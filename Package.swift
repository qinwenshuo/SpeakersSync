// swift-tools-version: 5.9
import PackageDescription
let package = Package(
    name: "DualSpeakerSync",
    platforms: [.macOS("14.2")],
    products: [.executable(name: "DualSpeakerSync", targets: ["DualSpeakerSync"])],
    targets: [
        .target(name: "CalibrationCore", publicHeadersPath: "include"),
        .target(name: "DSP", dependencies: ["CalibrationCore"], publicHeadersPath: "include", linkerSettings: [
            .linkedFramework("Foundation"), .linkedFramework("AudioToolbox"), .linkedFramework("CoreAudio")]),
        .executableTarget(name: "DualSpeakerSync", dependencies: ["DSP", "CalibrationCore"], linkerSettings: [
            .linkedFramework("SwiftUI"), .linkedFramework("ServiceManagement"), .linkedFramework("AVFoundation")])
    ]
)
