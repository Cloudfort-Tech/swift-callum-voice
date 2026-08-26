// swift-tools-version:5.5
import PackageDescription

let package = Package(
    name: "CallumVoice",
    platforms: [
        .iOS(.v13),
        .macOS(.v10_15),
        .tvOS(.v13),
        .watchOS(.v6)
    ],
    products: [
        .library(
            name: "CallumVoice",
            targets: ["CallumVoice"]
        ),
    ],
    dependencies: [],
    targets: [
        .target(
            name: "CallumVoice",
            dependencies: [],
            path: "Sources/CallumVoice"
        ),
        .testTarget(
            name: "CallumVoiceTests",
            dependencies: ["CallumVoice"],
            path: "Tests/CallumVoiceTests"
        ),
    ]
)
