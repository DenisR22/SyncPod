// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "SyncPod",
    platforms: [.macOS("15.0")],
    targets: [
        .target(name: "Capture"),
        .target(name: "AirPlay"),
        .executableTarget(name: "SyncPod", dependencies: ["Capture", "AirPlay"]),
    ],
    swiftLanguageModes: [.v5]
)
