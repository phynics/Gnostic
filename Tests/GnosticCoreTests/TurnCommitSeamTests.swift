// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticEventLog
import GnosticProtocol
import Testing

@_spi(RuntimeHost) @testable import GnosticCore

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

    @Test("a late terminal update cannot replace a committed Turn outcome, in process or after a restart")
    func lateTerminalUpdateKeepsTheCommittedOutcome() async throws {
        let directory = makeDirectory("turn-late-terminal-tests")
        let eventLog = directory.appendingPathComponent("turn-events.jsonl")
        let timelineID = UUID()
        let journals = TimelineJournalStore(directoryURL: directory.appendingPathComponent("journals"))
        let store = TurnUpdateStore(timelineJournals: journals)
        try await store.enableDurability(at: eventLog)
        let coordinator = TurnCoordinator(ledger: store)
        let request = TurnRequest(message: "hello", timelineID: timelineID, clientTurnID: "late-terminal-1")

        let first = try await coordinator.execute(request, runtimeInstanceID: UUID()) { "answer" }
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

        let retry = try await coordinator.execute(request, runtimeInstanceID: UUID()) {
            Issue.record("A committed Turn was dispatched again.")
            return "duplicate"
        }
        #expect(retry.text == "answer")
        #expect(retry.replayed)
        let terminals = await store.replay(timelineID: timelineID, clientTurnID: clientTurnID).updates.filter(\.terminal)
        #expect(terminals.count == 1)
        #expect(terminals.first?.kind == TurnUpdateKind.completion.rawValue)

        // A restart that recovers the event log answers the committed result.
        let restartedStore = TurnUpdateStore(timelineJournals: TimelineJournalStore(
            directoryURL: directory.appendingPathComponent("journals")
        ))
        try await restartedStore.enableDurability(at: eventLog)
        let restarted = try await TurnCoordinator(ledger: restartedStore)
            .execute(request, runtimeInstanceID: UUID()) {
                Issue.record("A restart dispatched a committed Turn.")
                return "duplicate"
            }
        #expect(restarted.text == "answer")

        // A restart that has only the Timeline journal holds the completion,
        // not the text. It reports the Turn unavailable, never cancelled.
        let journalOnly = TurnCoordinator(ledger: TurnUpdateStore(
            timelineJournals: TimelineJournalStore(directoryURL: directory.appendingPathComponent("journals"))
        ))
        do {
            _ = try await journalOnly.execute(request, runtimeInstanceID: UUID()) {
                Issue.record("A restart dispatched a committed Turn.")
                return "duplicate"
            }
            Issue.record("The journal-only restart returned a result it cannot hold.")
        } catch let error as TurnError {
            #expect(error.reasonCode == "replayUnavailable", "observed \(error.reasonCode)")
        }
    }

    @Test("the final update follows the end record")
    func finalUpdateFollowsTheEndRecord() async throws {
        let directory = makeDirectory("turn-held-final-tests")
        let timelineID = UUID()
        let journals = TimelineJournalStore(directoryURL: directory)
        let store = TurnUpdateStore(timelineJournals: journals)
        let eventLog = directory.appendingPathComponent("turn-events.jsonl")
        try await store.enableDurability(at: eventLog)
        let events = await store.events()
        let clientTurnID = try await store.validatedClientTurnID("held-final-1")
        let request = TurnRequest(message: "hello", timelineID: timelineID, clientTurnID: "held-final-1")

        _ = try await TurnCoordinator(ledger: store).execute(request, runtimeInstanceID: UUID()) {
            await store.holdFinalUpdate(
                timelineID: timelineID, clientTurnID: clientTurnID,
                RuntimeBackendUpdate(
                    kind: .completion, terminal: true,
                    reasonCode: TurnTerminalOutcome.endedUnspecified.rawValue
                )
            )
            let held = await store.replay(timelineID: timelineID, clientTurnID: clientTurnID)
            #expect(held.updates.isEmpty)
            #expect(!held.terminal)
            return "answer"
        }

        let ends = try await journals.journal(for: timelineID).replay().compactMap { record -> TurnTerminalOutcome? in
            if case let .turnCompleted(_, outcome, _, _) = record.payload { return outcome }
            return nil
        }
        #expect(ends == [.endedUnspecified])
        var logged: [TurnEventKind] = []
        try DurableReplayJournal<TurnEventRecord>(fileURL: eventLog).recover { logged.append($0.event) }
        let outcomeIndex = try #require(logged.firstIndex {
            if case .outcome = $0 { true } else { false }
        })
        let finalIndex = try #require(logged.firstIndex {
            if case let .update(update) = $0 { update.terminal } else { false }
        })
        #expect(outcomeIndex < finalIndex)
        await store.finish()
        var published: [TurnUpdate] = []
        for await event in events { published.append(event.update) }
        // The backend sent its own completion, so no assistant text is added.
        #expect(published.map(\.kind) == [TurnUpdateKind.completion.rawValue])
        #expect(published.first?.reasonCode == TurnTerminalOutcome.endedUnspecified.rawValue)
        #expect(published.first?.sequence == 1)
    }

    @Test("a held final update that disagrees with the outcome is not published")
    func heldFinalUpdateThatDisagreesIsReplaced() async throws {
        let directory = makeDirectory("turn-held-disagrees-tests")
        let timelineID = UUID()
        let store = TurnUpdateStore(timelineJournals: TimelineJournalStore(directoryURL: directory))
        let clientTurnID = try await store.validatedClientTurnID("held-disagrees-1")
        let request = TurnRequest(message: "hello", timelineID: timelineID, clientTurnID: "held-disagrees-1")

        await #expect(throws: TurnError.cancelled(timelineID: timelineID, clientTurnID: "held-disagrees-1")) {
            _ = try await TurnCoordinator(ledger: store).execute(request, runtimeInstanceID: UUID()) {
                await store.holdFinalUpdate(
                    timelineID: timelineID, clientTurnID: clientTurnID,
                    RuntimeBackendUpdate(kind: .completion, terminal: true)
                )
                throw CancellationError()
            }
        }

        let finals = await store.replay(timelineID: timelineID, clientTurnID: clientTurnID).updates.filter(\.terminal)
        #expect(finals.map(\.kind) == [TurnUpdateKind.cancellation.rawValue])
    }

    @Test("without Timeline journals a success that the Turn event log cannot store fails the Turn",
          arguments: [false, true])
    func unstoredOutcomeWithoutJournals(cancels: Bool) async throws {
        let directory = makeDirectory("turn-log-only-tests")
        defer { try? FileManager.default.removeItem(at: directory) }
        let eventLog = directory.appendingPathComponent("turn-events.jsonl")
        let saved = directory.appendingPathComponent("saved")
        let store = TurnUpdateStore()
        try await store.enableDurability(at: eventLog)
        let events = await store.events()
        let coordinator = TurnCoordinator(ledger: store)
        let timelineID = UUID()
        let clientTurnID = try await store.validatedClientTurnID("log-only-1")
        let request = TurnRequest(message: "hello", timelineID: timelineID, clientTurnID: "log-only-1")
        let unknown = TurnError.insertionUnknown(timelineID: timelineID, clientTurnID: "log-only-1")
        // A Turn that failed already keeps its own error.
        let expected = cancels ? TurnError.cancelled(timelineID: timelineID, clientTurnID: "log-only-1") : unknown

        await #expect(throws: expected) {
            _ = try await coordinator.execute(request, runtimeInstanceID: UUID()) {
                await store.holdFinalUpdate(
                    timelineID: timelineID, clientTurnID: clientTurnID,
                    RuntimeBackendUpdate(kind: .completion, terminal: true)
                )
                // A folder in the place of the log fails every later write.
                try FileManager.default.moveItem(at: eventLog, to: saved)
                try FileManager.default.createDirectory(at: eventLog, withIntermediateDirectories: false)
                if cancels { throw CancellationError() }
                return "lost"
            }
        }
        await #expect(throws: expected) {
            _ = try await coordinator.execute(request, runtimeInstanceID: UUID()) {
                Issue.record("An admitted Turn ran twice")
                return "unexpected"
            }
        }
        await store.finish()
        var finals: [TurnUpdate] = []
        for await event in events where event.update.terminal { finals.append(event.update) }
        #expect(finals.map(\.reasonCode) == [expected.reasonCode])

        // A restarted Node has only the admission.
        try FileManager.default.removeItem(at: eventLog)
        try FileManager.default.moveItem(at: saved, to: eventLog)
        let restarted = TurnUpdateStore()
        try await restarted.enableDurability(at: eventLog)
        await #expect(throws: unknown) {
            _ = try await TurnCoordinator(ledger: restarted).execute(request, runtimeInstanceID: UUID()) {
                Issue.record("A restart dispatched an admitted Turn.")
                return "unexpected"
            }
        }
    }

    @Test("a backend's completion is not published or logged before the end record")
    @MainActor
    func backendCompletionWaitsForTheEndRecord() async throws {
        let directory = makeDirectory("turn-end-order-tests")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let eventLog = directory.appendingPathComponent("turn-events.jsonl")
        let journalDirectory = directory.appendingPathComponent("journals")
        let timelineID = UUID()
        let runtimeInstanceID = UUID()
        let nodeID = UUID()
        let journalFile = TimelineJournalStore.fileURL(
            for: timelineID, in: TimelineJournalStore.nodeDirectory(for: nodeID, in: journalDirectory)
        )
        let observed = AtCompletion()
        var adapters = NodeRuntimeAdapters.default
        adapters.runtimeInstances.registerBackend(kind: "example-echo") { runtimeInstance, _, _, timelines in
            let backend = EchoRuntimeBackend(runtimeInstance: runtimeInstance, timelines: timelines)
            backend.onCompletion = {
                observed.journal = try? String(contentsOf: journalFile, encoding: .utf8)
                observed.eventLog = try? String(contentsOf: eventLog, encoding: .utf8)
            }
            return backend
        }
        let manifest = NodeManifest(
            broker: .init(host: "127.0.0.1", port: 1883, namespace: "turn-end-order-\(timelineID)"),
            node: .init(id: nodeID),
            runtimeInstances: [.init(
                id: runtimeInstanceID, name: "Echo", defaultTimelineID: timelineID, kind: "example-echo"
            )],
            timelines: [.init(id: timelineID, title: "Order", runtimeInstanceID: runtimeInstanceID)]
        )
        let runtime = try await NodeRuntime(
            plan: manifest.compileLaunchPlan(), adapters: adapters,
            turnLogURL: eventLog, timelineJournalDirectory: journalDirectory
        )
        try await runtime.start()
        do {
            _ = try await runtime.turn(.init(message: "go", timelineID: timelineID, clientTurnID: "order-1"))
        } catch {
            await runtime.shutdown()
            throw error
        }
        await runtime.shutdown()

        let journalAtCompletion = try #require(observed.journal)
        let logAtCompletion = try #require(observed.eventLog)
        #expect(!journalAtCompletion.contains("turnCompleted"))
        #expect(!logAtCompletion.contains(#""terminal":true"#), "The log had the final update before the end record.")
        #expect(try String(contentsOf: journalFile, encoding: .utf8).contains("turnCompleted"))
        #expect(try String(contentsOf: eventLog, encoding: .utf8).contains(#""terminal":true"#))
    }

    @Test("concurrent replay and retry of an admitted Turn share recovery and never dispatch it")
    func concurrentReplayAndRetryShareRecovery() async throws {
        let directory = makeDirectory("turn-concurrent-recovery-tests")
        let dispatches = DispatchCount()
        let writerJournals = TimelineJournalStore(directoryURL: directory)
        let writer = TurnUpdateStore(timelineJournals: writerJournals)
        for index in 0..<16 {
            let timelineID = UUID()
            let clientTurnID = "concurrent-\(index)"
            let validated = try await writer.validatedClientTurnID(clientTurnID)
            #expect(try await writer.admit(timelineID: timelineID, clientTurnID: validated, message: "lost") == .new)

            // The restarted Node holds only the journal. A replay and several
            // retries of the admitted identity arrive together.
            let restartedStore = TurnUpdateStore(
                timelineJournals: TimelineJournalStore(directoryURL: directory)
            )
            let coordinator = TurnCoordinator(ledger: restartedStore)
            let request = TurnRequest(message: "lost", timelineID: timelineID, clientTurnID: clientTurnID)
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    _ = try await restartedStore.replay(timelineID: timelineID, clientTurnID: clientTurnID)
                }
                for _ in 0..<3 {
                    group.addTask {
                        do {
                            _ = try await coordinator.execute(request, runtimeInstanceID: UUID()) {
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

@MainActor
private final class AtCompletion {
    var journal: String?
    var eventLog: String?
}

private actor DispatchCount {
    private(set) var value = 0

    func increment() { value += 1 }
}
