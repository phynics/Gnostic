// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import Foundation
@testable import GnosticACPFrontend
@testable import GnosticCore
import GnosticProtocol
import Synchronization
import Testing

/// What an editor is asked when the live update is all there is, from a 0.6.0
/// Node or when the replay cannot be read, and that it is not asked about a
/// request that only the replay shows as settled. The Node is simulated.
@Suite("gnostic acp permission options from a simulated Node", .serialized, .timeLimit(.minutes(2)))
struct ACPPermissionOptionsTests {
    enum Node: CaseIterable {
        case release060, namesCut, optionsLeftOut
        /// The live update lost the end of the request. Only the replay has it.
        case settledInReplay, settledOnALaterPage, turnEndedInReplay

        var isSettled: Bool { [.settledInReplay, .settledOnALaterPage, .turnEndedInReplay].contains(self) }

        /// The replay of the request, after the sequence `after`, or `nil` when it fails.
        func page(after: Int) -> TurnReplay? {
            guard isSettled else { return nil }
            func update(_ sequence: Int, _ status: String) -> TurnUpdate {
                TurnUpdate(sequence: sequence, kind: "permission_state", permissionState: TurnPermissionState(
                    correlationID: "permission-1", toolCallID: "tool-1", title: "Action", status: status,
                    options: status == "pending" ? [.init(optionID: "allow-always", name: "Always allow", kind: "allow_always")] : nil
                ))
            }
            let pending = update(1, "pending"), resolved = update(2, "selected")
            switch self {
            case .settledOnALaterPage:
                return after == 0
                    ? TurnReplay(updates: [pending], compacted: false, terminal: false, nextSequence: 1)
                    : TurnReplay(updates: [resolved], compacted: false, terminal: false)
            case .turnEndedInReplay: return TurnReplay(updates: [pending], compacted: false, terminal: true)
            default: return TurnReplay(updates: [pending, resolved], compacted: false, terminal: false)
            }
        }

        var state: TurnPermissionState {
            TurnPermissionState(
                correlationID: "permission-1", toolCallID: "tool-1", title: "Action", status: "pending",
                options: self == .namesCut
                    ? [.init(optionID: "allow-always", name: "Always all", kind: "allow_always", nameTruncated: true)]
                    : nil,
                optionsTruncated: self == .optionsLeftOut || isSettled ? true : nil
            )
        }

        var offered: [String] {
            self == .namesCut
                ? ["allow-always: Always all [name truncated]"]
                : ["allow_once: Allow once", "reject_once: Reject once"]
        }

        var title: String {
            switch self {
            case .release060: "Run a command"
            case .namesCut: "Action"
            case .optionsLeftOut, .settledInReplay, .settledOnALaterPage, .turnEndedInReplay: "Action [options left out]"
            }
        }

        var chosen: String {
            switch self {
            case .release060: "allow_once"
            case .namesCut: "allow-always"
            case .optionsLeftOut, .settledInReplay, .settledOnALaterPage, .turnEndedInReplay: "reject_once"
            }
        }
    }

    /// The channel event of the pending request. For 0.6.0 it is the recorded one.
    private static func event(_ node: Node, timelineID: UUID) throws -> ChannelEvent {
        guard node == .release060 else {
            return try TurnProvider.updateEvent(.init(
                timelineID: timelineID, clientTurnID: "turn-1",
                update: TurnUpdate(sequence: 1, kind: "permission_state", permissionState: node.state)
            ))
        }
        let file = WireCompatibilityTests.directory.appendingPathComponent("channel.turn-update.json")
        let recorded = try #require(
            try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
        )
        return try ChannelEvent.with(
            object: CoatyObject(
                coreType: .coatyObject, objectType: CoatyObject.objectType, objectId: CoatyUUID(),
                name: "Gnostic turn update"
            ),
            channelId: TurnProvider.updateChannel,
            privateData: recorded
        )
    }

    @Test(
        "the editor is asked with what the live update has, unless the replay shows that the request is settled",
        .enabled(
            if: ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"] != nil,
            "the test needs the broker of the integration setup"
        ),
        arguments: Node.allCases
    )
    @MainActor
    func editorIsAskedWithTheLiveUpdate(state: Node) async throws {
        let namespace = "acp-options-\(UUID().uuidString.lowercased())"
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("gnostic-acp-options-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let runtimeID = UUID.makeVersion4(), nodeID = UUID.makeVersion4()
        // The identifiers of the recorded 0.6.0 update.
        let timelineID = try #require(UUID(uuidString: "06000000-0000-4000-8000-000000000001"))

        let node = try TestBroker.makeManager(name: "node", namespace: namespace)
        let answer = Mutex<TurnPermissionResponse?>(nil)
        let replayedAfter = Mutex<[Int]>([])
        let turns = try await node.registerCallHandler(
            operation: TurnProvider.turnOperation, context: node.identity
        ) { _ in
            await node.publishChannel(try Self.event(state, timelineID: timelineID))
            // A settled request gets no answer. The Turn then stays open for long
            // enough that a question would arrive.
            let deadline = ContinuousClock.now + .seconds(state.isSettled ? 3 : 20)
            while answer.withLock({ $0 }) == nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            return try .encoded(TurnResult(clientTurnID: "turn-1", text: "done"), context: "result")
        }
        let replays = try await node.registerCallHandler(
            operation: TurnProvider.replayOperation, context: node.identity
        ) { call in
            let request = try JSONDecoder().decode(TurnReplayRequest.self, from: Data((call.parameters ?? "").utf8))
            let count = replayedAfter.withLock { $0.append(request.afterSequence); return $0.count }
            // The first read comes before the prompt starts, when the Node has no such Turn.
            guard count > 1, let page = state.page(after: request.afterSequence) else {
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
        let responses = try await node.observeChannelStream(channelId: PermissionProvider.responseChannel)
        let observer = Task {
            for await snapshot in responses {
                let response = try? JSONDecoder().decode(
                    TurnPermissionResponse.self, from: Data((snapshot.privateData ?? "").utf8)
                )
                answer.withLock { $0 = response }
            }
        }
        defer { observer.cancel() }

        let client = try RemoteTurnClient(host: "127.0.0.1", port: TestBroker.port, namespace: namespace, transport: TestBroker.transport)
        try await client.connect()
        let found = ContinuousClock.now + .seconds(20)
        while await client.listNetworkObjects().count < 2, ContinuousClock.now < found {
            try await Task.sleep(for: .milliseconds(100))
        }
        let registry = ACPSessionRegistry(url: scratch.appendingPathComponent("acp-sessions.json"))
        let session = try await registry.create(
            profileFingerprint: "\(namespace):\(runtimeID.uuidString.lowercased())", runtimeInstanceID: runtimeID,
            timelineID: timelineID, cwd: scratch.path, title: "Timeline", nodeID: nodeID
        ).id
        let wire = ACPWireCapture()
        let asked = Mutex<(params: GnosticJSONValue, replays: [Int])?>(nil)
        let dispatcher = ACPDispatcher(
            client: client,
            registry: registry,
            requestedRuntimeID: runtimeID,
            publish: { method, params in wire.record(notification: method, params: params) },
            requestPermission: { params in
                asked.withLock { $0 = (params, replayedAfter.withLock { $0 }) }
                return .dictionary(["outcome": .dictionary([
                    "outcome": .string("selected"), "optionId": .string(state.chosen),
                ])])
            }
        )
        let connection = JSONRPCSession(
            handler: { request in try await dispatcher.handle(request) },
            output: { data in wire.record(frame: data) },
            initialize: { try await dispatcher.initialize() }
        )
        await connection.receive(Data((
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":2}}"# + "\n"
                + #"{"jsonrpc":"2.0","id":2,"method":"session/prompt","params":{"sessionId":"\#(session)","#
                + #""prompt":[{"type":"text","text":"go"}],"_meta":{"\#(ACPProtocol.turnIDMetadataKey)":"turn-1"}}}"# + "\n"
        ).utf8))
        #expect(await wire.response(id: 2, timeout: .seconds(30))?.result != nil)

        guard !state.isSettled else {
            #expect(asked.withLock { $0?.params } == nil)
            #expect(answer.withLock { $0?.correlationID } == nil)
            // The replay was read, so the silence is not a lost update.
            #expect(replayedAfter.withLock { $0.count } > 1)
            await connection.finish()
            await client.stop()
            await node.stopAndWait()
            return
        }
        let request = try #require(asked.withLock { $0 }, "The client was never asked.")
        guard case let .dictionary(params) = request.params, case let .array(options)? = params["options"] else {
            Issue.record("Expected options: \(request.params)")
            return
        }
        #expect(options.map { option in
            guard case let .dictionary(fields) = option, case let .string(id)? = fields["optionId"],
                  case let .string(name)? = fields["name"] else { return "" }
            return "\(id): \(name)"
        } == state.offered)
        #expect(params["title"] == .string(state.title))
        // A prompt that names its Turn reads the replay once before it starts. Only
        // a cut request reads it again, before the client is asked.
        #expect(request.replays == (state == .release060 ? [0] : [0, 0]), "\(request.replays)")
        let response = try #require(answer.withLock { $0 }, "The Node got no answer.")
        #expect(response.selectedOptionID == (state == .namesCut ? "allow-always" : nil))
        #expect(response.approved == (state != .optionsLeftOut))
        #expect(response.unavailableReason == nil)

        await connection.finish()
        await client.stop()
        await node.stopAndWait()
    }
}
