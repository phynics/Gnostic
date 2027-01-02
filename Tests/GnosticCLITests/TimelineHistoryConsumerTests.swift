// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticClient
import GnosticCore
import GnosticProtocol
import Testing

/// A consumer reads a Timeline's history from a real Node over the broker (#672),
/// and the text it reads equals the text it saw live (#707). The Runtime is the
/// deterministic ACP fixture.
@Suite("Timeline history over a consumer session", .serialized)
@MainActor
struct TimelineHistoryConsumerTests {
    private static func text(
        _ entries: [TimelineHistoryEntry], of clientTurnID: String, _ kind: TimelineHistoryEntryKind
    ) -> String {
        entries.filter { $0.clientTurnID == clientTurnID && $0.entryKind == kind }.compactMap(\.text).joined()
    }

    /// The assistant text `turn.replay` holds for a Turn, drained page by page.
    private static func replayedText(_ client: GnosticTurnClient, _ timelineID: UUID, _ clientTurnID: String) async throws -> String {
        var text = ""
        var after: Int? = 0
        while let sequence = after {
            let replay = try await client.replay(timelineID: timelineID, clientTurnID: clientTurnID, afterSequence: sequence)
            text += replay.updates.filter(\.carriesAssistantText).compactMap(\.text).joined()
            after = replay.nextSequence
        }
        return text
    }

    @Test(
        "history equals what the consumer saw live, before and after the Node restarts",
        .timeLimit(.minutes(2)),
        .enabled(
            if: ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"] != nil,
            "GNOSTIC_ACP_AGENT_FIXTURE is not set"
        )
    )
    func historyMatchesLiveAcrossRestart() async throws {
        try await TimelineTestNode.run(TimelineTestNode()) { node in
            let prompts = [
                ("short", "hello"),
                ("long", "[fixture:long-chunk:12000]"),
                ("whole-message", "[fixture:agent-message] again"),
                // Text that doubles in JSON, so a page crosses the broker at its size limit.
                ("escaped", String(repeating: "\"/\\", count: 250)),
                ("unspecified", "[fixture:idle-without-stop-reason]"),
            ]
            let before = try await node.withSession { session in
                let turns = try session.turnClient(timeout: .seconds(30))
                var live: [String: String] = [:]
                for (id, prompt) in prompts {
                    _ = try await turns.run(message: prompt, timelineID: node.timelineID, clientTurnID: id)
                    live[id] = try await Self.replayedText(turns, node.timelineID, id)
                }
                let entries = try await TimelineTestNode.history(session, node.timelineID)
                #expect(entries.filter { $0.entryKind == .outcome }.map(\.outcome)
                    == [.completed, .completed, .completed, .completed, .endedUnspecified])
                for (id, prompt) in prompts {
                    #expect(Self.text(entries, of: id, .prompt) == prompt)
                    let text = Self.text(entries, of: id, .assistantText)
                    #expect(!text.isEmpty)
                    #expect(text == live[id], "Turn \(id) reads differently from history.")
                }
                // A Node with a journal needs an identifier, so the client makes one.
                let unnamed = try await turns.run(message: "no identifier", timelineID: node.timelineID)
                #expect(UUID(uuidString: unnamed.clientTurnID ?? "") != nil)
                return try await TimelineTestNode.history(session, node.timelineID)
            }

            await node.stop()
            try await node.start()
            let after = try await node.withSession { try await TimelineTestNode.history($0, node.timelineID) }
            #expect(after == before, "The restart changed the history.")
        }
    }

    /// The `reasonCode` on the wire of a Turn's outcome entry.
    private static func reason(_ entries: [TimelineHistoryEntry], of clientTurnID: String) throws -> String? {
        let entry = try #require(entries.first { $0.clientTurnID == clientTurnID && $0.entryKind == .outcome })
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(entry)) as? [String: Any]
        return object?["reasonCode"] as? String
    }

    private struct ReasonedTurn: Sendable {
        let id: String
        let prompt: String
        let reasonCode: String
        let fails: Bool
    }

    /// The reason of the last update of a Turn's replay.
    private static func replayedReason(_ client: GnosticTurnClient, _ timelineID: UUID, _ clientTurnID: String) async throws -> String? {
        let replay = try await client.replay(timelineID: timelineID, clientTurnID: clientTurnID)
        #expect(replay.terminal, "\(clientTurnID)")
        return replay.updates.last(where: \.terminal)?.reasonCode
    }

    /// The last update that a live observer gets, within 30 seconds.
    private static func liveEnd(of updates: AsyncThrowingStream<TurnUpdate, any Error>) async throws -> TurnUpdate? {
        let observed = Task {
            for try await update in updates where update.terminal { return Optional(update) }
            return nil
        }
        let timeout = Task {
            try await Task.sleep(for: .seconds(30))
            observed.cancel()
        }
        defer {
            timeout.cancel()
            observed.cancel()
        }
        return try await withTaskCancellationHandler { try await observed.value } onCancel: { observed.cancel() }
    }

    /// The answer of the call that ran the Turn, or of a repeat of it.
    private static func check(
        _ call: () async throws -> TurnResult, of turn: ReasonedTurn, replayed: Bool
    ) async {
        do {
            let result = try await call()
            #expect(!turn.fails, "\(turn.id)")
            #expect(result.text == "fixture reply: \(turn.prompt)", "\(turn.id)")
            #expect(result.replayed == replayed, "\(turn.id)")
        } catch let GnosticClientError.callFailed(reasonCode, _, _, _) {
            #expect(turn.fails, "\(turn.id)")
            #expect(reasonCode == turn.reasonCode, "\(turn.id)")
        } catch {
            Issue.record("\(turn.id): \(error)")
        }
    }

    @Test(
        "the reason of a Turn's end is the same live, in a replay, in history, and after a restart",
        .timeLimit(.minutes(2)),
        .enabled(
            if: ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"] != nil,
            "GNOSTIC_ACP_AGENT_FIXTURE is not set"
        )
    )
    func reasonSurvivesARestart() async throws {
        let turnsToRun = [
            ReasonedTurn(id: "limit", prompt: "[fixture:max-tokens]", reasonCode: "maxTokens", fails: false),
            ReasonedTurn(id: "requests", prompt: "[fixture:max-turn-requests]", reasonCode: "maxTurnRequests", fails: false),
            ReasonedTurn(id: "refused", prompt: "[fixture:refusal]", reasonCode: "refusal", fails: true),
        ]
        try await TimelineTestNode.run(TimelineTestNode()) { node in
            let id = node.timelineID
            let before = try await node.withSession { session in
                let turns = try session.turnClient(timeout: .seconds(30))
                let provider = try #require(await session.networkObjects().first { $0.objectID == id }?.providerID)
                for turn in turnsToRun {
                    let updates = try await turns.updates(for: turn.id, timelineID: id, providerID: provider)
                    let running = Task { @MainActor in
                        try await turns.run(message: turn.prompt, timelineID: id, clientTurnID: turn.id)
                    }
                    defer { running.cancel() }
                    let live = try await Self.liveEnd(of: updates)
                    #expect(live?.reasonCode == turn.reasonCode, "\(turn.id)")
                    #expect(live?.updateKind == (turn.fails ? .error : .completion), "\(turn.id)")
                    await Self.check({ try await running.value }, of: turn, replayed: false)
                    #expect(try await Self.replayedReason(turns, id, turn.id) == turn.reasonCode)
                    await Self.check(
                        { try await turns.run(message: turn.prompt, timelineID: id, clientTurnID: turn.id) },
                        of: turn, replayed: true
                    )
                }
                let entries = try await TimelineTestNode.history(session, id)
                #expect(entries.filter { $0.entryKind == .outcome }.map(\.outcome) == [.completed, .completed, .failed])
                for turn in turnsToRun {
                    #expect(try Self.reason(entries, of: turn.id) == turn.reasonCode, "\(turn.id)")
                }
                return entries
            }

            await node.stop()
            try await node.start()
            try await node.withSession { session in
                let after = try await TimelineTestNode.history(session, id)
                #expect(after == before, "The restart changed the history.")
                let turns = try session.turnClient(timeout: .seconds(30))
                for turn in turnsToRun {
                    #expect(try Self.reason(after, of: turn.id) == turn.reasonCode, "\(turn.id)")
                    #expect(try await Self.replayedReason(turns, id, turn.id) == turn.reasonCode)
                    await Self.check(
                        { try await turns.run(message: turn.prompt, timelineID: id, clientTurnID: turn.id) },
                        of: turn, replayed: true
                    )
                }
            }
        }
    }

    @Test(
        "a start of the Node writes nothing to the journal of a Timeline that is not used",
        .timeLimit(.minutes(2)),
        .enabled(
            if: ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"] != nil,
            "GNOSTIC_ACP_AGENT_FIXTURE is not set"
        )
    )
    func restartLeavesAnUnusedJournalAlone() async throws {
        try await TimelineTestNode.run(TimelineTestNode(extraTimelines: 1)) { node in
            let journals = node.scratch.appendingPathComponent("timeline-journals")
            func journal(of timelineID: UUID) throws -> Data {
                let name = TimelineJournalStore.fileURL(for: timelineID, in: journals).lastPathComponent
                let files = try #require(FileManager.default.enumerator(atPath: journals.path)).compactMap { $0 as? String }
                return try Data(contentsOf: journals.appendingPathComponent(try #require(files.first { $0.hasSuffix(name) })))
            }
            let unused = node.timelineIDs[0]
            // The first start opens a Session for each Timeline, so the second has none to open.
            try #require(String(decoding: try journal(of: unused), as: UTF8.self).contains("sessionTransition"))
            // Only the journal has this title. The manifest has another.
            try await node.withSession { session in
                _ = try await session.timelineClient(timeout: .seconds(5)).update(timelineID: unused, title: "Renamed")
            }
            await node.stop()
            let unusedBefore = try journal(of: unused)
            let usedBefore = try journal(of: node.timelineID)

            try await node.start()
            try await node.withSession { session in
                let rows = try await session.timelineClient(timeout: .seconds(5)).list()
                #expect(rows.first { $0.timelineID == unused }?.title == "Renamed")
                _ = try await TimelineTestNode.history(session, unused)
            }
            #expect(try journal(of: unused) == unusedBefore, "The start wrote to an unused Timeline.")
            #expect(try journal(of: node.timelineID) == usedBefore, "The start wrote to a Timeline before its use.")
            try await node.withSession { session in
                _ = try await session.turnClient(timeout: .seconds(30))
                    .run(message: "hello", timelineID: node.timelineID, clientTurnID: "used")
            }
            await node.stop()

            #expect(try journal(of: unused) == unusedBefore)
            let used = try journal(of: node.timelineID)
            #expect(used.starts(with: usedBefore))
            #expect(String(decoding: used.dropFirst(usedBefore.count), as: UTF8.self).contains("replayEpochStarted"))
        }
    }

    @Test(
        "a late client finds a waiting Turn beyond the first list page",
        .timeLimit(.minutes(2)),
        .enabled(if: ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"] != nil)
    )
    func listsPendingPermission() async throws {
        try await TimelineTestNode.run(TimelineTestNode(extraTimelines: GnosticWirePayload.maximumListItems)) { node in
            try await node.withSession { starter in
                let turns = try starter.turnClient(timeout: .seconds(10))
                let id = node.timelineID
                let provider = try #require(await starter.networkObjects().first { $0.objectID == id }?.providerID)
                let updates = try await turns.updates(for: "asking", timelineID: id, providerID: provider)
                let running = Task { @MainActor in
                    try await turns.run(
                        message: "[fixture:permission] [fixture:wait-after-permission]",
                        timelineID: id, clientTurnID: "asking"
                    )
                }
                for try await update in updates {
                    guard let permission = update.permissionState, permission.permissionStatus == .pending else { continue }
                    try await node.withSession { joiner in
                        let timelines = try joiner.timelineClient(timeout: .seconds(5))
                        let rows = try await timelines.list(providerID: provider)
                        #expect(rows.map(\.timelineID) == node.timelineIDs)
                        #expect(rows.last?.activity == .waiting)
                        #expect(rows.dropLast().allSatisfy { $0.activity == .idle })
                        #expect(try await timelines.status(timelineID: id).activity == nil)
                        #expect(rows.dropLast().allSatisfy { $0.activeClientTurnID == nil })
                        // The row leads to the pending request. No history is read.
                        let turnID = try #require(rows.last?.activeClientTurnID)
                        let joined = try joiner.turnClient(timeout: .seconds(10))
                        let live = try await joined.updates(for: turnID, timelineID: id, providerID: provider)
                        let replay = try await joined.replay(timelineID: id, clientTurnID: turnID, providerID: provider)
                        let pending = try #require(replay.updates.compactMap(\.permissionState)
                            .first { $0.permissionStatus == .pending })
                        try joined.respond(to: .init(
                            correlationID: pending.correlationID, timelineID: id, clientTurnID: turnID, approved: true
                        ), providerID: provider)
                        // A one-way answer is only confirmed by the resolution.
                        var selected = false
                        for try await next in live where next.permissionState?.permissionStatus == .selected {
                            selected = true
                            break
                        }
                        try #require(selected)
                        let resumed = try await timelines.list(providerID: provider).last
                        #expect(resumed?.activity == .running)
                        #expect(resumed?.activeClientTurnID == turnID)
                        #expect(try await joined.cancel(timelineID: id, clientTurnID: turnID))
                        _ = await running.result
                        let settled = try await timelines.list(providerID: provider).last
                        #expect(settled?.activity == .idle)
                        #expect(settled?.activeClientTurnID == nil)
                    }
                    return
                }
                Issue.record("The fixture ended without requesting permission.")
            }
        }
    }

    @Test(
        "a consumer that joins during a Turn reads its prompt, cancels it by ID, and reads an end that survives a restart",
        .timeLimit(.minutes(2)),
        .enabled(
            if: ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"] != nil,
            "GNOSTIC_ACP_AGENT_FIXTURE is not set"
        )
    )
    func joinsRunningTurnAndCancels() async throws {
        try await TimelineTestNode.run(TimelineTestNode()) { node in
            let before = try await node.withSession { starter in
                let running = Task { @MainActor in
                    try await starter.turnClient(timeout: .seconds(30))
                        .run(message: "[fixture:wait] cancel me", timelineID: node.timelineID, clientTurnID: "waiting")
                }
                return try await node.withSession { joiner in
                    let timelines = try joiner.timelineClient(timeout: .seconds(5))
                    var page = try await timelines.history(timelineID: node.timelineID)
                    let deadline = ContinuousClock.now + .seconds(20)
                    while page.entries.isEmpty, ContinuousClock.now < deadline {
                        try await Task.sleep(for: .milliseconds(50))
                        page = try await timelines.history(timelineID: node.timelineID)
                    }
                    let entry = try #require(page.entries.last)
                    #expect(entry.text == "[fixture:wait] cancel me")
                    #expect(entry.turnIsRunning)
                    #expect(try await timelines.list().first?.activity == .running)

                    let turns = try joiner.turnClient(timeout: .seconds(10))
                    #expect(try await turns.cancel(timelineID: node.timelineID, clientTurnID: entry.clientTurnID))
                    _ = await running.result

                    let end = try await timelines.history(
                        timelineID: node.timelineID, from: .after(cursor: try #require(page.endCursor))
                    )
                    #expect(end.entries.last?.outcome == .cancelled)
                    #expect(end.entries.allSatisfy { $0.clientTurnID == entry.clientTurnID })
                    return try await TimelineTestNode.history(joiner, node.timelineID)
                }
            }

            await node.stop()
            try await node.start()
            let after = try await node.withSession { session in
                #expect(try await session.timelineClient().list().first?.activity == .idle)
                return try await TimelineTestNode.history(session, node.timelineID)
            }
            #expect(after == before, "The restart changed a cancelled Turn's history.")
        }
    }

    @Test(
        "a Timeline the Node does not own, and a Node without a journal, answer with structured errors",
        .timeLimit(.minutes(1)),
        .enabled(
            if: ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"] != nil,
            "GNOSTIC_ACP_AGENT_FIXTURE is not set"
        )
    )
    func reportsStructuredErrors() async throws {
        try await TimelineTestNode.run(TimelineTestNode()) { node in
            let unknown = UUID()
            try await node.withSession { session in
                let client = try session.timelineClient(timeout: .seconds(5))
                let provider = try #require(await session.networkObjects().first { $0.objectID == node.timelineID }?.providerID)
                await expectRefusal("missingTimeline", 404) { try await client.history(timelineID: unknown, providerID: provider) }
                await expectRefusal("historyCursorInvalid", 410) { try await client.history(timelineID: node.timelineID, from: .after(cursor: "stale")) }
            }
            let journals = node.scratch.appendingPathComponent("timeline-journals")
            let files = try #require(FileManager.default.enumerator(atPath: journals.path)).compactMap { $0 as? String }
            #expect(!files.contains { $0.contains(unknown.uuidString.lowercased()) }, "A rejected read created a journal.")

            await node.stop()
            try await node.start(withJournal: false)
            try await node.withSession { session in
                await expectRefusal("timelineHistoryUnavailable", 501) { try await session.timelineClient(timeout: .seconds(5)).history(timelineID: node.timelineID) }
            }
        }
    }
}
