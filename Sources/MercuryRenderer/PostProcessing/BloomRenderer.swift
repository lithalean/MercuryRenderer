//
//  BloomRenderer.swift
//  MercuryRenderer
//
//  Dual-filter progressive bloom. Owns an rgba16Float pyramid at
//  half → 1/64 of the source resolution:
//  prefilter (13-tap + soft-knee HDR threshold) → downsample chain →
//  tent upsample-accumulate. `resultTexture` (the half-res top of the
//  pyramid) feeds TonemapRenderer, which applies the intensity scale.
//
//  Scratch follows the guard-on-size-change pattern of SceneRenderTarget;
//  teardown() frees everything when the setting turns off, so Off costs
//  zero memory.
//
//  Isolation: nonisolated; an instance belongs to the thread that encodes
//  the frame.
//

import Foundation
import Metal

public final class BloomRenderer {

    private let device: MTLDevice
    private let prefilterPipeline: MTLRenderPipelineState
    private let downsamplePipeline: MTLRenderPipelineState
    private let upsamplePipeline: MTLRenderPipelineState

    /// HDR brightness where bloom starts — at 1.0 only genuine HDR
    /// highlights (sun disc, water speculars, fire) contribute; the LDR
    /// image never blooms
    public var threshold: Float = 1.0

    /// Soft-knee half width (quadratic ramp below the threshold)
    public var softKnee: Float = 0.5

    /// Tent-filter radius in destination texels for the upsample chain
    public var filterRadius: Float = 1.0

    /// Per-accumulate attenuation for the upsample chain: deeper (wider)
    /// mips pass through more steps, so their contribution falls off
    /// geometrically (weight^level) — tight hot halos, no screen-wide blob
    public var levelWeight: Float = 0.72

    /// Bloom pyramid, [0] = half source res. Result accumulates into [0].
    private var chain: [MTLTexture] = []
    public private(set) var resultTexture: MTLTexture?

    private static let pyramidFormat = MTLPixelFormat.rgba16Float
    private static let maxLevels = 6
    private static let minLevelSize = 8

    // Must match Bloom.metal BloomPrefilterUniforms (bind with .stride)
    private struct PrefilterUniforms {
        var threshold: Float
        var knee: Float
    }

    /// Creates the bloom passes from MercuryRenderer's own library (where
    /// Bloom.metal is compiled).
    public convenience init(device: MTLDevice) throws {
        try self.init(device: device, library: RendererShaderLibrary.require(device))
    }

    /// Creates the bloom passes from `library`, which must contain the
    /// Bloom.metal functions.
    public init(device: MTLDevice, library: MTLLibrary) throws {
        self.device = device
        guard let vertex = library.makeFunction(name: "bloom_vertex"),
              let prefilter = library.makeFunction(name: "bloom_prefilter_fragment"),
              let downsample = library.makeFunction(name: "bloom_downsample_fragment"),
              let upsample = library.makeFunction(name: "bloom_upsample_fragment") else {
            throw RendererError.shaderCreationFailed("Could not create bloom shader functions")
        }

        func makePipeline(fragment: MTLFunction, label: String, additive: Bool) throws -> MTLRenderPipelineState {
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.label = label
            descriptor.vertexFunction = vertex
            descriptor.fragmentFunction = fragment
            descriptor.colorAttachments[0].pixelFormat = Self.pyramidFormat
            if additive {
                let attachment = descriptor.colorAttachments[0]!
                attachment.isBlendingEnabled = true
                attachment.sourceRGBBlendFactor = .one
                attachment.destinationRGBBlendFactor = .one
                attachment.sourceAlphaBlendFactor = .one
                attachment.destinationAlphaBlendFactor = .one
            }
            return try device.makeRenderPipelineState(descriptor: descriptor)
        }

        prefilterPipeline = try makePipeline(fragment: prefilter, label: "Bloom Prefilter Pipeline", additive: false)
        downsamplePipeline = try makePipeline(fragment: downsample, label: "Bloom Downsample Pipeline", additive: false)
        upsamplePipeline = try makePipeline(fragment: upsample, label: "Bloom Upsample Pipeline", additive: true)
    }

    /// Ensure the pyramid matches the source size (recreated only on
    /// change). Returns false when the size is degenerate or allocation
    /// fails — the caller should tonemap without bloom that frame.
    @discardableResult
    public func prepare(width: Int, height: Int) -> Bool {
        let topWidth = max(width / 2, 1)
        let topHeight = max(height / 2, 1)
        if let top = chain.first, top.width == topWidth, top.height == topHeight {
            return true
        }

        var textures: [MTLTexture] = []
        var levelWidth = topWidth
        var levelHeight = topHeight
        for level in 0..<Self.maxLevels {
            guard levelWidth >= Self.minLevelSize, levelHeight >= Self.minLevelSize else { break }
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: Self.pyramidFormat,
                width: levelWidth, height: levelHeight, mipmapped: false)
            descriptor.usage = [.renderTarget, .shaderRead]
            descriptor.storageMode = .private
            guard let texture = device.makeTexture(descriptor: descriptor) else {
                teardown()
                return false
            }
            texture.label = "Bloom Mip \(level)"
            textures.append(texture)
            levelWidth /= 2
            levelHeight /= 2
        }
        guard !textures.isEmpty else { return false }
        chain = textures
        resultTexture = textures.first
        return true
    }

    /// Free the pyramid when bloom turns off (in-flight command buffers
    /// keep the textures alive via refcounting)
    public func teardown() {
        chain = []
        resultTexture = nil
    }

    /// Encode the full bloom chain for this frame's HDR scene.
    /// `resultTexture` holds the accumulated half-res bloom afterwards.
    public func encode(commandBuffer: MTLCommandBuffer, source: MTLTexture) {
        guard !chain.isEmpty else { return }

        // Prefilter: full-res HDR → thresholded half-res mip 0
        var uniforms = PrefilterUniforms(threshold: threshold, knee: softKnee)
        encodePass(commandBuffer: commandBuffer,
                   pipeline: prefilterPipeline,
                   label: "Bloom Prefilter",
                   source: source, target: chain[0], loadAction: .dontCare) { encoder in
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<PrefilterUniforms>.stride, index: 0)
        }

        // Downsample the pyramid
        for level in 0..<(chain.count - 1) {
            encodePass(commandBuffer: commandBuffer,
                       pipeline: downsamplePipeline,
                       label: "Bloom Downsample \(level + 1)",
                       source: chain[level], target: chain[level + 1], loadAction: .dontCare)
        }

        // Tent upsample, accumulating additively back into mip 0
        var params = SIMD2<Float>(filterRadius, levelWeight)
        for level in stride(from: chain.count - 1, to: 0, by: -1) {
            encodePass(commandBuffer: commandBuffer,
                       pipeline: upsamplePipeline,
                       label: "Bloom Upsample \(level - 1)",
                       source: chain[level], target: chain[level - 1], loadAction: .load) { encoder in
                encoder.setFragmentBytes(&params, length: MemoryLayout<SIMD2<Float>>.stride, index: 0)
            }
        }
    }

    private func encodePass(commandBuffer: MTLCommandBuffer,
                            pipeline: MTLRenderPipelineState,
                            label: String,
                            source: MTLTexture,
                            target: MTLTexture,
                            loadAction: MTLLoadAction,
                            configure: ((MTLRenderCommandEncoder) -> Void)? = nil) {
        let descriptor = MTLRenderPassDescriptor()
        descriptor.colorAttachments[0].texture = target
        descriptor.colorAttachments[0].loadAction = loadAction
        descriptor.colorAttachments[0].storeAction = .store
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor) else { return }
        encoder.label = label
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentTexture(source, index: 0)
        configure?(encoder)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
    }
}
