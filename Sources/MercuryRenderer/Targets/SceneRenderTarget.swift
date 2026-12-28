//
//  SceneRenderTarget.swift
//  MercuryRenderer
//
//  Offscreen scene render target for a frame loop. The scene pass renders
//  into an owned color + depth pair instead of the drawable's implicit
//  target, then copies to the drawable. At full resolution this is visually
//  a no-op; it is the seam MetalFX temporal upscaling encodes through (the
//  upscaler reads offscreen color/depth/motion and writes the drawable).
//

import Foundation
import Metal

/// Owns the offscreen color + depth textures the scene pass renders into,
/// sized to the drawable or to the MetalFX input resolution.
/// `prepare` runs every frame and only recreates textures on size change.
/// In-flight
/// command buffers keep replaced textures alive via Metal refcounting, so
/// mid-session recreation is safe.
///
/// Isolation: nonisolated; an instance belongs to the thread that encodes
/// the frame.
public final class SceneRenderTarget {

    private let device: MTLDevice

    public private(set) var colorTexture: MTLTexture?
    public private(set) var depthTexture: MTLTexture?

    /// Per-pixel motion vectors (rg16Float, pixels) — allocated only while
    /// `motionVectorsEnabled`; written by the caller's velocity pass after the scene
    /// pass, consumed by the MetalFX temporal scaler
    public private(set) var velocityTexture: MTLTexture?

    /// When true, the depth attachment is stored after the scene pass (the
    /// velocity reprojection and MetalFX read it) and the velocity texture is
    /// kept allocated. Off = zero extra bandwidth/memory.
    public var motionVectorsEnabled: Bool = false

    /// When true, the depth attachment is stored for post passes that
    /// sample it (light rays reconstruct world positions from it) even
    /// while motion vectors are off. No velocity texture is allocated.
    public var storeDepthForPostFX: Bool = false

    public let colorPixelFormat: MTLPixelFormat
    public let depthPixelFormat: MTLPixelFormat

    public init(device: MTLDevice,
                colorPixelFormat: MTLPixelFormat = .bgra8Unorm,
                depthPixelFormat: MTLPixelFormat = .depth32Float) {
        self.device = device
        self.colorPixelFormat = colorPixelFormat
        self.depthPixelFormat = depthPixelFormat
    }

    /// Ensure the offscreen textures match the requested size, recreating
    /// them only on change. Returns false when the size is degenerate or
    /// allocation fails (caller should skip the frame).
    @discardableResult
    public func prepare(width: Int, height: Int) -> Bool {
        guard width > 0, height > 0 else { return false }

        if colorTexture == nil || colorTexture!.width != width || colorTexture!.height != height {
            let colorDescriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: colorPixelFormat, width: width, height: height, mipmapped: false)
            // shaderRead: the MetalFX scaler consumes this texture
            colorDescriptor.usage = [.renderTarget, .shaderRead]
            colorDescriptor.storageMode = .private

            let depthDescriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: depthPixelFormat, width: width, height: height, mipmapped: false)
            // shaderRead: velocity reprojection + MetalFX sample the depth
            depthDescriptor.usage = [.renderTarget, .shaderRead]
            depthDescriptor.storageMode = .private

            guard let color = device.makeTexture(descriptor: colorDescriptor),
                  let depth = device.makeTexture(descriptor: depthDescriptor) else {
                colorTexture = nil
                depthTexture = nil
                velocityTexture = nil
                return false
            }
            color.label = "SceneColor"
            depth.label = "SceneDepth"
            colorTexture = color
            depthTexture = depth
        }

        // Velocity target follows the motion-vectors toggle and the scene size
        if motionVectorsEnabled {
            if velocityTexture == nil || velocityTexture!.width != width || velocityTexture!.height != height {
                let velocityDescriptor = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: .rg16Float, width: width, height: height, mipmapped: false)
                velocityDescriptor.usage = [.renderTarget, .shaderRead]
                velocityDescriptor.storageMode = .private
                velocityTexture = device.makeTexture(descriptor: velocityDescriptor)
                velocityTexture?.label = "SceneVelocity"
            }
        } else if velocityTexture != nil {
            velocityTexture = nil
        }

        return true
    }

    /// Render pass descriptor targeting the offscreen pair — mirrors the
    /// drawable pass it replaces (clear color/depth come from the hosting
    /// view so the transparent compositing over layers behind the view is unchanged).
    public func makeRenderPassDescriptor(clearColor: MTLClearColor,
                                         clearDepth: Double) -> MTLRenderPassDescriptor? {
        guard let color = colorTexture, let depth = depthTexture else { return nil }
        let descriptor = MTLRenderPassDescriptor()
        descriptor.colorAttachments[0].texture = color
        descriptor.colorAttachments[0].loadAction = .clear
        descriptor.colorAttachments[0].clearColor = clearColor
        descriptor.colorAttachments[0].storeAction = .store   // blit/MetalFX reads it
        descriptor.depthAttachment.texture = depth
        descriptor.depthAttachment.loadAction = .clear
        descriptor.depthAttachment.clearDepth = clearDepth
        // Velocity reprojection / MetalFX / light rays read the depth after
        // the pass; with none of them active, skip the store bandwidth (TBDR)
        descriptor.depthAttachment.storeAction =
            (motionVectorsEnabled || storeDepthForPostFX) ? .store : .dontCare
        return descriptor
    }

    /// Copy the offscreen color into the drawable (the MetalFX-off path).
    /// Requires identical sizes and pixel formats — guaranteed while the
    /// target is prepared from the drawable's own dimensions.
    public func encodeBlit(to drawableTexture: MTLTexture, commandBuffer: MTLCommandBuffer) {
        guard let color = colorTexture,
              color.width == drawableTexture.width,
              color.height == drawableTexture.height,
              color.pixelFormat == drawableTexture.pixelFormat,
              let blit = commandBuffer.makeBlitCommandEncoder() else { return }
        blit.label = "SceneColor → Drawable"
        blit.copy(from: color, to: drawableTexture)
        blit.endEncoding()
    }
}
