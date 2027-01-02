// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import GnosticProtocol

/// Where a consumer session connects: a carrier and its address.
///
/// Make one with ``zenoh(host:port:)`` or ``mqtt(host:port:)``. The type has no
/// public cases, so a later release can add a kind of endpoint without breaking
/// source.
public struct GnosticEndpoint: Sendable, Equatable {
    /// The carrier shared with the serving Node.
    public let transport: GnosticTransport

    fileprivate let host: String
    fileprivate let port: Int

    /// A Zenoh router.
    ///
    /// - Parameters:
    ///   - host: The router host.
    ///   - port: Its TCP port.
    public static func zenoh(host: String, port: Int = 7447) -> GnosticEndpoint {
        GnosticEndpoint(transport: .zenoh, host: host, port: port)
    }

    /// An MQTT broker.
    ///
    /// - Parameters:
    ///   - host: The broker host.
    ///   - port: Its TCP port.
    public static func mqtt(host: String, port: Int = 1883) -> GnosticEndpoint {
        GnosticEndpoint(transport: .mqtt, host: host, port: port)
    }
}

/// What a consumer session signs in with.
///
/// Printing the value shows neither the username nor the password. Some brokers
/// take a token as the username.
public struct GnosticCredentials: Sendable, Equatable, CustomStringConvertible, CustomReflectable {
    fileprivate let username: String?
    fileprivate let password: String?

    /// An empty string means that there is none.
    init(username: String?, password: String?) {
        self.username = username.flatMap { $0.isEmpty ? nil : $0 }
        self.password = password.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// A username and a password, for an MQTT broker. Zenoh uses none.
    ///
    /// Empty strings count as absent, so a caller can pass `""` from a
    /// configuration. A password without a username makes
    /// ``GnosticConsumerSession/start()`` throw
    /// ``GnosticClientError/invalidCredentials``.
    ///
    /// - Parameters:
    ///   - username: The broker username.
    ///   - password: The broker password.
    public static func password(username: String, password: String) -> GnosticCredentials {
        GnosticCredentials(username: username, password: password)
    }

    /// A fixed text without the username and the password.
    public var description: String { "GnosticCredentials(hidden)" }

    /// A mirror without children, so that `dump` shows no secret either.
    public var customMirror: Mirror { Mirror(self, children: []) }
}

/// How a consumer session reaches the Node: the namespace, the endpoint and the
/// credentials.
///
/// Make a session from it with
/// ``GnosticConsumerSession/init(connection:identityName:connectTimeout:discoverTimeout:)``.
public struct GnosticConnectionSettings: Sendable, Equatable {
    /// The Axoloty namespace shared with the serving Node.
    public let namespace: String

    /// The Zenoh router or MQTT broker.
    public let endpoint: GnosticEndpoint

    /// The credentials, or `nil` for anonymous access.
    public let credentials: GnosticCredentials?

    /// Creates settings.
    ///
    /// - Parameters:
    ///   - namespace: The Axoloty namespace shared with the serving Node.
    ///   - endpoint: The Zenoh router or MQTT broker.
    ///   - credentials: The MQTT credentials, or `nil` for anonymous access.
    public init(namespace: String, endpoint: GnosticEndpoint, credentials: GnosticCredentials? = nil) {
        self.namespace = namespace
        self.endpoint = endpoint
        self.credentials = credentials
    }

    /// Converts broker settings. The result holds each of their values.
    ///
    /// - Parameter broker: The broker settings.
    public init(_ broker: GnosticBrokerSettings) {
        let endpoint: GnosticEndpoint = switch broker.transport {
        case .zenoh: .zenoh(host: broker.host, port: broker.port)
        case .mqtt: .mqtt(host: broker.host, port: broker.port)
        }
        self.init(
            namespace: broker.namespace,
            endpoint: endpoint,
            credentials: broker.username == nil && broker.password == nil
                ? nil
                : GnosticCredentials(username: broker.username, password: broker.password)
        )
    }
}

extension GnosticBrokerSettings {
    /// The values of connection settings, as a session holds them.
    init(_ connection: GnosticConnectionSettings) {
        self.init(
            host: connection.endpoint.host,
            port: connection.endpoint.port,
            namespace: connection.namespace,
            transport: connection.endpoint.transport,
            username: connection.credentials?.username,
            password: connection.credentials?.password
        )
    }
}
