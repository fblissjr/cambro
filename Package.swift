// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Cambro",
    platforms: [
        .macOS("27.2"),
        .iOS("27.2"),
    ],
    products: [
        .library(name: "CambroCore", targets: ["CambroCore"]),
        .library(name: "CambroEngine", targets: ["CambroEngine"]),
        .library(name: "CambroPost", targets: ["CambroPost"]),
        .library(name: "CambroUI", targets: ["CambroUI"]),
        .executable(name: "CambroMacApp", targets: ["CambroMacApp"]),
        .executable(name: "cambro", targets: ["CambroCLI"]),
    ],
    dependencies: [],
    targets: [
        .target(
            name: "CambroCore",
            linkerSettings: [
                .linkedLibrary("sqlite3"),
            ]
        ),
        .target(
            name: "CambroEngine",
            dependencies: ["CambroCore"],
            linkerSettings: [
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("Metal"),
                .linkedFramework("CoreImage"),
                .linkedFramework("ScreenCaptureKit", .when(platforms: [.macOS])),
                .linkedFramework("CoreAudio", .when(platforms: [.macOS])),
                .linkedFramework("AppKit", .when(platforms: [.macOS])),
            ]
        ),
        .target(
            name: "CambroPost",
            dependencies: ["CambroCore"],
            linkerSettings: [
                .linkedFramework("AVFoundation"),
                .linkedFramework("Speech"),
                .linkedFramework("Vision"),
                .linkedFramework("FoundationModels"),
            ]
        ),
        .target(
            name: "CambroUI",
            dependencies: ["CambroCore", "CambroEngine", "CambroPost"],
            swiftSettings: [
                .defaultIsolation(MainActor.self),
            ],
            linkerSettings: [
                .linkedFramework("SwiftUI"),
                .linkedFramework("AVKit"),
                .linkedFramework("AppKit", .when(platforms: [.macOS])),
            ]
        ),
        .executableTarget(
            name: "CambroMacApp",
            dependencies: ["CambroCore", "CambroEngine", "CambroPost", "CambroUI"],
            swiftSettings: [
                .defaultIsolation(MainActor.self),
            ],
            linkerSettings: [
                .linkedFramework("AppKit", .when(platforms: [.macOS])),
                .linkedFramework("ScreenCaptureKit", .when(platforms: [.macOS])),
                .linkedFramework("Carbon", .when(platforms: [.macOS])),
            ]
        ),
        .executableTarget(
            name: "CambroCLI",
            dependencies: ["CambroCore", "CambroEngine", "CambroPost"]
        ),
        .testTarget(
            name: "CambroTests",
            dependencies: ["CambroCore", "CambroEngine", "CambroPost", "CambroUI"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
