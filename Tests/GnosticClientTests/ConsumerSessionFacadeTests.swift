// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticClient
import GnosticCore
import Synchronization
import Testing

// Consumer-facing tests for the public session facade. This target does not
// depend on the CLI executable, so compiling and passing here proves that an
// external consumer can connect, discover, and read the catalog without the
// CLI module.
//
// The "provider" below is a raw Axoloty host that advertises objects. It is
// not a Gnostic Node: the facade only needs the broker, so discovery and
// catalog reads are exercised without hosting a Node.

@Suite("Consumer session facade", .timeLimit(.minutes(1)))
@MainActor
struct ConsumerSessionFacadeTests {
    private let host = "127.0.0.1"
    private let anonymousPort = 1883
    private let authenticatedPort = 1884
    private let authUsername = "gnostic-test"
    private let authPassword = "gnostic-secret"

    @Test("facade discovers and reads catalog objects without hosting a Node")
    func discoversAndReadsCatalog() async throws {
        let namespace = namespaced("discover")
        let provider = try makeProvider(namespace: namespace)
        try await provider.startAndWaitUntilReady()
        defer { provider.stop() }

        let workspaceID = UUID()
        provider.publishAdvertise(
            GnosticWorkspaceObject(workspace: makeWorkspace(id: workspaceID, uri: "workspace://facade"))
        )

        try await withSession(broker: .init(host: host, port: anonymousPort, namespace: namespace, transport: .mqtt)) { session in
            try await session.discover()

            let entries = await session.networkObjects()
            #expect(entries.contains { $0.objectID == workspaceID && $0.objectType == GnosticObjectType.workspace })

            let entry = await session.object(id: workspaceID, providerID: provider.identity.objectId.string)
            #expect(entry?.objectID == workspaceID)
            #expect(entry?.workspace?.uri == "workspace://facade")
        }
    }

    @Test("facade authenticates broker credentials end to end")
    func authenticatesBrokerCredentials() async throws {
        let namespace = namespaced("credentials")
        let provider = try makeProvider(
            namespace: namespace,
            port: authenticatedPort,
            username: authUsername,
            password: authPassword
        )
        try await provider.startAndWaitUntilReady()
        defer { provider.stop() }

        let workspaceID = UUID()
        provider.publishAdvertise(
            GnosticWorkspaceObject(workspace: makeWorkspace(id: workspaceID, uri: "workspace://credentials"))
        )

        try await withSession(broker: .init(
            host: host,
            port: authenticatedPort,
            namespace: namespace,
            transport: .mqtt,
            username: authUsername,
            password: authPassword
        )) { session in
            try await session.discover()
            #expect(await session.networkObjects().contains { $0.objectID == workspaceID })
        }
    }

    @Test("a session connects with connection settings, with and without credentials", arguments: [false, true])
    func connectsWithConnectionSettings(authenticated: Bool) async throws {
        let namespace = namespaced("connection")
        let port = authenticated ? authenticatedPort : anonymousPort
        let provider = try makeProvider(
            namespace: namespace,
            port: port,
            username: authenticated ? authUsername : nil,
            password: authenticated ? authPassword : nil
        )
        try await provider.startAndWaitUntilReady()
        defer { provider.stop() }
        let workspaceID = UUID()
        provider.publishAdvertise(
            GnosticWorkspaceObject(workspace: makeWorkspace(id: workspaceID, uri: "workspace://connection"))
        )

        let session = try GnosticConsumerSession(
            connection: .init(
                namespace: namespace,
                endpoint: .mqtt(host: host, port: port),
                credentials: authenticated ? .password(username: authUsername, password: authPassword) : nil
            ),
            connectTimeout: .seconds(3),
            discoverTimeout: .seconds(2)
        )
        defer { Task { @MainActor in await session.stop() } }
        try await session.start()
        try await session.discover()
        #expect(await session.networkObjects().contains { $0.objectID == workspaceID })
        await session.stop()
    }

    @Test("the old broker settings convert to connection settings without a loss", arguments: [
        GnosticBrokerSettings(host: "broker.example", port: 2883, namespace: "a", transport: .mqtt),
        GnosticBrokerSettings(host: "broker.example", port: 2883, namespace: "a", transport: .mqtt, username: "u", password: "p"),
        GnosticBrokerSettings(host: "broker.example", port: 2883, namespace: "a", transport: .mqtt, username: "u"),
        GnosticBrokerSettings(host: "broker.example", port: 2883, namespace: "a", transport: .mqtt, password: "p"),
        GnosticBrokerSettings(host: "router.example", port: 8447, namespace: "a", transport: .zenoh)
    ])
    func convertsBrokerSettings(old: GnosticBrokerSettings) throws {
        let connection = GnosticConnectionSettings(old)
        #expect(connection.namespace == old.namespace)
        #expect(connection.endpoint.transport == old.transport)
        #expect(connection.endpoint == (old.transport == .zenoh
            ? .zenoh(host: old.host, port: old.port)
            : .mqtt(host: old.host, port: old.port)))
        #expect((connection.credentials == nil) == (old.username == nil && old.password == nil))
        // A build without Zenoh cannot make a Zenoh session.
        #if Zenoh && (os(Linux) || os(macOS))
        let makesSession = true
        #else
        let makesSession = old.transport != .zenoh
        #endif
        if makesSession {
            #expect(try GnosticConsumerSession(connection: connection).broker == old)
        }
    }

    @Test("an endpoint without a port uses the usual port of its transport")
    func usesTheUsualPorts() {
        #expect(GnosticEndpoint.mqtt(host: host) == .mqtt(host: host, port: 1883))
        #expect(GnosticEndpoint.zenoh(host: host) == .zenoh(host: host, port: 7447))
        #expect(GnosticEndpoint.mqtt(host: host, port: 7447) != .zenoh(host: host, port: 7447))
    }

    @Test("connection settings with credentials are refused on Zenoh")
    func refusesCredentialsOnZenoh() {
        #expect(throws: GnosticClientError.connectionFailed("Zenoh does not use MQTT credentials.")) {
            _ = try GnosticConsumerSession(connection: .init(
                namespace: "a",
                endpoint: .zenoh(host: host),
                credentials: .password(username: authUsername, password: authPassword)
            ))
        }
    }

    @Test("empty credential strings in connection settings are absent, so a password alone is refused")
    func refusesAPasswordAloneInConnectionSettings() async throws {
        let empty = try GnosticConsumerSession(connection: .init(
            namespace: "a", endpoint: .mqtt(host: host), credentials: .password(username: "", password: "")
        ))
        #expect(empty.broker.username == nil)
        #expect(empty.broker.password == nil)

        let session = try GnosticConsumerSession(connection: .init(
            namespace: namespaced("invalid-connection"),
            endpoint: .mqtt(host: host, port: anonymousPort),
            credentials: .password(username: "", password: "secret")
        ))
        await #expect(throws: GnosticClientError.invalidCredentials) { try await session.start() }
        await session.stop()
    }

    @Test("printed connection settings hold no username and no password")
    func printsNoCredentials() {
        let credentials = GnosticCredentials.password(username: authUsername, password: authPassword)
        let settings = GnosticConnectionSettings(namespace: "a", endpoint: .mqtt(host: host), credentials: credentials)
        var dumped = ""
        dump(settings, to: &dumped)
        for text in ["\(credentials)", String(reflecting: credentials), "\(settings)", String(reflecting: settings), dumped] {
            #expect(!text.contains(authUsername) && !text.contains(authPassword), "\(text)")
        }
    }

    /// A 0.6.0 caller can hold the initializer without naming its type or labels.
    @Test("an untyped reference to the session initializer takes the broker settings")
    func keepsTheInitializerReference() throws {
        let makeSession = GnosticConsumerSession.init
        let broker = GnosticBrokerSettings(host: host, port: anonymousPort, namespace: "reference", transport: .mqtt)
        let session = try makeSession(broker, "reference", .seconds(1), .seconds(2))
        #expect(session.broker == broker)
        #expect(session.identityName == "reference")
        #expect(session.connectTimeout == .seconds(1))
        #expect(session.discoverTimeout == .seconds(2))
    }

    /// On macOS, Network.framework waits after a refused connection (axoloty#1411).
    private nonisolated static var failuresAtOnce: [Bool] {
        #if canImport(Network)
        [true]
        #else
        [true, false]
        #endif
    }

    @Test("a start that fails at once reports its cause before the timeout", arguments: failuresAtOnce)
    func reportsTheCauseOfAFailedStart(rejected: Bool) async throws {
        let session = try GnosticConsumerSession(
            broker: .init(
                host: host,
                // Nothing listens on port 1.
                port: rejected ? authenticatedPort : 1,
                namespace: namespaced("rejected"),
                transport: .mqtt,
                username: authUsername,
                password: "wrong-secret"
            ),
            connectTimeout: .seconds(20)
        )
        let clock = ContinuousClock()
        let started = clock.now
        let error = await #expect(throws: GnosticClientError.self) {
            try await session.start()
        }
        #expect(started.duration(to: clock.now) < .seconds(10))
        #expect(error?.reasonCode == "brokerUnreachable")
        let text = try #require(error?.errorDescription)
        #expect(text.contains(rejected ? "notAuthorized" : "refused"), "\(text)")
        #expect(!text.contains("wrong-secret"))
        #expect(!text.contains("AxolotyError") && !text.contains("\n"), "\(text)")
        await session.stop()
    }

    @Test("the cause of a failed start is one line without the error type", arguments: [
        (#"AxolotyError.network(error: refused (errno: 111), reason: "MQTT connection failed")"# + "\n└─ more",
         "MQTT connection failed: refused (errno: 111)"),
        (#"AxolotyError.runtime(code: X.brokerUnavailable, reason: "Zenoh session open failed")"# + "\n└─ more",
         "Zenoh session open failed"),
        ("some other text", "some other text")
    ])
    func plainCause(text: String, expected: String) {
        #expect(GnosticConsumerSession.plainCause(text) == expected)
    }

    @Test("facade rejects a password without a username before connecting")
    func rejectsPasswordWithoutUsername() async throws {
        let session = try GnosticConsumerSession(
            broker: .init(host: host, port: anonymousPort, namespace: namespaced("invalid"), transport: .mqtt, password: "secret"),
            connectTimeout: .milliseconds(500)
        )
        do {
            try await session.start()
            Issue.record("expected an invalidCredentials failure")
        } catch let error as GnosticClientError {
            #expect(error == .invalidCredentials)
        }
        #expect(session.connectionState == .stopped)
        await session.stop()
    }

    @Test("the consumer facade and its tests do not import the CLI module")
    func consumerFacadeDoesNotImportCLI() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        // Build the needle so this assertion's own source does not contain it.
        let needle = "import " + "GnosticCLI"

        let facade = try String(
            contentsOf: root.appendingPathComponent("Sources/GnosticClient/GnosticConsumerSession.swift"),
            encoding: .utf8
        )
        #expect(!facade.contains(needle))

        let consumerTest = try String(contentsOf: URL(fileURLWithPath: #filePath), encoding: .utf8)
        #expect(!consumerTest.contains(needle))
    }

    @Test("empty credential strings are normalized to absent")
    func normalizesEmptyCredentials() {
        let settings = GnosticBrokerSettings(
            host: host,
            port: anonymousPort,
            namespace: "credentials",
            transport: .mqtt,
            username: "",
            password: ""
        )
        #expect(settings.username == nil)
        #expect(settings.password == nil)
    }

    /// `make zenoh-smoke FILTER=ConsumerSessionFacadeTests` runs these two over a router.
    private nonisolated static var connectionTransport: (transport: GnosticTransport, port: Int) {
        let environment = ProcessInfo.processInfo.environment
        guard environment["GNOSTIC_TEST_TRANSPORT"] == "zenoh",
              let port = environment["GNOSTIC_TEST_ZENOH_PORT"].flatMap(Int.init) else { return (.mqtt, 1883) }
        return (.zenoh, port)
    }

    @Test("a session survives a lost connection and reports each state")
    func sessionSurvivesALostConnection() async throws {
        try await withProxiedNode("lost") { session, fixture, proxy in
            let client = try session.timelineClient(timeout: .seconds(2))
            #expect(session.connectionState == .online)
            var states = session.connectionStates().makeAsyncIterator()
            #expect(await states.next() == .online)
            #expect(try await client.list().map(\.timelineID) == [fixture.timelineID])

            proxy.dropConnections()
            #expect(await states.next() == .reconnecting)
            #expect(await states.next() == .online)
            #expect(session.connectionState == .online)
            #expect(session.hasLostConnection)
            #expect(try await client.list().map(\.timelineID) == [fixture.timelineID])
        }
    }

    @Test("a lost connection ends a running Turn and an open updates stream, and sends nothing again")
    func aLostConnectionEndsRunningWork() async throws {
        try await withProxiedNode("running") { session, fixture, proxy in
            let store = TurnUpdateStore()
            let forwarding = TurnClientFacadeServeBridge.forwardUpdates(from: store, to: fixture.manager)
            defer { forwarding.cancel() }
            let calls = Mutex(0)
            let registration = try await fixture.manager.registerCallHandler(operation: TurnProvider.turnOperation) { _ in
                calls.withLock { $0 += 1 }
                _ = try await store.append(
                    timelineID: fixture.timelineID, clientTurnID: "turn-1", kind: TurnUpdateKind.assistantText.rawValue, text: "Hel", terminal: false
                )
                // Longer than the test: the Turn is still running when the connection goes.
                try await Task.sleep(for: .seconds(30))
                return .failure(code: 500, message: "unused")
            }
            defer { registration.cancel() }
            try await session.discover()
            let client = try session.turnClient()
            let updates = try await client.updates(for: "turn-1", timelineID: fixture.timelineID)
            let received = Mutex<[String]>([])
            let observation = Task {
                for try await update in updates { received.withLock { $0.append(update.text ?? "") } }
            }
            defer { observation.cancel() }
            let turn = Task { try await client.run(message: "Hello", timelineID: fixture.timelineID, clientTurnID: "turn-1") }
            defer { turn.cancel() }
            let deadline = ContinuousClock.now + .seconds(10)
            while received.withLock({ $0.isEmpty }), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            try #require(received.withLock { $0 } == ["Hel"])

            #expect(await loseConnection(of: session, through: proxy) == [.online, .reconnecting, .online])
            let observed = await bounded(observation)
            let streamError = #expect(throws: GnosticClientError.self) { try observed.get() }
            #expect(["providerOffline", "observationEnded"].contains(streamError?.reasonCode))
            let answered = await bounded(turn)
            let callError = #expect(throws: GnosticClientError.self) { _ = try answered.get() }
            #expect(callError?.reasonCode == "providerOffline")

            // The observation window for a second copy of the Call ends when a
            // later call over the recovered connection was answered.
            let timelines = try session.timelineClient(timeout: .seconds(2))
            #expect(try await timelines.list().map(\.timelineID) == [fixture.timelineID])
            #expect(calls.withLock { $0 } == 1)
        }
    }

    // MQTT only: Zenoh reports no loss this short.
    @Test("a Turn started after a second loss does not fail for the first one")
    func aSecondLossEndsNothingThatStartsLater() async throws {
        try await withProxiedNode("twice", over: (.mqtt, anonymousPort)) { session, fixture, proxy in
            let registration = try await fixture.manager.registerCallHandler(operation: TurnProvider.turnOperation) { _ in
                // Longer than the discovery that follows the first recovery.
                try await Task.sleep(for: .seconds(4))
                let result = TurnResult(clientTurnID: "turn-2", text: "Done")
                return .success(result: String(decoding: try JSONEncoder().encode(result), as: UTF8.self))
            }
            defer { registration.cancel() }
            try await session.discover()
            let client = try session.turnClient()
            let blink = Duration.milliseconds(100)
            #expect(await loseConnection(of: session, through: proxy, for: blink) == [.online, .reconnecting, .online])
            // The second loss comes while the discovery of the first recovery
            // still collects, and after it listed the Timeline again.
            let listedAgain = ContinuousClock.now + .seconds(2)
            for id in [fixture.runtimeInstanceID, fixture.timelineID] {
                while await session.object(id: id, providerID: fixture.providerID) == nil, ContinuousClock.now < listedAgain {
                    try await Task.sleep(for: .milliseconds(20))
                }
                try #require(await session.object(id: id, providerID: fixture.providerID) != nil)
            }
            #expect(await loseConnection(of: session, through: proxy, for: blink) == [.online, .reconnecting, .online])
            let turn = Task { try await client.run(message: "Hello", timelineID: fixture.timelineID, clientTurnID: "turn-2") }
            defer { turn.cancel() }
            let answered = await bounded(turn)
            #expect(throws: Never.self) { _ = try answered.get() }
            #expect((try? answered.get())?.text == "Done")
        }
    }

    @Test("a reported loss ends an updates stream whose owner this session never discovered")
    func aLossEndsAnUndiscoveredObservation() async throws {
        try await withProxiedNode("undiscovered") { session, fixture, proxy in
            let client = try session.turnClient()
            let named = try await client.updates(
                for: "turn-1", timelineID: fixture.timelineID, providerID: fixture.providerID
            )
            let unknown = try await client.updates(for: "turn-1", timelineID: UUID())
            // A direct call, which discovers nothing. A Zenoh loss right after the
            // start, with no traffic yet, is not reported.
            let timelines = try session.timelineClient(timeout: .seconds(2))
            _ = try await timelines.status(timelineID: fixture.timelineID, providerID: fixture.providerID)
            #expect(await session.object(id: fixture.timelineID, providerID: fixture.providerID) == nil)
            let observations = [named, unknown].map { updates in Task { for try await _ in updates {} } }
            defer { observations.forEach { $0.cancel() } }

            #expect(await loseConnection(of: session, through: proxy) == [.online, .reconnecting, .online])
            for observation in observations {
                let observed = await bounded(observation)
                let error = #expect(throws: GnosticClientError.self) { try observed.get() }
                #expect(error?.reasonCode == "providerOffline")
            }
        }
    }

    @Test("stop ends the connection states with stopped")
    func stopEndsTheConnectionStates() async throws {
        let session = try GnosticConsumerSession(
            broker: .init(host: host, port: anonymousPort, namespace: namespaced("states"), transport: .mqtt)
        )
        #expect(session.connectionState == .reconnecting)
        let unread = session.connectionStates()
        try await session.start()
        var states = session.connectionStates().makeAsyncIterator()
        #expect(await states.next() == .online)

        await session.stop()
        #expect(session.connectionState == .stopped)
        #expect(await states.next() == .stopped)
        #expect(await states.next() == nil)
        // Only the newest state is kept for a reader that falls behind.
        var seen: [GnosticConnectionState] = []
        for await state in unread { seen.append(state) }
        #expect(seen == [.stopped])
        var late: [GnosticConnectionState] = []
        for await state in session.connectionStates() { late.append(state) }
        #expect(late == [.stopped])
    }

    @Test("facade observes deadvertisement and evicts the object")
    func observesDeadvertisement() async throws {
        let namespace = namespaced("deadvertise")

        // Connect before the provider advertises. Axoloty delivers a
        // deadvertise only to subscribers that observed the advertisement, so
        // the session must be live before the object is advertised.
        let session = try GnosticConsumerSession(
            broker: .init(host: host, port: anonymousPort, namespace: namespace, transport: .mqtt),
            connectTimeout: .seconds(3),
            discoverTimeout: .seconds(2)
        )
        defer { Task { @MainActor in await session.stop() } }
        try await session.start()

        let provider = try Container.resolve(
            components: Components(
                controllers: ["ObjectLifecycleController": ObjectLifecycleController.self],
                objectTypes: [GnosticWorkspaceObject.self]
            ),
            configuration: Configuration(
                common: CommonOptions(agentIdentity: ["name": "facade-deadvertise-provider"]),
                communication: CommunicationOptions(
                    namespace: namespace,
                    shouldEnableCrossNamespacing: false,
                    mqttClientOptions: MQTTClientOptions(
                        host: host,
                        port: UInt16(anonymousPort),
                        shouldTryMDNSDiscovery: false,
                        autoReconnect: false
                    ),
                    shouldAutoStart: false
                )
            )
        )
        try await provider.startAndWaitUntilReady()
        defer { provider.shutdown() }
        let lifecycle = try #require(
            provider.controller(named: "ObjectLifecycleController") as ObjectLifecycleController?
        )

        let workspaceID = UUID()
        let object = GnosticWorkspaceObject(
            workspace: makeWorkspace(id: workspaceID, uri: "workspace://deadvertise")
        )

        let advertiseStream = await session.catalogUpdates()
        async let advertised = firstChange(in: advertiseStream, timeout: .seconds(5)) { change in
            guard case let .advertised(entry) = change else { return false }
            return entry.objectID == workspaceID
        }
        lifecycle.advertiseDiscoverableObject(object: object)
        #expect(await advertised != nil)

        try await session.discover()
        #expect(await session.networkObjects().contains { $0.objectID == workspaceID })

        let deadvertiseStream = await session.catalogUpdates()
        async let deadvertised = firstChange(in: deadvertiseStream, timeout: .seconds(5)) { change in
            guard case let .deadvertised(objectID, _) = change else { return false }
            return objectID == workspaceID
        }
        lifecycle.deadvertiseDiscoverableObject(object: object)
        #expect(await deadvertised != nil)
        #expect(!(await session.networkObjects().contains { $0.objectID == workspaceID }))

        await session.stop()
    }

    @Test("facade exposes bounded raw advertise events with object metadata")
    func observesRawAdvertiseEvent() async throws {
        let namespace = namespaced("raw-advertise")
        let provider = try makeProvider(namespace: namespace)
        try await provider.startAndWaitUntilReady()
        defer { provider.stop() }

        let workspaceID = UUID()
        try await withSession(broker: .init(host: host, port: anonymousPort, namespace: namespace, transport: .mqtt)) { session in
            let rawEvents = await session.rawEvents()
            async let observed = firstRawEvent(in: rawEvents, timeout: .seconds(5)) { event in
                event.kind == .advertise && event.targetObjectId == workspaceID
            }

            provider.publishAdvertise(
                GnosticWorkspaceObject(workspace: makeWorkspace(id: workspaceID, uri: "workspace://raw-advertise"))
            )

            let event = try #require(await observed)
            #expect(event.objectType == GnosticObjectType.workspace)
            #expect(event.sourceId == provider.identity.objectId.string)
            #expect(event.channelId == nil)
            #expect(event.payload.utf8.count <= GnosticRawWireEvent.maximumPayloadBytes)
        }
    }

    @Test("facade exposes raw discover responses")
    func observesRawDiscoverResponse() async throws {
        let namespace = namespaced("raw-discover")
        let provider = try makeProvider(namespace: namespace)
        try await provider.startAndWaitUntilReady()
        defer { provider.stop() }

        let workspaceID = UUID()
        provider.publishAdvertise(
            GnosticWorkspaceObject(workspace: makeWorkspace(id: workspaceID, uri: "workspace://raw-discover"))
        )

        try await withSession(broker: .init(host: host, port: anonymousPort, namespace: namespace, transport: .mqtt)) { session in
            let rawEvents = await session.rawEvents()
            async let observed = firstRawEvent(in: rawEvents, timeout: .seconds(5)) { event in
                event.kind == .resolve && event.targetObjectId == workspaceID
            }

            try await session.discover()

            let event = try #require(await observed)
            #expect(event.objectType == GnosticObjectType.workspace)
            #expect(event.correlationId != nil)
        }
    }

    @Test("facade observes raw traffic on an arbitrary channel")
    func observesRawChannelEvent() async throws {
        let namespace = namespaced("raw-channel")
        let provider = try makeProvider(namespace: namespace)
        try await provider.startAndWaitUntilReady()
        defer { provider.stop() }

        try await withSession(broker: .init(host: host, port: anonymousPort, namespace: namespace, transport: .mqtt)) { session in
            let channelID = "me.atkn.gnostic.test.channel.\(UUID().uuidString.lowercased())"
            let rawEvents = await session.rawEvents()
            async let observed = firstRawEvent(in: rawEvents, timeout: .seconds(5)) { event in
                event.kind == .channel && event.channelId == channelID
            }

            let object = GnosticWorkspaceObject(workspace: makeWorkspace(id: UUID(), uri: "workspace://raw-channel"))
            provider.publishChannel(try .with(object: object, channelId: channelID))

            let event = try #require(await observed)
            #expect(event.objectType == GnosticObjectType.workspace)
            #expect(event.sourceId == provider.identity.objectId.string)
        }
    }

    @Test("facade emits one raw event per channel delivery")
    func rawChannelEventIsNotDuplicated() async throws {
        let namespace = namespaced("raw-channel-dedup")
        let provider = try makeProvider(namespace: namespace)
        try await provider.startAndWaitUntilReady()
        defer { provider.stop() }

        try await withSession(broker: .init(host: host, port: anonymousPort, namespace: namespace, transport: .mqtt)) { session in
            let channelID = "me.atkn.gnostic.test.channel.\(UUID().uuidString.lowercased())"
            let rawEvents = await session.rawEvents()
            async let collected = collectRawEvents(in: rawEvents, timeout: .milliseconds(800)) { event in
                event.channelId == channelID
            }

            let object = GnosticWorkspaceObject(workspace: makeWorkspace(id: UUID(), uri: "workspace://raw-channel-dedup"))
            provider.publishChannel(try .with(object: object, channelId: channelID))

            #expect(await collected.count == 1)
        }
    }

    @Test("raw event envelope bounds diagnostic payloads")
    func rawEventEnvelopeBoundsPayload() {
        let event = GnosticRawWireEvent(
            kind: .call,
            sourceId: "source",
            correlationId: "correlation",
            payload: String(repeating: "x", count: GnosticRawWireEvent.maximumPayloadBytes + 100)
        )

        #expect(event.payload.utf8.count == GnosticRawWireEvent.maximumPayloadBytes)
    }

    // MARK: - Helpers

    private func namespaced(_ label: String) -> String {
        "gnostic-facade-\(label)-\(UUID().uuidString.prefix(8))"
    }

    private func makeWorkspace(id: UUID, uri: String) -> GnosticWorkspaceReference {
        GnosticWorkspaceReference(
            id: id,
            uri: uri,
            tools: [GnosticWorkspaceToolDefinition(id: "echo", name: "Echo", description: "Echoes input.")],
            createdAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
    }

    private func makeProvider(
        namespace: String,
        port: Int = 1883,
        username: String? = nil,
        password: String? = nil
    ) throws -> CommunicationManager {
        try CommunicationManager(
            identity: Identity(name: "gnostic-facade-provider"),
            communicationOptions: CommunicationOptions(
                namespace: namespace,
                shouldEnableCrossNamespacing: false,
                mqttClientOptions: MQTTClientOptions(
                    host: host,
                    port: UInt16(port),
                    shouldTryMDNSDiscovery: false,
                    username: username,
                    password: password,
                    autoReconnect: false
                ),
                shouldAutoStart: false
            ),
            commonOptions: nil
        )
    }

    /// Returns the first catalog change matching `predicate`, or `nil` once
    /// `timeout` elapses, so a missing lifecycle event fails the test instead
    /// of hanging it.
    nonisolated private func firstChange(
        in stream: AsyncStream<NetworkCatalogChange>,
        timeout: Duration,
        where predicate: @escaping @Sendable (NetworkCatalogChange) -> Bool
    ) async -> NetworkCatalogChange? {
        await withTaskGroup(of: NetworkCatalogChange?.self) { group in
            group.addTask {
                for await change in stream where predicate(change) {
                    return change
                }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            let result = await group.next() ?? nil
            group.cancelAll()
            return result
        }
    }

    nonisolated private func collectRawEvents(
        in stream: AsyncStream<GnosticRawWireEvent>,
        timeout: Duration,
        where predicate: @escaping @Sendable (GnosticRawWireEvent) -> Bool
    ) async -> [GnosticRawWireEvent] {
        await withTaskGroup(of: [GnosticRawWireEvent].self) { group in
            group.addTask {
                var matches: [GnosticRawWireEvent] = []
                for await event in stream where predicate(event) {
                    matches.append(event)
                }
                return matches
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return []
            }
            // Whichever finishes first wins the race. The collector only ends
            // when the stream ends or it is cancelled, so cancel it and then
            // read its partial matches.
            var result = await group.next() ?? []
            group.cancelAll()
            if let partial = await group.next(), !partial.isEmpty { result = partial }
            return result
        }
    }

    nonisolated private func firstRawEvent(
        in stream: AsyncStream<GnosticRawWireEvent>,
        timeout: Duration,
        where predicate: @escaping @Sendable (GnosticRawWireEvent) -> Bool
    ) async -> GnosticRawWireEvent? {
        await withTaskGroup(of: GnosticRawWireEvent?.self) { group in
            group.addTask {
                for await event in stream where predicate(event) {
                    return event
                }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            let result = await group.next() ?? nil
            group.cancelAll()
            return result
        }
    }

    /// A session behind the proxy, and a fake Node that connects to the server
    /// directly, so that only the session loses its connection.
    private func withProxiedNode(
        _ label: String,
        over carrier: (transport: GnosticTransport, port: Int)? = nil,
        _ body: (GnosticConsumerSession, TimelineClientFacadeBridge.Fixture, ConnectionProxy) async throws -> Void
    ) async throws {
        let (transport, port) = carrier ?? Self.connectionTransport
        let namespace = namespaced(label)
        let fixture = try await TimelineClientFacadeBridge.makeFixture(
            namespace: namespace, host: host, port: port, options: .init(transport: transport)
        )
        defer { fixture.teardown() }
        let proxy = try await ConnectionProxy.launch(upstream: port)
        defer { proxy.terminate() }
        try await withSession(broker: .init(host: host, port: proxy.port, namespace: namespace, transport: transport)) { session in
            try await body(session, fixture, proxy)
        }
    }

    /// Cuts the connection and returns the states that a reader sees until the
    /// session is back, or until 15 seconds passed.
    private func loseConnection(
        of session: GnosticConsumerSession, through proxy: ConnectionProxy, for outage: Duration = .seconds(3)
    ) async -> [GnosticConnectionState] {
        let states = session.connectionStates()
        let reader = Task {
            var seen: [GnosticConnectionState] = []
            for await state in states {
                seen.append(state)
                if state == .online, seen.contains(.reconnecting) { break }
            }
            return seen
        }
        // The reader takes the current state before the next one replaces it.
        await Task.yield()
        proxy.dropConnections(for: outage)
        let watchdog = Task {
            try await Task.sleep(for: .seconds(15))
            reader.cancel()
        }
        defer { watchdog.cancel() }
        return await reader.value
    }

    /// The result of a task, which is cancelled after 10 seconds, so that a
    /// missing end fails the test instead of holding it.
    private func bounded<Value: Sendable>(_ task: Task<Value, any Error>) async -> Result<Value, any Error> {
        let watchdog = Task {
            try await Task.sleep(for: .seconds(10))
            task.cancel()
        }
        defer { watchdog.cancel() }
        return await task.result
    }

    private func withSession(
        broker: GnosticBrokerSettings,
        connectTimeout: Duration = .seconds(3),
        discoverTimeout: Duration = .seconds(2),
        _ body: (GnosticConsumerSession) async throws -> Void
    ) async throws {
        let session = try GnosticConsumerSession(
            broker: broker,
            connectTimeout: connectTimeout,
            discoverTimeout: discoverTimeout
        )
        do {
            try await session.start()
            try await body(session)
        } catch {
            await session.stop()
            throw error
        }
        await session.stop()
    }
}
