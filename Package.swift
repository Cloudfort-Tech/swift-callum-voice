// swift-tools-version:5.9
import PackageDescription

// Product/target module name is `CloudfortCallum` — the name the published
// docs use (`import CloudfortCallum`). The repository URL
// https://github.com/Cloudfort-Tech/swift-callum-voice.git resolves to this
// package; consuming it as
//   .package(url: "https://github.com/Cloudfort-Tech/swift-callum-voice.git", from: "0.0.1")
// yields the `CloudfortCallum` library product.
//
// Platforms: iPadOS ships inside `.iOS`; visionOS needs tools 5.9+ and the
// `.visionOS(.v1)` declaration. The minimums below match the APIs this target
// actually calls: `NWConnection` (iOS 12/macOS 10.14), AVAudioEnvironmentNode
// (iOS 8/macOS 10.10), `AVAudioInputNode.setVoiceProcessingEnabled` and
// `setVoiceProcessingAGCEnabled` (iOS 13/macOS 10.15). .macOS(.v11) is chosen
// above the bare API minimum because visionOS-era audio-session behavior and
// the voice-processing unit are only jointly tested on macOS 11+; lowering it
// would not enable any API used here.
//
// Callum protocol v2 keeps this package dependency-free: SPM consumers get the
// pure-Swift build (v2 framing with PCM payloads, UDP data plane, noise gate,
// spatial field, measured RTT). Opus encoding needs a real libopus — Apple has
// no public Opus encoder — so link one yourself and enable the gated backend:
//
//   1. Add an Opus binary/library target exposed as module `Opus`, `COpus`, or
//      `libopus` (e.g. an Opus XCFramework, or a system C shim with a modulemap).
//   2. Add `.define("CALLUM_LIBOPUS")` to the CloudfortCallum target's swiftSettings.
//
// `Codec/LibopusBackend.swift` compiles in only when both conditions hold;
// otherwise the SDK sends PCM inside v2 framing and reports it honestly via
// the degraded/codec-changed events instead of pretending Opus is present.
// CocoaPods consumers get the same split via the `Opus` subspec (`libopus` pod).
let package = Package(
    name: "swift-callum-voice",
    platforms: [
        .iOS(.v13),
        .macOS(.v11),
        .visionOS(.v1),
        .tvOS(.v13),
        .watchOS(.v6)
    ],
    products: [
        .library(
            name: "CloudfortCallum",
            targets: ["CloudfortCallum"]
        ),
    ],
    dependencies: [],
    targets: [
        .target(
            name: "CloudfortCallum",
            dependencies: [],
            path: "Sources/CloudfortCallum"
        ),
        .testTarget(
            name: "CloudfortCallumTests",
            dependencies: ["CloudfortCallum"],
            path: "Tests/CloudfortCallumTests"
        ),
    ]
)
