// swift-tools-version: 5.9
import PackageDescription
let package = Package(
    name: "SpeakersSync",
    platforms: [.macOS("14.2")],
    products: [.executable(name: "SpeakersSync", targets: ["SpeakersSync"])],
    targets: [
        .target(name: "CalibrationCore", publicHeadersPath: "include"),
        .target(name: "DSP", dependencies: ["CalibrationCore"], publicHeadersPath: "include", linkerSettings: [
            .linkedFramework("Foundation"), .linkedFramework("AudioToolbox"), .linkedFramework("CoreAudio")]),
        .executableTarget(name: "SpeakersSync", dependencies: ["DSP", "CalibrationCore"], linkerSettings: [
            .linkedFramework("SwiftUI"), .linkedFramework("ServiceManagement"), .linkedFramework("AVFoundation")])
    ]
)
