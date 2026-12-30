// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticProtocol
import Testing

@testable import GnosticCore

/// Production-seam coverage for what a Turn commits and what a restart or a
/// concurrent retry may do with it. The tests drive the real coordinator over
/// the Turn ledger and the Timeline journal.
@Suite("Turn commit seams")
struct TurnCommitSeamTests {
    private func makeDirectory(_ name: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent(name, isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    @Test("A failed completion releases capacity and never replays an uncommitted result", arguments: [false, true])
    func failedSettlementReleasesCapacity(streamedTerminal: Bool) async throws {
        let directory = makeDirectory("turn-failed-settlement-tests")
        defer { try? FileManager.default.removeItem(at: directory) }
        let eventLog = directory.appendingPathComponent("turn-events.jsonl")
        let timelineID = UUID(), runtimeID = UUID()
        let request = TurnRequest(message: "once", timelineID: timelineID, clientTurnID: "blocked")
        let journals = TimelineJournalStore(directoryURL: directory)
        let store = AscendantTurnUpdateStore(maxEntries: 1, identityCapacity: 1, timelineJournals: journals)
        try await store.enableDurability(at: eventLog)
        let coordinator = AscendantTurnCoordinator(ledger: store)
        let file = TimelineJournalStore.fileURL(for: timelineID, in: directory)
        let saved = directory.appendingPathComponent("saved")
        let unavailable = TurnError.replayUnavailable(timelineID: timelineID, clientTurnID: "blocked")

        await #expect(throws: unavailable) {
            _ = try await coordinator.execute(request, ascendantID: runtimeID) {
                try await store.append(timelineID: timelineID, clientTurnID: "blocked", kind: "assistant_text", text: "partial")
                if streamedTerminal {
                    try await store.append(timelineID: timelineID, clientTurnID: "blocked", kind: "completion", terminal: true)
                }
                // Break only the completion write, after admission and Runtime work.
                try FileManager.default.moveItem(at: file, to: saved)
                try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
                return "answer"
            }
        }
        try FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: saved, to: file)
        let log = try AppendOnlyEventLog<TurnEventRecord>(fileURL: eventLog).scan()
        for record in log.records {
            switch record.payload.event {
            case .outcome: Issue.record("A failed settlement left an outcome in the Turn log.")
            case .update(let update): #expect(!update.terminal)
            case .checkpoint(let snapshot): #expect(snapshot.outcome == nil && !snapshot.terminal)
            default: break
            }
        }

        func checkUnsettled(_ ledger: AscendantTurnUpdateStore, _ turns: AscendantTurnCoordinator) async throws {
            await #expect(throws: unavailable) {
                try await ledger.append(timelineID: timelineID, clientTurnID: "blocked", kind: "completion", terminal: true)
            }
            for cursor in [0, 1] {
                await #expect(throws: unavailable) {
                    _ = try await ledger.replay(timelineID: timelineID, clientTurnID: "blocked", afterSequence: cursor)
                }
            }
            await #expect(throws: TurnError.insertionUnknown(timelineID: timelineID, clientTurnID: "blocked")) {
                _ = try await turns.execute(request, ascendantID: runtimeID) {
                    Issue.record("An admitted prompt ran twice.")
                    return "duplicate"
                }
            }
            let conflict = try await ledger.replay(timelineID: timelineID, clientTurnID: "blocked", message: "different")
            #expect(conflict.conflict)
        }

        try await checkUnsettled(store, coordinator)
        let next = TurnRequest(message: "next", timelineID: UUID(), clientTurnID: "next")
        #expect(try await coordinator.execute(next, ascendantID: runtimeID) { "healthy" }.text == "healthy")
        try await checkUnsettled(store, coordinator)

        await store.finish()
        var terminals: [TurnUpdate] = []
        for await event in await store.events() where event.timelineID == timelineID && event.update.terminal {
            terminals.append(event.update)
        }
        #expect(terminals.map(\.sequence) == [TurnUpdate.observationLostSequence])
        #expect(terminals.first?.reasonCode == unavailable.reasonCode)
        #expect(terminals.first?.retryable == false)

        let records = try await journals.journal(for: timelineID).replay()
        #expect(!records.contains { if case .turnCompleted = $0.payload { true } else { false } })
        for recoverLog in [true, false] {
            let restarted = AscendantTurnUpdateStore(timelineJournals: TimelineJournalStore(directoryURL: directory))
            if recoverLog { try await restarted.enableDurability(at: eventLog) }
            try await checkUnsettled(restarted, AscendantTurnCoordinator(ledger: restarted))
        }
    }

    @Test("A recovered Runtime completion cannot settle an admission missing its Timeline outcome")
    func recoveredTerminalWithoutSettlement() async throws {
        let directory = makeDirectory("turn-recovered-terminal-tests")
        defer { try? FileManager.default.removeItem(at: directory) }
        let timelineID = UUID()
        let journals = TimelineJournalStore(directoryURL: directory)
        let writer = AscendantTurnUpdateStore(timelineJournals: journals)
        let id = try await writer.validatedClientTurnID("interrupted")
        _ = try await writer.admit(timelineID: timelineID, clientTurnID: id, message: "once")

        // Older writers could persist a Runtime terminal before settlement.
        let eventLog = directory.appendingPathComponent("turn-events.jsonl")
        let log = AscendantTurnUpdateStore()
        try await log.enableDurability(at: eventLog)
        try await log.start(timelineID: timelineID, clientTurnID: "interrupted", message: "once")
        try await log.append(timelineID: timelineID, clientTurnID: "interrupted", kind: "completion", terminal: true)

        let recovered = TimelineJournalStore(directoryURL: directory)
        let store = AscendantTurnUpdateStore(timelineJournals: recovered)
        try await store.enableDurability(at: eventLog)
        await #expect(throws: TurnError.replayUnavailable(timelineID: timelineID, clientTurnID: "interrupted")) {
            _ = try await store.replay(timelineID: timelineID, clientTurnID: "interrupted")
        }
        let missing = try await store.replay(timelineID: UUID(), clientTurnID: "unknown")
        #expect(missing.updates.isEmpty && !missing.terminal)
        #expect(try await recovered.timelineIDs() == [timelineID])
    }

    @Test("A Runtime terminal becomes visible only when the Timeline commits it")
    func durableTerminalWaitsForSettlement() async throws {
        let directory = makeDirectory("turn-terminal-settlement-tests")
        defer { try? FileManager.default.removeItem(at: directory) }
        let journals = TimelineJournalStore(directoryURL: directory)
        let store = AscendantTurnUpdateStore(timelineJournals: journals)
        let coordinator = AscendantTurnCoordinator(ledger: store)
        let timelineID = UUID()
        let request = TurnRequest(message: "once", timelineID: timelineID, clientTurnID: "bound")
        let id = try await store.validatedClientTurnID("bound")
        _ = try await coordinator.execute(request, ascendantID: UUID()) {
            await store.bindMessageID(timelineID: timelineID, clientTurnID: id, messageID: "message")
            try await store.append(
                timelineID: timelineID, clientTurnID: "bound", kind: "completion", terminal: true,
                reasonCode: TurnTerminalOutcome.endedUnspecified.rawValue
            )
            #expect(await store.hasBoundCompletion(timelineID: timelineID, clientTurnID: id))
            let pending = try await store.replay(timelineID: timelineID, clientTurnID: "bound")
            #expect(!pending.terminal && pending.updates.isEmpty)
            return ""
        }
        let replay = try await store.replay(timelineID: timelineID, clientTurnID: "bound")
        #expect(replay.updates.filter(\.terminal).map(\.reasonCode) == [TurnTerminalOutcome.endedUnspecified.rawValue])
        let last = try await journals.journal(for: timelineID).replay().last
        #expect(last?.payload == .turnCompleted(clientTurnID: "bound", outcome: .endedUnspecified, messageID: "message"))
    }

    @Test("a late terminal update cannot replace a committed Turn outcome, in process or after a restart")
    func lateTerminalUpdateKeepsTheCommittedOutcome() async throws {
        let directory = makeDirectory("turn-late-terminal-tests")
        let eventLog = directory.appendingPathComponent("turn-events.jsonl")
        let timelineID = UUID()
        let journals = TimelineJournalStore(directoryURL: directory.appendingPathComponent("journals"))
        let store = AscendantTurnUpdateStore(timelineJournals: journals)
        try await store.enableDurability(at: eventLog)
        let coordinator = AscendantTurnCoordinator(ledger: store)
        let request = TurnRequest(message: "hello", timelineID: timelineID, clientTurnID: "late-terminal-1")

        let first = try await coordinator.execute(request, ascendantID: UUID()) { "answer" }
        #expect(first.text == "answer")

        // The Runtime reports a cancelled `idle` after the Turn committed.
        let clientTurnID = try await store.validatedClientTurnID("late-terminal-1")
        _ = try await store.append(
            timelineID: timelineID, clientTurnID: clientTurnID, kind: "cancellation",
            text: "late", terminal: true, reasonCode: "cancelled"
        )
        try await TimelineJournalRecorder(journals: journals).appendTurnUpdate(
            sessionID: "session-late",
            update: TurnSessionUpdate(
                timelineID: timelineID, clientTurnID: "late-terminal-1", sequence: 99,
                update: .stateUpdate(.idle(stopReason: .cancelled, meta: nil)),
                terminal: true, terminalOutcome: .cancelled
            )
        )

        let retry = try await coordinator.execute(request, ascendantID: UUID()) {
            Issue.record("A committed Turn was dispatched again.")
            return "duplicate"
        }
        #expect(retry.text == "answer")
        #expect(retry.replayed)
        let terminals = await store.replay(timelineID: timelineID, clientTurnID: clientTurnID).updates.filter(\.terminal)
        #expect(terminals.count == 1)
        #expect(terminals.first?.kind == TurnUpdateKind.completion.rawValue)

        // A restart that recovers the event log answers the committed result.
        let restartedStore = AscendantTurnUpdateStore(timelineJournals: TimelineJournalStore(
            directoryURL: directory.appendingPathComponent("journals")
        ))
        try await restartedStore.enableDurability(at: eventLog)
        let restarted = try await AscendantTurnCoordinator(ledger: restartedStore)
            .execute(request, ascendantID: UUID()) {
                Issue.record("A restart dispatched a committed Turn.")
                return "duplicate"
            }
        #expect(restarted.text == "answer")

        // A restart that has only the Timeline journal holds the completion,
        // not the text. It reports the Turn unavailable, never cancelled.
        let journalOnly = AscendantTurnCoordinator(ledger: AscendantTurnUpdateStore(
            timelineJournals: TimelineJournalStore(directoryURL: directory.appendingPathComponent("journals"))
        ))
        do {
            _ = try await journalOnly.execute(request, ascendantID: UUID()) {
                Issue.record("A restart dispatched a committed Turn.")
                return "duplicate"
            }
            Issue.record("The journal-only restart returned a result it cannot hold.")
        } catch let error as TurnError {
            #expect(error.reasonCode == "replayUnavailable", "observed \(error.reasonCode)")
        }
    }

    @Test("concurrent replay and retry of an admitted Turn share recovery and never dispatch it")
    func concurrentReplayAndRetryShareRecovery() async throws {
        let directory = makeDirectory("turn-concurrent-recovery-tests")
        let dispatches = DispatchCount()
        let writerJournals = TimelineJournalStore(directoryURL: directory)
        let writer = AscendantTurnUpdateStore(timelineJournals: writerJournals)
        for index in 0..<16 {
            let timelineID = UUID()
            let clientTurnID = "concurrent-\(index)"
            let validated = try await writer.validatedClientTurnID(clientTurnID)
            #expect(try await writer.admit(timelineID: timelineID, clientTurnID: validated, message: "lost") == .new)

            // The restarted Node holds only the journal. A replay and several
            // retries of the admitted identity arrive together.
            let restartedStore = AscendantTurnUpdateStore(
                timelineJournals: TimelineJournalStore(directoryURL: directory)
            )
            let coordinator = AscendantTurnCoordinator(ledger: restartedStore)
            let request = TurnRequest(message: "lost", timelineID: timelineID, clientTurnID: clientTurnID)
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    await #expect(throws: TurnError.replayUnavailable(timelineID: timelineID, clientTurnID: clientTurnID)) {
                        _ = try await restartedStore.replay(timelineID: timelineID, clientTurnID: clientTurnID)
                    }
                }
                for _ in 0..<3 {
                    group.addTask {
                        do {
                            _ = try await coordinator.execute(request, ascendantID: UUID()) {
                                await dispatches.increment()
                                return "duplicate"
                            }
                            Issue.record("A retry of an admitted Turn returned a result.")
                        } catch let error as TurnError {
                            #expect(error.reasonCode == "insertionUnknown", "observed \(error.reasonCode)")
                        }
                    }
                }
                try await group.waitForAll()
            }
        }
        #expect(await dispatches.value == 0, "Recovery dispatched an admitted Turn.")
    }
}

private actor DispatchCount {
    private(set) var value = 0

    func increment() { value += 1 }
}
