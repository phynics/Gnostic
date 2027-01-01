// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticACPRuntime
import GnosticClient
import GnosticProtocol
import Testing

/// What the public answers say about one Timeline (#707). Each test reads it before the Node
/// stops and after the Node started again, and expects the same.
struct TimelineFacts: Equatable {
    /// The Runtime Session record, without the two differences that a restart may cause.
    struct Recovery: Equatable {
        /// A Session that the Node last confirmed as `live` can read as `resumable` after a
        /// restart, so both read as `live` here. `lost` and `ambiguous` stay distinct.
        var state: DiagnosticsTimelineSessionState?
        var contextWasLost: Bool
        // The message is left out: after a restart it can say that the connection is not verified.
    }

    var title: String
    var isArchived: Bool
    var attachedWorkspaceIDs: [UUID]
    /// Only the answer to a create request names the Project, so a status reads `nil`.
    var project: Project?
    var history: [TimelineHistoryEntry]
    var recovery: Recovery?
    var workspaces: [DiagnosticsWorkspaceSummary]

    @MainActor
    static func read(_ session: GnosticConsumerSession, _ timelineID: UUID) async throws -> TimelineFacts {
        let status = try await session.timelineClient(timeout: .seconds(5)).status(timelineID: timelineID)
        let diagnostics = try await session.diagnosticsClient().timeline(timelineID)
        return TimelineFacts(
            title: status.title,
            isArchived: status.isArchived,
            attachedWorkspaceIDs: status.attachedWorkspaceIDs,
            project: status.project,
            history: try await TimelineTestNode.history(session, timelineID),
            recovery: diagnostics.sessionRecovery.map {
                Recovery(state: $0.state == .resumable ? .live : $0.state, contextWasLost: $0.contextWasLost)
            },
            workspaces: diagnostics.workspaces
        )
    }

    /// The text of one kind of entry of one Turn, joined.
    func text(of clientTurnID: String, _ kind: TimelineHistoryEntryKind) -> String {
        history.filter { $0.clientTurnID == clientTurnID && $0.entryKind == kind }.compactMap(\.text).joined()
    }

    var outcomes: [TurnTerminalOutcome] { history.compactMap(\.outcome) }

    /// Restarts `node` and expects that it says the same as `before`, fact by fact.
    @MainActor
    static func expectUnchangedByRestart(
        of node: TimelineTestNode, _ before: TimelineFacts, sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        await node.stop()
        try await node.start()
        let after = try await node.withSession { try await read($0, node.timelineID) }
        #expect(after.title == before.title, "The restart changed the title.", sourceLocation: sourceLocation)
        #expect(after.isArchived == before.isArchived, "The restart changed the archive state.", sourceLocation: sourceLocation)
        #expect(
            after.attachedWorkspaceIDs == before.attachedWorkspaceIDs,
            "The restart changed the attached Workspaces.", sourceLocation: sourceLocation
        )
        #expect(after.project == before.project, "The restart changed the Project.", sourceLocation: sourceLocation)
        #expect(after.history == before.history, "The restart changed the history.", sourceLocation: sourceLocation)
        #expect(after.recovery == before.recovery, "The restart changed the Session recovery.", sourceLocation: sourceLocation)
        #expect(after.workspaces == before.workspaces, "The restart changed the Workspace diagnostics.", sourceLocation: sourceLocation)
        // Catches a fact that has no line above.
        #expect(after == before, "The restart changed the Timeline.", sourceLocation: sourceLocation)
    }
}

/// A Timeline reads the same after its Node restarted (#707). The Runtime is the
/// deterministic ACP fixture.
@Suite("Timeline facts across a Node restart", .serialized)
@MainActor
struct TimelineFactsTests {
    @Test(
        "a cancelled Turn reads the same after a restart",
        .timeLimit(.minutes(2)),
        .enabled(
            if: ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"] != nil,
            "GNOSTIC_ACP_AGENT_FIXTURE is not set"
        )
    )
    func cancelledTurn() async throws {
        let node = try TimelineTestNode(withTurnLog: true)
        let started = node.scratch.appendingPathComponent("prompt-started")
        node.fixtureEnvironment["GNOSTIC_ACP_FIXTURE_PROMPT_STARTED_FILE"] = started.path
        try await TimelineTestNode.run(node) { node in
            let before = try await node.withSession { session in
                let turns = try session.turnClient(timeout: .seconds(30))
                let running = Task { @MainActor in
                    try await turns.run(message: "[fixture:wait]", timelineID: node.timelineID, clientTurnID: "cancelled")
                }
                // The Runtime has the prompt, so it is the Runtime that confirms the cancel.
                let deadline = ContinuousClock.now + .seconds(20)
                while !FileManager.default.fileExists(atPath: started.path), ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(20))
                }
                try #require(FileManager.default.fileExists(atPath: started.path))
                #expect(try await turns.cancel(timelineID: node.timelineID, clientTurnID: "cancelled"))
                _ = await running.result
                return try await TimelineFacts.read(session, node.timelineID)
            }
            #expect(before.outcomes == [.cancelled])
            #expect(before.text(of: "cancelled", .prompt) == "[fixture:wait]")
            // The journal keeps what the Runtime sent after the cancel.
            #expect(before.text(of: "cancelled", .assistantText) == "late update")
            #expect(before.recovery == .init(state: .live, contextWasLost: false))
            try await TimelineFacts.expectUnchangedByRestart(of: node, before)
        }
    }

    @Test(
        "a Timeline with a replaced Session reads the same after a restart",
        .timeLimit(.minutes(2)),
        .enabled(
            if: ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"] != nil,
            "GNOSTIC_ACP_AGENT_FIXTURE is not set"
        )
    )
    func replacedSession() async throws {
        let node = try TimelineTestNode(withTurnLog: true)
        let sessions = node.scratch.appendingPathComponent("new-sessions")
        node.fixtureEnvironment["GNOSTIC_ACP_FIXTURE_NEW_SESSION_FILE"] = sessions.path
        try await TimelineTestNode.run(node) { node in
            let next = node.scratch.appendingPathComponent("next", isDirectory: true)
            try FileManager.default.createDirectory(at: next, withIntermediateDirectories: false)
            let before = try await node.withSession { session in
                let turns = try session.turnClient(timeout: .seconds(30))
                _ = try await turns.run(message: "first Project", timelineID: node.timelineID, clientTurnID: "first")
                try await #require(node.backend).setProject(.local(next.path), for: node.timelineID)
                _ = try await turns.run(message: "next Project", timelineID: node.timelineID, clientTurnID: "next")
                return try await TimelineFacts.read(session, node.timelineID)
            }
            #expect(try String(contentsOf: sessions, encoding: .utf8).split(separator: "\n").count == 2)
            #expect(before.outcomes == [.completed, .completed])
            #expect(before.recovery == .init(state: .live, contextWasLost: false))
            // The operator's configuration names the new Project from here on.
            node.projectDirectory = next
            try await TimelineFacts.expectUnchangedByRestart(of: node, before)
            #expect(try String(contentsOf: sessions, encoding: .utf8).split(separator: "\n").count == 2)
        }
    }

    @Test(
        "an attached and a detached Workspace read the same after a restart",
        .timeLimit(.minutes(2)),
        .enabled(
            if: ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"] != nil,
            "GNOSTIC_ACP_AGENT_FIXTURE is not set"
        )
    )
    func attachedAndDetachedWorkspace() async throws {
        let node = try TimelineTestNode(withTurnLog: true, workspaces: 2)
        node.fixtureEnvironment["GNOSTIC_ACP_FIXTURE_MCP"] = "1"
        try await TimelineTestNode.run(node) { node in
            let kept = node.workspaceIDs[0]
            let removed = node.workspaceIDs[1]
            let before = try await node.withSession { session in
                let turns = try session.turnClient(timeout: .seconds(30))
                let workspaces = try session.workspaceClient(timeout: .seconds(10))
                try await workspaces.attach(workspaceID: kept, to: node.timelineID)
                try await workspaces.attach(workspaceID: removed, to: node.timelineID)
                _ = try await turns.run(message: "two Workspaces", timelineID: node.timelineID, clientTurnID: "both")
                try await workspaces.detach(workspaceID: removed, from: node.timelineID)
                _ = try await turns.run(message: "one Workspace", timelineID: node.timelineID, clientTurnID: "one")
                return try await TimelineFacts.read(session, node.timelineID)
            }
            #expect(before.attachedWorkspaceIDs == [kept])
            #expect(before.workspaces.map(\.id) == [kept])
            #expect(before.workspaces.map(\.status) == [.available])
            #expect(before.outcomes == [.completed, .completed])
            try await TimelineFacts.expectUnchangedByRestart(of: node, before)
        }
    }

    // ADR 0019 section 2 gives an update before a refused prompt to the open span of the
    // Timeline. History shows it as the failed Turn's answer instead (#1063). The
    // expectations below record what the readers show today.
    @Test(
        "an update before a refused prompt reads the same after a restart",
        .timeLimit(.minutes(2)),
        .enabled(
            if: ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"] != nil,
            "GNOSTIC_ACP_AGENT_FIXTURE is not set"
        )
    )
    func updateBeforeRefusedPrompt() async throws {
        let node = try TimelineTestNode(withTurnLog: true)
        let prompts = node.scratch.appendingPathComponent("prompts")
        node.fixtureEnvironment["GNOSTIC_ACP_FIXTURE_PROMPT_REQUEST_FILE"] = prompts.path
        try await TimelineTestNode.run(node) { node in
            let before = try await node.withSession { session in
                let turns = try session.turnClient(timeout: .seconds(30))
                await #expect(throws: (any Error).self) {
                    try await turns.run(
                        message: "[fixture:refuse-after-progress]", timelineID: node.timelineID, clientTurnID: "refused"
                    )
                }
                return try await TimelineFacts.read(session, node.timelineID)
            }
            #expect(before.outcomes == [.failed])
            #expect(before.text(of: "refused", .prompt) == "[fixture:refuse-after-progress]")
            #expect(before.text(of: "refused", .assistantText) == "progress before refusal")
            #expect(before.recovery == .init(state: .live, contextWasLost: false))
            try await TimelineFacts.expectUnchangedByRestart(of: node, before)
            // Neither the refusal nor the restart sends the prompt again.
            #expect(try String(contentsOf: prompts, encoding: .utf8).split(separator: "\n").count == 1)
        }
    }
}
