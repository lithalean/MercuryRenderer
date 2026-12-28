# MercuryRenderer

A small Metal rendering foundation for Apple platforms: offscreen render targets, MetalFX temporal upscaling, HDR bloom and tonemapping, and a SwiftUI host for a Metal view.

MercuryRenderer was extracted from the Mercury game engine so the same code can be used by apps that don't have an engine at all. It draws no scene of its own. You render your frame; it gives you the targets to render into and the passes that take the result to the screen.

- **Zero package dependencies.** Apple system frameworks only (Metal, MetalKit, MetalFX, SwiftUI for hosting).
- **No actor isolation.** Renderer types are nonisolated and belong to whichever thread encodes the frame, so they work from a render thread as well as the main thread. Only `RenderView` is `@MainActor`.
- **Swift 6 language mode.**
- **Self-contained shaders.** Each pass loads its functions from the package's own Metal library.

## Requirements

| Platform | Minimum |
| --- | --- |
| macOS | 14 |
| iOS / iPadOS | 17 |
| tvOS | 26 (MetalFX upscaling needs 27.2) |

Swift tools 6.2 (Xcode 26 or later). The shaders are compiled by Xcode's build system, so build with Xcode or `xcodebuild`, not `swift build`.

## Installation

```swift
dependencies: [
    .package(url: "https://github.com/lithalean/MercuryRenderer.git", branch: "main")
],
targets: [
    .target(name: "YourTarget", dependencies: ["MercuryRenderer"])
]
```

## What's included

| Type | Purpose |
| --- | --- |
| `SceneRenderTarget` | Owns offscreen color, depth and (optionally) motion-vector textures, recreated only when the size changes. |
| `MetalFXUpscaler` | Wraps `MTLFXTemporalScaler`: low-resolution color, depth and motion in, full-resolution image out. |
| `BloomRenderer` | Dual-filter progressive bloom over an HDR source. |
| `TonemapRenderer` | Resolves an HDR image (plus optional bloom) into the SDR drawable. |
| `RenderView` | SwiftUI host for an `MTKView`, driven by your `MTKViewDelegate`. |
| `RendererShaderLibrary` | Loads the package's compiled Metal library. |

## Usage

Render your scene into an HDR target, then bloom and tonemap it into the drawable:

```swift
import MercuryRenderer

let target = SceneRenderTarget(device: device, colorPixelFormat: .rgba16Float)
let bloom = try BloomRenderer(device: device)
let tonemap = try TonemapRenderer(device: device, drawablePixelFormat: view.colorPixelFormat)

// Each frame:
guard target.prepare(width: width, height: height),
      let pass = target.makeRenderPassDescriptor(clearColor: clearColor, clearDepth: 1.0),
      let sceneColor = target.colorTexture else { return }

// ... encode your scene into `pass` ...

var bloomTexture: MTLTexture?
if bloom.prepare(width: width, height: height) {
    bloom.encode(commandBuffer: commandBuffer, source: sceneColor)
    bloomTexture = bloom.resultTexture
}
tonemap.encode(commandBuffer: commandBuffer,
               color: sceneColor,
               bloom: bloomTexture,
               to: drawable.texture)
```

Host the view in SwiftUI:

```swift
RenderView(device: device, delegate: myFrameDelegate)
```

### Threading

An instance belongs to the thread that encodes with it. Don't share one instance across threads.

## License

BSD 3-Clause. See [LICENSE](LICENSE).
