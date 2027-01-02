// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import Foundation
@testable import GnosticACPRuntime
@testable import GnosticACPFrontend
@_spi(RuntimeHost) import GnosticCore
import GnosticProtocol
import Testing

/// A `gnostic acp` session over a real Node and the deterministic ACP fixture.
///
/// The harness drives the same `ACPDispatcher` and `JSONRPCSession` the
/// `gnostic acp` command uses, and it captures every frame and notification the
/// client would see.
@MainActor
final class ACPFrontendHarness {
    let scratch: URL
    let wire: ACPWireCapture
    let sessionID: String
    /// `nil` when the caller runs the Node.
    private var runtime: NodeRuntime?
    private let makeRuntime: (@MainActor () async throws -> NodeRuntime)?
    let client: RemoteTurnClient
    private let session: JSONRPCSession
    private let registry: ACPSessionRegistry
    private let namespace: String
    private let runtimeID: UUID
    private var nextRequestID = 100
    private var secondConnections: [SecondConnection] = []
    private var silentProviders: [CommunicationManager] = []
    private var silentCalls: [CallHandlerRegistration] = []
    /// How many calls for a Timeline's status the silent providers got.
    private(set) var unansweredStatusCalls = 0

    /// Starts a Node with one fixture-backed Timeline and opens an ACP session on it.
    ///
    /// - Parameter environment: Extra environment for the fixture Runtime process.
    /// - Returns: `nil`, after recording an issue, when no session could be opened.
    static func start(
        environment extra: [String: String] = [:],
        promptTimeout: Duration? = nil,
        omitClientMCPServers: Bool = false,
        allowClientProject: Bool = false,
        permissionTimeoutSeconds: Int? = nil
    ) async throws -> ACPFrontendHarness? {
        let fixture = try #require(ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"])
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("gnostic-acp-frontend-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let runtimeID = UUID()
        let namespace = "acp-frontend-\(UUID().uuidString.lowercased())"
        var environment = ["GNOSTIC_ACP_FIXTURE_STATE": scratch.appendingPathComponent("agent-sessions.json").path]
        environment.merge(extra) { _, new in new }
        var configuration = RuntimeBackendConfiguration(
            kind: ACPRuntimeBackend.kind,
            settings: [
                "command": .string("node"),
                "args": .string(String(decoding: try JSONEncoder().encode([fixture]), as: UTF8.self)),
                "env": .string(String(decoding: try JSONEncoder().encode(environment), as: UTF8.self)),
            ]
        )
        if allowClientProject {
            configuration.settings["projectRoots"] = .string(String(decoding: try JSONEncoder().encode([scratch.path]), as: UTF8.self))
        }
        let configuredTimelineID = UUID()
        var node = NodeManifest.Node(id: UUID())
        node.permissionTimeoutSeconds = permissionTimeoutSeconds
        let manifest = NodeManifest(
            broker: .test(namespace: namespace),
            node: node,
            runtimeInstances: [.init(
                id: runtimeID, name: "Frontend fixture", defaultTimelineID: configuredTimelineID, backend: configuration
            )],
            timelines: [.init(
                id: configuredTimelineID, title: "Configured", runtimeInstanceID: runtimeID,
                project: .local(scratch.path)
            )]
        )
        var adapters = NodeRuntimeAdapters.default
        adapters.runtimeInstances.registerBackend(
            kind: ACPRuntimeBackend.kind,
            settings: ACPRuntimeBackend.settingsSchema
        ) { runtimeInstance, backendConfiguration, services, timelines in
            try ACPRuntimeBackend(
                runtimeInstance: runtimeInstance,
                configuration: backendConfiguration,
                services: services,
                timelines: timelines
            )
        }
        let makeRuntime: @MainActor () async throws -> NodeRuntime = { [adapters] in
            try await NodeRuntime(
                plan: manifest.compileLaunchPlan(),
                adapters: adapters,
                timelineJournalDirectory: scratch.appendingPathComponent("timeline-journals")
            )
        }
        let runtime = try await makeRuntime()
        try await runtime.start()
        let (client, registry, wire, session) = try await connect(
            namespace: namespace, runtimeID: runtimeID, scratch: scratch,
            promptTimeout: promptTimeout, omitClientMCPServers: omitClientMCPServers
        )
        await session.receive(Data(
            #"{"jsonrpc":"2.0","id":2,"method":"session/new","params":{"cwd":"\#(scratch.path)","mcpServers":[]}}"#.utf8 + [0x0A]
        ))
        guard let created = await wire.response(id: 2, timeout: .seconds(20)),
              case let .dictionary(result)? = created.result,
              case let .string(sessionID)? = result["sessionId"] else {
            Issue.record("session/new did not return a session: \(String(describing: await wire.response(id: 2, timeout: .zero)))")
            await session.finish()
            await client.stop()
            await runtime.shutdown()
            try? FileManager.default.removeItem(at: scratch)
            return nil
        }
        return ACPFrontendHarness(
            scratch: scratch, wire: wire, sessionID: sessionID, runtime: runtime, makeRuntime: makeRuntime, client: client,
            session: session, registry: registry, namespace: namespace, runtimeID: runtimeID
        )
    }

    /// A `gnostic acp` connection with a session on one Timeline of a Node that
    /// the caller runs and stops.
    static func attach(namespace: String, runtimeID: UUID, timelineID: UUID) async throws -> ACPFrontendHarness {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("gnostic-acp-frontend-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let (client, registry, wire, session) = try await connect(namespace: namespace, runtimeID: runtimeID, scratch: scratch)
        let sessionID = try await registry.create(
            profileFingerprint: "\(namespace):\(runtimeID.uuidString.lowercased())",
            runtimeInstanceID: runtimeID, timelineID: timelineID, cwd: scratch.path, title: "Attached"
        ).id
        return ACPFrontendHarness(
            scratch: scratch, wire: wire, sessionID: sessionID, runtime: nil, makeRuntime: nil, client: client,
            session: session, registry: registry, namespace: namespace, runtimeID: runtimeID
        )
    }

    /// An initialized `gnostic acp` connection that keeps its sessions in `scratch`.
    private static func connect(
        namespace: String, runtimeID: UUID, scratch: URL,
        promptTimeout: Duration? = nil, omitClientMCPServers: Bool = false
    ) async throws -> (RemoteTurnClient, ACPSessionRegistry, ACPWireCapture, JSONRPCSession) {
        let client = try RemoteTurnClient(host: "127.0.0.1", port: TestBroker.port, namespace: namespace, transport: TestBroker.transport, promptTimeout: promptTimeout)
        try await client.connect()
        let registry = ACPSessionRegistry(url: scratch.appendingPathComponent("acp-sessions.json"))
        let wire = ACPWireCapture()
        let requestBroker = ACPClientRequestBroker(output: { data in wire.record(frame: data) })
        let dispatcher = ACPDispatcher(
            client: client,
            registry: registry,
            requestedRuntimeID: runtimeID,
            omitClientMCPServers: omitClientMCPServers,
            publish: { method, params in wire.record(notification: method, params: params) },
            requestPermission: { params in
                try await requestBroker.request(method: "session/request_permission", params: params)
            }
        )
        let session = JSONRPCSession(
            handler: { request in try await dispatcher.handle(request) },
            output: { data in wire.record(frame: data) },
            initialize: { try await dispatcher.initialize() },
            response: { response in await requestBroker.receive(response) },
            replied: { id in await dispatcher.replied(to: id) }
        )
        await session.receive(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":2}}"#.utf8 + [0x0A]))
        return (client, registry, wire, session)
    }

    private init(
        scratch: URL, wire: ACPWireCapture, sessionID: String,
        runtime: NodeRuntime?, makeRuntime: (@MainActor () async throws -> NodeRuntime)?,
        client: RemoteTurnClient, session: JSONRPCSession,
        registry: ACPSessionRegistry, namespace: String, runtimeID: UUID
    ) {
        self.scratch = scratch
        self.wire = wire
        self.sessionID = sessionID
        self.runtime = runtime
        self.makeRuntime = makeRuntime
        self.client = client
        self.session = session
        self.registry = registry
        self.namespace = namespace
        self.runtimeID = runtimeID
    }

    /// A second `gnostic acp` connection to the same Node that resolves this
    /// harness's session to the same Timeline. Its dispatcher holds no prompt
    /// reservation for the session, so a prompt on it reaches the Node's
    /// coordinator instead of the dispatcher's per-session guard.
    @MainActor
    final class SecondConnection {
        let wire: ACPWireCapture
        fileprivate let client: RemoteTurnClient
        fileprivate let session: JSONRPCSession
        private let sessionID: String
        private var nextRequestID = 500

        fileprivate init(wire: ACPWireCapture, client: RemoteTurnClient, session: JSONRPCSession, sessionID: String) {
            self.wire = wire
            self.client = client
            self.session = session
            self.sessionID = sessionID
        }

        /// Sends `session/prompt` for `text` and returns the ID its response will carry.
        @discardableResult
        func prompt(_ text: String) async -> Int {
            await send("session/prompt", #"{"sessionId":"\#(sessionID)","prompt":[{"type":"text","text":"\#(text)"}]}"#)
        }

        /// Sends a request and returns the ID its response will carry.
        @discardableResult
        func send(_ method: String, _ params: String) async -> Int {
            nextRequestID += 1
            let id = nextRequestID
            await session.receive(Data(
                #"{"jsonrpc":"2.0","id":\#(id),"method":"\#(method)","params":\#(params)}"#.utf8 + [0x0A]
            ))
            return id
        }
    }

    /// Creates Timelines until the Node no longer advertises the session's Timeline.
    ///
    /// - Returns: Whether the Timeline is hidden now.
    func hideSessionTimeline() async throws -> Bool {
        let timelineID = try #require(try await registry.record(id: sessionID)).timelineID
        for number in 0..<64 { _ = try await client.createTimeline(title: "Newer \(number)", runtimeID: runtimeID) }
        for _ in 0..<50 {
            if await !client.listNetworkObjects().contains(where: { $0.objectID == timelineID }) { return true }
            try await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    /// Includes Timelines the frontend might have failed to register locally.
    func timelineCount() async -> Int { await runtime?.snapshot().timelineIDs.count ?? 0 }

    /// How many objects the Node shows to a client that asks for all of them.
    func visibleObjectCount() async -> Int { await client.listNetworkObjects().count }

    /// Read the Node's outcome even after the frontend has closed the session.
    func turnEnded(_ clientTurnID: String) async throws -> Bool {
        let timelineID = try #require(await registry.record(id: sessionID)).timelineID
        return try await client.replay(timelineID: timelineID, clientTurnID: clientTurnID).terminal
    }

    /// The live updates of a Turn of this session, as the frontend gets them.
    func turnUpdates(for clientTurnID: String) async throws -> AsyncThrowingStream<TurnUpdate, any Error> {
        let record = try #require(try await registry.record(id: sessionID))
        let nodeID = try #require(record.nodeID)
        let providerID = try #require(await client.timelinePresenceSnapshot().providers(of: nodeID).first)
        return try await client.turnUpdates(for: clientTurnID, timelineID: record.timelineID, providerID: providerID)
    }

    /// Records a session on a Timeline that the Node does not have.
    func addLostSession() async throws -> String {
        let known = try #require(try await registry.record(id: sessionID))
        return try await registry.create(
            profileFingerprint: known.profileFingerprint, runtimeInstanceID: known.runtimeInstanceID, timelineID: UUID(),
            cwd: known.cwd, title: "Lost", nodeID: known.nodeID
        ).id
    }

    /// Adds a provider that names the harness's Node but answers no call, as
    /// the connection of a Node that was killed does until its lease ends.
    func addSilentProvider() async throws {
        let nodeID = try #require(try await registry.record(id: sessionID)?.nodeID)
        let provider = try TestBroker.makeManager(name: "silent-provider", namespace: namespace)
        silentProviders.append(provider)
        silentCalls.append(try await provider.registerCallHandler(
            operation: TimelineStatusProvider.statusOperation, context: provider.identity
        ) { [weak self] _ in
            await self?.countUnansweredStatusCall()
            try await Task.sleep(for: .seconds(60))
            return .failure(code: 503, message: "too late")
        })
        provider.publishAdvertise(GnosticRuntimeInstanceObject(
            id: runtimeID, name: "Old provider", kind: "fixture", nodeID: nodeID, rawCapabilities: ["session": .dictionary([:])]
        ))
        try await provider.startAndWaitUntilReady()
        for _ in 0..<100 {
            if await client.timelinePresenceSnapshot().providers(of: nodeID).count == 2 { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        Issue.record("The second provider of the Node is not visible.")
    }

    /// Replaces the Node by a new process of the same Node, which has another
    /// provider identity, and waits until the client sees the change.
    func restartNode() async throws {
        let nodeID = try #require(try await registry.record(id: sessionID)?.nodeID)
        let makeRuntime = try #require(makeRuntime)
        await runtime?.shutdown()
        let restarted = try await makeRuntime()
        runtime = restarted
        try await restarted.start()
        for _ in 0..<100 {
            let providers = await client.timelinePresenceSnapshot().providers(of: nodeID)
            if providers.count == 1, !client.evictedProviderIDs.isEmpty,
               !providers.contains(where: { client.evictedProviderIDs.contains($0.lowercased()) }) { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        Issue.record("The new provider of the Node is not visible.")
    }

    /// Whether the Node has a Timeline that no process knows, after `silent`
    /// did not answer an earlier call.
    func presenceOfUnknownTimeline(silent: Set<String>) async throws -> TimelinePresence {
        let nodeID = try #require(try await registry.record(id: sessionID)?.nodeID)
        var silent = silent
        return await client.timelinePresence(of: UUID(), ownedBy: nodeID, in: nil, silentProviders: &silent)
    }

    private func countUnansweredStatusCall() { unansweredStatusCalls += 1 }

    /// Whether the session record in the file is ended, as a new process reads it.
    func isEnded(_ sessionID: String) async throws -> Bool {
        let stored = ACPSessionRegistry(url: scratch.appendingPathComponent("acp-sessions.json"))
        return try #require(try await stored.record(id: sessionID)).closedAt != nil
    }

    /// - Parameter restarted: Whether the connection reads the sessions from
    ///   the file, as a new `gnostic acp` process does.
    func openSecondConnection(restarted: Bool = false, useClientCWD: Bool = false) async throws -> SecondConnection {
        let secondClient = try RemoteTurnClient(host: "127.0.0.1", port: TestBroker.port, namespace: namespace, transport: TestBroker.transport)
        try await secondClient.connect()
        let secondWire = ACPWireCapture()
        let dispatcher = ACPDispatcher(
            client: secondClient,
            registry: restarted ? ACPSessionRegistry(url: scratch.appendingPathComponent("acp-sessions.json")) : registry,
            requestedRuntimeID: runtimeID,
            useClientCWD: useClientCWD,
            publish: { method, params in secondWire.record(notification: method, params: params) },
            requestPermission: { _ in throw CancellationError() }
        )
        let secondSession = JSONRPCSession(
            handler: { request in try await dispatcher.handle(request) },
            output: { data in secondWire.record(frame: data) },
            initialize: { try await dispatcher.initialize() },
            replied: { id in await dispatcher.replied(to: id) }
        )
        await secondSession.receive(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":2}}"#.utf8 + [0x0A]))
        let connection = SecondConnection(wire: secondWire, client: secondClient, session: secondSession, sessionID: sessionID)
        secondConnections.append(connection)
        return connection
    }

    /// Ends the connection as `gnostic acp` does at the end of its input.
    func stopClient() async {
        await session.finish()
        await client.stop()
    }

    /// Sends a request and returns the ID its response will carry.
    @discardableResult
    func send(_ method: String, _ params: String) async -> Int {
        nextRequestID += 1
        let id = nextRequestID
        await session.receive(Data(
            #"{"jsonrpc":"2.0","id":\#(id),"method":"\#(method)","params":\#(params)}"#.utf8 + [0x0A]
        ))
        return id
    }

    /// Answers a request that the frontend sent to the client.
    ///
    /// - Parameter outcome: The `result` or `error` member of the response.
    func answer(_ id: JSONRPCIdentifier, _ outcome: String) async throws {
        let id = String(decoding: try JSONEncoder().encode(id), as: UTF8.self)
        await session.receive(Data(#"{"jsonrpc":"2.0","id":\#(id),\#(outcome)}"#.utf8 + [0x0A]))
    }

    /// Sends a notification: a message without an ID, which gets no answer.
    func notify(_ method: String, _ params: String) async {
        await session.receive(Data(#"{"jsonrpc":"2.0","method":"\#(method)","params":\#(params)}"#.utf8 + [0x0A]))
    }

    /// Sends `session/prompt` for `text`, optionally under a client Turn ID.
    @discardableResult
    func prompt(_ text: String, clientTurnID: String? = nil) async -> Int {
        let meta = clientTurnID.map { #","_meta":{"\#(ACPProtocol.turnIDMetadataKey)":"\#($0)"}"# } ?? ""
        return await send(
            "session/prompt",
            #"{"sessionId":"\#(sessionID)","prompt":[{"type":"text","text":"\#(text)"}]\#(meta)}"#
        )
    }

    func tearDown() async {
        silentCalls.forEach { $0.cancel() }
        for provider in silentProviders { provider.stop() }
        for connection in secondConnections {
            await connection.session.finish()
            await connection.client.stop()
        }
        await session.finish()
        await client.stop()
        await runtime?.shutdown()
        try? FileManager.default.removeItem(at: scratch)
    }
}

/// Collects the JSON-RPC frames and notifications a `gnostic acp` session emits.
final class ACPWireCapture: @unchecked Sendable { // SAFETY: `lock` guards every stored property.
    private let lock = NSLock()
    private var responses: [JSONRPCIdentifier: JSONRPCResponse] = [:]
    private var notifications: [String] = []
    private var boundary = 0

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    func record(frame data: Data) {
        for line in data.split(separator: 0x0A) {
            if let response = try? JSONDecoder().decode(JSONRPCResponse.self, from: Data(line)), let id = response.id {
                locked { responses[id] = response }
            } else {
                let text = String(decoding: line, as: UTF8.self)
                locked { notifications.append(text) }
            }
        }
    }

    func record(notification method: String, params: GnosticJSONValue) {
        let encoded = (try? JSONEncoder().encode(params)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        locked { notifications.append("\(method) \(encoded)") }
    }

    func markBoundary() async {
        // Let in-flight publication of the first prompt settle before marking.
        try? await Task.sleep(for: .milliseconds(300))
        locked { boundary = notifications.count }
    }

    func notificationsAfterBoundary() async -> [String] {
        try? await Task.sleep(for: .milliseconds(300))
        return locked { Array(notifications.dropFirst(boundary)) }
    }

    /// Every notification so far, without a wait. A handler publishes its updates
    /// before it answers, so read this after the response.
    func notificationSnapshot() -> [String] { locked { notifications } }

    /// The first request or notification for `method` that was sent as a frame.
    func request(method: String, timeout: Duration) async -> JSONRPCRequest? {
        let deadline = ContinuousClock.now + timeout
        repeat {
            for text in locked({ notifications }) {
                if let request = try? JSONDecoder().decode(JSONRPCRequest.self, from: Data(text.utf8)),
                   request.method == method { return request }
            }
            try? await Task.sleep(for: .milliseconds(20))
        } while ContinuousClock.now < deadline
        return nil
    }

    func response(id: Int, timeout: Duration) async -> JSONRPCResponse? {
        await response(id: JSONRPCIdentifier.number(Int64(id)), timeout: timeout)
    }

    func response(id key: JSONRPCIdentifier, timeout: Duration) async -> JSONRPCResponse? {
        let deadline = ContinuousClock.now + timeout
        repeat {
            if let found = locked({ responses[key] }) { return found }
            try? await Task.sleep(for: .milliseconds(20))
        } while ContinuousClock.now < deadline
        return nil
    }
}
