// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticClient
import GnosticCore

/// The broker the integration tests connect to.
///
/// It is the Mosquitto broker of the test setup, or the Zenoh router that
/// `make zenoh-smoke` starts, so both transports run the same tests.
enum TestBroker {
    static let transport: GnosticTransport = zenohPort == nil ? .mqtt : .zenoh
    static let port = zenohPort ?? 1883

    private static let zenohPort: Int? = {
        let environment = ProcessInfo.processInfo.environment
        guard environment["GNOSTIC_TEST_TRANSPORT"] == "zenoh" else { return nil }
        return environment["GNOSTIC_TEST_ZENOH_PORT"].flatMap(Int.init)
    }()

    /// The connection options for a `gnostic` command.
    ///
    /// - Parameter mqttPort: The port of a test's own Mosquitto broker, or `nil`
    ///   for the shared broker.
    static func arguments(namespace: String, mqttPort: Int? = nil) -> [String] {
        let transport = mqttPort == nil ? transport : .mqtt
        return [
            "--transport", transport.rawValue, "--host", "127.0.0.1",
            "--port", String(mqttPort ?? port), "--namespace", namespace,
        ]
    }
}

extension NodeManifest.Broker {
    static func test(namespace: String) -> Self {
        .init(host: "127.0.0.1", port: TestBroker.port, namespace: namespace, transport: TestBroker.transport)
    }
}

extension GnosticBrokerSettings {
    static func test(namespace: String) -> Self {
        .init(host: "127.0.0.1", port: TestBroker.port, namespace: namespace, transport: TestBroker.transport)
    }
}
