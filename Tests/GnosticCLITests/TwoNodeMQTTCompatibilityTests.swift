// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import Foundation
import GnosticClient
import GnosticProtocol
import Testing

@testable import GnosticCLI
@testable import GnosticCore

/// Nodes and clients of different versions (issue #1042).
extension TwoNodeMQTTIntegrationTests {
    private static let unknownOperation = "me.atkn.gnostic.test.unknown"
    private static let parameters = #"{"protocolMajor":3}"#
    /// How long a test waits before it accepts that no answer comes.
    private static let silence = Duration.seconds(2)

    @Test("A Node that is asked by name for an operation that it does not serve refuses it")
    @MainActor
    func unknownOperationIsRefusedAtOnce() async throws {
        try await withNode("unknown-operation") { node, session, peer, providerID in
            // The Node serves no Workspace, so the second name is known and has no handler.
            for operation in [Self.unknownOperation, GnosticWorkspaceProtocol.invocationOperation] {
                try await expectUnsupported(operation, from: peer, to: providerID)
            }
            let entry = try #require(await session.networkObjects().first { $0.runtimeInstance?.id == node.runtimeID })
            #expect(GnosticProtocol.contractRevision == 1)
            #expect(entry.runtimeInstance?.contractRevision == 1)
            #expect(entry.knownProperties["contractRevision"] == .integer(1))
            #expect(entry.dynamicProperties["contractRevision"] == nil)
        }
    }

    @Test("A Node that is not named stays silent about an operation that it does not serve")
    @MainActor
    func unaddressedUnknownOperationStaysSilent() async throws {
        try await withNode("unaddressed-operation") { _, _, peer, providerID in
            // The Node hears the peer.
            try await expectUnsupported(Self.unknownOperation, from: peer, to: providerID)
            await expectSilence(Self.unknownOperation, from: peer, to: nil)
            await expectSilence(Self.unknownOperation, from: peer, to: UUID().uuidString.lowercased())
        }
    }

    @Test("A client session answers no Call, also when it is named")
    @MainActor
    func clientSessionAnswersNothing() async throws {
        let namespace = "silent-client-\(UUID().uuidString.lowercased())"
        let session = try GnosticConsumerSession(broker: .test(namespace: namespace))
        let peer = try TestBroker.makeManager(name: "raw-peer", namespace: namespace)
        let events = await peer.observeRawEventStream()
        do {
            try await peer.startAndWaitUntilReady()
            try await session.start()
            // The session's own discovery carries its identity.
            let sender = Task { () -> String? in
                for await event in events where event.kind == .discover { return event.sourceId }
                return nil
            }
            let limit = Task {
                try await Task.sleep(for: .seconds(10))
                sender.cancel()
            }
            defer { limit.cancel() }
            try await session.discover(timeout: .milliseconds(500))
            let clientID = try #require(await sender.value)
            await expectSilence(Self.unknownOperation, from: peer, to: clientID)
        } catch {
            peer.stop()
            await session.stop()
            throw error
        }
        peer.stop()
        await session.stop()
    }

    @Test("A 0.6.0 client reads the answers of a current Node")
    @MainActor
    func release060ClientReadsACurrentNode() async throws {
        try await withNode("release-060-client") { node, _, peer, providerID in
            /// Sends a recorded 0.6.0 request with the values of this Node put in.
            func ask<Answer: Decodable>(
                _ operation: String, _ file: String, _ changes: [String: Any] = [:], reading: Answer.Type
            ) async throws -> Answer {
                var request = try #require(try JSONSerialization.jsonObject(with: Self.recorded(file)) as? [String: Any])
                if request["timelineID"] != nil { request["timelineID"] = node.timelineID.uuidString }
                // This Runtime has no Session options, so the recorded choice cannot apply.
                request["expectedOptions"] = nil
                request.merge(changes) { _, new in new }
                let response = try await peer.call(
                    operation: operation,
                    parameters: String(decoding: try JSONSerialization.data(withJSONObject: request), as: UTF8.self),
                    context: .provider(providerID), timeout: .seconds(30)
                )
                return try JSONDecoder().decode(Answer.self, from: Data(response.result.utf8))
            }
            let turn = try await ask(TurnProvider.turnOperation, "turn.request.json", reading: Release060.TurnResult.self)
            #expect(turn.clientTurnID == "turn-1")
            // The recorded offset and sequence would skip every row and update here.
            let list = try await ask(
                TimelineManagementProvider.listOperation, "timeline.list.request.json", ["offset": 0],
                reading: Release060.TimelineListResult.self
            )
            #expect(list.timelines.map(\.timelineID) == [node.timelineID])
            let status = try await ask(
                TimelineStatusProvider.statusOperation, "timeline.status.request.json",
                reading: Release060.TimelineStatus.self
            )
            #expect(status.timelineID == node.timelineID)
            let replay = try await ask(
                TurnProvider.replayOperation, "turn.replay.request.json", ["afterSequence": 0],
                reading: Release060.TurnReplay.self
            )
            #expect(replay.terminal && !replay.updates.isEmpty)
            let history = try await ask(
                TimelineHistoryProvider.historyOperation, "timeline.history.request.json",
                reading: Release060.TimelineHistoryPage.self
            )
            #expect(history.entries.contains { $0.clientTurnID == "turn-1" })
        }
    }

    @Test("A current client reads the answers of a 0.6.0 Node, which sends no revision")
    @MainActor
    func currentClientReadsARelease060Node() async throws {
        let namespace = "release-060-node-\(UUID().uuidString.lowercased())"
        let timelineID = UUID(uuidString: "06000000-0000-4000-8000-000000000001")!
        let runtimeID = UUID(uuidString: "06000000-0000-4000-8000-000000000003")!
        let node = try TestBroker.makeManager(name: "release-060", namespace: namespace)
        var registrations: [CallHandlerRegistration] = []
        for (operation, file) in [
            (TimelineManagementProvider.listOperation, "timeline.list.response.json"),
            (TimelineStatusProvider.statusOperation, "timeline.status.response.json"),
            (TimelineHistoryProvider.historyOperation, "timeline.history.response.json"),
            (TurnProvider.turnOperation, "turn.response.json"),
            (TurnProvider.replayOperation, "turn.replay.response.json"),
        ] {
            let answer = String(decoding: try Self.recorded(file), as: UTF8.self)
            registrations.append(try await node.registerCallHandler(operation: operation, context: node.identity) { _ in
                .success(result: answer)
            })
        }
        node.publishAdvertise(GnosticRuntimeInstanceObject(id: runtimeID, name: "Old", kind: "acp"))
        node.publishAdvertise(GnosticTimelineObject(
            id: timelineID, title: "Daily", attachedWorkspaceIDs: [], runtimeInstanceID: runtimeID,
            isArchived: false, isPrivate: false, createdAt: Date(), updatedAt: Date(), nodeID: nil
        ))
        let session = try GnosticConsumerSession(broker: .test(namespace: namespace))
        defer { registrations.forEach { $0.cancel() } }
        do {
            try await node.startAndWaitUntilReady()
            try await session.start()
            try await session.discover(timeout: .seconds(2))
            let runtime = try #require(await session.networkObjects().compactMap(\.runtimeInstance).first)
            #expect(runtime.contractRevision == nil)
            let timelines = try session.timelineClient()
            #expect(try await timelines.list().map(\.timelineID).first == timelineID)
            #expect(try await timelines.status(timelineID: timelineID).title == "Daily")
            #expect(try await timelines.history(timelineID: timelineID).journalState == .writable)
            let turns = try session.turnClient()
            let result = try await turns.run(message: "List the files.", timelineID: timelineID, clientTurnID: "turn-1")
            #expect(result.text == "Two files.")
            #expect(try await turns.replay(timelineID: timelineID, clientTurnID: "turn-1").updates.count == 3)
        } catch {
            node.stop()
            await session.stop()
            throw error
        }
        node.stop()
        await session.stop()
    }

    @Test("A Runtime instance with no room for the revision is advertised without it")
    @MainActor
    func advertisementWithNoRoomForTheRevisionDropsOnlyTheRevision() async throws {
        let namespace = "wide-advertisement-\(UUID().uuidString.lowercased())"
        let node = try TestBroker.makeManager(name: "wide-node", namespace: namespace)
        let client = try TestBroker.makeManager(name: "raw-client", namespace: namespace)
        defer { client.stop(); node.stop() }
        try await node.startAndWaitUntilReady()
        try await client.startAndWaitUntilReady()

        func instance(padding: Int, revision: Int?) -> GnosticRuntimeInstanceObject {
            GnosticRuntimeInstanceObject(
                id: UUID(), name: "wide", kind: "acp",
                rawCapabilities: ["padding": .string(String(repeating: "x", count: padding))],
                contractRevision: revision
            )
        }
        func json(_ object: GnosticRuntimeInstanceObject) throws -> [String: Any] {
            try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(object)) as? [String: Any])
        }
        // The largest padding with which the event of 0.6.0, without a revision, fits.
        var event: [String: Any] = ["object": try json(instance(padding: 0, revision: nil))]
        if node.usesZenoh {
            event["leaseMS"] = CommunicationManager.zenohLeaseMS
            event["ownerEpoch"] = Int.max
        }
        let largest = try GnosticWirePayload.maximumStandardEventBytes
            - JSONSerialization.data(withJSONObject: event, options: [.sortedKeys]).count

        let roomy = instance(padding: largest - #","contractRevision":1"#.utf8.count, revision: 1)
        let old = instance(padding: largest, revision: nil)
        let full = instance(padding: largest, revision: 1)
        let tooWide = instance(padding: largest + 1, revision: 1)
        for object in [tooWide, roomy, old, full] { await node.readvertiseDiscoverableObjectAndWait(object) }

        let responses = await client.publishDiscover(.with(objectTypes: [GnosticObjectType.runtimeInstance]))
        let collector = Task { () -> [String] in
            var payloads: [String] = []
            for await response in responses { payloads.append(response.payload) }
            return payloads
        }
        try await Task.sleep(for: Self.silence)
        collector.cancel()
        var received: [String: NSDictionary] = [:]
        for payload in await collector.value {
            let answer = try JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any]
            let object = try #require(answer?["object"] as? [String: Any])
            received[try #require(object["objectId"] as? String)] = object as NSDictionary
        }
        var fullWithoutRevision = try json(full)
        fullWithoutRevision["contractRevision"] = nil
        #expect(received == [
            roomy.objectId.string: try json(roomy) as NSDictionary,
            old.objectId.string: try json(old) as NSDictionary,
            full.objectId.string: fullWithoutRevision as NSDictionary,
        ])
    }

    private static func recorded(_ file: String) throws -> Data {
        try Data(contentsOf: WireCompatibilityTests.directory.appendingPathComponent(file))
    }

    @MainActor
    private func expectUnsupported(_ operation: String, from peer: CommunicationManager, to providerID: String) async throws {
        let refusal = await #expect(throws: RemoteCallFailure.self) {
            try await peer.call(
                operation: operation, parameters: Self.parameters, context: .provider(providerID), timeout: .seconds(10)
            )
        }
        let failure = try #require(refusal)
        #expect(failure.code == 501)
        let envelope = try JSONDecoder().decode(GnosticProtocolFailure.self, from: Data(failure.message.utf8))
        #expect(envelope.reasonCode == "unsupportedOperation")
        #expect(envelope.statusCode == 501)
        #expect(envelope.protocolMajor == 3)
        #expect(envelope.message == "This Node does not support the operation \(operation).")
        #expect(!envelope.retryable)
    }

    /// Only a timeout passes: an answer, or any other error, fails this check.
    @MainActor
    private func expectSilence(_ operation: String, from peer: CommunicationManager, to providerID: String?) async {
        let label = "\(operation) to \(providerID ?? "every participant")"
        let silence = await #expect(throws: AxolotyError.self, "\(label)") {
            try await peer.call(
                operation: operation, parameters: Self.parameters, context: providerID.map(ObjectFilter.provider),
                timeout: Self.silence
            )
        }
        guard case let .runtime(code, _)? = silence else {
            Issue.record("\(label) did not time out: \(String(describing: silence))")
            return
        }
        #expect(code == .timedOut, "\(label)")
    }

    /// Runs `body` with one served Node, a client session and a raw peer.
    @MainActor
    private func withNode(
        _ label: String,
        _ body: @MainActor (NodeProcess, GnosticConsumerSession, CommunicationManager, String) async throws -> Void
    ) async throws {
        let serveBinary = try #require(ProcessInfo.processInfo.environment["GNOSTIC_SERVE_BINARY"])
        let agentFixture = try #require(ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"])
        let namespace = "\(label)-\(UUID().uuidString.lowercased())"
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(namespace, isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let node = try await launchNode(
            name: "node", namespace: namespace, serveBinary: serveBinary, agentFixture: agentFixture, scratch: scratch
        )
        let session = try GnosticConsumerSession(broker: .test(namespace: namespace))
        let peer = try TestBroker.makeManager(name: "raw-peer", namespace: namespace)
        do {
            try await session.start()
            try await session.discover(timeout: .seconds(3))
            let provider = try #require(await providerID(for: node.timelineID, session: session))
            try await peer.startAndWaitUntilReady()
            try await body(node, session, peer, provider)
        } catch {
            peer.stop()
            await session.stop()
            await node.shutdown()
            throw error
        }
        peer.stop()
        await session.stop()
        await node.shutdown()
    }
}
