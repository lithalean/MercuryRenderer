//
//  TonemapRenderer.swift
//  MercuryRenderer
//
//  HDR → drawable resolve pass. Once the scene
//  target is rgba16Float the blit present paths silently no-op on the
//  format mismatch, so this fullscreen pass is the required final step:
//  it composites bloom in HDR, applies exposure, soft-clips highlights,
//  and writes the SDR drawable while preserving scene alpha (the gameplay
//  layer composites transparently over layers behind it when the scene is not opaque).
//
//  Isolation: nonisolated; an instance belongs to the thread that encodes
//  the frame.
//

import Foundation
import Metal

public final class TonemapRenderer {

    private let device: MTLDevice
    private let pipeline: MTLRenderPipelineState

    /// Scene multiplier applied before the curve (1.0 = neutral).
    /// Dev constant for v1; the eye-adaptation hook would drive it later.
    public var exposure: Float = 1.0

    /// Bloom contribution scale — conservative by design (the look is
    /// soft-cel, not photoreal; bloom should read as "the light got
    /// prettier", never smoky)
    public var bloomIntensity: Float = 0.2

    /// The curve is identity below this value, so the LDR toon image is
    /// untouched and only genuine HDR highlights compress
    public var shoulderKnee: Float = 0.8

    // Must match Tonemap.metal TonemapUniforms (bind with .stride, not .size)
    private struct TonemapUniforms {
        var exposure: Float
        var bloomIntensity: Float
        var shoulderKnee: Float
        var hasBloom: UInt32
    }

    /// Creates the tonemap pass from MercuryRenderer's own library (where
    /// Tonemap.metal is compiled).
    public convenience init(device: MTLDevice,
                            drawablePixelFormat: MTLPixelFormat = .bgra8Unorm) throws {
        try self.init(device: device,
                      library: RendererShaderLibrary.require(device),
                      drawablePixelFormat: drawablePixelFormat)
    }

    /// Creates the tonemap pass from `library`, which must contain the
    /// Tonemap.metal functions.
    public init(device: MTLDevice, library: MTLLibrary,
                drawablePixelFormat: MTLPixelFormat = .bgra8Unorm) throws {
        self.device = device
        guard let vertex = library.makeFunction(name: "tonemap_vertex"),
              let fragment = library.makeFunction(name: "tonemap_fragment") else {
            throw RendererError.shaderCreationFailed("Could not create tonemap shader functions")
        }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.label = "Tonemap Pipeline"
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = fragment
        descriptor.colorAttachments[0].pixelFormat = drawablePixelFormat
        pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
    }

    /// Resolve the HDR color (+ optional bloom) into the drawable.
    /// Every pixel is written, so the pass loads .dontCare.
    public func encode(commandBuffer: MTLCommandBuffer,
                       color: MTLTexture,
                       bloom: MTLTexture?,
                       to drawableTexture: MTLTexture) {
        let descriptor = MTLRenderPassDescriptor()
        descriptor.colorAttachments[0].texture = drawableTexture
        descriptor.colorAttachments[0].loadAction = .dontCare
        descriptor.colorAttachments[0].storeAction = .store
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor) else { return }
        encoder.label = "Tonemap (HDR → Drawable)"
        encoder.setRenderPipelineState(pipeline)

        var uniforms = TonemapUniforms(exposure: exposure,
                                       bloomIntensity: bloomIntensity,
                                       shoulderKnee: shoulderKnee,
                                       hasBloom: bloom != nil ? 1 : 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<TonemapUniforms>.stride, index: 0)
        encoder.setFragmentTexture(color, index: 0)
        // The shader only samples texture(1) behind the hasBloom flag;
        // binding color as a placeholder keeps the argument table valid
        encoder.setFragmentTexture(bloom ?? color, index: 1)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
    }
}
