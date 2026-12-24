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
        .executable(name: "gnostic-rlm-benchmark", targets: ["GnosticRLMBenchmark"]),
        .executable(name: "gnostic-rlm-scenario", targets: ["GnosticRLMScenario"]),
        .executable(name: "gnostic-acp-live-smoke", targets: ["GnosticACPLiveSmoke"]),
        .executable(name: "gnostic-soak-driver", targets: ["GnosticSoakDriver"]),
        .executable(name: "gnostic-workspace-attach", targets: ["GnosticWorkspaceAttach"]),
        .executable(name: "gnostic", targets: ["GnosticCLI"]),
        .executable(name: "gnostic-experiment", targets: ["GnosticExperimentCLI"]),
        .executable(name: "gnostic-pk-runtime", targets: ["GnosticPositronicRuntime"]),
    ],
    traits: [
        .default(enabledTraits: defaultTraits),
        .trait(name: "Zenoh", description: "Include the Zenoh transport. Needs the native zenoh-c SDK."),
    ],
    dependencies: [
        .package(
            url: "https://github.com/phynics/Axoloty.git",
            exact: "1.4.0",
            traits: [.defaults, .trait(name: "Zenoh", condition: .when(traits: ["Zenoh"]))]
        ),
        .package(url: "https://github.com/phynics/PositronicKit.git", exact: "7.0.0-rc.3"),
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
            name: "GnosticCore",
            dependencies: [
                "GnosticACPWire",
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
            name: "GnosticKit",
            dependencies: [
                "GnosticCore",
            ]
        ),
        .target(
            name: "GnosticRLM"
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
        .target(
            name: "GnosticRLMProcessWorker",
            dependencies: [
                "GnosticRLM",
            ]
        ),
        .target(
            name: "GnosticRLMGuile",
            dependencies: [
                "GnosticRLM",
                "GnosticRLMProcessWorker",
            ],
            resources: [.copy("Resources/worker.scm")]
        ),
        .target(
            name: "GnosticRLMChibi",
            dependencies: [
                "GnosticRLM",
                "GnosticRLMProcessWorker",
            ],
            resources: [.copy("Resources/worker.scm")]
        ),
        .target(
            name: "GnosticRLMWorkerSupport",
            dependencies: [
                "GnosticRLM",
                "GnosticRLMGuile",
                "GnosticRLMChibi",
                "GnosticRLMProcessWorker",
            ]
        ),
        .testTarget(
            name: "GnosticRLMWorkerSupportTests",
            dependencies: [
                "GnosticRLM",
                "GnosticRLMGuile",
                "GnosticRLMChibi",
                "GnosticRLMProcessWorker",
                "GnosticRLMWorkerSupport",
            ]
        ),
        .executableTarget(
            name: "GnosticRLMBenchmark",
            dependencies: [
                "GnosticRLM",
                "GnosticRLMWorkerSupport",
            ]
        ),
        .executableTarget(
            name: "GnosticRLMScenario",
            dependencies: [
                "GnosticKit",
                "GnosticRLM",
                "GnosticRLMGuile",
                "GnosticRLMChibi",
                "GnosticRLMWorkerSupport",
            ]
        ),
        .testTarget(
            name: "GnosticRLMScenarioTests",
            dependencies: [
                "GnosticRLM",
            ]
        ),
        .testTarget(
            name: "GnosticRLMBenchmarkTests",
            dependencies: [
                "GnosticRLMBenchmark",
            ]
        ),
        .testTarget(
            name: "GnosticCoreTests",
            dependencies: [
                "GnosticACPWire",
                "GnosticRuntimeConformance",
                "GnosticClient",
                "GnosticCore",
                "GnosticWorkspaceTestSupport",
                .product(name: "Axoloty", package: "Axoloty"),
                .product(name: "AxolotyWire", package: "Axoloty"),
            ]
        ),
        .testTarget(
            name: "GnosticPositronicRuntimeTests",
            dependencies: ["GnosticACPWire"],
            path: "Tests/GnosticPositronicRuntimeTests"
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
        .testTarget(
            name: "GnosticRLMTests",
            dependencies: [
                "GnosticRLM",
            ]
        ),
        .testTarget(
            name: "GnosticKitTests",
            dependencies: [
                "GnosticKit",
            ]
        ),
        .testTarget(
            name: "GnosticRLMGuileTests",
            dependencies: [
                "GnosticRLMGuile",
                "GnosticRLM",
            ]
        ),
        .testTarget(
            name: "GnosticRLMChibiTests",
            dependencies: [
                "GnosticRLMChibi",
                "GnosticRLM",
            ]
        ),
        .testTarget(
            name: "GnosticRLMWorkerParityTests",
            dependencies: [
                "GnosticRLMGuile",
                "GnosticRLMChibi",
                "GnosticRLM",
            ]
        ),
        .executableTarget(
            name: "GnosticACPLiveSmoke",
            dependencies: ["GnosticACPRuntime", "GnosticCore"]
        ),
        .executableTarget(
            name: "GnosticPositronicRuntime",
            dependencies: [
                "GnosticACPWire",
                .product(name: "PositronicKit", package: "PositronicKit"),
                .product(name: "PKContracts", package: "PositronicKit"),
                .product(name: "PKOpenAIProvider", package: "PositronicKit"),
                .product(name: "PKOpenRouterProvider", package: "PositronicKit"),
            ]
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
            name: "GnosticExperimentCLI",
            dependencies: [
                "GnosticKit",
                "GnosticRLM",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
        .executableTarget(
            name: "GnosticCLI",
            dependencies: [
                "GnosticACPFrontend",
                "GnosticClient",
                "GnosticCore",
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
        .testTarget(
            name: "GnosticExperimentCLITests",
            dependencies: [
                "GnosticExperimentCLI",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
    ],
    swiftLanguageModes: [.v6]
)
