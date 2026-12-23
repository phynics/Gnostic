// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation

/// Selects the Axoloty carrier for a Gnostic Node or consumer.
public enum GnosticTransport: String, Codable, Sendable {
    /// MQTT with the Coaty 3 JSON profile.
    case mqtt
    /// Router-assisted Zenoh with the Axoloty 1 CBOR profile.
    case zenoh

    /// The transport a new configuration uses: Zenoh, or MQTT when this build
    /// does not include Zenoh. A stored configuration that names no transport
    /// is from before Zenoh existed, so it always means MQTT.
    package static let preferred: Self = {
        #if Zenoh && (os(Linux) || os(macOS))
        .zenoh
        #else
        .mqtt
        #endif
    }()

    /// The usual port of the broker or router.
    package var defaultPort: Int {
        switch self {
        case .mqtt: 1883
        case .zenoh: 7447
        }
    }

    /// Returns the port to use when a caller changes the transport but names no
    /// port. The usual port of the old transport moves with the change; any
    /// other port was chosen on purpose and stays.
    package func port(replacing previous: Self, port: Int) -> Int {
        port == previous.defaultPort ? defaultPort : port
    }

    package static func zenohEndpoint(host: String, port: Int) throws -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-:")
        guard !host.isEmpty, host.unicodeScalars.allSatisfy(allowed.contains), (1...65_535).contains(port) else {
            throw InvalidZenohEndpoint()
        }
        let address = host.contains(":") ? "[\(host)]" : host
        let endpoint = "tcp/\(address):\(port)"
        guard endpoint.utf8.count <= 512 else { throw InvalidZenohEndpoint() }
        return endpoint
    }

    private struct InvalidZenohEndpoint: LocalizedError {
        var errorDescription: String? { "A Zenoh router requires a TCP host and a port between 1 and 65535." }
    }
}
