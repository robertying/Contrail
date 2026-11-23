// swift-tools-version: 6.0
import PackageDescription

// Unit tests for the app's pure logic: share links, plugin options, and the Xray configuration.
// The app itself is built by build.sh with swiftc; this package compiles only the sources the tests use.
//   swift test --package-path macos
let package = Package(
    name: "Contrail",
    platforms: [.macOS(.v14)],
    targets: [
        .target(
            name: "ContrailCore",
            path: "Sources",
            sources: ["ServerLink.swift", "PluginOptions.swift", "XrayConfig.swift", "Settings.swift", "Log.swift"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(name: "ContrailTests", dependencies: ["ContrailCore"], path: "Tests"),
    ]
)
