// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import Foundation
import GnosticCore
import GnosticProtocol

/// The broker endpoint and credentials a consumer session connects with.
///
/// Empty credential strings are normalized to `nil` at creation, so a caller
/// can pass `""` from configuration or an environment fallback without asking
/// the broker to authenticate with a blank value.
public struct GnosticBrokerSettings: Sendable, Equatable {
    /// The Zenoh router or MQTT broker host.
    public let host: String

    /// The Zenoh router or MQTT broker port.
    public let port: Int

    /// The Axoloty namespace shared with the serving Node.
    public let namespace: String

    /// The broker username, or `nil` for anonymous access.
    public let username: String?

    /// The broker password, or `nil` for anonymous access.
    public let password: String?

    /// The carrier shared with the serving Node.
    public let transport: GnosticTransport

    /// Creates settings, clearing empty credential strings.
    ///
    /// The transport has no default, because it must be the one the Node uses.
    ///
    /// - Parameters:
    ///   - host: The Zenoh router or MQTT broker host.
    ///   - port: Its port: usually 7447 for Zenoh and 1883 for MQTT.
    ///   - namespace: The Axoloty namespace shared with the serving Node.
    ///   - transport: The carrier shared with the serving Node.
    ///   - username: The MQTT username, or `nil` for anonymous access. Zenoh uses none.
    ///   - password: The MQTT password, or `nil` for anonymous access. Zenoh uses none.
    public init(
        host: String,
        port: Int,
        namespace: String,
        transport: GnosticTransport,
        username: String? = nil,
        password: String? = nil
    ) {
        self.host = host
        self.transport = transport
        self.port = port
        self.namespace = namespace
        self.username = username.flatMap { $0.isEmpty ? nil : $0 }
        self.password = password.flatMap { $0.isEmpty ? nil : $0 }
    }
}

/// Whether a ``GnosticConsumerSession`` is connected.
///
/// The enum is frozen: no 0.7.x release adds or removes a case.
public enum GnosticConnectionState: Sendable, Equatable {
    /// The transport is connected.
    case online

    /// The session is not connected, and it was not stopped: ``GnosticConsumerSession/start()``
    /// has not brought it online yet, or it lost the connection and connects again.
    case reconnecting

    /// The session was stopped, or its start failed. It stays so.
    case stopped
}

/// A public consumer facade over the connect, discover, and catalog seams.
///
/// The facade owns a ``GnosticSubscription`` and a ``NetworkCatalog``. It
/// connects to a broker, waits for the transport to come online within a
/// bounded window, ingests advertisements, issues active discovery requests,
/// and exposes the catalog for reading. It hides the generic Axoloty host
/// objects so an external consumer does not need to build them.
///
/// ## Timeouts
///
/// `connectTimeout` bounds the wait for the transport to report online. When
/// it elapses, ``start()`` tears the session down and throws
/// ``GnosticClientError/brokerUnreachable(_:)``. `discoverTimeout`
/// bounds how long ``discover(timeout:)`` collects resolve responses; the
/// broker request stream stays open for the request lifetime, so discovery
/// returns at the deadline rather than waiting for a stream end. A per-call
/// timeout overrides the configured default.
///
/// ## Deadvertisement
///
/// A per-object deadvertisement removes only that provider's record. A
/// lifecycle identity deadvertisement, or the expiry of the provider's last
/// record, removes every record owned by the provider. Both changes surface through ``catalogUpdates()`` as
/// ``NetworkCatalogChange/deadvertised(objectID:providerID:)`` and
/// ``NetworkCatalogChange/providerEvicted(_:)``, and are reflected by
/// ``networkObjects(includeIncompatible:)`` and ``object(id:providerID:)``.
///
/// ## Lost connection
///
/// The session and its clients stay valid when the connection is lost, so an app
/// makes no new ones. The transport connects again by itself, and
/// ``connectionStates()`` reports ``GnosticConnectionState/reconnecting`` and then
/// ``GnosticConnectionState/online``.
///
/// On Zenoh, not each loss is reported: one that heals within about 1 second is
/// not, and one right after ``start()``, before a first call, can be missed. The
/// state then stays ``GnosticConnectionState/online``, running calls go on, and
/// messages from that moment can be missing. The rules below apply to a reported
/// loss.
///
/// - A running Turn call ends with `providerOffline`, unless its own timeout
///   comes first. An open ``GnosticTurnClient/updates(for:timelineID:providerID:)``
///   stream ends with `providerOffline` or `observationEnded`.
/// - Another running call can still complete when its answer arrives. Without an
///   answer it ends at its timeout.
/// - A call that was sent is never sent again. A call that starts while the
///   session is reconnecting can wait for the connection, within its timeout.
/// - The catalogue is cleared, and discovered again when the session is online.
///   It can be empty for a moment.
///
/// ## Lifecycle
///
/// A session is single-use. Create one, ``start()`` it once, then ``stop()``
/// it. Calling ``start()`` again after a failed start or after ``stop()``
/// throws ``GnosticClientError/alreadyStopped``.
@MainActor
public final class GnosticConsumerSession {
    /// The broker endpoint and credentials this session connects with.
    public let broker: GnosticBrokerSettings

    /// The Axoloty identity name this session publishes.
    public let identityName: String

    /// The bounded window in which the transport must report online.
    public let connectTimeout: Duration

    /// The default window used by ``discover(timeout:)`` to collect responses.
    public let discoverTimeout: Duration

    private enum State: Equatable {
        case ready
        case running
        case stopped
    }

    private let manager: CommunicationManager
    private let catalog: NetworkCatalog
    private let subscription: GnosticSubscription
    private var state = State.ready
    private var connectionMonitor: Task<Void, Never>?

    /// Whether the transport has gone offline since ``start()`` brought it
    /// online. The transport reconnects on its own, but messages from the time
    /// in between can be missing, so once set this stays `true`. To follow the
    /// connection as it is now, use ``connectionStates()``.
    public private(set) var hasLostConnection = false

    /// The state of the connection now.
    public private(set) var connectionState = GnosticConnectionState.reconnecting
    private var connectionStateObservers: [UUID: AsyncStream<GnosticConnectionState>.Continuation] = [:]
    /// What the transport reported last. A loss can arrive before the start ends.
    private var transportIsOnline = true

    /// Creates a session bound to a broker namespace.
    ///
    /// The session is not connected until ``start()`` is called.
    ///
    /// - Parameters:
    ///   - broker: The broker endpoint and credentials.
    ///   - identityName: The Axoloty identity this session publishes.
    ///   - connectTimeout: The bounded online wait used by ``start()``.
    ///   - discoverTimeout: The default discovery collection window.
    /// - Throws: An error when the underlying Axoloty host cannot be built.
    public init(
        broker: GnosticBrokerSettings,
        identityName: String = "gnostic-consumer",
        connectTimeout: Duration = .seconds(5),
        discoverTimeout: Duration = .seconds(5)
    ) throws {
        self.broker = broker
        self.identityName = identityName
        self.connectTimeout = connectTimeout
        self.discoverTimeout = discoverTimeout
        catalog = NetworkCatalog()
        if broker.transport == .zenoh {
            guard broker.username == nil, broker.password == nil else {
                throw GnosticClientError.connectionFailed("Zenoh does not use MQTT credentials.")
            }
            manager = try CommunicationManager(
                identity: Identity(name: identityName),
                namespace: broker.namespace,
                zenohEndpoint: GnosticTransport.zenohEndpoint(host: broker.host, port: broker.port)
            )
        } else {
            manager = try CommunicationManager(
                identity: Identity(name: identityName),
                communicationOptions: CommunicationOptions(
                    namespace: broker.namespace,
                    shouldEnableCrossNamespacing: false,
                    mqttClientOptions: MQTTClientOptions(
                        host: broker.host,
                        port: UInt16(clamping: broker.port),
                        shouldTryMDNSDiscovery: false,
                        username: broker.username,
                        password: broker.password,
                        autoReconnect: false
                    ),
                    shouldAutoStart: false
                ),
                commonOptions: nil
            )
        }
        subscription = GnosticSubscription(catalog: catalog, communicationManager: manager)
    }

    // `@_disfavoredOverload` ranks this initializer below `init(broker:)`, so the
    // untyped reference `GnosticConsumerSession.init` of a 0.6.0 caller is not
    // ambiguous. Both have four parameters, and only this attribute ranks them.
    /// Creates a session from connection settings.
    ///
    /// The session is not connected until ``start()`` is called. Its ``broker``
    /// holds the same values.
    ///
    /// - Parameters:
    ///   - connection: The namespace, endpoint and credentials.
    ///   - identityName: The Axoloty identity this session publishes.
    ///   - connectTimeout: The bounded online wait used by ``start()``.
    ///   - discoverTimeout: The default discovery collection window.
    /// - Throws: An error when the underlying Axoloty host cannot be built, or when
    ///   the settings name credentials for Zenoh.
    @_disfavoredOverload
    public convenience init(
        connection: GnosticConnectionSettings,
        identityName: String = "gnostic-consumer",
        connectTimeout: Duration = .seconds(5),
        discoverTimeout: Duration = .seconds(5)
    ) throws {
        try self.init(
            broker: GnosticBrokerSettings(connection),
            identityName: identityName,
            connectTimeout: connectTimeout,
            discoverTimeout: discoverTimeout
        )
    }

    /// Starts the transport, waits for online, then subscribes to Gnostic
    /// advertisements.
    ///
    /// A start that fails at once, such as a refused connection or a rejected
    /// login, does not wait for `connectTimeout`. The error gives the cause. On
    /// macOS, a refused MQTT connection takes up to 10 seconds and has no cause.
    ///
    /// - Throws: ``GnosticClientError`` when credentials are invalid, the broker
    ///   cannot be reached within `connectTimeout`, or the subscription cannot
    ///   start. The session is torn down on any failure.
    public func start() async throws {
        switch state {
        case .running:
            return
        case .stopped:
            throw GnosticClientError.alreadyStopped
        case .ready:
            break
        }

        guard !(broker.password != nil && broker.username == nil) else {
            state = .stopped
            await teardown()
            throw GnosticClientError.invalidCredentials
        }

        do {
            let stateStream = await transportStates()
            // Subscribed before the start, so that no loss falls between the two.
            let laterStates = await transportStates()
            try requireReady()
            try manager.start()
            switch await firstState(in: stateStream, timeout: connectTimeout) {
            case .online: break
            case .offline: throw await failedStart()
            case nil: throw unreachable("did not come online within \(connectTimeout)")
            }
            try requireReady()
            // The subscription follows what comes after this first state.
            for await _ in laterStates { break }
            subscription.transportFollower = (laterStates, { [weak self] in self?.follow($0) })
            try await subscription.start()
            try requireReady()
            state = .running
            publish(transportIsOnline ? .online : .reconnecting)
            monitorConnection()
        } catch {
            let wasStopped = state == .stopped
            state = .stopped
            await teardown()
            if wasStopped { throw GnosticClientError.alreadyStopped }
            throw error as? GnosticClientError ?? .connectionFailed(String(describing: error))
        }
    }

    /// Observes the state of the connection.
    ///
    /// The stream yields the current state first, then each change, and ends after
    /// ``GnosticConnectionState/stopped``. It keeps only the newest state: a reader
    /// that falls behind can miss a short change, but never the last state.
    ///
    /// - Returns: A new stream for this reader.
    public func connectionStates() -> AsyncStream<GnosticConnectionState> {
        let pair = AsyncStream<GnosticConnectionState>.makeStream(bufferingPolicy: .bufferingNewest(1))
        pair.continuation.yield(connectionState)
        guard connectionState != .stopped else {
            pair.continuation.finish()
            return pair.stream
        }
        let id = UUID()
        connectionStateObservers[id] = pair.continuation
        pair.continuation.onTermination = { [weak self] _ in
            Task { @MainActor in self?.connectionStateObservers[id] = nil }
        }
        return pair.stream
    }

    private func publish(_ newState: GnosticConnectionState) {
        guard connectionState != .stopped, connectionState != newState else { return }
        connectionState = newState
        for observer in connectionStateObservers.values {
            observer.yield(newState)
            if newState == .stopped { observer.finish() }
        }
        if newState == .stopped { connectionStateObservers.removeAll() }
    }

    /// Hears of each transport state after the subscription handled it, so that
    /// the catalog is cleared before a reader learns of a loss or a recovery.
    private func follow(_ transportState: CommunicationState) {
        transportIsOnline = transportState == .online
        if !transportIsOnline { hasLostConnection = true }
        if state == .running { publish(transportIsOnline ? .online : .reconnecting) }
    }

    func transportStates() async -> AsyncStream<CommunicationState> {
        await manager.observeCommunicationStateStream()
    }

    /// ``stop()`` can run while ``start()`` waits. The start must not go on then.
    private func requireReady() throws {
        guard state == .ready else { throw GnosticClientError.alreadyStopped }
    }

    /// Publishes one active discover request and ingests its resolve responses.
    ///
    /// - Parameter timeout: The collection window, or `nil` to use
    ///   ``discoverTimeout``.
    /// - Throws: ``GnosticClientError/notStarted`` when the session is
    ///   not running.
    public func discover(timeout: Duration? = nil) async throws {
        guard state == .running else { throw GnosticClientError.notStarted }
        await subscription.discover(using: manager, timeout: timeout ?? discoverTimeout)
    }

    /// Returns every currently advertised object.
    ///
    /// - Parameter includeIncompatible: Whether objects with an incompatible
    ///   protocol major are included. Defaults to `false`.
    /// - Returns: The provider-scoped catalog entries, sorted deterministically.
    public func networkObjects(includeIncompatible: Bool = false) async -> [NetworkCatalogEntry] {
        await catalog.networkObjects(includeIncompatible: includeIncompatible)
    }

    /// Returns one provider-scoped object record.
    ///
    /// - Parameters:
    ///   - id: The advertised object identifier.
    ///   - providerID: The provider identity that advertised the object.
    /// - Returns: The retained entry, or `nil` when it was never advertised or
    ///   was deadvertised.
    public func object(id: UUID, providerID: String) async -> NetworkCatalogEntry? {
        await catalog.object(id: id, providerID: providerID)
    }

    /// Returns one workspace descriptor with query-only tools merged in.
    ///
    /// - Parameters:
    ///   - id: The advertised workspace identifier.
    ///   - providerID: The provider identity that advertised the workspace.
    /// - Returns: The workspace descriptor, or `nil` when the catalog has no
    ///   well-formed workspace for that provider.
    package func workspaceDescriptor(id: UUID, providerID: String) async -> NetworkWorkspaceDescriptor? {
        await catalog.workspaceDescriptor(id: id, providerID: providerID)
    }

    /// Observes advertisements, deadvertisements, and provider evictions
    /// ingested by this session.
    ///
    /// Advertisement observation begins at ``start()`` and stops at ``stop()``.
    ///
    /// - Returns: A bounded, latest-biased stream of catalog changes.
    public func catalogUpdates() async -> AsyncStream<NetworkCatalogChange> {
        await catalog.changes()
    }

    /// Observes the raw wire events this session receives.
    ///
    /// This is a bounded view of the connection: it reports advertisements,
    /// deadvertisements, discover/query responses, call/return traffic, and
    /// channel traffic (including channels whose identifiers the caller does not
    /// know in advance). The signatures are supported. Only delivery is best
    /// effort: the stream retains at most 64 pending events and drops the oldest
    /// when an observer falls behind, so it never blocks the runtime. Events are
    /// not persisted or replayed.
    ///
    /// Observation begins at ``start()`` and stops at ``stop()``. The stream
    /// does not end with the session, so callers cancel their iteration at
    /// shutdown.
    ///
    /// - Returns: A bounded, latest-biased stream of raw wire events.
    public func rawEvents() async -> AsyncStream<GnosticRawWireEvent> {
        await manager.observeRawEventStream()
    }

    /// Creates a public turn client over this session's connected transport.
    ///
    /// The session keeps ownership of the connection. The returned client
    /// shares the session's subscription and catalog, so it runs Turns and
    /// answers permission requests without a second connection or a hosted
    /// Node; neither the session nor the client advertises.
    ///
    /// - Parameters:
    ///   - timeout: The bounded window for replay and provider discovery.
    ///   - promptTimeout: The bounded window for a whole Turn. By default the
    ///     client waits a little longer than a Node lets a Turn run, one hour,
    ///     so it gets the Node's answer.
    /// - Returns: A turn client bound to this session's transport.
    /// - Throws: ``GnosticClientError/notStarted`` when the session is
    ///   not running.
    public func turnClient(
        timeout: Duration = .seconds(5),
        promptTimeout: Duration? = nil
    ) throws -> GnosticTurnClient {
        guard state == .running else { throw GnosticClientError.notStarted }
        return GnosticTurnClient(
            manager: manager,
            catalog: catalog,
            subscription: subscription,
            timeout: timeout,
            promptTimeout: promptTimeout ?? GnosticWirePayload.defaultTurnCallTimeout
        )
    }

    /// Creates a public workspace client over this session's connected
    /// transport.
    ///
    /// The session keeps ownership of the connection. The returned client
    /// shares the session's subscription and catalog, so it discovers, attaches,
    /// and detaches Workspaces without a second connection or a hosted Node;
    /// neither the session nor the client advertises.
    ///
    /// - Parameters:
    ///   - timeout: The bounded window for discovery refreshes.
    ///   - runtimeStartTimeout: The bounded window for an attach and a detach. The
    ///     Node may first start a stopped Runtime again. A value below `timeout`
    ///     has no effect.
    /// - Returns: A workspace client bound to this session's transport.
    /// - Throws: ``GnosticClientError/notStarted`` when the session is
    ///   not running.
    public func workspaceClient(
        timeout: Duration = .seconds(5), runtimeStartTimeout: Duration = .seconds(65)
    ) throws -> GnosticWorkspaceClient {
        guard state == .running else { throw GnosticClientError.notStarted }
        return GnosticWorkspaceClient(
            manager: manager,
            catalog: catalog,
            subscription: subscription,
            timeout: timeout,
            runtimeStartTimeout: runtimeStartTimeout
        )
    }

    /// Creates a public Timeline client over this session's connected transport.
    ///
    /// The session keeps ownership of the connection. The returned client
    /// shares the session's subscription and catalog, so it creates and renames
    /// remote Timelines without a second connection or a hosted Node; neither
    /// the session nor the client advertises.
    ///
    /// - Parameters:
    ///   - timeout: The bounded window for discovery refreshes and each Timeline
    ///     call that needs no Runtime.
    ///   - runtimeStartTimeout: The bounded window for a create, a rename, a read
    ///     of the Project folders, and a read or change of Session options. The
    ///     Node may first start a stopped Runtime again, and a create whose answer
    ///     comes too late still makes a Timeline. A value below `timeout` has no
    ///     effect.
    /// - Returns: A Timeline client bound to this session's transport.
    /// - Throws: ``GnosticClientError/notStarted`` when the session is
    ///   not running.
    public func timelineClient(
        timeout: Duration = .seconds(5), runtimeStartTimeout: Duration = .seconds(65)
    ) throws -> GnosticTimelineClient {
        guard state == .running else { throw GnosticClientError.notStarted }
        return GnosticTimelineClient(
            manager: manager,
            catalog: catalog,
            subscription: subscription,
            timeout: timeout,
            runtimeStartTimeout: runtimeStartTimeout
        )
    }

    /// Creates a public live-diagnostics client over this session's connected
    /// transport.
    ///
    /// The session keeps ownership of the connection. The returned client
    /// shares the session's subscription and catalog, so it reads payload-free
    /// Node, Runtime instance, and Timeline diagnostics without a second connection or
    /// a hosted Node; neither the session nor the client advertises. Every call
    /// requires a provider that advertises a Runtime instance, so a Node
    /// with none degrades without a wire call.
    ///
    /// - Parameter timeout: The bounded window for discovery refreshes and each
    ///   diagnostics call.
    /// - Returns: A diagnostics client bound to this session's transport.
    /// - Throws: ``GnosticClientError/notStarted`` when the session is
    ///   not running.
    public func diagnosticsClient(timeout: Duration = .seconds(5)) throws -> GnosticDiagnosticsClient {
        guard state == .running else { throw GnosticClientError.notStarted }
        return GnosticDiagnosticsClient(
            manager: manager,
            catalog: catalog,
            subscription: subscription,
            timeout: timeout
        )
    }

    /// Stops subscriptions and the transport with ordered cleanup.
    ///
    /// Safe to call before ``start()`` and safe to call more than once. A
    /// stopped session cannot be restarted.
    public func stop() async {
        guard state != .stopped else { return }
        state = .stopped
        await teardown()
    }

    /// Records the first transport state change away from online.
    private func monitorConnection() {
        connectionMonitor = Task { @MainActor [weak self, manager] in
            let states = await manager.observeCommunicationStateStream()
            for await state in states where state != .online {
                self?.hasLostConnection = true
            }
        }
    }

    /// The first state that the transport reports within a bounded window. A start
    /// that fails reports `.offline`.
    private func firstState(in stream: AsyncStream<CommunicationState>, timeout: Duration) async -> CommunicationState? {
        await withTaskGroup(of: CommunicationState?.self) { group in
            group.addTask { await stream.first { _ in true } }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            let state = await group.next() ?? nil
            group.cancelAll()
            return state
        }
    }

    /// The error of a transport that went offline before it was online.
    private func failedStart() async -> GnosticClientError {
        guard state != .stopped else { return .alreadyStopped }
        do {
            try await manager.finishStart()
            return unreachable("the connection closed during the start")
        } catch {
            return unreachable(Self.cause(of: error))
        }
    }

    private func unreachable(_ detail: String) -> GnosticClientError {
        broker.transport == .zenoh ? .connectionFailed("Zenoh router: \(detail)") : .brokerUnreachable(detail)
    }

    /// The transport's reason in words. It holds no credential, because the
    /// transport errors name only a status or an address.
    private static func cause(of error: any Error) -> String {
        guard let error = error as? AxolotyError else { return String(describing: error) }
        if case let .network(underlying, reason) = error { return "\(reason): \(underlying)" }
        return plainCause(error.userFriendlyMessage)
    }

    /// Axoloty reports a failed start as a printed error chain. This keeps the
    /// reason and the underlying network error of its first line. A text of
    /// another shape stays as it is.
    package static func plainCause(_ text: String) -> String {
        let line = text.prefix { !$0.isNewline }
        guard let type = line.range(of: "AxolotyError."),
              let reason = line.range(of: "reason: \"", options: .backwards),
              let end = line[reason.upperBound...].lastIndex(of: "\"")
        else { return text }
        let message = line[reason.upperBound..<end]
        let network = "network(error: "
        guard line[type.upperBound...].hasPrefix(network) else { return String(message) }
        let start = line.index(type.upperBound, offsetBy: network.count)
        guard let separator = line[start...].range(of: ", reason: \"", options: .backwards) else { return String(message) }
        return "\(message): \(line[start..<separator.lowerBound])"
    }

    /// Releases the subscription scope and the transport exactly once.
    ///
    /// Transport teardown stays synchronous, matching the established client
    /// path: an active discover request has no broker-side deadline, so an
    /// awaited runtime stop can block on it. The manager owns its own teardown
    /// task, so the session does not await it here.
    private func teardown() async {
        connectionMonitor?.cancel()
        connectionMonitor = nil
        publish(.stopped)
        await subscription.stopAndWait()
        await subscription.disposeScope()
        manager.stop()
    }
}
