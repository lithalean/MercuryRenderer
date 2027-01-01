//
//  MetalFXUpscaler.swift
//  MercuryRenderer
//
//  MetalFX temporal upscaling.
//  Wraps MTLFXTemporalScaler: the scene renders at a reduced input
//  resolution into SceneRenderTarget (color + depth + velocity), and the
//  scaler reconstructs a full-resolution image into an owned output texture
//  which the frame loop blits to the drawable.
//
//  Why an owned output instead of the drawable: the scaler requires
//  shader-writable output; MTKView drawables don't carry .shaderWrite.
//  The extra full-res blit is cheap and reuses the SceneRenderTarget blit path.
//
//  Inputs contract:
//  - motion texture: rg16Float, (prevScreenPos - currentScreenPos) in pixels
//    at input resolution, from UNJITTERED matrices → motionVectorScale = 1,
//    isJitteredMotionVectorsEnabled stays false
//  - depth: scene depth (standard, not reversed), stored + shaderRead
//  - jitter: the sub-pixel offset applied to the projection matrix each
//    frame (e.g. a Halton sequence), handed to the scaler in pixel units
//
//  Isolation: nonisolated. An instance belongs to the thread that encodes
//  the frame (the main thread in a game, an emulator's GPU thread);
//  don't share one instance across threads.
//

import Foundation
import Metal
#if canImport(MetalFX)
import MetalFX
#endif

public final class MetalFXUpscaler {

    /// Whether this device can create a temporal scaler at all. Cache the
    /// result at launch; unsupported hardware silently keeps the legacy
    /// drawable-scale path.
    public static func isSupported(device: MTLDevice) -> Bool {
        #if canImport(MetalFX)
        // The temporal scaler arrived in tvOS 27.2; older tvOS reports
        // unsupported, exactly like hardware without MetalFX
        guard #available(tvOS 27.2, *) else { return false }
        return MTLFXTemporalScalerDescriptor.supportsDevice(device)
        #else
        return false
        #endif
    }

    /// System-default-device support, computed once — for the settings UIs
    /// to hide the MetalFX row on unsupported hardware (features can't reach
    /// the game's device; the system default is the same GPU in practice)
    public static let deviceSupported: Bool = {
        guard let device = MTLCreateSystemDefaultDevice() else { return false }
        return isSupported(device: device)
    }()

    private let device: MTLDevice

    #if canImport(MetalFX)
    // Stored type-erased: a stored property can't carry the tvOS 27.2
    // availability the MTLFXTemporalScaler type requires
    private var scalerStorage: AnyObject?

    @available(tvOS 27.2, *)
    private var scaler: (any MTLFXTemporalScaler)? {
        get { scalerStorage as? any MTLFXTemporalScaler }
        set { scalerStorage = newValue }
    }
    #endif

    /// Full-resolution upscaled result (valid after encode)
    public private(set) var outputTexture: MTLTexture?

    /// Alpha-restoring output → drawable composite (see setupComposite)
    private var compositePipeline: MTLRenderPipelineState?

    private var inputWidth = 0
    private var inputHeight = 0
    private var outputWidth = 0
    private var outputHeight = 0
    private var colorFormat: MTLPixelFormat = .invalid
    private var depthFormat: MTLPixelFormat = .invalid

    public init(device: MTLDevice) {
        self.device = device
    }

    /// Ensure the scaler + output texture match the requested sizes and
    /// formats, recreating only on change (scaler creation is expensive — descriptor
    /// sizes are baked in). Returns false when the effect can't be created;
    /// the caller should fall back to the legacy path and stop asking.
    @discardableResult
    public func prepare(inputWidth: Int, inputHeight: Int,
                        outputWidth: Int, outputHeight: Int,
                        colorFormat: MTLPixelFormat = .bgra8Unorm,
                        depthFormat: MTLPixelFormat = .depth32Float) -> Bool {
        #if canImport(MetalFX)
        guard #available(tvOS 27.2, *) else { return false }
        guard inputWidth > 0, inputHeight > 0,
              outputWidth >= inputWidth, outputHeight >= inputHeight else { return false }

        if scaler != nil, outputTexture != nil,
           inputWidth == self.inputWidth, inputHeight == self.inputHeight,
           outputWidth == self.outputWidth, outputHeight == self.outputHeight,
           colorFormat == self.colorFormat, depthFormat == self.depthFormat {
            return true
        }

        let descriptor = MTLFXTemporalScalerDescriptor()
        descriptor.inputWidth = inputWidth
        descriptor.inputHeight = inputHeight
        descriptor.outputWidth = outputWidth
        descriptor.outputHeight = outputHeight
        descriptor.colorTextureFormat = colorFormat
        descriptor.depthTextureFormat = depthFormat
        descriptor.motionTextureFormat = .rg16Float
        descriptor.outputTextureFormat = colorFormat
        // LDR toon content in bgra8Unorm: auto-exposure isn't needed and can
        // pump scene brightness against the layers composited around the scene
        descriptor.isAutoExposureEnabled = false

        guard let scaler = descriptor.makeTemporalScaler(device: device) else {
            invalidate()
            return false
        }
        // Recreation is expensive — this should print once per size change,
        // not per frame (a per-frame stream here = the perf bug)
        #if DEBUG
        print("🔍 MetalFX scaler created: \(inputWidth)×\(inputHeight) → \(outputWidth)×\(outputHeight)")
        #endif
        // The velocity input is already in pixels pointing current → previous
        scaler.motionVectorScaleX = 1.0
        scaler.motionVectorScaleY = 1.0
        self.scaler = scaler

        let outputDescriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: colorFormat, width: outputWidth, height: outputHeight, mipmapped: false)
        outputDescriptor.usage = [.renderTarget, .shaderRead, .shaderWrite]
        outputDescriptor.storageMode = .private
        outputTexture = device.makeTexture(descriptor: outputDescriptor)
        outputTexture?.label = "MetalFXOutput"

        self.inputWidth = inputWidth
        self.inputHeight = inputHeight
        self.outputWidth = outputWidth
        self.outputHeight = outputHeight
        self.colorFormat = colorFormat
        self.depthFormat = depthFormat
        return outputTexture != nil
        #else
        return false
        #endif
    }

    /// Free the scaler + output when upscaling turns off (in-flight command
    /// buffers keep them alive via refcounting)
    public func invalidate() {
        #if canImport(MetalFX)
        scalerStorage = nil
        #endif
        outputTexture = nil
        inputWidth = 0
        inputHeight = 0
        outputWidth = 0
        outputHeight = 0
        colorFormat = .invalid
        depthFormat = .invalid
    }

    /// Encode the upscale: low-res color/depth/motion → full-res
    /// outputTexture. Returns the output for the drawable blit, or nil if
    /// the scaler isn't ready.
    public func encode(commandBuffer: MTLCommandBuffer,
                       colorTexture: MTLTexture,
                       depthTexture: MTLTexture,
                       motionTexture: MTLTexture,
                       jitter: SIMD2<Float>) -> MTLTexture? {
        #if canImport(MetalFX)
        guard #available(tvOS 27.2, *) else { return nil }
        guard let scaler, let output = outputTexture else { return nil }
        scaler.colorTexture = colorTexture
        scaler.depthTexture = depthTexture
        scaler.motionTexture = motionTexture
        scaler.outputTexture = output
        // Sign convention: the projection jitter of +j pixels shifts the
        // rendered sampling grid by -j in screen space (NDC/texture y flip
        // folded in) — if the upscaled image wobbles or stays soft on
        // device, flipping these signs is the first knob to try
        scaler.jitterOffsetX = -jitter.x
        scaler.jitterOffsetY = -jitter.y
        scaler.inputContentWidth = inputWidth
        scaler.inputContentHeight = inputHeight
        scaler.encode(commandBuffer: commandBuffer)
        return output
        #else
        return nil
        #endif
    }

    /// Build the alpha-restoring composite pipeline (MetalFXComposite.metal).
    /// Call once before the first encodeComposite; safe to call repeatedly.
    /// Needed because the scaler does not preserve alpha and the gameplay
    /// layer is transparent over layers behind it — a plain copy blacks them out.
    /// `library` defaults to MercuryRenderer's own library, which is where
    /// MetalFXComposite.metal is compiled.
    public func setupComposite(library: MTLLibrary? = nil, drawablePixelFormat: MTLPixelFormat = .bgra8Unorm) {
        guard compositePipeline == nil else { return }
        guard let library = library ?? RendererShaderLibrary.make(device),
              let vertex = library.makeFunction(name: "metalfx_composite_vertex"),
              let fragment = library.makeFunction(name: "metalfx_composite_fragment") else { return }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.label = "MetalFX Composite Pipeline"
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = fragment
        descriptor.colorAttachments[0].pixelFormat = drawablePixelFormat
        compositePipeline = try? device.makeRenderPipelineState(descriptor: descriptor)
    }

    /// Write the upscaled RGB into the drawable with alpha restored from the
    /// low-res scene color (fullscreen pass), compensating the alpha sample
    /// for this frame's camera jitter (alpha isn't temporally reconstructed —
    /// uncompensated it makes silhouettes against the sky crawl). Falls back
    /// to a plain copy if the composite pipeline isn't available.
    public func encodeComposite(to drawableTexture: MTLTexture,
                                sceneColor: MTLTexture,
                                jitter: SIMD2<Float>,
                                commandBuffer: MTLCommandBuffer) {
        guard let output = outputTexture,
              output.width == drawableTexture.width,
              output.height == drawableTexture.height else { return }

        guard let pipeline = compositePipeline else {
            encodeCopy(to: drawableTexture, commandBuffer: commandBuffer)
            return
        }

        let descriptor = MTLRenderPassDescriptor()
        descriptor.colorAttachments[0].texture = drawableTexture
        descriptor.colorAttachments[0].loadAction = .dontCare   // every pixel written
        descriptor.colorAttachments[0].storeAction = .store
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor) else { return }
        encoder.label = "MetalFX Composite"
        encoder.setRenderPipelineState(pipeline)
        // Projection jitter of +j shifts rasterized content by −j pixels, so
        // the unjittered content for uv sits at uv − j/renderSize (matches
        // the scaler's jitterOffset = −j convention; flip together if ever
        // retuned)
        var jitterUV = SIMD2<Float>(jitter.x / Float(sceneColor.width),
                                    jitter.y / Float(sceneColor.height))
        encoder.setFragmentBytes(&jitterUV, length: MemoryLayout<SIMD2<Float>>.size, index: 0)
        encoder.setFragmentTexture(output, index: 0)
        encoder.setFragmentTexture(sceneColor, index: 1)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
    }

    /// Copy the upscaled output into the drawable (sizes/formats must match).
    /// NOTE: loses alpha (opaque sky) — prefer encodeComposite.
    public func encodeCopy(to drawableTexture: MTLTexture, commandBuffer: MTLCommandBuffer) {
        guard let output = outputTexture,
              output.width == drawableTexture.width,
              output.height == drawableTexture.height,
              output.pixelFormat == drawableTexture.pixelFormat,
              let blit = commandBuffer.makeBlitCommandEncoder() else { return }
        blit.label = "MetalFXOutput → Drawable"
        blit.copy(from: output, to: drawableTexture)
        blit.endEncoding()
    }
}
