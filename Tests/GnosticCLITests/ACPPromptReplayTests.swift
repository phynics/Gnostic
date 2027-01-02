// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
@testable import GnosticACPFrontend
@testable import GnosticCore
import GnosticProtocol
import Synchronization
import Testing

/// The answer text that an ACP client sees when live updates or replay fail.
/// The Node is simulated, because a real one does not lose its Turns on demand.
@Suite("gnostic acp with failed replay", .serialized)
struct ACPPromptReplayTests {
    enum Case: CaseIterable {
        /// Every update arrives live, and replay fails.
        case endArrives
        /// The end of the Turn is lost, and the Node no longer holds the Turn.
        case endIsLost
        /// Nothing arrives live, and replay fails.
        case onlyTheResult
        /// The same, for an answer that is longer than a result can hold.
        case onlyACutResult
        /// Nothing arrives live, and replay answers late, in two pages.
        case lateReplay
        /// The same, but the second page fails.
        case lateReplayBreaks
        /// The first update arrives live, and replay answers only after the marker.
        case replayAfterTheMarker
        /// Only a thought arrives live, and replay fails.
        case onlyAThought
        /// Nothing arrives live. Replay answers late with a thought, and then fails.
        case lateThoughtOnly
        /// The client repeats an ended Turn. The Node drops it between two pages.
        case repeatedTurnIsDropped
        /// The same, but the Node then answers from its journal, with a snapshot on the later page.
        case repeatedTurnBecomesASnapshot
        /// Nothing arrives live. Replay answers late, and its later page is such a snapshot.
        case lateReplayBecomesASnapshot
        /// The client repeats an ended Turn. The snapshot on the third page is cut, and
        /// shorter than the text of the two pages before it.
        case repeatedTurnBecomesACutSnapshot
        /// The same, for a replay that answers late.
        case lateReplayBecomesACutSnapshot
        /// The Runtime writes two messages by turns, and the client misses the last part
        /// of the first one and the end. The journal joins each message.
        case interleavedMessagesBecomeASnapshot

        var repeatsATurn: Bool {
            [.repeatedTurnIsDropped, .repeatedTurnBecomesASnapshot, .repeatedTurnBecomesACutSnapshot].contains(self)
        }

        var live: [TurnUpdate] {
            switch self {
            case .endArrives: ACPPromptReplayTests.updates
            case .endIsLost, .replayAfterTheMarker: Array(ACPPromptReplayTests.updates.prefix(1))
            case .onlyAThought: [TurnUpdate(sequence: 1, kind: .thought, text: "hm")]
            case .interleavedMessagesBecomeASnapshot:
                [TurnUpdate(sequence: 1, kind: .assistantText, text: "A"), TurnUpdate(sequence: 2, kind: .assistantText, text: "B")]
            default: []
            }
        }

        var answer: String {
            switch self {
            case .onlyACutResult: String(repeating: "x", count: 70_000)
            case .interleavedMessagesBecomeASnapshot: "ACB"
            default: "first second"
            }
        }

        /// Only an update can say how the Turn ended. The result does not.
        var clientSeesTheEnd: Bool {
            switch self {
            case .endArrives, .lateReplay, .repeatedTurnBecomesASnapshot, .lateReplayBecomesASnapshot,
                 .repeatedTurnBecomesACutSnapshot, .lateReplayBecomesACutSnapshot, .interleavedMessagesBecomeASnapshot:
                true
            default: false
            }
        }

        var expected: String {
            switch self {
            case .repeatedTurnIsDropped: ""
            case .endArrives, .onlyTheResult, .lateReplay, .onlyAThought, .lateThoughtOnly,
                 .repeatedTurnBecomesASnapshot, .lateReplayBecomesASnapshot: "first second"
            case .endIsLost, .lateReplayBreaks, .replayAfterTheMarker: "first " + TurnUpdate.truncationMarker
            case .onlyACutResult:
                String(repeating: "x", count: GnosticWirePayload.maximumTurnResultTextBytes) + TurnUpdate.truncationMarker
            case .repeatedTurnBecomesACutSnapshot, .lateReplayBecomesACutSnapshot:
                "first second" + TurnUpdate.truncationMarker
            case .interleavedMessagesBecomeASnapshot: "ACB"
            }
        }

        /// The reply to replay request number `count`, which counts from 1.
        /// The first three belong to the prompt loop.
        func page(_ count: Int, after sequence: Int) -> TurnReplay? {
            switch self {
            case .endArrives, .onlyTheResult, .onlyACutResult, .onlyAThought: return nil
            case .lateThoughtOnly:
                guard count > 3, sequence == 0 else { return nil }
                return TurnReplay(
                    updates: [TurnUpdate(sequence: 1, kind: .thought, text: "hm")], compacted: false, terminal: true, nextSequence: 1
                )
            case .repeatedTurnIsDropped:
                guard sequence == 0 else { return TurnReplay(updates: [], compacted: false, terminal: false) }
                return TurnReplay(
                    updates: Array(ACPPromptReplayTests.updates.prefix(1)), compacted: false, terminal: true, nextSequence: 1
                )
            case .endIsLost: return TurnReplay(updates: [], compacted: false, terminal: false)
            case .repeatedTurnBecomesASnapshot, .lateReplayBecomesASnapshot:
                if self == .lateReplayBecomesASnapshot, count <= 3 { return nil }
                guard sequence == 0 else {
                    return TurnReplay(updates: ACPPromptReplayTests.journalPage(text: "first second"), compacted: true, terminal: true)
                }
                return TurnReplay(
                    updates: Array(ACPPromptReplayTests.updates.prefix(1)), compacted: false, terminal: true, nextSequence: 1
                )
            case .repeatedTurnBecomesACutSnapshot, .lateReplayBecomesACutSnapshot:
                if self == .lateReplayBecomesACutSnapshot, count <= 3 { return nil }
                guard sequence < 2 else {
                    return TurnReplay(
                        updates: ACPPromptReplayTests.journalPage(text: "first" + TurnUpdate.truncationMarker),
                        compacted: true, terminal: true
                    )
                }
                return TurnReplay(
                    updates: [ACPPromptReplayTests.updates[sequence]], compacted: false, terminal: true,
                    nextSequence: sequence + 1
                )
            case .interleavedMessagesBecomeASnapshot:
                guard sequence == 2 else { return nil }
                return TurnReplay(updates: ACPPromptReplayTests.journalPage(text: "ACB"), compacted: true, terminal: true)
            case .lateReplay, .lateReplayBreaks, .replayAfterTheMarker:
                guard count > 3, self != .lateReplayBreaks || sequence == 0 else { return nil }
                let rest = ACPPromptReplayTests.updates.filter { $0.sequence > sequence }
                let page = sequence == 0 ? Array(rest.prefix(1)) : rest
                return TurnReplay(
                    updates: page, compacted: false, terminal: true, nextSequence: sequence == 0 ? page.last?.sequence : nil
                )
            }
        }
    }

    private static let updates = [
        TurnUpdate(sequence: 1, kind: .assistantText, text: "first "),
        TurnUpdate(sequence: 2, kind: .assistantText, text: "second"),
        TurnUpdate(sequence: 3, kind: .completion, terminal: true),
    ]

    /// What a Node answers for a Turn that it has only in its journal.
    private static func journalPage(text: String) -> [TurnUpdate] {
        [
            TurnUpdate(sequence: Int(Int32.max) - 1, kind: .assistantTextSnapshot, text: text),
            TurnUpdate(sequence: Int(Int32.max), kind: .completion, terminal: true),
        ]
    }

    /// The text that an editor shows. A chunk adds to its message, and an
    /// `agent_message` replaces it.
    private static func shownText(_ notifications: [String], replayed: Bool) -> String {
        var order: [String] = []
        var messages: [String: String] = [:]
        for line in notifications {
            guard line.hasPrefix("session/update "),
                  let object = try? JSONSerialization.jsonObject(with: Data(line.dropFirst(15).utf8)) as? [String: Any],
                  let update = object["update"] as? [String: Any],
                  let id = update["messageId"] as? String,
                  let meta = update["_meta"] as? [String: Any],
                  (meta["replayed"] as? Bool ?? false) == replayed else { continue }
            switch update["sessionUpdate"] as? String {
            case "agent_message_chunk":
                messages[id, default: ""] += (update["content"] as? [String: Any])?["text"] as? String ?? ""
            case "agent_message":
                messages[id] = (update["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined()
            default: continue
            }
            if !order.contains(id) { order.append(id) }
        }
        return order.map { messages[$0] ?? "" }.joined()
    }

    @Test(
        "the client gets the complete answer, or a marker where text can be missing",
        .timeLimit(.minutes(2)),
        .enabled(
            if: ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"] != nil,
            "the test needs the broker of the integration setup"
        ),
        arguments: Case.allCases
    )
    @MainActor
    func answerIsCompleteOrMarked(state: Case) async throws {
        let namespace = "acp-replay-\(UUID().uuidString.lowercased())"
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("gnostic-acp-replay-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let runtimeID = UUID.makeVersion4(), timelineID = UUID.makeVersion4(), nodeID = UUID.makeVersion4()

        let node = try TestBroker.makeManager(name: "node", namespace: namespace)
        let turns = try await node.registerCallHandler(
            operation: TurnProvider.turnOperation, context: node.identity
        ) { call in
            let request = try JSONDecoder().decode(TurnRequest.self, from: Data((call.parameters ?? "").utf8))
            for update in state.live {
                await node.publishChannel(try TurnProvider.updateEvent(
                    .init(timelineID: timelineID, clientTurnID: request.clientTurnID ?? "", update: update)
                ))
            }
            try await Task.sleep(for: .milliseconds(300))
            return try .encoded(TurnResult(clientTurnID: request.clientTurnID, text: state.answer), context: "result")
        }
        let replayCalls = Mutex(0)
        let replays = try await node.registerCallHandler(
            operation: TurnProvider.replayOperation, context: node.identity
        ) { call in
            let request = try JSONDecoder().decode(TurnReplayRequest.self, from: Data((call.parameters ?? "").utf8))
            let count = replayCalls.withLock { $0 += 1; return $0 }
            guard let page = state.page(count, after: request.afterSequence) else {
                return .failure(code: 503, message: "not now")
            }
            return try .encoded(page, context: "replay")
        }
        defer { turns.cancel(); replays.cancel() }
        node.publishAdvertise(GnosticRuntimeInstanceObject(
            id: runtimeID, name: "Runtime", kind: "fixture", nodeID: nodeID, rawCapabilities: ["session": .dictionary([:])]
        ))
        node.publishAdvertise(GnosticTimelineObject(
            id: timelineID, title: "Timeline", runtimeInstanceID: runtimeID, createdAt: .now, updatedAt: .now
        ))
        try await node.startAndWaitUntilReady()

        let client = try RemoteTurnClient(host: "127.0.0.1", port: TestBroker.port, namespace: namespace, transport: TestBroker.transport)
        try await client.connect()
        while await client.listNetworkObjects().count < 2 { try await Task.sleep(for: .milliseconds(100)) }
        let registry = ACPSessionRegistry(url: scratch.appendingPathComponent("acp-sessions.json"))
        let session = try await registry.create(
            profileFingerprint: "\(namespace):\(runtimeID.uuidString.lowercased())", runtimeInstanceID: runtimeID,
            timelineID: timelineID, cwd: scratch.path, title: "Timeline", nodeID: nodeID
        ).id
        let wire = ACPWireCapture()
        let dispatcher = ACPDispatcher(
            client: client,
            registry: registry,
            requestedRuntimeID: runtimeID,
            publish: { method, params in wire.record(notification: method, params: params) },
            requestPermission: { _ in throw CancellationError() }
        )
        let connection = JSONRPCSession(
            handler: { request in try await dispatcher.handle(request) },
            output: { data in wire.record(frame: data) },
            initialize: { try await dispatcher.initialize() }
        )
        let meta = state.repeatsATurn ? #","_meta":{"\#(ACPProtocol.turnIDMetadataKey)":"again"}"# : ""
        await connection.receive(Data((
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":2}}"# + "\n"
                + #"{"jsonrpc":"2.0","id":2,"method":"session/prompt","params":{"sessionId":"\#(session)","#
                + #""prompt":[{"type":"text","text":"go"}]\#(meta)}}"# + "\n"
        ).utf8))
        let response = await wire.response(id: 2, timeout: .seconds(30))
        #expect(response != nil && (response?.error != nil) == (state == .repeatedTurnIsDropped), "\(String(describing: response))")
        let notifications = await wire.notificationsAfterBoundary()
        #expect(notifications.contains { $0.contains(#""stopReason":"end_turn""#) } == state.clientSeesTheEnd)
        let text = Self.shownText(notifications, replayed: state.repeatsATurn)
        #expect(text == state.expected, "got \(text.utf8.count) bytes: \(text.prefix(60))…\(text.suffix(30))")

        await connection.finish()
        await client.stop()
        await node.stopAndWait()
    }
}
