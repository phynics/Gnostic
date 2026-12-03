// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation

/// Selects the Axoloty carrier for a Gnostic Node or consumer.
public enum GnosticTransport: String, Codable, Sendable {
    /// MQTT with the Coaty 3 JSON profile.
    case mqtt
    /// Router-assisted Zenoh with the Axoloty 1 CBOR profile.
    case zenoh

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
