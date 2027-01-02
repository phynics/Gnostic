// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
@testable import GnosticACPFrontend
import GnosticACPWire
import GnosticCore
import GnosticProtocol
import Testing

/// What a `gnostic acp` client sees of a Runtime's tool calls (issue #1045).
@Suite("gnostic acp tool calls", .serialized)
struct ACPEditorToolCallTests {
    @Test(
        "the editor gets the kind, the paths and the status of a patched tool call, live and after a replay",
        .timeLimit(.minutes(2)),
        .enabled(
            if: ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"] != nil,
            "GNOSTIC_ACP_AGENT_FIXTURE is not set"
        )
    )
    @MainActor
    func patchedToolCallReachesTheEditor() async throws {
        // The fixture sends three patches. Each editor update holds the whole call after one of them.
        let location = GnosticJSONValue.dictionary(["path": .string("/fixture/notes.txt"), "line": .integer(3)])
        func call(_ title: String, _ status: String, kind: GnosticJSONValue, locations: [GnosticJSONValue]) -> [String: GnosticJSONValue] {
            [
                "sessionUpdate": .string("tool_call_update"),
                "toolCallId": .string("fixture-patch-tool"),
                "title": .string(title),
                "status": .string(status),
                "kind": kind,
                "locations": .array(locations),
            ]
        }
        try await Self.expectEditorCalls("[fixture:tool-patch]", [
            call("Edit fixture file", "pending", kind: .null, locations: []),
            call("Edit fixture file", "completed", kind: .string("edit"), locations: [location]),
            call("Edited fixture file", "completed", kind: .string("edit"), locations: [location]),
        ])
    }

    @Test(
        "a kind that the Runtime clears with null is cleared in the editor, live and after a replay",
        .timeLimit(.minutes(2)),
        .enabled(
            if: ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"] != nil,
            "GNOSTIC_ACP_AGENT_FIXTURE is not set"
        )
    )
    @MainActor
    func clearedKindReachesTheEditor() async throws {
        func call(_ status: String, kind: GnosticJSONValue, location: [String: GnosticJSONValue]) -> [String: GnosticJSONValue] {
            [
                "sessionUpdate": .string("tool_call_update"),
                "toolCallId": .string("fixture-cleared-tool"),
                "title": .string("Change fixture file"),
                "status": .string(status),
                "kind": kind,
                "locations": .array([.dictionary(location)]),
            ]
        }
        try await Self.expectEditorCalls("[fixture:tool-kind-clear]", [
            call("pending", kind: .string("delete"), location: ["path": .string("/fixture/old.txt")]),
            call("completed", kind: .null, location: ["path": .string("/fixture/notes.txt"), "line": .integer(3)]),
        ])
    }

    @Test("a compacted replay clears a cleared kind in the editor")
    func compactedReplayClearsTheKind() async throws {
        // Room for one state and the end of the Turn, so the states fold into a snapshot.
        let store = TurnUpdateStore(maxEvents: 2)
        let timelineID = UUID()
        var fold = ACPToolCallFold()
        for patch in [
            #"{"toolCallId":"call","kind":"delete","status":"pending","locations":[{"path":"/fixture/old.txt"}]}"#,
            #"{"toolCallId":"call","kind":null,"status":"completed","locations":[{"path":"/fixture/notes.txt"}]}"#,
        ] {
            let update = try JSONDecoder().decode(ACPToolCallUpdate.self, from: Data(patch.utf8))
            _ = try await store.append(
                timelineID: timelineID, clientTurnID: "turn", kind: TurnUpdateKind.toolState.rawValue,
                toolState: TurnUpdateStore.toolState(for: fold.apply(update))
            )
        }
        _ = try await store.append(
            timelineID: timelineID, clientTurnID: "turn", kind: TurnUpdateKind.completion.rawValue, terminal: true
        )

        let replay = try await store.replay(timelineID: timelineID, clientTurnID: "turn")
        #expect(replay.compacted)
        let notifications = try replay.updates.flatMap {
            ACPUpdateRenderer.updates(sessionID: "session", turnID: "turn", update: $0, replayed: true)
        }.map { "\($0.method) \(String(decoding: try JSONEncoder().encode($0.params), as: UTF8.self))" }
        #expect(try Self.toolCalls(notifications) == [[
            "sessionUpdate": .string("tool_call_update"),
            "toolCallId": .string("call"),
            "status": .string("completed"),
            "kind": .null,
            "locations": .array([.dictionary(["path": .string("/fixture/notes.txt")])]),
            "_meta": .dictionary(["replayed": .boolean(true), "compacted": .boolean(true)]),
        ]])
    }

    @Test("the editor sees that a tool call was cut")
    func cutStateIsMarked() throws {
        let cut = TurnToolState(toolCallID: "call", status: "completed", kind: nil, locations: [], truncated: true)
        guard case let .dictionary(meta)? = try Self.editorUpdate(of: cut)["_meta"] else {
            Issue.record("The update has no _meta.")
            return
        }
        #expect(meta["truncated"] == .boolean(true))
        let whole = TurnToolState(toolCallID: "call", status: "completed", kind: nil, locations: [])
        guard case let .dictionary(wholeMeta)? = try Self.editorUpdate(of: whole)["_meta"] else {
            Issue.record("The update has no _meta.")
            return
        }
        #expect(wholeMeta["truncated"] == nil)
    }

    @Test("a line that ACP cannot hold is left out and the path stays", arguments: [
        (-1, false), (0, true), (Int(UInt32.max), true), (Int(UInt32.max) + 1, false),
    ])
    func lineOutsideTheRangeIsLeftOut(line: Int, isKept: Bool) throws {
        let state = TurnToolState(
            toolCallID: "call", status: "completed", kind: nil, locations: [.init(path: "/fixture/notes.txt", line: line)]
        )
        var location: [String: GnosticJSONValue] = ["path": .string("/fixture/notes.txt")]
        if isKept { location["line"] = .integer(Int64(line)) }
        #expect(try Self.editorUpdate(of: state)["locations"] == .array([.dictionary(location)]))
    }

    /// Runs a fixture Turn and a retry of it, which replays it, and compares every tool call
    /// that the editor got with `calls`.
    @MainActor
    private static func expectEditorCalls(_ directive: String, _ calls: [[String: GnosticJSONValue]]) async throws {
        func expected(replayed: Bool) -> [[String: GnosticJSONValue]] {
            calls.map { $0.merging(["_meta": .dictionary(["replayed": .boolean(replayed)])]) { $1 } }
        }
        guard let harness = try await ACPFrontendHarness.start(promptTimeout: .seconds(90)) else { return }
        let id = await harness.prompt(directive, clientTurnID: "tool-turn")
        let response = try #require(await harness.wire.response(id: id, timeout: .seconds(90)))
        #expect(response.error == nil)
        let live = await harness.wire.notificationsAfterBoundary()
        #expect(try toolCalls(live) == expected(replayed: false))

        await harness.wire.markBoundary()
        let retry = await harness.prompt(directive, clientTurnID: "tool-turn")
        let retryReply = try #require(await harness.wire.response(id: retry, timeout: .seconds(30)))
        #expect(retryReply.error == nil)
        let replayed = await harness.wire.notificationsAfterBoundary()
        #expect(try toolCalls(replayed) == expected(replayed: true))
        await harness.tearDown()
    }

    @Test("a status or kind that ACP does not name reaches the editor unchanged", arguments: ["cancelled", "_paused"])
    func otherWordsAreForwarded(status: String) throws {
        let state = TurnToolState(
            toolCallID: "call", status: status, kind: "_lint", locations: [.init(path: "/fixture/notes.txt")]
        )
        let update = try Self.editorUpdate(of: state)
        #expect(update["status"] == .string(status))
        #expect(update["kind"] == .string("_lint"))
        #expect(update["locations"] == .array([.dictionary(["path": .string("/fixture/notes.txt")])]))
    }

    @Test("a state from an older Node adds no kind and no locations")
    func olderNodeState() throws {
        let update = try Self.editorUpdate(of: TurnToolState(toolCallID: "call", status: "completed"))
        #expect(update["kind"] == nil)
        #expect(update["locations"] == nil)
    }

    private static func editorUpdate(of state: TurnToolState) throws -> [String: GnosticJSONValue] {
        let notification = try #require(ACPUpdateRenderer.updates(
            sessionID: "session", turnID: "turn",
            update: TurnUpdate(sequence: 1, kind: .toolState, toolState: state), replayed: false
        ).first)
        guard case let .dictionary(params) = notification.params, case let .dictionary(update)? = params["update"] else {
            Issue.record("Not a session update: \(notification.params)")
            return [:]
        }
        return update
    }

    /// Every `tool_call_update` of `notifications`, in order. Of `_meta`, only the
    /// marks of a replay, a snapshot and a cut stay.
    private static func toolCalls(_ notifications: [String]) throws -> [[String: GnosticJSONValue]] {
        let prefix = "session/update "
        return try notifications.compactMap { line in
            guard line.hasPrefix(prefix),
                  case let .dictionary(params) = try JSONDecoder().decode(
                      GnosticJSONValue.self, from: Data(line.dropFirst(prefix.count).utf8)
                  ),
                  case var .dictionary(update)? = params["update"],
                  update["sessionUpdate"] == .string("tool_call_update"),
                  case let .dictionary(meta)? = update["_meta"] else { return nil }
            update["_meta"] = .dictionary(meta.filter { ["replayed", "compacted", "truncated"].contains($0.key) })
            return update
        }
    }
}
