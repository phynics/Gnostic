// swift-tools-version: 6.4

import Foundation
import PackageDescription

/// Zenoh becomes the default transport (ADR 0022) and needs the native `zenoh-c`
/// SDK. Linux builds include it. Other hosts include it only when
/// `pkg-config` can find the SDK, so a Mac without it still builds with MQTT.
/// Pass `--disable-default-traits` to build without Zenoh, or `--traits Zenoh`
/// to require it.
let defaultTraits: Set<String> = {
    #if os(Linux)
    return ["Zenoh"]
    #else
    let configured = (Context.environment["PKG_CONFIG_PATH"] ?? "").split(separator: ":").map(String.init)
    let directories = configured + ["/opt/homebrew/lib/pkgconfig", "/usr/local/lib/pkgconfig"]
    let isInstalled = directories.contains { FileManager.default.fileExists(atPath: "\($0)/zenohc.pc") }
    return isInstalled ? ["Zenoh"] : []
    #endif
}()

let package = Package(
    name: "Gnostic",
    platforms: [
        .macOS("26.0"),
        .iOS("26.0"),
    ],
    products: [
        .library(name: "GnosticACPWire", targets: ["GnosticACPWire"]),
        .library(name: "GnosticProtocol", targets: ["GnosticProtocol"]),
        .library(name: "GnosticClient", targets: ["GnosticClient"]),
        .executable(name: "gnostic-acp-live-smoke", targets: ["GnosticACPLiveSmoke"]),
        .executable(name: "gnostic-soak-driver", targets: ["GnosticSoakDriver"]),
        .executable(name: "gnostic-workspace-attach", targets: ["GnosticWorkspaceAttach"]),
        .executable(name: "gnostic", targets: ["GnosticCLI"]),
    ],
    traits: [
        .default(enabledTraits: defaultTraits),
        .trait(name: "Zenoh", description: "Include the Zenoh transport. Needs the native zenoh-c SDK."),
    ],
    dependencies: [
        .package(
            url: "https://github.com/phynics/Axoloty.git",
            exact: "1.11.0",
            traits: [.defaults, .trait(name: "Zenoh", condition: .when(traits: ["Zenoh"]))]
        ),
        .package(url: "https://github.com/apple/swift-log.git", from: "1.15.1"),
        .package(url: "https://github.com/apple/swift-argument-parser.git", exact: "1.8.2"),
    ],
    targets: [
        .target(
            name: "GnosticACPWire",
            path: "Sources/GnosticACPWire"
        ),
        .target(
            name: "GnosticProtocol",
            dependencies: [
                "GnosticACPWire",
                .product(name: "Axoloty", package: "Axoloty"),
                .product(name: "AxolotyWire", package: "Axoloty"),
            ]
        ),
        .target(
            name: "GnosticEventLog"
        ),
        .target(
            name: "GnosticCore",
            dependencies: [
                "GnosticACPWire",
                "GnosticEventLog",
                "GnosticProtocol",
                .product(name: "Axoloty", package: "Axoloty"),
                .product(name: "AxolotyMQTT", package: "Axoloty"),
                .product(name: "AxolotyZenoh", package: "Axoloty", condition: .when(platforms: [.macOS, .linux], traits: ["Zenoh"])),
                .product(name: "Logging", package: "swift-log"),
            ]
        ),
        .target(
            name: "GnosticClient",
            dependencies: [
                "GnosticProtocol",
                "GnosticCore",
                .product(name: "Axoloty", package: "Axoloty"),
            ]
        ),
        .target(
            name: "GnosticHost",
            dependencies: [
                "GnosticACPRuntime",
                "GnosticCore",
            ]
        ),
        .target(
            name: "GnosticACPFrontend",
            dependencies: [
                "GnosticACPWire",
                "GnosticClient",
                "GnosticCore",
                "GnosticProtocol",
            ]
        ),
        .target(
            name: "GnosticACPRuntime",
            dependencies: [
                "GnosticACPWire",
                "GnosticCore",
                "GnosticProtocol",
            ]
        ),
        .testTarget(
            name: "GnosticACPRuntimeTests",
            dependencies: [
                "GnosticACPRuntime",
                "GnosticACPWire",
                "GnosticRuntimeConformance",
                "GnosticCore",
                "GnosticEventLog",
            ]
        ),
        .target(
            name: "GnosticRuntimeConformance",
            dependencies: [
                "GnosticCore",
            ],
            path: "Tests/Support/GnosticRuntimeConformance"
        ),
        .target(
            name: "GnosticWorkspaceTestSupport",
            dependencies: [
                "GnosticCore",
            ],
            path: "Tests/Support/GnosticWorkspaceTestSupport"
        ),
        .testTarget(
            name: "GnosticCoreTests",
            dependencies: [
                "GnosticACPWire",
                "GnosticRuntimeConformance",
                "GnosticClient",
                "GnosticCore",
                "GnosticEventLog",
                "GnosticWorkspaceTestSupport",
                .product(name: "Axoloty", package: "Axoloty"),
                .product(name: "AxolotyWire", package: "Axoloty"),
            ]
        ),
        .testTarget(
            name: "GnosticClientTests",
            dependencies: [
                "GnosticClient",
                "GnosticCore",
                "GnosticWorkspaceTestSupport",
                .product(name: "Axoloty", package: "Axoloty"),
            ]
        ),
        .executableTarget(
            name: "GnosticACPLiveSmoke",
            dependencies: ["GnosticACPRuntime", "GnosticCore"]
        ),
        .executableTarget(
            name: "GnosticSoakDriver",
            dependencies: [
                "GnosticClient",
                "GnosticCore",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
        .executableTarget(
            name: "GnosticWorkspaceAttach",
            dependencies: [
                "GnosticClient",
                "GnosticProtocol",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
        .executableTarget(
            name: "GnosticCLI",
            dependencies: [
                "GnosticACPFrontend",
                "GnosticClient",
                "GnosticCore",
                "GnosticEventLog",
                "GnosticHost",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "Axoloty", package: "Axoloty"),
            ]
        ),
        .testTarget(
            name: "GnosticCLITests",
            dependencies: [
                "GnosticACPFrontend",
                "GnosticACPWire",
                "GnosticCLI",
                "GnosticACPRuntime",
                "GnosticCore",
                "GnosticEventLog",
                "GnosticClient",
                "GnosticHost",
                "GnosticProtocol",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "Axoloty", package: "Axoloty"),
            ]
        ),
        .testTarget(
            name: "GnosticHostTests",
            dependencies: [
                "GnosticCore",
                "GnosticHost",
            ]
        ),
    ],
    swiftLanguageModes: [.v6]
)
