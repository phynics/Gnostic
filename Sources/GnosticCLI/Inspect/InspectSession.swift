// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticClient
import GnosticCore

/// Bounded broker observation through the public consumer facade: connect,
/// discover within the observe window, snapshot every advertised object
/// (including incompatible ones), then disconnect.
@MainActor
final class InspectSession {
    private let values: InspectConnectionValues

    init(values: InspectConnectionValues) {
        self.values = values
    }

    func collect() async throws -> [NetworkCatalogEntry] {
        try await Self.withRunningSession(values: values) { session in
            try await session.discover()
            return await session.networkObjects(includeIncompatible: true)
        }
    }

    /// The manifest store that `--config` selects, or the default store.
    ///
    /// - Parameter values: The parsed connection values.
    /// - Returns: The store `inspect` and `serve --config` both read.
    static func store(for values: InspectConnectionValues) -> CLIConfigurationStore {
        CLIConfigurationStore(configPath: values.configPath)
    }

    /// The broker settings for one invocation: explicit flags win, then the
    /// effective configuration of the selected manifest.
    ///
    /// - Parameter values: The parsed connection values.
    /// - Returns: The broker settings `inspect` connects with.
    /// - Throws: The store's load error when the manifest cannot be read.
    static func brokerSettings(values: InspectConnectionValues) throws -> GnosticBrokerSettings {
        let connection = try store(for: values).load().connecting(
            transport: values.transport, host: values.host, port: values.port, namespace: values.namespace
        )
        return GnosticBrokerSettings(
            host: connection.mqttHost,
            port: connection.mqttPort,
            namespace: connection.mqttNamespace,
            transport: connection.effectiveTransport,
            username: connection.mqttUsername,
            password: connection.mqttPassword
        )
    }

    /// Runs one body against a started consumer session and always stops it.
    ///
    /// Session and cancellation failures map to ``InspectError``; every other
    /// failure, including ``GnosticDiagnosticsClientError`` and
    /// ``InspectError``, propagates unchanged so a caller can map it at its
    /// own seam.
    ///
    /// - Parameters:
    ///   - values: The resolved broker connection values.
    ///   - body: The work to run against the running session.
    /// - Returns: The body's value.
    /// - Throws: ``InspectError`` for connection failures, or the body's error.
    static func withRunningSession<T>(
        values: InspectConnectionValues,
        _ body: (GnosticConsumerSession) async throws -> T
    ) async throws -> T {
        let window = Duration.seconds(values.observeSeconds)
        let session = try GnosticConsumerSession(
            broker: try brokerSettings(values: values),
            identityName: "gnostic-inspect",
            connectTimeout: window,
            discoverTimeout: window
        )
        do {
            try await session.start()
            let result = try await body(session)
            await session.stop()
            return result
        } catch let error as GnosticConsumerSessionError {
            await session.stop()
            switch error {
            case .brokerUnreachable:
                throw InspectError.brokerUnreachable("timed out connecting")
            case let .connectionFailed(detail):
                throw InspectError.connectionFailed(detail)
            case .invalidCredentials, .notStarted, .alreadyStopped:
                throw InspectError.connectionFailed(error.errorDescription ?? error.reasonCode)
            }
        } catch is CancellationError {
            await session.stop()
            throw InspectError.brokerUnreachable("timed out")
        } catch let error as InspectError {
            await session.stop()
            throw error
        } catch let error as GnosticDiagnosticsClientError {
            await session.stop()
            throw error
        } catch {
            await session.stop()
            throw InspectError.connectionFailed(String(describing: error))
        }
    }
}
