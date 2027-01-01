// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Bandstand",
    platforms: [.macOS("14.4")],
    targets: [
        // Real-time audio code. No allocation, locks or Swift runtime on the audio thread.
        .target(
            name: "BandstandDSP",
            cxxSettings: [.unsafeFlags(["-O3", "-fno-exceptions", "-fno-rtti"])],
            linkerSettings: [.linkedFramework("CoreAudio")]
        ),
        // Models, presets, import/export. No UI, no hardware.
        .target(name: "BandstandCore", dependencies: ["BandstandDSP"]),
        .executableTarget(name: "Bandstand", dependencies: ["BandstandCore", "BandstandDSP"]),
        .testTarget(name: "BandstandTests", dependencies: ["BandstandCore", "BandstandDSP"]),
    ],
    swiftLanguageModes: [.v5],
    cxxLanguageStandard: .cxx20
)
