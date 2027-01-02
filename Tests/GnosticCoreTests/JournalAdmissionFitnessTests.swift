// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticACPWire
@testable import GnosticCore
import Testing

@Suite("Journal-backed Turn admission capacity invariants")
struct JournalAdmissionFitnessTests {
    private static func makeTempDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("gnostic-admission-fitness-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private static func admittedIDs(in journals: TimelineJournalStore, timelineID: UUID) async throws -> [String] {
        let journal = try await journals.journal(for: timelineID)
        return try await journal.replay().compactMap { record -> String? in
            if case let .turnAdmitted(id, _, _, _, _, _) = record.payload { return id }
            return nil
        }
    }

    @Test("Definite identity-capacity rejection leaves no durable admission and does not poison retry")
    func identityCapacityRejectionLeavesNoDurableAdmissionAndDoesNotPoisonRetry() async throws {
        let directory = try Self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let journals = TimelineJournalStore(directoryURL: directory)
        let ledger = TurnUpdateStore(identityCapacity: 1, timelineJournals: journals)
        let coordinator = TurnCoordinator(ledger: ledger)
        let timelineID = UUID()
        let runtimeID = UUID()
        let existing = TurnRequest(message: "first", timelineID: UUID(), clientTurnID: "first")
        let rejected = TurnRequest(message: "second", timelineID: timelineID, clientTurnID: "second")

        // Only a running Turn holds the one identity slot; a finished one gives it up.
        let (started, startedContinuation) = AsyncStream<Void>.makeStream()
        let (release, releaseContinuation) = AsyncStream<Void>.makeStream()
        let running = Task {
            try await coordinator.execute(existing, runtimeInstanceID: runtimeID) {
                startedContinuation.finish()
                for await _ in release {}
                return "first result"
            }
        }
        for await _ in started {}
        await #expect(throws: TurnError.capacityExceeded(timelineID: timelineID, clientTurnID: "second")) {
            _ = try await coordinator.execute(rejected, runtimeInstanceID: runtimeID) {
                Issue.record("A definitively rejected Turn dispatched")
                return "unexpected result"
            }
        }

        releaseContinuation.finish()
        #expect(try await running.value.text == "first result")
        let admitted = try await Self.admittedIDs(in: journals, timelineID: timelineID)
        #expect(admitted == [], "Journal admissions after identity-capacity rejection: \(admitted)")

        // After restart with room in the ledger, retrying the previously rejected ID
        // must execute cleanly rather than failing with insertionUnknown.
        let restartedJournals = TimelineJournalStore(directoryURL: directory)
        let restartedLedger = TurnUpdateStore(identityCapacity: 2, timelineJournals: restartedJournals)
        let restartedCoordinator = TurnCoordinator(ledger: restartedLedger)
        let retryResult = try await restartedCoordinator.execute(rejected, runtimeInstanceID: runtimeID) {
            "second result"
        }
        #expect(retryResult.text == "second result")
        #expect(retryResult.replayed == false)
    }

    @Test("The number of finished Turns never stops a Node from taking a new one, also after a restart")
    func finishedTurnsDoNotUseUpCapacity() async throws {
        let directory = try Self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let eventLog = directory.appendingPathComponent("turn-events.jsonl")
        let timelineID = UUID(), runtimeID = UUID()
        func request(_ index: Int, message: String? = nil) -> TurnRequest {
            TurnRequest(message: message ?? "prompt \(index)", timelineID: timelineID, clientTurnID: "turn-\(index)")
        }

        for process in 0..<3 {
            let journals = TimelineJournalStore(directoryURL: directory.appendingPathComponent("timelines"))
            let ledger = TurnUpdateStore(maxEntries: 3, identityCapacity: 4, timelineJournals: journals)
            try await ledger.enableDurability(at: eventLog)
            let coordinator = TurnCoordinator(ledger: ledger)
            for index in (process * 10)..<(process * 10 + 10) {
                let result = try await coordinator.execute(request(index), runtimeInstanceID: runtimeID) { "answer \(index)" }
                #expect(result.text == "answer \(index)")
            }
            #expect(await coordinator.retainedIdentityCount <= 4)
            // An identity that left memory still never reruns.
            await #expect(throws: TurnError.replayUnavailable(timelineID: timelineID, clientTurnID: "turn-0")) {
                _ = try await coordinator.execute(request(0), runtimeInstanceID: runtimeID) { "ran again" }
            }
            await #expect(throws: TurnError.conflict(timelineID: timelineID, clientTurnID: "turn-0")) {
                _ = try await coordinator.execute(request(0, message: "changed"), runtimeInstanceID: runtimeID) { "ran again" }
            }
        }
    }

    @Test("Turns that a crash interrupted do not hold active slots after a restart")
    func interruptedTurnsDoNotHoldActiveSlots() async throws {
        let directory = try Self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let eventLog = directory.appendingPathComponent("turn-events.jsonl")
        let timelines = (0..<6).map { _ in UUID() }
        do {
            let journals = TimelineJournalStore(directoryURL: directory.appendingPathComponent("timelines"))
            let ledger = TurnUpdateStore(timelineJournals: journals)
            try await ledger.enableDurability(at: eventLog)
            // Admitted, and then the process ends before any outcome.
            for timelineID in timelines {
                _ = try await ledger.admit(
                    timelineID: timelineID, clientTurnID: try await ledger.validatedClientTurnID("lost"), message: "lost"
                )
            }
        }

        let journals = TimelineJournalStore(directoryURL: directory.appendingPathComponent("timelines"))
        let ledger = TurnUpdateStore(maxEntries: 3, timelineJournals: journals)
        try await ledger.enableDurability(at: eventLog)
        let coordinator = TurnCoordinator(ledger: ledger)
        for timelineID in timelines {
            let lost = TurnRequest(message: "lost", timelineID: timelineID, clientTurnID: "lost")
            await #expect(throws: TurnError.insertionUnknown(timelineID: timelineID, clientTurnID: "lost")) {
                _ = try await coordinator.execute(lost, runtimeInstanceID: UUID()) { "ran again" }
            }
        }
        let result = try await coordinator.execute(
            TurnRequest(message: "new", timelineID: UUID(), clientTurnID: "new"), runtimeInstanceID: UUID()
        ) { "new answer" }
        #expect(result.text == "new answer")
    }

    @Test("A Turn that is evicted as it ends does not come back as a running one")
    func evictedTurnDoesNotReopen() async throws {
        // The update budget is so small that every finished entry is evicted at once.
        let ledger = TurnUpdateStore(maxBytes: 256, maxEntries: 2)
        let coordinator = TurnCoordinator(ledger: ledger)
        for index in 0..<8 {
            let timelineID = UUID()
            _ = try await coordinator.execute(
                TurnRequest(message: "p", timelineID: timelineID, clientTurnID: "turn-\(index)"), runtimeInstanceID: UUID()
            ) {
                for _ in 0..<4 {
                    _ = try await ledger.append(
                        timelineID: timelineID, clientTurnID: "turn-\(index)", kind: TurnUpdateKind.assistantText.rawValue,
                        text: String(repeating: "x", count: 100)
                    )
                }
                return String(repeating: "x", count: 400)
            }
        }
        #expect(await ledger.retainedStateCounts.entries <= 2)
    }

    @Test("Definite active entry-capacity rejection leaves no durable admission")
    func activeEntryCapacityRejectionLeavesNoDurableAdmission() async throws {
        let directory = try Self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let journals = TimelineJournalStore(directoryURL: directory)
        let ledger = TurnUpdateStore(maxEntries: 1, identityCapacity: 4, timelineJournals: journals)
        let coordinator = TurnCoordinator(ledger: ledger)
        let timelineA = UUID()
        let timelineB = UUID()
        let runtimeID = UUID()

        let (startedStream, startedContinuation) = AsyncStream<Void>.makeStream()
        let (releaseStream, releaseContinuation) = AsyncStream<Void>.makeStream()

        let activeTask = Task {
            try await coordinator.execute(
                TurnRequest(message: "active", timelineID: timelineA, clientTurnID: "active-1"),
                runtimeInstanceID: runtimeID
            ) {
                startedContinuation.yield()
                startedContinuation.finish()
                for await _ in releaseStream { break }
                return "active done"
            }
        }

        for await _ in startedStream { break }

        await #expect(throws: TurnError.capacityExceeded(timelineID: timelineB, clientTurnID: "rejected-entry")) {
            _ = try await coordinator.execute(
                TurnRequest(message: "second", timelineID: timelineB, clientTurnID: "rejected-entry"),
                runtimeInstanceID: runtimeID
            ) {
                Issue.record("A Turn rejected at active entry capacity dispatched")
                return "unexpected"
            }
        }

        releaseContinuation.yield()
        releaseContinuation.finish()
        let activeResult = try await activeTask.value
        #expect(activeResult.text == "active done")

        let admittedB = try await Self.admittedIDs(in: journals, timelineID: timelineB)
        #expect(admittedB.isEmpty, "Timeline B journal should contain no admission after entry-capacity rejection: \(admittedB)")
    }

    @Test("Finished entry eviction still admits a new Turn when maxEntries is reached")
    func finishedEntryEvictionStillAdmitsNewTurn() async throws {
        let directory = try Self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let journals = TimelineJournalStore(directoryURL: directory)
        let ledger = TurnUpdateStore(maxEntries: 1, identityCapacity: 2, timelineJournals: journals)
        let coordinator = TurnCoordinator(ledger: ledger)
        let timelineA = UUID()
        let timelineB = UUID()
        let runtimeID = UUID()

        let first = try await coordinator.execute(
            TurnRequest(message: "first", timelineID: timelineA, clientTurnID: "first"),
            runtimeInstanceID: runtimeID
        ) { "first result" }
        #expect(first.text == "first result")

        let second = try await coordinator.execute(
            TurnRequest(message: "second", timelineID: timelineB, clientTurnID: "second"),
            runtimeInstanceID: runtimeID
        ) { "second result" }
        #expect(second.text == "second result")

        #expect(try await Self.admittedIDs(in: journals, timelineID: timelineA) == ["first"])
        #expect(try await Self.admittedIDs(in: journals, timelineID: timelineB) == ["second"])
    }

    @Test("Retry of an already-journaled identity still classifies when identity capacity is full")
    func journaledRetryStillClassifiesWhenIdentityCapacityIsFull() async throws {
        let directory = try Self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let timelineA = UUID()
        let timelineB = UUID()
        let runtimeID = UUID()

        do {
            let journals = TimelineJournalStore(directoryURL: directory)
            let ledger = TurnUpdateStore(identityCapacity: 2, timelineJournals: journals)
            let coordinator = TurnCoordinator(ledger: ledger)
            _ = try await coordinator.execute(
                TurnRequest(message: "first", timelineID: timelineA, clientTurnID: "first"),
                runtimeInstanceID: runtimeID
            ) { "first result" }
        }

        // Simulate restart with identityCapacity = 1, fill the in-memory ledger with another Timeline,
        // then retry the already-journaled Turn on timelineA (both matching and conflicting message).
        let restartedJournals = TimelineJournalStore(directoryURL: directory)
        let restartedLedger = TurnUpdateStore(identityCapacity: 1, timelineJournals: restartedJournals)
        let restartedCoordinator = TurnCoordinator(ledger: restartedLedger)

        _ = try await restartedCoordinator.execute(
            TurnRequest(message: "other", timelineID: timelineB, clientTurnID: "other"),
            runtimeInstanceID: runtimeID
        ) { "other result" }

        await #expect(throws: TurnError.replayUnavailable(timelineID: timelineA, clientTurnID: "first")) {
            _ = try await restartedCoordinator.execute(
                TurnRequest(message: "first", timelineID: timelineA, clientTurnID: "first"),
                runtimeInstanceID: runtimeID
            ) {
                Issue.record("Already-journaled Turn dispatched again")
                return "unexpected"
            }
        }

        await #expect(throws: TurnError.conflict(timelineID: timelineA, clientTurnID: "first")) {
            _ = try await restartedCoordinator.execute(
                TurnRequest(message: "different-prompt", timelineID: timelineA, clientTurnID: "first"),
                runtimeInstanceID: runtimeID
            ) {
                Issue.record("Conflicting retry of already-journaled Turn dispatched")
                return "unexpected"
            }
        }
    }

    @Test("Busy Timeline at full capacity returns timelineBusy without writing a durable admission")
    func busyTimelineAtFullCapacityReturnsBusyWithoutWritingJournal() async throws {
        let directory = try Self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let journals = TimelineJournalStore(directoryURL: directory)
        let ledger = TurnUpdateStore(maxEntries: 1, identityCapacity: 1, timelineJournals: journals)
        let coordinator = TurnCoordinator(ledger: ledger)
        let timelineID = UUID()
        let runtimeID = UUID()

        let (startedStream, startedContinuation) = AsyncStream<Void>.makeStream()
        let (releaseStream, releaseContinuation) = AsyncStream<Void>.makeStream()

        let activeTask = Task {
            try await coordinator.execute(
                TurnRequest(message: "active", timelineID: timelineID, clientTurnID: "active"),
                runtimeInstanceID: runtimeID
            ) {
                startedContinuation.yield()
                startedContinuation.finish()
                for await _ in releaseStream { break }
                return "done"
            }
        }

        for await _ in startedStream { break }

        await #expect(throws: TurnError.timelineBusy(timelineID: timelineID, clientTurnID: "busy-rejected")) {
            _ = try await coordinator.execute(
                TurnRequest(message: "second", timelineID: timelineID, clientTurnID: "busy-rejected"),
                runtimeInstanceID: runtimeID
            ) {
                Issue.record("Busy Turn dispatched")
                return "unexpected"
            }
        }

        releaseContinuation.yield()
        releaseContinuation.finish()
        _ = try await activeTask.value

        #expect(try await Self.admittedIDs(in: journals, timelineID: timelineID) == ["active"])
    }

    @Test("Failed journal append releases admission reservation for healthy Timelines")
    func failedJournalAppendReleasesReservationForHealthyTimelines() async throws {
        let directory = try Self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let quarantinedTimeline = UUID()
        let healthyTimeline = UUID()
        let runtimeID = UUID()

        // Create and corrupt quarantinedTimeline's journal so reopening quarantines it.
        do {
            let setupJournals = TimelineJournalStore(directoryURL: directory)
            let journal = try await setupJournals.journal(for: quarantinedTimeline)
            _ = try await journal.append(.timelineCreated(
                title: "quarantined",
                runtimeInstanceID: runtimeID,
                attachments: []
            ))
            let files = try FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil
            )
            let journalFile = try #require(files.first {
                $0.lastPathComponent.lowercased().contains(quarantinedTimeline.uuidString.lowercased())
            })
            let handle = try FileHandle(forWritingTo: journalFile)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data("0000000000000000 1700000000000 {\"invalid\":true}\n".utf8))
            try handle.close()
        }

        let journals = TimelineJournalStore(directoryURL: directory)
        let ledger = TurnUpdateStore(maxEntries: 1, identityCapacity: 1, timelineJournals: journals)
        let coordinator = TurnCoordinator(ledger: ledger)

        var quarantinedFailed = false
        do {
            _ = try await coordinator.execute(
                TurnRequest(message: "fail", timelineID: quarantinedTimeline, clientTurnID: "fail-1"),
                runtimeInstanceID: runtimeID
            ) {
                Issue.record("Quarantined Timeline dispatched")
                return "unexpected"
            }
        } catch {
            quarantinedFailed = true
        }
        #expect(quarantinedFailed)

        // If the reservation had leaked on append failure, identityCapacity=1 / maxEntries=1
        // would reject this healthy Timeline with capacityExceeded.
        let healthyResult = try await coordinator.execute(
            TurnRequest(message: "ok", timelineID: healthyTimeline, clientTurnID: "healthy-1"),
            runtimeInstanceID: runtimeID
        ) { "healthy done" }
        #expect(healthyResult.text == "healthy done")
        #expect(try await Self.admittedIDs(in: journals, timelineID: healthyTimeline) == ["healthy-1"])
    }

    @Test("A Turn whose completion cannot be journaled gives up its slot and never reruns")
    func failedCompletionWriteReleasesTheSlot() async throws {
        let directory = try Self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let journals = TimelineJournalStore(directoryURL: directory)
        let ledger = TurnUpdateStore(maxEntries: 1, identityCapacity: 1, timelineJournals: journals)
        let coordinator = TurnCoordinator(ledger: ledger)
        let failing = TurnRequest(message: "first", timelineID: UUID(), clientTurnID: "failing")
        let journalFile = TimelineJournalStore.fileURL(for: failing.timelineID, in: directory)
        let saved = directory.appendingPathComponent("saved")

        await #expect(throws: (any Error).self) {
            _ = try await coordinator.execute(failing, runtimeInstanceID: UUID()) {
                // A folder in the place of the file fails only the completion write.
                try FileManager.default.moveItem(at: journalFile, to: saved)
                try FileManager.default.createDirectory(at: journalFile, withIntermediateDirectories: false)
                return "lost"
            }
        }
        try FileManager.default.removeItem(at: journalFile)
        try FileManager.default.moveItem(at: saved, to: journalFile)

        let next = TurnRequest(message: "next", timelineID: UUID(), clientTurnID: "next")
        #expect(try await coordinator.execute(next, runtimeInstanceID: UUID()) { "done" }.text == "done")
        await #expect(throws: TurnError.insertionUnknown(timelineID: failing.timelineID, clientTurnID: "failing")) {
            _ = try await coordinator.execute(failing, runtimeInstanceID: UUID()) {
                Issue.record("An admitted Turn ran twice")
                return "unexpected"
            }
        }
    }

    @Test("a Turn whose end cannot be stored ends insertionUnknown for its caller and its observer")
    func failedEndRecordEndsInsertionUnknown() async throws {
        let directory = try Self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let journals = TimelineJournalStore(directoryURL: directory)
        let ledger = TurnUpdateStore(timelineJournals: journals)
        let events = await ledger.events()
        let coordinator = TurnCoordinator(ledger: ledger)
        let timelineID = UUID()
        let request = TurnRequest(message: "first", timelineID: timelineID, clientTurnID: "unstored")
        let clientTurnID = try await ledger.validatedClientTurnID("unstored")
        let journalFile = TimelineJournalStore.fileURL(for: timelineID, in: directory)
        let saved = directory.appendingPathComponent("saved")
        let unknown = TurnError.insertionUnknown(timelineID: timelineID, clientTurnID: "unstored")

        await #expect(throws: unknown) {
            _ = try await coordinator.execute(request, runtimeInstanceID: UUID()) {
                await ledger.holdFinalUpdate(
                    timelineID: timelineID, clientTurnID: clientTurnID,
                    RuntimeBackendUpdate(kind: .completion, terminal: true)
                )
                // A folder in the place of the file fails only the completion write.
                try FileManager.default.moveItem(at: journalFile, to: saved)
                try FileManager.default.createDirectory(at: journalFile, withIntermediateDirectories: false)
                return "lost"
            }
        }

        let replay = await ledger.replay(timelineID: timelineID, clientTurnID: clientTurnID)
        #expect(replay.terminal)
        await ledger.finish()
        var finals: [TurnUpdate] = []
        for await event in events where event.update.terminal { finals.append(event.update) }
        #expect(finals.map(\.kind) == [TurnUpdateKind.error.rawValue])
        #expect(finals.first?.reasonCode == "insertionUnknown")
        #expect(replay.updates.filter(\.terminal) == finals)

        await #expect(throws: unknown) {
            _ = try await coordinator.execute(request, runtimeInstanceID: UUID()) {
                Issue.record("An admitted Turn ran twice")
                return "unexpected"
            }
        }
    }

    @Test("Concurrent cross-Timeline admissions compete cleanly for the last identity and entry slots")
    func concurrentCrossTimelineAdmissionsCompeteCleanlyForLastSlots() async throws {
        enum Outcome: Sendable {
            case succeeded(UUID)
            case capacityRejected(UUID)
        }

        for (round, config) in [(1, (maxEntries: 4, identityCapacity: 1)),
                                (2, (maxEntries: 4, identityCapacity: 1)),
                                (3, (maxEntries: 4, identityCapacity: 1)),
                                (4, (maxEntries: 4, identityCapacity: 1)),
                                (5, (maxEntries: 1, identityCapacity: 4)),
                                (6, (maxEntries: 1, identityCapacity: 4)),
                                (7, (maxEntries: 1, identityCapacity: 4)),
                                (8, (maxEntries: 1, identityCapacity: 4))] {
            let directory = try Self.makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }

            let journals = TimelineJournalStore(directoryURL: directory)
            let ledger = TurnUpdateStore(
                maxEntries: config.maxEntries,
                identityCapacity: config.identityCapacity,
                timelineJournals: journals
            )
            let coordinator = TurnCoordinator(ledger: ledger)
            let timelineA = UUID()
            let timelineB = UUID()
            let runtimeID = UUID()

            let outcomes = try await withThrowingTaskGroup(of: Outcome.self) { group in
                for (timelineID, turnID) in [(timelineA, "turn-a-\(round)"), (timelineB, "turn-b-\(round)")] {
                    group.addTask {
                        do {
                            _ = try await coordinator.execute(
                                TurnRequest(message: turnID, timelineID: timelineID, clientTurnID: turnID),
                                runtimeInstanceID: runtimeID
                            ) {
                                // Keep the winning entry active long enough for the rival task to contend.
                                try await Task.sleep(for: .milliseconds(15))
                                return "ok-\(turnID)"
                            }
                            return .succeeded(timelineID)
                        } catch let error as TurnError where error == .capacityExceeded(timelineID: timelineID, clientTurnID: turnID) {
                            return .capacityRejected(timelineID)
                        }
                    }
                }
                var results: [Outcome] = []
                for try await outcome in group {
                    results.append(outcome)
                }
                return results
            }

            let winners = outcomes.compactMap { if case let .succeeded(id) = $0 { id } else { nil } }
            let rejected = outcomes.compactMap { if case let .capacityRejected(id) = $0 { id } else { nil } }
            #expect(winners.count == 1, "Round \(round): expected 1 winner, got \(winners.count)")
            #expect(rejected.count == 1, "Round \(round): expected 1 capacity rejection, got \(rejected.count)")

            if let winner = winners.first, let loser = rejected.first {
                let winnerAdmitted = try await Self.admittedIDs(in: journals, timelineID: winner)
                let loserAdmitted = try await Self.admittedIDs(in: journals, timelineID: loser)
                #expect(winnerAdmitted.count == 1, "Round \(round): winner missing admission")
                #expect(loserAdmitted.isEmpty, "Round \(round): rejected Timeline \(loser) should have no durable admission, got \(loserAdmitted)")
            }
        }
    }

    @Test("A Turn whose event log write fails after admission is recorded as failed and leaves no active entry")
    func failedEventLogWriteRecordsAnOutcome() async throws {
        let directory = try Self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let eventLog = directory.appendingPathComponent("turn-events.jsonl")
        let journals = TimelineJournalStore(directoryURL: directory.appendingPathComponent("timelines"))
        // Room for one, so a leaked entry or identity would refuse every later Turn.
        let ledger = TurnUpdateStore(maxEntries: 1, identityCapacity: 1, timelineJournals: journals)
        try await ledger.enableDurability(at: eventLog)
        let coordinator = TurnCoordinator(ledger: ledger)
        let timelineID = UUID(), runtimeID = UUID()
        try await journals.ensureTimelineCreated(
            timelineID: timelineID, title: "Full disk", runtimeInstanceID: runtimeID, attachments: []
        )

        // A directory in place of the file makes each write of the event log fail.
        try? FileManager.default.removeItem(at: eventLog)
        try FileManager.default.createDirectory(at: eventLog, withIntermediateDirectories: true)
        let blocked = TurnRequest(message: "never sent", timelineID: timelineID, clientTurnID: "blocked")
        await #expect(throws: (any Error).self) {
            _ = try await coordinator.execute(blocked, runtimeInstanceID: runtimeID) {
                Issue.record("The prompt was sent.")
                return "unexpected"
            }
        }

        let payloads = try await journals.journal(for: timelineID).replay().map(\.payload)
        #expect(payloads.last == .turnCompleted(clientTurnID: "blocked", outcome: .failed, messageID: nil))
        let history = try await journals.history(.init(timelineID: timelineID, anchor: .newest, limit: 10))
        #expect(history.entries.map(\.kind) == ["prompt", "outcome"])
        #expect(history.entries.last?.outcome == .failed)
        #expect(history.entries.allSatisfy { !$0.turnIsRunning })

        try FileManager.default.removeItem(at: eventLog)
        await #expect(throws: TurnError.failed(timelineID: timelineID, clientTurnID: "blocked", detail: "The Turn failed.")) {
            _ = try await coordinator.execute(blocked, runtimeInstanceID: runtimeID) {
                Issue.record("A recorded Turn ran again.")
                return "unexpected"
            }
        }
        let next = TurnRequest(message: "next", timelineID: timelineID, clientTurnID: "next")
        #expect(try await coordinator.execute(next, runtimeInstanceID: runtimeID) { "next result" }.text == "next result")

        // A new Node reads the same outcome, and it does not run the Turn either.
        let restartedJournals = TimelineJournalStore(directoryURL: directory.appendingPathComponent("timelines"))
        let restartedLedger = TurnUpdateStore(timelineJournals: restartedJournals)
        try await restartedLedger.enableDurability(at: eventLog)
        let restarted = TurnCoordinator(ledger: restartedLedger)
        await #expect(throws: TurnError.failed(timelineID: timelineID, clientTurnID: "blocked", detail: "The Turn failed.")) {
            _ = try await restarted.execute(blocked, runtimeInstanceID: runtimeID) {
                Issue.record("A recorded Turn ran again after a restart.")
                return "unexpected"
            }
        }
        let recovered = try await restartedJournals.history(.init(timelineID: timelineID, anchor: .newest, limit: 10))
        #expect(recovered.entries.first { $0.kind == "outcome" }?.outcome == .failed)
    }

    @Test("A completion that the Timeline journal rejects quarantines the Timeline, and the Turn reads as insertionUnknown")
    func failedCompletionWriteQuarantinesTheTimeline() async throws {
        let directory = try Self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let journals = TimelineJournalStore(directoryURL: directory)
        let timelineID = UUID()
        try await journals.ensureTimelineCreated(
            timelineID: timelineID, title: "Full disk", runtimeInstanceID: UUID(), attachments: []
        )
        let journal = try await journals.journal(for: timelineID)
        try await journal.append(.turnAdmitted(
            clientTurnID: "blocked", admissionDigest: try TurnAdmissionDigest.hex(prompt: [], acpVersionTag: ACPv2Protocol.versionTag), turnSequence: 1,
            acpVersionTag: ACPv2Protocol.versionTag, prompt: []
        ))

        // A directory in place of the file makes the next write fail.
        let file = TimelineJournalStore.fileURL(for: timelineID, in: directory)
        let saved = directory.appendingPathComponent("saved")
        try FileManager.default.moveItem(at: file, to: saved)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        let completion = TimelineJournalPayload.turnCompleted(clientTurnID: "blocked", outcome: .failed, messageID: nil)
        await #expect(throws: TimelineJournalError.self) { try await journal.append(completion) }
        try FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: saved, to: file)

        await #expect(throws: TimelineJournalError.self, "The Timeline stays read-only until the Node restarts.") {
            try await journal.append(completion)
        }
        let history = try await journals.history(.init(timelineID: timelineID, anchor: .newest, limit: 10))
        #expect(history.journalState == .quarantined)
        #expect(history.entries.last?.outcome == .insertionUnknown)
    }
}
