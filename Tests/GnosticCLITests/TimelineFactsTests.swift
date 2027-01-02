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

    /// What the replay of one Turn says, with all its pages drained.
    struct ReplayFacts: Equatable {
        var text: String
        /// The kind and the code of the last update of the Turn.
        var kind: String?
        var reasonCode: String?
    }

    var title: String
    var isArchived: Bool
    var attachedWorkspaceIDs: [UUID]
    /// Only the answer to a create request names the Project, so a status reads `nil`.
    var project: Project?
    var history: [TimelineHistoryEntry]
    /// By `clientTurnID`, for each Turn of the history.
    var replays: [String: ReplayFacts]
    var recovery: Recovery?
    var workspaces: [DiagnosticsWorkspaceSummary]

    @MainActor
    static func read(_ session: GnosticConsumerSession, _ timelineID: UUID) async throws -> TimelineFacts {
        let status = try await session.timelineClient(timeout: .seconds(5)).status(timelineID: timelineID)
        let diagnostics = try await session.diagnosticsClient().timeline(timelineID)
        let history = try await TimelineTestNode.history(session, timelineID)
        let turns = try session.turnClient(timeout: .seconds(10))
        var replays: [String: ReplayFacts] = [:]
        for id in Set(history.map(\.clientTurnID)) {
            let updates = try await replayedUpdates(turns, timelineID, id)
            let ends = updates.filter(\.terminal)
            #expect(ends.count == 1, "The replay of Turn \(id) has \(ends.count) last updates.")
            replays[id] = ReplayFacts(text: text(of: updates), kind: ends.last?.kind, reasonCode: ends.last?.reasonCode)
        }
        return TimelineFacts(
            title: status.title,
            isArchived: status.isArchived,
            attachedWorkspaceIDs: status.attachedWorkspaceIDs,
            project: status.project,
            history: history,
            replays: replays,
            recovery: diagnostics.sessionRecovery.map {
                Recovery(state: $0.state == .resumable ? .live : $0.state, contextWasLost: $0.contextWasLost)
            },
            workspaces: diagnostics.workspaces
        )
    }

    /// The updates of a Turn after `sequence`, drained page by page.
    @MainActor
    static func replayedUpdates(
        _ turns: GnosticTurnClient, _ timelineID: UUID, _ clientTurnID: String, after sequence: Int = 0
    ) async throws -> [TurnUpdate] {
        var updates: [TurnUpdate] = []
        var after: Int? = sequence
        while let cursor = after {
            let page = try await turns.replay(timelineID: timelineID, clientTurnID: clientTurnID, afterSequence: cursor)
            updates += page.updates
            after = page.nextSequence
        }
        return updates
    }

    /// The assistant text of `updates`, joined, so that a repeated text shows.
    static func text(of updates: [TurnUpdate]) -> String {
        updates.filter(\.carriesAssistantText).compactMap(\.text).joined()
    }

    /// The text of one kind of entry of one Turn, joined.
    func text(of clientTurnID: String, _ kind: TimelineHistoryEntryKind) -> String {
        history.filter { $0.clientTurnID == clientTurnID && $0.entryKind == kind }.compactMap(\.text).joined()
    }

    var outcomes: [TurnTerminalOutcome] { history.compactMap(\.outcome) }

    /// Restarts `node` and expects that it says the same as `before`, fact by fact.
    ///
    /// `replayDiffersFor` names the Turns whose replay is known to differ.
    @MainActor
    static func expectUnchangedByRestart(
        of node: TimelineTestNode, _ before: TimelineFacts, replayDiffersFor known: [String] = [],
        sourceLocation: SourceLocation = #_sourceLocation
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
        var expected = before
        var actual = after
        for id in known {
            withKnownIssue("Before a restart, replay leaves out text sent after a cancel (#1071, increment 4 of #1022).") {
                #expect(after.replays[id] == before.replays[id], sourceLocation: sourceLocation)
            }
            expected.replays[id] = nil
            actual.replays[id] = nil
        }
        #expect(actual.replays == expected.replays, "The restart changed a replay.", sourceLocation: sourceLocation)
        #expect(after.recovery == before.recovery, "The restart changed the Session recovery.", sourceLocation: sourceLocation)
        #expect(after.workspaces == before.workspaces, "The restart changed the Workspace diagnostics.", sourceLocation: sourceLocation)
        // Catches a fact that has no line above.
        #expect(actual == expected, "The restart changed the Timeline.", sourceLocation: sourceLocation)
    }
}

/// Polls until `met` is true, for at most 20 seconds.
@MainActor
private func wait(until what: Comment, _ met: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(20)
    while !met() {
        try #require(ContinuousClock.now < deadline, what)
        try await Task.sleep(for: .milliseconds(20))
    }
}

/// What one observer of a Turn has received from its live stream.
@MainActor
private final class TurnObserver {
    private(set) var updates: [TurnUpdate] = []
    private var reading: Task<Void, Never>?

    init(_ stream: AsyncThrowingStream<TurnUpdate, any Error>) {
        reading = Task { @MainActor in
            do {
                for try await update in stream { self.updates.append(update) }
            } catch {
                Issue.record(error, "The observer lost the Turn.")
            }
        }
    }

    /// Stops reading the stream.
    func stop() async {
        reading?.cancel()
        await reading?.value
    }
}

/// A Timeline reads the same after its Node restarted, and to an observer that comes
/// back during a Turn (#707). The Runtime is the deterministic ACP fixture.
@Suite("Timeline facts across a Node restart", .serialized)
@MainActor
struct TimelineFactsTests {
    /// Runs a Turn that waits and cancels it. The Runtime appends to `started` when it has the prompt.
    private static func runCancelledTurn(_ turns: GnosticTurnClient, _ timelineID: UUID, started: URL) async throws {
        let running = Task { @MainActor in
            try await turns.run(message: "[fixture:wait]", timelineID: timelineID, clientTurnID: "cancelled")
        }
        // The Runtime has the prompt, so it is the Runtime that confirms the cancel.
        try await wait(until: "The Runtime never got the prompt.") {
            FileManager.default.fileExists(atPath: started.path)
        }
        #expect(try await turns.cancel(timelineID: timelineID, clientTurnID: "cancelled"))
        _ = await running.result
    }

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
                try await Self.runCancelledTurn(turns, node.timelineID, started: started)
                return try await TimelineFacts.read(session, node.timelineID)
            }
            #expect(before.outcomes == [.cancelled])
            #expect(before.text(of: "cancelled", .prompt) == "[fixture:wait]")
            // The journal keeps what the Runtime sent after the cancel.
            #expect(before.text(of: "cancelled", .assistantText) == "late update")
            #expect(before.recovery == .init(state: .live, contextWasLost: false))
            // The live replay does not have that text. After a restart it comes from the journal.
            #expect(before.replays["cancelled"]?.text == "")
            try await TimelineFacts.expectUnchangedByRestart(of: node, before, replayDiffersFor: ["cancelled"])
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

    @Test(
        "replay after a restart equals history",
        .timeLimit(.minutes(2)),
        .enabled(
            if: ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"] != nil,
            "GNOSTIC_ACP_AGENT_FIXTURE is not set"
        )
    )
    func replayAfterRestart() async throws {
        let node = try TimelineTestNode(withTurnLog: true)
        let started = node.scratch.appendingPathComponent("prompt-started")
        let prompts = node.scratch.appendingPathComponent("prompt-texts")
        node.fixtureEnvironment["GNOSTIC_ACP_FIXTURE_PROMPT_STARTED_FILE"] = started.path
        node.fixtureEnvironment["GNOSTIC_ACP_FIXTURE_PROMPT_TEXT_FILE"] = prompts.path
        try await TimelineTestNode.run(node) { node in
            try await node.withSession { session in
                let turns = try session.turnClient(timeout: .seconds(30))
                _ = try await turns.run(message: "hello", timelineID: node.timelineID, clientTurnID: "completed")
                _ = try await turns.run(
                    message: "[fixture:long-chunk:12000]", timelineID: node.timelineID, clientTurnID: "long"
                )
                try await Self.runCancelledTurn(turns, node.timelineID, started: started)
                await #expect(throws: (any Error).self) {
                    try await turns.run(
                        message: "[fixture:refuse-after-progress]", timelineID: node.timelineID, clientTurnID: "failed"
                    )
                }
                // The Runtime never answers this prompt, and the Node stops while it waits.
                let cut = Task { @MainActor in
                    try await turns.run(
                        message: "[fixture:drop-prompt-response]", timelineID: node.timelineID, clientTurnID: "unknown"
                    )
                }
                try await wait(until: "The Runtime never got the prompt.") {
                    (try? String(contentsOf: prompts, encoding: .utf8))?.contains("drop-prompt-response") == true
                }
                await node.stop()
                _ = await cut.result
            }
            try await node.start()
            let after = try await node.withSession { try await TimelineFacts.read($0, node.timelineID) }

            #expect(after.outcomes == [.completed, .completed, .cancelled, .failed, .insertionUnknown])
            #expect(after.text(of: "completed", .assistantText) == "fixture reply: hello")
            #expect(after.text(of: "long", .assistantText).utf8.count >= 12_000)
            #expect(after.text(of: "cancelled", .assistantText) == "late update")
            // History keeps this text as the failed Turn's answer, against ADR 0019 section 2 (#1063).
            #expect(after.text(of: "failed", .assistantText) == "progress before refusal")
            #expect(after.text(of: "unknown", .assistantText) == "")
            // History records no reason code, so each code is what the Node reports.
            let ends: [(String, TurnUpdateKind, String?)] = [
                ("completed", .completion, nil),
                ("long", .completion, nil),
                ("cancelled", .cancellation, "cancelled"),
                ("failed", .error, "acpAgentFailure"),
                ("unknown", .error, "insertionUnknown"),
            ]
            for (id, kind, reasonCode) in ends {
                let expected = TimelineFacts.ReplayFacts(
                    text: after.text(of: id, .assistantText), kind: kind.rawValue, reasonCode: reasonCode
                )
                #expect(after.replays[id] == expected, "The replay of Turn \(id) differs from history.")
            }
            // The Turn that the stop cut has no read from before it, so a second restart compares it.
            try await TimelineFacts.expectUnchangedByRestart(of: node, after)
        }
    }

    @Test(
        "an observer that comes back during a Turn misses nothing and repeats nothing",
        .timeLimit(.minutes(2)),
        .enabled(
            if: ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"] != nil,
            "GNOSTIC_ACP_AGENT_FIXTURE is not set"
        )
    )
    func returningObserver() async throws {
        let node = try TimelineTestNode(withTurnLog: true)
        // A waiting Turn then sends text until it is cancelled, for at most 20 seconds.
        node.fixtureEnvironment["GNOSTIC_ACP_FIXTURE_PROMPT_PROGRESS_INTERVAL_MS"] = "100"
        try await TimelineTestNode.run(node) { node in
            try await node.withSession { starter in
                let turns = try starter.turnClient(timeout: .seconds(30))
                let stayed = TurnObserver(try await turns.updates(for: "watched", timelineID: node.timelineID))

                // The observer that leaves has its own session, which ends when it leaves.
                let (running, seen) = try await node.withSession { session in
                    let leaving = TurnObserver(try await session.turnClient()
                        .updates(for: "watched", timelineID: node.timelineID))
                    let running = Task { @MainActor in
                        try await turns.run(message: "[fixture:wait]", timelineID: node.timelineID, clientTurnID: "watched")
                    }
                    try await wait(until: "The observer got no text.") {
                        leaving.updates.filter(\.carriesAssistantText).count >= 3
                    }
                    await leaving.stop()
                    return (running, leaving.updates)
                }
                let cursor = try #require(seen.last?.sequence)
                try await wait(until: "The Runtime sent no more.") {
                    (stayed.updates.last?.sequence ?? 0) >= cursor + 3
                }

                try await node.withSession { session in
                    let joiner = try session.turnClient(timeout: .seconds(10))
                    // Subscribe before the replay, or an update between the two is lost.
                    let back = TurnObserver(try await joiner.updates(for: "watched", timelineID: node.timelineID))
                    let missed = try await TimelineFacts.replayedUpdates(
                        joiner, node.timelineID, "watched", after: cursor
                    )
                    let replayedTo = try #require(missed.last?.sequence)
                    #expect(missed.first?.sequence == cursor + 1)
                    try await wait(until: "Nothing live followed the replay.") {
                        (back.updates.last?.sequence ?? 0) > replayedTo
                    }
                    #expect(try await joiner.cancel(timelineID: node.timelineID, clientTurnID: "watched"))
                    try await wait(until: "An observer got no last update.") {
                        back.updates.last?.terminal == true && stayed.updates.last?.terminal == true
                    }

                    let returned = seen + missed + back.updates.filter { $0.sequence > replayedTo }
                    #expect(stayed.updates.map(\.sequence) == Array(1...stayed.updates.count))
                    #expect(returned.map(\.sequence) == stayed.updates.map(\.sequence))
                    #expect(TimelineFacts.text(of: returned) == TimelineFacts.text(of: stayed.updates))
                    #expect(returned == stayed.updates)
                }
                _ = await running.result
            }
        }
    }
}
