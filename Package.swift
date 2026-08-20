// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MeetingScribe",
    // macOS 15 is required for SCStream microphone capture, which keeps the mic
    // and system audio on a single clock.
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(
            name: "MeetingScribe",
            path: "Sources/MeetingScribe",
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
