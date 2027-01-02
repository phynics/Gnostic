// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
@testable import GnosticACPFrontend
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
        guard let harness = try await ACPFrontendHarness.start(promptTimeout: .seconds(90)) else { return }
        let directive = "[fixture:tool-patch]"
        // The fixture sends three patches. Each editor update holds the whole call after one of them.
        let location = GnosticJSONValue.dictionary(["path": .string("/fixture/notes.txt"), "line": .integer(3)])
        func call(_ title: String, _ status: String, kind: String?, locations: [GnosticJSONValue]) -> [String: GnosticJSONValue] {
            var call: [String: GnosticJSONValue] = [
                "sessionUpdate": .string("tool_call_update"),
                "toolCallId": .string("fixture-patch-tool"),
                "title": .string(title),
                "status": .string(status),
                "locations": .array(locations),
            ]
            if let kind { call["kind"] = .string(kind) }
            return call
        }
        let expected = [
            call("Edit fixture file", "pending", kind: nil, locations: []),
            call("Edit fixture file", "completed", kind: "edit", locations: [location]),
            call("Edited fixture file", "completed", kind: "edit", locations: [location]),
        ]

        let id = await harness.prompt(directive, clientTurnID: "tool-turn")
        let response = try #require(await harness.wire.response(id: id, timeout: .seconds(90)))
        #expect(response.error == nil)
        let live = await harness.wire.notificationsAfterBoundary()
        #expect(try Self.toolCalls(live, replayed: false) == expected)

        // A retry replays the completed Turn.
        let retry = await harness.prompt(directive, clientTurnID: "tool-turn")
        let retryReply = try #require(await harness.wire.response(id: retry, timeout: .seconds(30)))
        #expect(retryReply.error == nil)
        let replayed = await harness.wire.notificationsAfterBoundary()
        #expect(try Self.toolCalls(replayed, replayed: true) == expected)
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

    /// The `tool_call_update` payloads of `notifications`, in order, without `_meta`.
    private static func toolCalls(_ notifications: [String], replayed: Bool) throws -> [[String: GnosticJSONValue]] {
        let prefix = "session/update "
        return try notifications.compactMap { line in
            guard line.hasPrefix(prefix),
                  case let .dictionary(params) = try JSONDecoder().decode(
                      GnosticJSONValue.self, from: Data(line.dropFirst(prefix.count).utf8)
                  ),
                  case var .dictionary(update)? = params["update"],
                  update["sessionUpdate"] == .string("tool_call_update"),
                  case let .dictionary(meta)? = update["_meta"],
                  meta["replayed"] == .boolean(replayed) else { return nil }
            update["_meta"] = nil
            return update
        }
    }
}
