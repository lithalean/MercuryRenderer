// swift-tools-version: 6.2
import PackageDescription

// MercuryRenderer — a standalone Metal rendering foundation.
//
//   • No default actor isolation. Renderer types are nonisolated and owned by
//     whichever thread drives them (the main thread in a game, an emulator's
//     GPU thread). Only the SwiftUI/MTKView bridge is explicitly @MainActor.
//   • Swift 6 language mode, so cross-thread misuse is a compile error rather
//     than a silent hop to the main thread.
//   • Zero package dependencies — Apple system frameworks only. It must never
//     depend on an engine or game built on top of it.
let package = Package(
    name: "MercuryRenderer",
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
        .tvOS(.v26)
    ],
    products: [
        .library(name: "MercuryRenderer", targets: ["MercuryRenderer"])
    ],
    dependencies: [],
    targets: [
        .target(
            name: "MercuryRenderer",
            resources: [
                // .metal sources are compiled into default.metallib by Xcode's
                // build system and land in Bundle.module automatically
                // (loaded via RendererShaderLibrary.make(_:)). Resources/ is
                // processed so Bundle.module is generated.
                .process("Resources")
            ],
            swiftSettings: [
                .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
                .enableUpcomingFeature("InferIsolatedConformances"),
                .enableUpcomingFeature("MemberImportVisibility")
            ]
        )
    ],
    swiftLanguageModes: [.v6]
)
