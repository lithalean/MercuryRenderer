//
//  RenderView.swift
//  MercuryRenderer
//
//  Generic SwiftUI host for an MTKView. It knows nothing about what is
//  drawn: the caller supplies the device, an MTKViewDelegate that encodes
//  each frame, and the view configuration. A game engine hosts its frame
//  coordinator through this; an app without an engine hosts its own frame
//  presenter the same way.
//
//  This is the only @MainActor type in MercuryRenderer — MTKView and SwiftUI
//  require it. The renderers it drives are nonisolated.
//

import SwiftUI
import MetalKit

#if os(macOS)
public typealias ViewRepresentable = NSViewRepresentable
#else
public typealias ViewRepresentable = UIViewRepresentable
#endif

/// How the hosted MTKView is set up. Defaults suit a gameplay viewport
/// layered over other views (transparent, depth32Float, continuous 60 fps,
/// readable drawables for post passes).
public struct RenderViewConfiguration: Sendable {
    public var colorPixelFormat: MTLPixelFormat
    public var depthStencilPixelFormat: MTLPixelFormat
    public var clearColor: MTLClearColor
    /// False lets SwiftUI layers behind the view show through.
    public var isOpaque: Bool
    /// False allows drawables to be blit/sample targets (post passes, MetalFX).
    public var framebufferOnly: Bool
    public var preferredFramesPerSecond: Int

    public init(colorPixelFormat: MTLPixelFormat = .bgra8Unorm,
                depthStencilPixelFormat: MTLPixelFormat = .depth32Float,
                clearColor: MTLClearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0),
                isOpaque: Bool = false,
                framebufferOnly: Bool = false,
                preferredFramesPerSecond: Int = 60) {
        self.colorPixelFormat = colorPixelFormat
        self.depthStencilPixelFormat = depthStencilPixelFormat
        self.clearColor = clearColor
        self.isOpaque = isOpaque
        self.framebufferOnly = framebufferOnly
        self.preferredFramesPerSecond = preferredFramesPerSecond
    }
}

/// Hosts an MTKView driven by `delegate`. The view keeps `delegate` alive
/// (MTKView only holds it weakly).
@MainActor
public struct RenderView: ViewRepresentable {
    public let device: MTLDevice?
    public let delegate: MTKViewDelegate
    public let configuration: RenderViewConfiguration

    public init(device: MTLDevice?,
                delegate: MTKViewDelegate,
                configuration: RenderViewConfiguration = RenderViewConfiguration()) {
        self.device = device
        self.delegate = delegate
        self.configuration = configuration
    }

    /// Holds the delegate strongly for the lifetime of the hosted view.
    public final class Coordinator {
        var delegate: MTKViewDelegate
        init(delegate: MTKViewDelegate) { self.delegate = delegate }
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(delegate: delegate)
    }

    private func makeMTKView() -> MTKView {
        let view = MTKView()
        view.device = device
        view.delegate = delegate
        view.colorPixelFormat = configuration.colorPixelFormat
        view.depthStencilPixelFormat = configuration.depthStencilPixelFormat
        view.clearColor = configuration.clearColor
        #if os(macOS)
        view.layer?.isOpaque = configuration.isOpaque
        #else
        view.layer.isOpaque = configuration.isOpaque
        #endif
        view.framebufferOnly = configuration.framebufferOnly
        view.isPaused = false                 // continuous rendering
        view.enableSetNeedsDisplay = false    // driven by the display link
        view.preferredFramesPerSecond = configuration.preferredFramesPerSecond
        return view
    }

    /// SwiftUI can re-create this struct with a different delegate for the
    /// same hosted view; follow it, or the view keeps drawing with the old one.
    private func update(_ view: MTKView, coordinator: Coordinator) {
        guard coordinator.delegate !== delegate else { return }
        coordinator.delegate = delegate
        view.delegate = delegate
    }

    #if os(macOS)
    public func makeNSView(context: Context) -> MTKView { makeMTKView() }
    public func updateNSView(_ nsView: MTKView, context: Context) {
        update(nsView, coordinator: context.coordinator)
    }
    #else
    public func makeUIView(context: Context) -> MTKView { makeMTKView() }
    public func updateUIView(_ uiView: MTKView, context: Context) {
        update(uiView, coordinator: context.coordinator)
    }
    #endif
}
