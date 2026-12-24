// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if Zenoh && (os(Linux) || os(macOS))
import Foundation
import GnosticClient
import GnosticWorkspaceTestSupport
import Testing
#if os(Linux)
import Glibc
#else
import Darwin
#endif

@_spi(RuntimeHost) @testable import GnosticCore

@Suite(
    "Gnostic compatibility over a Zenoh router", .serialized, .timeLimit(.minutes(2)),
    .enabled(if: ProcessInfo.processInfo.environment["GNOSTIC_TEST_ZENOH_PORT"] != nil, "make zenoh-smoke starts the router")
)
@MainActor
struct ZenohCompatibilityTests {
    @Test func discoveryAndCallsUseTheNativeProfile() async throws {
        let endpoint = "tcp/127.0.0.1:\(try routerPort())"
        let namespace = "gnostic-test-\(UUID().uuidString.lowercased())"
        let owner = try CommunicationManager(identity: .init(name: "owner"), namespace: namespace, zenohEndpoint: endpoint)
        let client = try CommunicationManager(identity: .init(name: "client"), namespace: namespace, zenohEndpoint: endpoint)
        defer { client.stop(); owner.stop() }
        try await owner.startAndWaitUntilReady()
        let object = CoatyObject(coreType: .coatyObject, objectType: "gnostic.test", objectId: .init(), name: "東京")
        await owner.readvertiseDiscoverableObjectAndWait(object)
        let registration = try await owner.registerCallHandler(operation: DiagnosticsProvider.nodeOperation) { event in
            let data = try #require(event.parameters?.data(using: .utf8))
            let payload = try JSONDecoder().decode([String: String].self, from: data)
            #expect(payload == ["message": "東京"])
            return .success(result: #"{"answer":"世界"}"#)
        }
        defer { registration.cancel() }

        try await client.startAndWaitUntilReady()
        let responses = await client.publishDiscover(.with(objectTypes: [object.objectType]))
        let objectID = object.objectId.string
        let discovered = await first(in: responses) { $0.object?.objectId == objectID }
        #expect(discovered?.object?.name == "東京")

        let advertisements = try await client.observeAdvertiseStream(withObjectType: object.objectType)
        let replacement = CoatyObject(
            coreType: object.coreType, objectType: object.objectType, objectId: object.objectId, name: "大阪"
        )
        await owner.readvertiseDiscoverableObjectAndWait(replacement)
        let reannounced = await first(in: advertisements) { $0.object.name == "大阪" }
        #expect(reannounced?.object.objectId == objectID)

        let response = try await client.call(
            operation: DiagnosticsProvider.nodeOperation,
            parameters: #"{"message":"東京"}"#,
            timeout: .seconds(5)
        )
        let resultJSON = try JSONDecoder().decode([String: String].self, from: Data(response.result.utf8))
        #expect(resultJSON == ["answer": "世界"])

        let channel = AscendantTurnProvider.updateChannel
        let events = try await client.observeChannelStream(channelId: channel)
        owner.publishChannel(try .with(object: object, channelId: channel, privateData: ["message": "世界"]))
        let event = await first(in: events) { $0.object?.objectId == objectID }
        let update = try #require(event)
        #expect(update.object?.objectId == objectID)
        let privateData = try #require(update.privateData)
        #expect(try JSONDecoder().decode([String: String].self, from: Data(privateData.utf8)) == ["message": "世界"])
    }

    /// Zenoh limits how many objects one participant advertises. A Node with
    /// more Timelines than that still offers its Runtime instance and its
    /// Workspaces, because no Turn runs without them.
    @Test func aNodeWithTooManyTimelinesStillRunsTurns() async throws {
        let port = try routerPort()
        let namespace = "gnostic-capacity-\(UUID().uuidString.lowercased())"
        let workspaceID = UUID.makeVersion4()
        let instanceID = UUID.makeVersion4()
        let localWorkspace = WorkspaceInvocationTestWorkspace(id: workspaceID, tools: [])
        let timelineIDs = (0..<70).map { _ in UUID.makeVersion4() }
        let manifest = NodeManifest(
            broker: .init(host: "127.0.0.1", port: port, namespace: namespace, transport: .zenoh),
            node: .init(id: .makeVersion4()),
            ascendants: [.init(id: instanceID, name: "Echo", defaultTimelineID: timelineIDs[0], kind: "example-echo")],
            timelines: timelineIDs.map { .init(id: $0, title: "Timeline", operatingAscendantID: instanceID) },
            workspaces: [.init(id: workspaceID, name: "Extra Workspace", uri: localWorkspace.reference.uri)]
        )
        var adapters = NodeRuntimeAdapters.default
        adapters.workspaces.registerProduct(kind: "echo") { _ in localWorkspace }
        adapters.ascendants.registerBackend(kind: "example-echo") { ascendant, _, _, timelines in
            EchoAscendantBackend(ascendant: ascendant, timelines: timelines)
        }
        let owner = try await NodeRuntime(plan: manifest.compileLaunchPlan(), adapters: adapters)
        let client = try GnosticConsumerSession(
            broker: .init(host: "127.0.0.1", port: port, namespace: namespace, transport: .zenoh)
        )
        do {
            try await owner.start()
            try await client.start()
            var entries: [NetworkCatalogEntry] = []
            let deadline = ContinuousClock.now + .seconds(15)
            repeat {
                try await client.discover(timeout: .seconds(1))
                entries = await client.networkObjects()
            } while ContinuousClock.now < deadline && !(
                entries.contains { $0.objectID == instanceID } && entries.contains { $0.objectID == workspaceID }
                    && entries.contains { $0.timeline != nil }
            )
            #expect(entries.contains { $0.objectID == instanceID }, "The Runtime instance is not advertised.")
            #expect(entries.contains { $0.objectID == workspaceID }, "The Workspace is not advertised.")
            let timeline = try #require(entries.first { $0.timeline != nil })

            let result = try await client.turnClient().run(
                message: "still here", timelineID: timeline.objectID, clientTurnID: "over-capacity"
            )
            #expect(result.text == "echo: still here")

            let refusal = await #expect(throws: GnosticTimelineClientError.self) {
                _ = try await client.timelineClient().create(
                    title: "One too many", runtimeInstanceID: instanceID, providerID: timeline.providerID
                )
            }
            #expect(refusal?.reasonCode == "timelineLimitReached")
        } catch {
            await client.stop()
            await owner.shutdown()
            throw error
        }
        await client.stop()
        await owner.shutdown()
    }

    @Test func aTimelineWaitsForAFreeSlot() async throws {
        let endpoint = "tcp/127.0.0.1:\(try routerPort())"
        let namespace = "gnostic-waiting-\(UUID().uuidString.lowercased())"
        let owner = try CommunicationManager(identity: .init(name: "owner"), namespace: namespace, zenohEndpoint: endpoint)
        let client = try CommunicationManager(identity: .init(name: "client"), namespace: namespace, zenohEndpoint: endpoint)
        try await owner.startAndWaitUntilReady()
        try await client.startAndWaitUntilReady()
        let advertised = try await client.observeAdvertiseStream(withObjectType: GnosticObjectType.timeline)
        let limit = CommunicationManager.zenohProjectionCapacity
        let timelines = (0...limit).map {
            GnosticTimelineObject(id: .makeVersion4(), title: "\($0)", createdAt: .now, updatedAt: .now)
        }
        var seen: Set<String> = []
        let reading = Task { @MainActor in for await event in advertised { seen.insert(event.object.name) } }
        for timeline in timelines { await owner.readvertiseDiscoverableObjectAndWait(timeline) }
        #expect(!seen.contains("\(limit)"))
        await #expect(throws: NodeRuntimeError.self) { try await owner.withProjectionSlot {} }

        func waitUntilSeen(_ title: String) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while !seen.contains(title), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            #expect(seen.contains(title))
        }
        // It appears with its newest title.
        let waiting = GnosticTimelineObject(
            id: try #require(UUID(uuidString: timelines[limit].objectId.string)), title: "renamed", createdAt: .now, updatedAt: .now
        )
        await owner.readvertiseDiscoverableObjectAndWait(waiting)
        await owner.publishDeadvertiseAndWait(timelines[0])
        try await waitUntilSeen("renamed")
        #expect(!seen.contains("\(limit)"))

        // Another kind of object takes the slot of a Timeline, which comes back later.
        let last = try #require(([waiting] + timelines[1..<limit]).max { $0.objectId.string < $1.objectId.string })
        let other = CoatyObject(coreType: .coatyObject, objectType: "gnostic.test", objectId: .init(), name: "other")
        let others = try await client.observeAdvertiseStream(withObjectType: other.objectType)
        await owner.readvertiseDiscoverableObjectAndWait(other)
        for await _ in others { break }
        seen.remove(last.title)
        await owner.publishDeadvertiseAndWait(other)
        try await waitUntilSeen(last.title)
        reading.cancel()
        await client.stopAndWait()
        await owner.stopAndWait()
    }

    @Test func aTimelineGetsTheSlotOfAnObjectThatWasNeverSent() async throws {
        let endpoint = "tcp/127.0.0.1:\(try routerPort())"
        let namespace = "gnostic-unsent-\(UUID().uuidString.lowercased())"
        let owner = try CommunicationManager(identity: .init(name: "owner"), namespace: namespace, zenohEndpoint: endpoint)
        let client = try CommunicationManager(identity: .init(name: "client"), namespace: namespace, zenohEndpoint: endpoint)
        try await owner.startAndWaitUntilReady()
        try await client.startAndWaitUntilReady()
        let advertised = try await client.observeAdvertiseStream(withObjectType: GnosticObjectType.timeline)
        let fillers = (1..<CommunicationManager.zenohProjectionCapacity).map {
            GnosticTimelineObject(id: .makeVersion4(), title: "\($0)", createdAt: .now, updatedAt: .now)
        }
        for filler in fillers {
            await owner.readvertiseDiscoverableObjectAndWait(filler)
            try await Task.sleep(for: .milliseconds(30))
        }
        // The last slot goes to an object that is withdrawn before it is sent.
        let unsent = GnosticTimelineObject(id: .makeVersion4(), title: "unsent", createdAt: .now, updatedAt: .now)
        let waiting = GnosticTimelineObject(id: .makeVersion4(), title: "waiting", createdAt: .now, updatedAt: .now)
        owner.publishAdvertise(unsent)
        owner.publishAdvertise(waiting)
        owner.publishDeadvertise(unsent)
        #expect(await first(in: advertised) { $0.object.name == "waiting" } != nil)
        await client.stopAndWait()
        await owner.stopAndWait()
    }

    @Test func aFailedCreateGivesItsSlotBack() async throws {
        let endpoint = "tcp/127.0.0.1:\(try routerPort())"
        let namespace = "gnostic-reserved-\(UUID().uuidString.lowercased())"
        let owner = try CommunicationManager(identity: .init(name: "owner"), namespace: namespace, zenohEndpoint: endpoint)
        let client = try CommunicationManager(identity: .init(name: "client"), namespace: namespace, zenohEndpoint: endpoint)
        try await owner.startAndWaitUntilReady()
        try await client.startAndWaitUntilReady()
        let advertised = try await client.observeAdvertiseStream(withObjectType: GnosticObjectType.timeline)
        var seen: [String: Int] = [:]
        let reading = Task { @MainActor in for await event in advertised { seen[event.object.name, default: 0] += 1 } }
        let timelines = (1..<CommunicationManager.zenohProjectionCapacity).map {
            GnosticTimelineObject(id: .makeVersion4(), title: "\($0)", createdAt: .now, updatedAt: .now)
        }
        for timeline in timelines {
            await owner.readvertiseDiscoverableObjectAndWait(timeline)
            try await Task.sleep(for: .milliseconds(30))
        }
        // The last slot is kept for the create, so another object takes the
        // slot of a Timeline. The Timeline gets the slot of the failed create.
        let displaced = try #require(timelines.max { $0.objectId.string < $1.objectId.string }).title
        let other = CoatyObject(coreType: .coatyObject, objectType: "gnostic.test", objectId: .init(), name: "other")
        await #expect(throws: CancellationError.self) {
            try await owner.withProjectionSlot {
                await owner.readvertiseDiscoverableObjectAndWait(other)
                try await Task.sleep(for: .milliseconds(300))
                #expect(seen[displaced] == 1)
                throw CancellationError()
            }
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while seen[displaced] != 2, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(seen[displaced] == 2)

        // Another Timeline does not take the slot that a create keeps.
        await owner.publishDeadvertiseAndWait(other)
        let rival = GnosticTimelineObject(id: .makeVersion4(), title: "rival", createdAt: .now, updatedAt: .now)
        let created = GnosticTimelineObject(id: .makeVersion4(), title: "created", createdAt: .now, updatedAt: .now)
        let late = GnosticTimelineObject(id: .makeVersion4(), title: "late", createdAt: .now, updatedAt: .now)
        let (createEnded, endCreate) = AsyncStream<Void>.makeStream()
        var straggler: Task<Void, Never>?
        try await owner.withProjectionSlot {
            await Task.detached { await owner.readvertiseDiscoverableObjectAndWait(rival) }.value
            await owner.readvertiseDiscoverableObjectAndWait(created)
            // This task outlives the create, so the slot is no longer its own.
            straggler = Task {
                for await _ in createEnded {}
                let started = ContinuousClock.now
                await owner.readvertiseDiscoverableObjectAndWait(late)
                // It waits for a free slot and does not try again and again.
                #expect(ContinuousClock.now - started < .milliseconds(500))
            }
        }
        endCreate.finish()
        await straggler?.value
        let arrival = ContinuousClock.now + .seconds(5)
        while seen["created"] == nil, ContinuousClock.now < arrival { try await Task.sleep(for: .milliseconds(20)) }
        #expect(seen["created"] == 1)
        #expect(seen["rival"] == nil)
        try await Task.sleep(for: .milliseconds(300))
        #expect(seen["late"] == nil)
        reading.cancel()
        await client.stopAndWait()
        await owner.stopAndWait()
    }

    @Test func twoNodesRouteTurnsAndReplayAfterOwnerRestart() async throws {
        let port = try routerPort()
        let namespace = "gnostic-nodes-\(UUID().uuidString.lowercased())"
        let broker = NodeManifest.Broker(host: "127.0.0.1", port: port, namespace: namespace, transport: .zenoh)
        let stateHome = FileManager.default.temporaryDirectory.appendingPathComponent(namespace, isDirectory: true)
        try FileManager.default.createDirectory(at: stateHome, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: stateHome) }

        func manifest(title: String, timelineID: UUID) -> NodeManifest {
            let instanceID = UUID.makeVersion4()
            return NodeManifest(
                broker: broker,
                node: .init(id: .makeVersion4()),
                ascendants: [
                    .init(id: instanceID, name: title, defaultTimelineID: timelineID, kind: "example-echo")
                ],
                timelines: [.init(id: timelineID, title: title, operatingAscendantID: instanceID)]
            )
        }
        var adapters = NodeRuntimeAdapters.default
        adapters.ascendants.registerBackend(kind: "example-echo") { ascendant, _, _, timelines in
            EchoAscendantBackend(ascendant: ascendant, timelines: timelines)
        }
        var nodes: [NodeRuntime] = []
        func start(_ manifest: NodeManifest) async throws -> NodeRuntime {
            let node = try await NodeRuntime(
                plan: manifest.compileLaunchPlan(), adapters: adapters,
                turnLogURL: stateHome.appendingPathComponent("\(manifest.node.id)-turn-events.jsonl"),
                timelineJournalDirectory: stateHome
            )
            nodes.append(node)
            try await node.start()
            return node
        }
        let client = try GnosticConsumerSession(
            broker: .init(host: broker.host, port: port, namespace: namespace, transport: .zenoh)
        )
        do {
            let firstID = UUID.makeVersion4()
            let secondID = UUID.makeVersion4()
            let secondManifest = manifest(title: "Second", timelineID: secondID)
            _ = try await start(manifest(title: "First", timelineID: firstID))
            let second = try await start(secondManifest)
            try await client.start()
            let turns = try client.turnClient()
            _ = try await discoverRoute(to: firstID, using: client)
            let firstResult = try await turns.run(message: "東京", timelineID: firstID, clientTurnID: "zenoh-first")
            let originalProvider = try await discoverRoute(to: secondID, using: client)
            let secondResult = try await turns.run(message: "世界", timelineID: secondID, clientTurnID: "zenoh-replay")
            #expect(firstResult.text == "echo: 東京")
            #expect(secondResult.text == "echo: 世界")

            await second.shutdown()
            _ = nodes.popLast()
            _ = try await start(secondManifest)
            _ = try await discoverRoute(to: secondID, replacing: originalProvider, using: client)
            let replay = try await turns.run(message: "世界", timelineID: secondID, clientTurnID: "zenoh-replay")
            #expect(replay.replayed)
            #expect(replay.text == secondResult.text)
        } catch {
            await client.stop()
            for node in nodes.reversed() { await node.shutdown() }
            throw error
        }
        await client.stop()
        for node in nodes.reversed() { await node.shutdown() }
    }

    /// Discover collects a bounded window of responses. A single sweep can
    /// leave the Timeline and Runtime projections out of sync in the catalog.
    private func discoverRoute(
        to timelineID: UUID, replacing previousProvider: String? = nil, using client: GnosticConsumerSession
    ) async throws -> String {
        let deadline = ContinuousClock.now + .seconds(12)
        while true {
            let entries = await client.networkObjects()
            let owners = entries.filter { $0.objectID == timelineID && $0.timeline != nil }
            if owners.count == 1, let owner = owners.first,
               owner.providerID != previousProvider, let runtimeID = owner.timeline?.runtimeInstanceID,
               entries.contains(where: { $0.objectID == runtimeID && $0.providerID == owner.providerID && $0.runtimeInstance != nil }) {
                return owner.providerID
            }

            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else {
                let routes = entries.map { "\($0.objectType) \($0.objectID) from \($0.providerID)" }
                throw RouteDiscoveryTimeout(timelineID: timelineID, previousProvider: previousProvider, catalog: routes)
            }
            try await client.discover(timeout: min(.seconds(2), remaining))
        }
    }

    private struct RouteDiscoveryTimeout: Error {
        let timelineID: UUID
        let previousProvider: String?
        let catalog: [String]
    }

    /// The transport recovers from a short outage by itself. After 10 seconds
    /// each participant starts a new runtime.
    @Test(arguments: [Duration.zero, .seconds(12)])
    func clientsResumeCallsAfterRouterRestart(outage: Duration) async throws {
        let environment = ProcessInfo.processInfo.environment
        let executable = try #require(environment["GNOSTIC_TEST_ZENOHD"])
        let portString = try #require(environment["GNOSTIC_TEST_ZENOH_RESTART_PORT"])
        let port = try #require(UInt16(portString))
        let endpoint = "tcp/127.0.0.1:\(port)"
        let namespace = "gnostic-restart-\(UUID().uuidString.lowercased())"
        func startRouter() async throws -> Process {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = ["-l", endpoint]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            do {
                let deadline = ContinuousClock.now + .seconds(5)
                while process.isRunning, ContinuousClock.now < deadline {
                    if routerAcceptsConnections(port: port) { return process }
                    try await Task.sleep(for: .milliseconds(50))
                }
                throw RouterStartupFailure()
            } catch {
                stopRouter(process)
                throw error
            }
        }
        func stopRouter(_ process: Process) {
            if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
            process.waitUntilExit()
        }

        var router = try await startRouter()
        defer { stopRouter(router) }
        let owner = try CommunicationManager(identity: .init(name: "owner"), namespace: namespace, zenohEndpoint: endpoint)
        let client = try CommunicationManager(identity: .init(name: "client"), namespace: namespace, zenohEndpoint: endpoint)
        let catalogClient = try GnosticConsumerSession(
            broker: .init(host: "127.0.0.1", port: Int(port), namespace: namespace, transport: .zenoh)
        )
        let timeline = CoatyObject(
            coreType: .coatyObject, objectType: GnosticObjectType.timeline, objectId: .init(), name: "Recovering Timeline"
        )
        let timelineID = try #require(UUID(uuidString: timeline.objectId.string))
        do {
            try await owner.startAndWaitUntilReady()
            try await client.startAndWaitUntilReady()
            try await catalogClient.start()
            let catalogChanges = await catalogClient.catalogUpdates()
            let isTimeline: @Sendable (NetworkCatalogChange) -> Bool = {
                if case let .advertised(entry) = $0 { return entry.objectID == timelineID }
                return false
            }
            await owner.readvertiseDiscoverableObjectAndWait(timeline)
            try #require(await first(in: catalogChanges, matching: isTimeline) != nil)
            let operation = DiagnosticsProvider.nodeOperation
            let registration = try await owner.registerCallHandler(operation: operation) { _ in
                .success(result: #"{"answer":"ready"}"#)
            }
            defer { registration.cancel() }
            _ = try await client.call(operation: operation, timeout: .seconds(5))
            // All slots are in use, and one Timeline waits for the next free one.
            let fillers = (1..<CommunicationManager.zenohProjectionCapacity).map {
                GnosticTimelineObject(id: .makeVersion4(), title: "\($0)", createdAt: .now, updatedAt: .now)
            }
            for filler in fillers { await owner.readvertiseDiscoverableObjectAndWait(filler) }
            let waitingID = UUID.makeVersion4()
            await owner.readvertiseDiscoverableObjectAndWait(
                GnosticTimelineObject(id: waitingID, title: "waiting", createdAt: .now, updatedAt: .now)
            )
            let clientStates = await client.observeCommunicationStateStream()
            let ownerStates = await owner.observeCommunicationStateStream()

            stopRouter(router)
            try #require(await first(in: clientStates) { $0 == .offline } == .offline)
            try #require(await first(in: ownerStates) { $0 == .offline } == .offline)
            try #require(await first(in: catalogChanges) {
                if case .providerEvicted = $0 { return true }
                return false
            } != nil)
            #expect(await catalogClient.networkObjects(includeIncompatible: true).isEmpty)
            // The Timeline gets a slot that becomes free without a connection.
            owner.publishDeadvertise(fillers[0])
            try await Task.sleep(for: outage)
            router = try await startRouter()
            try #require(await first(in: clientStates, timeout: .seconds(25)) { $0 == .online } == .online)
            try #require(await first(in: ownerStates, timeout: .seconds(25)) { $0 == .online } == .online)
            let response = try await client.call(operation: operation, timeout: .seconds(5))
            #expect(response.result == #"{"answer":"ready"}"#)
            try #require(await first(in: catalogChanges, timeout: .seconds(18), matching: isTimeline) != nil)
            #expect(await catalogClient.networkObjects(includeIncompatible: true).contains { $0.objectID == timelineID })
            let deadline = ContinuousClock.now + .seconds(10)
            while await !catalogClient.networkObjects(includeIncompatible: true).contains(where: { $0.objectID == waitingID }),
                  ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
            #expect(await catalogClient.networkObjects(includeIncompatible: true).contains { $0.objectID == waitingID })
        } catch {
            await catalogClient.stop()
            await client.stopAndWait()
            await owner.stopAndWait()
            throw error
        }
        await catalogClient.stop()
        await client.stopAndWait()
        await owner.stopAndWait()
    }

    @Test func catalogClearsExpiredPresenceForEarlyAndLateClients() async throws {
        let executable = try #require(ProcessInfo.processInfo.environment["GNOSTIC_SERVE_BINARY"])
        let port = try routerPort()
        let namespace = "gnostic-expiry-\(UUID().uuidString.lowercased())"
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(namespace, isDirectory: true)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporary) }

        let timelineID = UUID.makeVersion4()
        var manifest = NodeManifest.empty(
            broker: .init(host: "127.0.0.1", port: port, namespace: namespace, transport: .zenoh)
        )
        manifest.timelines = [.init(id: timelineID, title: "Lease test Timeline")]
        let config = temporary.appendingPathComponent("config.json")
        try JSONEncoder().encode(manifest).write(to: config)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["serve", "--config", config.path]
        var environment = ProcessInfo.processInfo.environment
        environment["GNOSTIC_STATE_HOME"] = temporary.appendingPathComponent("state").path
        process.environment = environment
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.standardError
        func killOwner() {
            if process.isRunning {
                _ = kill(process.processIdentifier, SIGKILL)
                process.waitUntilExit()
            }
        }
        defer { killOwner() }

        let session = try GnosticConsumerSession(
            broker: .init(host: "127.0.0.1", port: port, namespace: namespace, transport: .zenoh)
        )
        let lateSession = try GnosticConsumerSession(
            broker: .init(host: "127.0.0.1", port: port, namespace: namespace, transport: .zenoh)
        )
        do {
            try await session.start()
            let changes = await session.catalogUpdates()
            try process.run()
            let discoveryDeadline = ContinuousClock.now + .seconds(8)
            while await session.networkObjects().allSatisfy({ $0.objectID != timelineID }) {
                guard process.isRunning, ContinuousClock.now < discoveryDeadline else { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            let entry = try #require(await session.networkObjects().first { $0.objectID == timelineID })
            try await lateSession.start()
            let lateChanges = await lateSession.catalogUpdates()
            try await lateSession.discover(timeout: .seconds(1))
            let providerID = entry.providerID
            try #require(await lateSession.networkObjects().contains {
                $0.objectID == timelineID && $0.providerID == providerID
            })
            killOwner()

            // The early client sees the provider's identity lease. The late
            // client can discover the Timeline before seeing that identity.
            // Its Timeline lease can expire independently.
            async let earlyRemoval = first(in: changes, timeout: .seconds(55)) { change in
                if case let .providerEvicted(provider) = change { return provider == providerID }
                return false
            }
            async let lateRemoval = first(in: lateChanges, timeout: .seconds(65)) { change in
                switch change {
                case let .providerEvicted(provider):
                    return provider == providerID
                case let .deadvertised(id, provider):
                    return id == timelineID && provider == providerID
                case .advertised:
                    return false
                }
            }
            let removals = await (earlyRemoval, lateRemoval)
            #expect(removals.0 != nil)
            #expect(removals.1 != nil)
            #expect(await session.networkObjects().allSatisfy { $0.providerID != providerID })
            #expect(await lateSession.networkObjects().allSatisfy { $0.providerID != providerID })
        } catch {
            await lateSession.stop()
            await session.stop()
            throw error
        }
        await lateSession.stop()
        await session.stop()
    }

    private func first<Value: Sendable>(
        in stream: AsyncStream<Value>, timeout: Duration = .seconds(5),
        matching: @escaping @Sendable (Value) -> Bool
    ) async -> Value? {
        await withTaskGroup(of: Value?.self) { group in
            group.addTask {
                for await value in stream where matching(value) { return value }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            defer { group.cancelAll() }
            return await group.next() ?? nil
        }
    }

    private struct RouterStartupFailure: Error {}

    private func routerAcceptsConnections(port: UInt16) -> Bool {
        #if os(Linux)
        let stream = Int32(SOCK_STREAM.rawValue)
        #else
        let stream = SOCK_STREAM
        #endif
        let descriptor = socket(AF_INET, stream, 0)
        guard descriptor >= 0 else { return false }
        defer { _ = close(descriptor) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr = in_addr(s_addr: UInt32(0x7f000001).bigEndian)
        #if !os(Linux)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
    }

    private func routerPort() throws -> Int {
        let value = try #require(ProcessInfo.processInfo.environment["GNOSTIC_TEST_ZENOH_PORT"])
        return try #require(Int(value))
    }

}
#endif
