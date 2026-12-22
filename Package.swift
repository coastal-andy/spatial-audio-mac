// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "SpotifySpatialAudio",
    platforms: [.macOS("14.4")],
    targets: [
        // Real-time audio code. Plain C: no allocation, locks or ARC on the audio thread.
        .target(
            name: "SpatialCore",
            cSettings: [.unsafeFlags(["-O3", "-ffast-math", "-fno-finite-math-only"])],
            linkerSettings: [
                .linkedFramework("Accelerate"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("CoreFoundation"),
            ]
        ),
        .executableTarget(name: "SpotifySpatialAudio", dependencies: ["SpatialCore"]),
        .testTarget(name: "SpatialCoreTests", dependencies: ["SpatialCore", "SpotifySpatialAudio"]),
    ]
)
