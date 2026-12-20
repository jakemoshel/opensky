// swift-tools-version: 6.0
// Skydrift macOS client. Builds with Command Line Tools only (no Xcode):
//   swift build && swift test
import Foundation
import PackageDescription

let v5: [SwiftSetting] = [.swiftLanguageMode(.v5)]

// With Command Line Tools only, swift-testing's Testing.framework lives outside
// the default search path. Add it when present (no-op under full Xcode).
let cltFrameworks = "/Library/Developer/CommandLineTools/Library/Developer/Frameworks"
let hasCLTTesting = FileManager.default.fileExists(atPath: cltFrameworks + "/Testing.framework")
// The CLT copy of _Testing_Foundation ships without a module, so the
// Testing+Foundation cross-import overlay is turned off.
let testSwift: [SwiftSetting] = v5 + (hasCLTTesting
    ? [.unsafeFlags(["-F", cltFrameworks, "-Xfrontend", "-disable-cross-import-overlays"])] : [])
let testLink: [LinkerSetting] = hasCLTTesting ? [.unsafeFlags(["-F", cltFrameworks, "-Xlinker", "-rpath", "-Xlinker", cltFrameworks])] : []

let package = Package(
    name: "Skydrift",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "SkydriftCore", targets: ["SkydriftCore"]),
        .library(name: "SkydriftClient", targets: ["SkydriftClient"]),
        .executable(name: "SkydriftApp", targets: ["SkydriftApp"]),
        .executable(name: "skydrift-client", targets: ["skydrift-client"]),
        .executable(name: "FixtureApp", targets: ["FixtureApp"]),
    ],
    dependencies: [
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.7"),
    ],
    targets: [
        // Pure Foundation: protocol, parser, mapping, event planning, kill switch.
        .target(name: "SkydriftCore", swiftSettings: v5),
        // macOS frameworks: capture, audio, executor, input tap, overlay, session.
        .target(
            name: "SkydriftClient",
            dependencies: [
                "SkydriftCore",
                .product(name: "FluidAudio", package: "FluidAudio"),
            ],
            resources: [.copy("Resources/Annotations")],
            swiftSettings: v5,
            linkerSettings: [
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("AppKit"),
                .linkedFramework("Carbon"),
            ]
        ),
        .executableTarget(
            name: "SkydriftApp",
            dependencies: ["SkydriftCore", "SkydriftClient"],
            swiftSettings: v5,
            linkerSettings: [.linkedFramework("Carbon"), .linkedFramework("Security")]
        ),
        .executableTarget(name: "skydrift-client", dependencies: ["SkydriftCore", "SkydriftClient"], swiftSettings: v5),
        .executableTarget(name: "FixtureApp", swiftSettings: v5),
        .testTarget(name: "SkydriftCoreTests", dependencies: ["SkydriftCore"], swiftSettings: testSwift, linkerSettings: testLink),
        .testTarget(
            name: "SkydriftClientTests", dependencies: ["SkydriftCore", "SkydriftClient", "SkydriftApp"],
            swiftSettings: testSwift, linkerSettings: testLink),
    ]
)
