// swift-tools-version: 6.2
// G-Pilot: native macOS app that streams the screen to the student model on the HP and acts on its answers.
import PackageDescription

let package = Package(
    name: "Pilot",
    platforms: [.macOS(.v26)],
    targets: [
        .executableTarget(name: "Pilot", path: "Sources/Pilot")
    ],
    swiftLanguageModes: [.v5]
)
