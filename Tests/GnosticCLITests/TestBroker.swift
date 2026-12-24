// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import Foundation
import GnosticClient
import GnosticCore
import GnosticProtocol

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

    /// A raw connection for a peer that sends wire operations without a public client.
    @MainActor
    static func makeManager(name: String, namespace: String) throws -> CommunicationManager {
        if transport == .zenoh {
            return try CommunicationManager(
                identity: Identity(name: name),
                namespace: namespace,
                zenohEndpoint: GnosticTransport.zenohEndpoint(host: "127.0.0.1", port: port)
            )
        }
        return try CommunicationManager(
            identity: Identity(name: name),
            communicationOptions: CommunicationOptions(
                namespace: namespace,
                shouldEnableCrossNamespacing: false,
                mqttClientOptions: MQTTClientOptions(
                    host: "127.0.0.1",
                    port: UInt16(clamping: port),
                    shouldTryMDNSDiscovery: false,
                    autoReconnect: false
                ),
                shouldAutoStart: false
            ),
            commonOptions: nil
        )
    }

    /// Starts a raw connection and returns when it is online.
    @MainActor
    static func start(_ manager: CommunicationManager) async throws {
        let states = await manager.observeCommunicationStateStream()
        try manager.start()
        for await state in states where state == .online { return }
        throw CancellationError()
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
