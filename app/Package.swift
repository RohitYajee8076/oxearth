// swift-tools-version: 6.0
// OxEarth native macOS app — compiles and tests with Apple Command Line Tools (no Xcode required).
import Foundation
import PackageDescription

let swift5: [SwiftSetting] = [.swiftLanguageMode(.v5)]

// Under Command Line Tools (no Xcode), Swift Testing's Testing.framework lives outside the
// default search path. Wire it automatically when xcode-select points at CLT.
let cltFrameworks = "/Library/Developer/CommandLineTools/Library/Developer/Frameworks"
func activeDeveloperDir() -> String? {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
    proc.arguments = ["-p"]
    let pipe = Pipe()
    proc.standardOutput = pipe
    proc.standardError = FileHandle.nullDevice
    do {
        try proc.run()
    } catch {
        return nil
    }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    proc.waitUntilExit()
    guard proc.terminationStatus == 0, let raw = String(data: data, encoding: .utf8) else { return nil }
    return URL(fileURLWithPath: raw.trimmingCharacters(in: .whitespacesAndNewlines)).resolvingSymlinksInPath().path
}
let cltDir = URL(fileURLWithPath: "/Library/Developer/CommandLineTools").resolvingSymlinksInPath().path
let hasCLTTesting = activeDeveloperDir() == cltDir
    && FileManager.default.fileExists(atPath: cltFrameworks + "/Testing.framework")

let cltTestingPluginDir = "/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing"
let cltTestingPluginFlags: [String] = FileManager.default.fileExists(atPath: cltTestingPluginDir)
    ? ["-plugin-path", cltTestingPluginDir]
    : []

let testSwiftSettings: [SwiftSetting] = swift5 + (hasCLTTesting
    ? [.unsafeFlags(["-F", cltFrameworks, "-Xfrontend", "-disable-cross-import-overlays"] + cltTestingPluginFlags)]
    : [])
let testLinkerSettings: [LinkerSetting] = hasCLTTesting
    ? [.unsafeFlags(["-F", cltFrameworks, "-Xlinker", "-rpath", "-Xlinker", cltFrameworks])]
    : []

let package = Package(
    name: "OxEarth",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "OxEarthCore", targets: ["OxEarthCore"]),
        .library(name: "OxEarthClient", targets: ["OxEarthClient"]),
        .executable(name: "OxEarthApp", targets: ["OxEarthApp"]),
    ],
    targets: [
        .executableTarget(name: "FixtureApp", path: "Sources/FixtureApp"),
        .target(
            name: "OxEarthCore",
            swiftSettings: swift5
        ),
        .target(
            name: "OxEarthClient",
            dependencies: ["OxEarthCore"],
            swiftSettings: swift5,
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Carbon"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Speech"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("CoreImage"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("Security"),
            ]
        ),
        .executableTarget(
            name: "OxEarthApp",
            dependencies: ["OxEarthCore", "OxEarthClient"],
            swiftSettings: swift5,
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("Carbon"),
                .linkedFramework("Security"),
            ]
        ),
        .testTarget(
            name: "OxEarthCoreTests",
            dependencies: ["OxEarthCore"],
            swiftSettings: testSwiftSettings,
            linkerSettings: testLinkerSettings
        ),
        .testTarget(
            name: "OxEarthClientTests",
            dependencies: ["OxEarthCore", "OxEarthClient"],
            swiftSettings: testSwiftSettings,
            linkerSettings: testLinkerSettings
        ),
    ]
)
