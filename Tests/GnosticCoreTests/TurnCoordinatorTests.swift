// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
@testable import GnosticCore
import Testing

@Suite("Turn coordination")
struct TurnCoordinatorTests {
    @Test("same id and content executes once and replays the result")
    func duplicateTurnReplays() async throws {
        let coordinator = TurnCoordinator()
        let probe = TurnProbe()
        let timelineID = UUID()
        let request = TurnRequest(
            message: "hello",
            timelineID: timelineID,
            clientTurnID: "pi:session:entry-1"
        )

        let first = try await coordinator.execute(request, runtimeInstanceID: UUID()) {
            await probe.enter("first")
            await probe.leave()
            return "answer"
        }
        let replay = try await coordinator.execute(request, runtimeInstanceID: UUID()) {
            await probe.enter("duplicate")
            await probe.leave()
            return "wrong answer"
        }

        #expect(first.clientTurnID == request.clientTurnID)
        #expect(first.text == "answer")
        #expect(!first.replayed)
        #expect(replay.clientTurnID == request.clientTurnID)
        #expect(replay.text == "answer")
        #expect(replay.replayed)
        #expect(await probe.starts == 1)
    }

    @Test("explicit cancellation is scoped to one admitted Turn and is replayed as cancelled")
    func explicitCancellationIsStoredForReplay() async throws {
        let coordinator = TurnCoordinator()
        let probe = TurnProbe()
        let timelineID = UUID()
        let request = TurnRequest(message: "wait", timelineID: timelineID, clientTurnID: "cancel-me")
        let turn = Task {
            try await coordinator.execute(request, runtimeInstanceID: UUID(), cancel: {
                await probe.cancelRequested()
            }) {
                await probe.enter("cancelled")
                try await Task.sleep(for: .seconds(30))
                return "must not complete"
            }
        }
        await probe.waitForStarts(1)

        #expect(await coordinator.cancelTurn(timelineID: timelineID, clientTurnID: "cancel-me"))
        do {
            _ = try await turn.value
            Issue.record("The explicitly cancelled Turn unexpectedly succeeded.")
        } catch let error as TurnError {
            guard case .cancelled = error else {
                Issue.record("Expected a cancelled Turn, received \(error).")
                return
            }
        }
        #expect(await probe.cancellationRequests == 1)
        #expect(await coordinator.cancelTurn(timelineID: timelineID, clientTurnID: "cancel-me") == false)
        await #expect(throws: TurnError.self) {
            _ = try await coordinator.execute(request, runtimeInstanceID: UUID()) {
                await probe.enter("unexpected replay operation")
                return "wrong"
            }
        }
        #expect(await probe.starts == 1)
    }

    @Test("reusing an id with different content is rejected before execution")
    func conflictingTurnIsRejected() async throws {
        let coordinator = TurnCoordinator()
        let probe = TurnProbe()
        let timelineID = UUID()
        let firstRequest = TurnRequest(message: "first", timelineID: timelineID, clientTurnID: "turn-1")
        let conflictRequest = TurnRequest(message: "different", timelineID: timelineID, clientTurnID: "turn-1")

        _ = try await coordinator.execute(firstRequest, runtimeInstanceID: UUID()) {
            await probe.enter("first")
            await probe.leave()
            return "answer"
        }

        await #expect(throws: TurnError.self) {
            _ = try await coordinator.execute(conflictRequest, runtimeInstanceID: UUID()) {
                await probe.enter("conflict")
                await probe.leave()
                return "must not run"
            }
        }
        #expect(await probe.starts == 1)
    }

    @Test("canceling a caller does not duplicate an admitted turn")
    func lostCallerDoesNotRetryTheTurn() async throws {
        let coordinator = TurnCoordinator()
        let probe = TurnProbe()
        let request = TurnRequest(message: "once", timelineID: UUID(), clientTurnID: "turn-cancelled")

        let caller = Task {
            try await coordinator.execute(request, runtimeInstanceID: UUID()) {
                await probe.enter("original")
                try await Task.sleep(for: .milliseconds(100))
                await probe.leave()
                return "completed"
            }
        }
        await probe.waitForStarts(1)
        caller.cancel()

        let replay = try await coordinator.execute(request, runtimeInstanceID: UUID()) {
            await probe.enter("retry")
            await probe.leave()
            return "must not run"
        }
        _ = try? await caller.value

        #expect(replay.text == "completed")
        #expect(replay.replayed)
        #expect(await probe.starts == 1)
    }

    @Test("failed and cancelled turns remain terminal and are not retried")
    func terminalFailuresAreCached() async throws {
        let coordinator = TurnCoordinator()
        let probe = TurnProbe()
        let failedRequest = TurnRequest(message: "fails", timelineID: UUID(), clientTurnID: "turn-fails")
        let cancelledRequest = TurnRequest(message: "cancels", timelineID: UUID(), clientTurnID: "turn-cancels")

        await #expect(throws: TurnError.self) {
            _ = try await coordinator.execute(failedRequest, runtimeInstanceID: UUID()) {
                await probe.enter("failed")
                throw TestTurnError.failed
            }
        }
        await #expect(throws: TurnError.self) {
            _ = try await coordinator.execute(failedRequest, runtimeInstanceID: UUID()) {
                await probe.enter("failed-retry")
                return "must not run"
            }
        }

        await #expect(throws: TurnError.self) {
            _ = try await coordinator.execute(cancelledRequest, runtimeInstanceID: UUID()) {
                await probe.enter("cancelled")
                throw CancellationError()
            }
        }
        await #expect(throws: TurnError.self) {
            _ = try await coordinator.execute(cancelledRequest, runtimeInstanceID: UUID()) {
                await probe.enter("cancelled-retry")
                return "must not run"
            }
        }

        #expect(await probe.starts == 2)
    }

    @Test("backend terminal metadata survives coordination")
    func backendTerminalMetadataIsPreserved() async throws {
        let coordinator = TurnCoordinator()
        let request = TurnRequest(message: "fails", timelineID: UUID(), clientTurnID: "turn-terminal")

        do {
            _ = try await coordinator.execute(request, runtimeInstanceID: UUID()) {
                throw RuntimeBackendError.terminal(.init(code: "providerUnavailable", message: "provider is offline", retryable: true))
            }
            Issue.record("The terminal backend failure unexpectedly succeeded.")
        } catch let error as TurnError {
            #expect(error.reasonCode == "providerUnavailable")
            #expect(error.retryable)
            #expect(error.localizedDescription == "provider is offline")
        }
    }

    @Test("backend domain status survives coordinator caching")
    func backendDomainStatusCodesArePreserved() async throws {
        let failures: [(String, RuntimeBackendError, Int, String)] = [
            ("invalid", .invalidConfiguration("secret invalid configuration"), 400, "invalidConfiguration"),
            ("missing", .timelineNotFound(UUID()), 404, "timelineNotFound"),
            ("lifecycle", .lifecycleUnusable(.init(code: "lifecycleDown", message: "secret lifecycle detail")), 503, "backendLifecycleUnusable")
        ]
        for (id, backendError, status, reason) in failures {
            let coordinator = TurnCoordinator()
            let request = TurnRequest(message: id, timelineID: UUID(), clientTurnID: id)
            do {
                _ = try await coordinator.execute(request, runtimeInstanceID: UUID()) { throw backendError }
                Issue.record("The backend failure unexpectedly succeeded: \(id)")
            } catch let error as TurnError {
                #expect(error.statusCode == status)
                #expect(error.reasonCode == reason)
                #expect(error.statusCode == status)
                await #expect(throws: TurnError.self) {
                _ = try await coordinator.execute(request, runtimeInstanceID: UUID()) { "must not rerun" }
                }
            }
        }
    }

    @Test("capacity rejects a new identity before operation admission")
    func identityCapacityRejectsBeforeOperation() async throws {
        let coordinator = TurnCoordinator(completedCapacity: 1, identityCapacity: 2)
        let probe = TurnProbe()
        for index in 0..<2 {
            let request = TurnRequest(
                message: "message-\(index)",
                timelineID: UUID(),
                clientTurnID: "admitted-\(index)"
            )
            _ = try await coordinator.execute(request, runtimeInstanceID: UUID()) {
                await probe.enter("admitted-\(index)")
                return "answer-\(index)"
            }
        }

        let rejected = TurnRequest(
            message: "not admitted",
            timelineID: UUID(),
            clientTurnID: "rejected"
        )
        do {
            _ = try await coordinator.execute(rejected, runtimeInstanceID: UUID()) {
                await probe.enter("rejected")
                return "must not run"
            }
            Issue.record("A new identity was admitted after the identity ledger reached capacity.")
        } catch let error as TurnError {
            #expect(error == .capacityExceeded(timelineID: rejected.timelineID, clientTurnID: "rejected"))
        }
        #expect(await probe.starts == 2)
        #expect(await coordinator.retainedIdentityCount == 2)
    }

    @Test("retained terminal errors have a bounded completed payload")
    func retainedTerminalErrorsAreBounded() async throws {
        let completedCapacity = 2
        let coordinator = TurnCoordinator(completedCapacity: completedCapacity, identityCapacity: 2)
        let huge = String(repeating: "x", count: 100_000)
        let request = TurnRequest(message: "failure", timelineID: UUID(), clientTurnID: "huge-error")

        await #expect(throws: TurnError.self) {
            _ = try await coordinator.execute(request, runtimeInstanceID: UUID()) {
                throw RuntimeBackendError.terminal(.init(code: huge, message: huge))
            }
        }

        let counts = await coordinator.retainedStateCounts
        #expect(counts.completed == 1)
        #expect(counts.completedBytes <= completedCapacity * GnosticWirePayload.maximumEmbeddedValueBytes)
    }

    @Test("finished results are bounded in memory by size as well as by count")
    func retainedResultsAreBoundedByBytes() async throws {
        let coordinator = TurnCoordinator()
        let largest = String(repeating: "x", count: GnosticWirePayload.maximumTurnResultTextBytes)
        let timelineID = UUID()
        func run(_ index: Int, text: String) async throws -> TurnResult {
            try await coordinator.execute(
                TurnRequest(message: "large", timelineID: timelineID, clientTurnID: "large-\(index)"), runtimeInstanceID: UUID()
            ) { text }
        }
        for index in 0..<80 { _ = try await run(index, text: largest + "beyond what a result can carry") }

        let counts = await coordinator.retainedStateCounts
        #expect(counts.identities == 80)
        #expect(counts.completed < 80)
        #expect(counts.completedBytes <= TurnUpdateStore.maxCompletedBytes)
        let newest = try await run(79, text: "must not run")
        #expect(newest.replayed)
        #expect(newest.text == largest)
        await #expect(throws: TurnError.replayUnavailable(timelineID: timelineID, clientTurnID: "large-0")) {
            _ = try await run(0, text: "must not run")
        }
    }

    @Test("newer evicted identities remain conflict-checked and non-retryable")
    func newerEvictedIdentitiesNeverRerun() async throws {
        let coordinator = TurnCoordinator(completedCapacity: 1, identityCapacity: 3)
        let probe = TurnProbe()
        var requests: [TurnRequest] = []
        for index in 0..<3 {
            let request = TurnRequest(
                message: "message-\(index)",
                timelineID: UUID(),
                clientTurnID: "evicted-\(index)"
            )
            requests.append(request)
            _ = try await coordinator.execute(request, runtimeInstanceID: UUID()) {
                await probe.enter("evicted-\(index)")
                return "answer-\(index)"
            }
        }

        await #expect(throws: TurnError.self) {
            _ = try await coordinator.execute(requests[1], runtimeInstanceID: UUID()) {
                await probe.enter("rerun")
                return "must not run"
            }
        }
        let conflict = TurnRequest(
            message: "different",
            timelineID: requests[1].timelineID,
            clientTurnID: requests[1].clientTurnID
        )
        do {
            _ = try await coordinator.execute(conflict, runtimeInstanceID: UUID()) {
                await probe.enter("conflict")
                return "must not run"
            }
            Issue.record("An evicted identity was accepted with different content.")
        } catch let error as TurnError {
            #expect(error == .conflict(timelineID: conflict.timelineID, clientTurnID: conflict.clientTurnID!))
        }
        #expect(await probe.starts == 3)
    }

    @Test("evicted results retain a non-retryable identity tombstone")
    func evictedResultsNeverRerun() async throws {
        let coordinator = TurnCoordinator(completedCapacity: 1)
        let probe = TurnProbe()
        let first = TurnRequest(message: "first", timelineID: UUID(), clientTurnID: "turn-1")
        let second = TurnRequest(message: "second", timelineID: UUID(), clientTurnID: "turn-2")

        _ = try await coordinator.execute(first, runtimeInstanceID: UUID()) {
            await probe.enter("first")
            return "one"
        }
        _ = try await coordinator.execute(second, runtimeInstanceID: UUID()) {
            await probe.enter("second")
            return "two"
        }

        await #expect(throws: TurnError.self) {
            _ = try await coordinator.execute(first, runtimeInstanceID: UUID()) {
                await probe.enter("rerun")
                return "must not run"
            }
        }
        #expect(await probe.starts == 2)
    }

    enum TurnEnd: CaseIterable, Sendable {
        case succeeded, failed, cancelled

        var updateKind: TurnUpdateKind {
            switch self {
            case .succeeded: .completion
            case .failed: .error
            case .cancelled: .cancellation
            }
        }

        var recorded: TurnTerminalOutcome {
            switch self {
            case .succeeded: .completed
            case .failed: .failed
            case .cancelled: .cancelled
            }
        }
    }

    @Test("the final update of a Turn means that its Timeline is free", .timeLimit(.minutes(1)), arguments: TurnEnd.allCases)
    func finalUpdateMeansTheTimelineIsFree(_ end: TurnEnd) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let journals = TimelineJournalStore(directoryURL: directory)
        let ledger = TurnUpdateStore(timelineJournals: journals)
        let coordinator = TurnCoordinator(ledger: ledger)
        let started = TurnSignal(), reached = TurnSignal(), proceed = TurnSignal()
        await coordinator.pauseAfterOutcome {
            await reached.set()
            await proceed.wait()
        }
        let events = await ledger.events()
        let timelineID = UUID()
        let turnID = try await ledger.validatedClientTurnID("first")
        let observer = Task { () -> (TurnUpdateKind?, String)? in
            for await event in events where event.clientTurnID == "first" && event.update.terminal {
                let next = try await coordinator.execute(
                    TurnRequest(message: "next", timelineID: timelineID, clientTurnID: "next"), runtimeInstanceID: UUID()
                ) { "next answer" }
                return (event.update.updateKind, next.text)
            }
            return nil
        }
        let first = Task {
            try await coordinator.execute(
                TurnRequest(message: "first", timelineID: timelineID, clientTurnID: "first"), runtimeInstanceID: UUID()
            ) {
                await started.set()
                switch end {
                case .succeeded: return "answer"
                case .failed: throw TestTurnError.failed
                case .cancelled:
                    try await Task.sleep(for: .seconds(10))
                    return "not cancelled"
                }
            }
        }
        await started.wait()
        if end == .cancelled {
            #expect(await coordinator.cancelTurn(timelineID: timelineID, clientTurnID: "first"))
        }

        // Before the release, the journal has the end and no reader has the final update.
        await reached.wait()
        let recorded = try await journals.journal(for: timelineID).replay().compactMap { record -> TurnTerminalOutcome? in
            guard case let .turnCompleted(_, outcome, _, _) = record.payload else { return nil }
            return outcome
        }
        #expect(recorded == [end.recorded])
        #expect(!(await ledger.replay(timelineID: timelineID, clientTurnID: turnID).terminal))
        #expect(await coordinator.retainedTimelineCount == 1)
        await proceed.set()

        let watchdog = Task {
            try await Task.sleep(for: .seconds(10))
            observer.cancel()
        }
        defer { watchdog.cancel() }
        let observed = try #require(try await observer.value, "The Turn published no final update.")
        #expect(observed.0 == end.updateKind)
        #expect(observed.1 == "next answer")
        _ = await first.result
    }

    @Test("a retry between the release and the final update joins its Turn", .timeLimit(.minutes(1)), arguments: [false, true])
    func retryAfterTheReleaseJoinsTheTurn(failing: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let ledger = TurnUpdateStore(timelineJournals: TimelineJournalStore(directoryURL: directory))
        let coordinator = TurnCoordinator(ledger: ledger)
        let probe = TurnProbe()
        let released = TurnSignal(), publish = TurnSignal(), classified = TurnSignal()
        let timelineID = UUID()
        let request = TurnRequest(message: "hello", timelineID: timelineID, clientTurnID: "retried")
        let turnID = try await ledger.validatedClientTurnID("retried")
        /// The text of the answer, or the code and status of the failure.
        @Sendable func answer() async -> String {
            do {
                return try await coordinator.execute(request, runtimeInstanceID: UUID()) {
                    await probe.enter("run")
                    guard failing else { return "answer" }
                    // The backend's last update and its error name different codes.
                    await ledger.holdFinalUpdate(timelineID: timelineID, clientTurnID: turnID, RuntimeBackendUpdate(
                        kind: .error, terminal: true, reasonCode: "acpTurnStopped", statusCode: 503
                    ))
                    throw TurnError.lifecycleUnusable(timelineID: timelineID, clientTurnID: "retried", detail: "gone")
                }.text
            } catch {
                guard let error = error as? TurnError else { return String(describing: error) }
                return "\(error.reasonCode) \(error.statusCode)"
            }
        }
        await coordinator.pauseAfterRelease {
            await released.set()
            await publish.wait()
        }
        let first = Task { await answer() }
        await released.wait()
        #expect(await coordinator.retainedTimelineCount == 0)
        #expect(!(await ledger.replay(timelineID: timelineID, clientTurnID: turnID).terminal))

        await coordinator.pauseAfterClassification { await classified.set() }
        let retry = Task { await answer() }
        await classified.wait()
        // The ledger has classified the retry, and the Turn has no final update yet.
        await publish.set()

        let expected = failing ? "backendLifecycleUnusable 503" : "answer"
        #expect(await first.value == expected)
        #expect(await retry.value == expected, "the retry that joined")
        #expect(await answer() == (failing ? "acpTurnStopped 500" : "answer"), "a retry after the end")
        #expect(await probe.starts == 1)
    }

    @Test(
        "a Turn log without Timeline journals has the end of a Turn before the release",
        .timeLimit(.minutes(1)),
        // A bound of one byte compacts the log at each write.
        arguments: [TurnUpdateStore.defaultMaxJournalBytes, 1]
    )
    func turnLogHasTheEndBeforeTheRelease(maxJournalBytes: Int) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let log = directory.appendingPathComponent("turns.jsonl")
        let stopped = directory.appendingPathComponent("stopped.jsonl")
        let ledger = TurnUpdateStore(maxJournalBytes: maxJournalBytes)
        try await ledger.enableDurability(at: log)
        let coordinator = TurnCoordinator(ledger: ledger)
        let released = TurnSignal(), publish = TurnSignal(), nextRuns = TurnSignal()
        await coordinator.pauseAfterRelease {
            await released.set()
            await publish.wait()
        }
        let timelineID = UUID()
        let request = TurnRequest(message: "hello", timelineID: timelineID, clientTurnID: "first")
        let first = Task {
            try await coordinator.execute(request, runtimeInstanceID: UUID()) { "answer" }
        }
        await released.wait()
        // The next Turn is admitted, and then the Node stops.
        let next = Task {
            try await coordinator.execute(
                TurnRequest(message: "next", timelineID: timelineID, clientTurnID: "next"), runtimeInstanceID: UUID()
            ) {
                await nextRuns.set()
                await publish.wait()
                return "next answer"
            }
        }
        await nextRuns.wait()
        try FileManager.default.copyItem(at: log, to: stopped)
        // The running Node still counts the first Turn as in flight.
        let turnID = try await ledger.validatedClientTurnID("first")
        #expect(try await ledger.admit(timelineID: timelineID, clientTurnID: turnID, message: "hello") == .inFlight)

        let recovered = TurnUpdateStore()
        try await recovered.enableDurability(at: stopped)
        let retried = try await TurnCoordinator(ledger: recovered).execute(request, runtimeInstanceID: UUID()) {
            Issue.record("A retry dispatched an admitted Turn.")
            return "duplicate"
        }
        #expect(retried.text == "answer")
        #expect(retried.replayed)

        await publish.set()
        #expect(try await first.value.text == "answer")
        #expect(try await next.value.text == "next answer")
    }

    @Test("a failed journal commit publishes no success and frees the Timeline", .timeLimit(.minutes(1)))
    func failedCommitPublishesNoSuccess() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let journals = TimelineJournalStore(directoryURL: directory)
        let ledger = TurnUpdateStore(timelineJournals: journals)
        let coordinator = TurnCoordinator(ledger: ledger)
        let reached = TurnSignal(), proceed = TurnSignal()
        await coordinator.pauseAfterOutcome {
            await reached.set()
            await proceed.wait()
        }
        let events = await ledger.events()
        let timelineID = UUID()
        let turnID = try await ledger.validatedClientTurnID("unstored")
        let journalFile = TimelineJournalStore.fileURL(for: timelineID, in: directory)
        let observer = Task { () -> (updates: [TurnUpdate], heldTimelines: Int) in
            var updates: [TurnUpdate] = []
            for await event in events {
                updates.append(event.update)
                if event.update.terminal { break }
            }
            return (updates, await coordinator.retainedTimelineCount)
        }
        let turn = Task {
            try await coordinator.execute(
                TurnRequest(message: "hello", timelineID: timelineID, clientTurnID: "unstored"), runtimeInstanceID: UUID()
            ) {
                // A folder in the place of the file fails only the completion write.
                try FileManager.default.removeItem(at: journalFile)
                try FileManager.default.createDirectory(at: journalFile, withIntermediateDirectories: false)
                return "lost"
            }
        }

        // The write was tried before the release: only a failed write quarantines the journal.
        await reached.wait()
        let status = try await journals.journal(for: timelineID).status()
        if case .quarantined = status {} else { Issue.record("The journal write was not tried: \(status)") }
        #expect(!(await ledger.replay(timelineID: timelineID, clientTurnID: turnID).terminal))
        #expect(await coordinator.retainedTimelineCount == 1)
        await proceed.set()

        let watchdog = Task {
            try await Task.sleep(for: .seconds(10))
            observer.cancel()
        }
        defer { watchdog.cancel() }
        await #expect(throws: TurnError.insertionUnknown(timelineID: timelineID, clientTurnID: "unstored")) {
            _ = try await turn.value
        }
        let observed = await observer.value
        #expect(observed.updates.filter(\.terminal).map(\.updateKind) == [.error])
        #expect(observed.updates.last?.reasonCode == "insertionUnknown")
        #expect(!observed.updates.contains { $0.updateKind == .completion })
        #expect(observed.heldTimelines == 0)
    }
}

    @Test("completed coordinator state is globally retained within its bound")
    func completedStateIsGloballyBounded() async throws {
        let coordinator = TurnCoordinator(completedCapacity: 2, identityCapacity: 8)
        for index in 0..<8 {
            let request = TurnRequest(message: "message-\(index)", timelineID: UUID(), clientTurnID: "turn-\(index)")
            _ = try await coordinator.execute(request, runtimeInstanceID: UUID()) { "answer-\(index)" }
        }

        let counts = await coordinator.retainedStateCounts
        #expect(counts.completed <= 2)
        #expect(counts.tombstones <= 8)
        #expect(counts.identities == 8)
    }

    @Test("completed Timeline lanes are removed after their operation finishes")
    func completedTimelineLanesAreCleanedUp() async throws {
        let coordinator = TurnCoordinator()
        for _ in 0..<24 {
            let request = TurnRequest(message: "lane", timelineID: UUID())
            _ = try await coordinator.execute(request, runtimeInstanceID: UUID()) { "done" }
        }

        #expect(await coordinator.retainedTimelineCount == 0)
    }

    @Test("a busy rejection leaves nothing in flight, so shutdown settles only the active Turn")
    func busyRejectionIsNotLeftInFlight() async throws {
        let coordinator = TurnCoordinator()
        let gate = TurnGate()
        let probe = TurnProbe()
        let timelineID = UUID()
        let firstRequest = TurnRequest(message: "first", timelineID: timelineID, clientTurnID: "first")
        let rejectedRequest = TurnRequest(message: "rejected", timelineID: timelineID, clientTurnID: "rejected")

        let first = Task {
            try await coordinator.execute(firstRequest, runtimeInstanceID: UUID()) {
                await probe.enter("first")
                await gate.wait()
                try Task.checkCancellation()
                return "first"
            }
        }
        await probe.waitForStarts(1)
        await #expect(throws: TurnError.timelineBusy(timelineID: timelineID, clientTurnID: "rejected")) {
            _ = try await coordinator.execute(rejectedRequest, runtimeInstanceID: UUID()) {
                await probe.enter("rejected")
                return "must-not-run"
            }
        }
        #expect(await coordinator.inFlightCount == 1)

        await coordinator.cancelAll(waitForCompletion: false)
        await gate.release()
        _ = try? await first.value
        #expect(await probe.order == ["first"])
        #expect(await coordinator.inFlightCount == 0)
        #expect(await coordinator.retainedTimelineCount == 0)
    }

    @Test("original success is observed once with stable identity after replay commit")
    func originalSuccessIsObservedOnce() async throws {
        let timelineID = UUID()
        let runtimeInstanceID = UUID()
        let request = TurnRequest(message: "hello", timelineID: timelineID, clientTurnID: "turn-observed")
        let replayCheck = ObservationReplayCheck(request: request)
        let observer = TerminalTurnObservationProbe { record in
            await replayCheck.check(record)
        }
        let coordinator = TurnCoordinator(observers: [observer])
        await replayCheck.install(coordinator: coordinator)

        let first = try await coordinator.execute(request, runtimeInstanceID: runtimeInstanceID) { "answer" }
        await observer.waitForRecords(1)
        await replayCheck.waitForCheck()
        let replay = try await coordinator.execute(request, runtimeInstanceID: runtimeInstanceID) { "must-not-run" }

        let records = await observer.records
        #expect(first.text == "answer")
        #expect(replay.replayed)
        #expect(records.count == 1)
        #expect(records[0].operationID.isEmpty == false)
        #expect(records[0].runtimeInstanceID == runtimeInstanceID)
        #expect(records[0].clientTurnID == request.clientTurnID)
        #expect(await replayCheck.sawCommittedReplay)
    }

    @Test("a retry attaches to its Turn although the Turn ends before the retry attaches")
    func retryAttachesToATurnThatEndsBeforeItAttaches() async throws {
        let coordinator = TurnCoordinator()
        let request = TurnRequest(message: "hello", timelineID: UUID(), clientTurnID: "attach-late")
        let started = TurnGate(), finish = TurnGate(), classified = TurnGate(), attach = TurnGate()
        let first = Task {
            try await coordinator.execute(request, runtimeInstanceID: UUID()) {
                await started.open()
                await finish.waitUntilOpen()
                return "answer"
            }
        }
        await started.waitUntilOpen()
        await coordinator.pauseAfterClassification {
            await classified.open()
            await attach.waitUntilOpen()
        }
        let retry = Task {
            try await coordinator.execute(request, runtimeInstanceID: UUID()) {
                Issue.record("A retry dispatched an admitted Turn.")
                return "duplicate"
            }
        }
        await classified.waitUntilOpen()
        await finish.open()
        #expect(try await first.value.text == "answer")
        await attach.open()

        let result = try await retry.value
        #expect(result.text == "answer")
        #expect(result.replayed)
    }

    @Test("a Turn whose end cannot be stored is observed once as insertionUnknown")
    func unstoredEndIsObserved() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let journals = TimelineJournalStore(directoryURL: directory)
        let observer = TerminalTurnObservationProbe()
        let coordinator = TurnCoordinator(
            observers: [observer], ledger: TurnUpdateStore(timelineJournals: journals)
        )
        let timelineID = UUID()
        let request = TurnRequest(message: "hello", timelineID: timelineID, clientTurnID: "unstored-observed")
        let journalFile = TimelineJournalStore.fileURL(for: timelineID, in: directory)
        let unknown = TurnError.insertionUnknown(timelineID: timelineID, clientTurnID: "unstored-observed")

        await #expect(throws: unknown) {
            _ = try await coordinator.execute(request, runtimeInstanceID: UUID()) {
                // A folder in the place of the file fails only the completion write.
                try FileManager.default.removeItem(at: journalFile)
                try FileManager.default.createDirectory(at: journalFile, withIntermediateDirectories: false)
                return "lost"
            }
        }
        // The shutdown drains the observations, so no delivery can follow.
        await coordinator.cancelAll()

        let records = await observer.records
        #expect(records.map(\.clientTurnID) == ["unstored-observed"])
        #expect(records.map(\.outcome) == [.failed(TerminalTurnFailure(
            reasonCode: unknown.reasonCode, statusCode: unknown.statusCode, retryable: unknown.retryable
        ))])
    }

    @Test("unidentified admitted turns receive distinct stable observation identities")
    func unidentifiedTurnsReceiveOperationIdentity() async throws {
        let observer = TerminalTurnObservationProbe()
        let coordinator = TurnCoordinator(observers: [observer])
        let runtimeInstanceID = UUID()

        _ = try await coordinator.execute(.init(message: "one", timelineID: UUID()), runtimeInstanceID: runtimeInstanceID) { "one" }
        _ = try await coordinator.execute(.init(message: "two", timelineID: UUID()), runtimeInstanceID: runtimeInstanceID) { "two" }
        await observer.waitForRecords(2)

        let records = await observer.records
        #expect(records.count == 2)
        #expect(records.allSatisfy { !$0.operationID.isEmpty })
        #expect(Set(records.map(\.operationID)).count == 2)
        #expect(records.allSatisfy { $0.clientTurnID == nil })
    }

    @Test("tombstone state is committed before the terminal observation")
    func tombstoneCommitPrecedesObservation() async throws {
        let first = TurnRequest(message: "first", timelineID: UUID(), clientTurnID: "first")
        let second = TurnRequest(message: "second", timelineID: UUID(), clientTurnID: "second")
        let check = ObservationTombstoneCheck(request: first)
        let observer = TerminalTurnObservationProbe { record in
            await check.check(record)
        }
        let coordinator = TurnCoordinator(completedCapacity: 1, observers: [observer])
        await check.install(coordinator: coordinator)

        _ = try await coordinator.execute(first, runtimeInstanceID: UUID()) { "one" }
        _ = try await coordinator.execute(second, runtimeInstanceID: UUID()) { "two" }
        await check.waitForTombstone()

        #expect(await check.sawCommittedTombstone)
    }

    @Test("structured failures and cancellation each produce one terminal observation")
    func failuresAndCancellationAreObserved() async throws {
        let observer = TerminalTurnObservationProbe()
        let coordinator = TurnCoordinator(observers: [observer])
        let runtimeInstanceID = UUID()
        let failureRequest = TurnRequest(message: "failure", timelineID: UUID(), clientTurnID: "failure")
        let cancellationRequest = TurnRequest(message: "cancel", timelineID: UUID(), clientTurnID: "cancel")

        await #expect(throws: TurnError.self) {
            _ = try await coordinator.execute(failureRequest, runtimeInstanceID: runtimeInstanceID) {
                throw RuntimeBackendError.terminal(.init(code: "providerUnavailable", message: "offline", retryable: true))
            }
        }
        await #expect(throws: TurnError.self) {
            _ = try await coordinator.execute(cancellationRequest, runtimeInstanceID: runtimeInstanceID) {
                throw CancellationError()
            }
        }
        await observer.waitForRecords(2)

        let outcomes = await observer.records.map(\.outcome)
        #expect(outcomes.contains(.failed(.init(reasonCode: "providerUnavailable", statusCode: 500, retryable: true))))
        #expect(outcomes.contains(.cancelled))
    }

    @Test("duplicates, replay, tombstones, conflicts, and pre-admission failures are not observed")
    func nonOriginalRequestsAreNotObserved() async throws {
        let observer = TerminalTurnObservationProbe()
        let coordinator = TurnCoordinator(completedCapacity: 1, identityCapacity: 2, observers: [observer])
        let timelineID = UUID()
        let request = TurnRequest(message: "same", timelineID: timelineID, clientTurnID: "same")
        let conflict = TurnRequest(message: "different", timelineID: timelineID, clientTurnID: "same")
        let gate = TurnGate()
        let probe = TurnProbe()

        let original = Task {
            try await coordinator.execute(request, runtimeInstanceID: UUID()) {
                await probe.enter("original")
                await gate.wait()
                return "answer"
            }
        }
        await probe.waitForStarts(1)
        let duplicate = Task {
            try await coordinator.execute(request, runtimeInstanceID: UUID()) { "must-not-run" }
        }
        await #expect(throws: TurnError.self) {
            _ = try await coordinator.execute(conflict, runtimeInstanceID: UUID()) { "must-not-run" }
        }
        await gate.release()
        _ = try await original.value
        _ = try await duplicate.value
        await observer.waitForRecords(1)

        let second = TurnRequest(message: "second", timelineID: UUID(), clientTurnID: "second")
        _ = try await coordinator.execute(second, runtimeInstanceID: UUID()) { "second" }
        await observer.waitForRecords(2)
        await #expect(throws: TurnError.self) {
            _ = try await coordinator.execute(request, runtimeInstanceID: UUID()) { "must-not-rerun" }
        }
        let replay = try await coordinator.execute(second, runtimeInstanceID: UUID()) { "must-not-rerun" }
        #expect(replay.replayed)

        let rejected = TurnRequest(message: "rejected", timelineID: UUID(), clientTurnID: "rejected")
        do {
            _ = try await coordinator.execute(rejected, runtimeInstanceID: UUID()) { "must-not-run" }
            Issue.record("The capacity rejection unexpectedly succeeded.")
        } catch let error as TurnError {
            #expect(error == .capacityExceeded(timelineID: rejected.timelineID, clientTurnID: "rejected"))
        }
        #expect(await observer.records.count == 2)

        let incompatible = TurnRequest(
            message: "incompatible",
            timelineID: UUID(),
            clientTurnID: "incompatible",
            protocolMajor: 1
        )
        await #expect(throws: GnosticProtocolError.self) {
            _ = try await coordinator.execute(incompatible, runtimeInstanceID: UUID()) { "must-not-run" }
        }
        #expect(await observer.records.count == 2)
    }

    @Test("observer failures are contained and later observers still receive the record")
    func observerFailuresAreContained() async throws {
        let order = ObservationOrder()
        let failing = TerminalTurnObservationProbe(label: "failing", order: order, fails: true)
        let succeeding = TerminalTurnObservationProbe(label: "succeeding", order: order)
        let coordinator = TurnCoordinator(observers: [failing, succeeding])
        let request = TurnRequest(message: "hello", timelineID: UUID(), clientTurnID: "observer-failure")

        let result = try await coordinator.execute(request, runtimeInstanceID: UUID()) { "answer" }
        await succeeding.waitForRecords(1)

        #expect(result.text == "answer")
        #expect(await failing.records.count == 1)
        #expect(await succeeding.records.count == 1)
        #expect(await order.values == ["failing", "succeeding"])
    }

    @Test("a backend that ignores cancellation still commits and observes its real outcome")
    func cancelIgnoredByBackendKeepsRealOutcome() async throws {
        let observer = TerminalTurnObservationProbe()
        let coordinator = TurnCoordinator(observers: [observer])
        let gate = TurnGate()
        let probe = TurnProbe()
        let runtimeInstanceID = UUID()
        let request = TurnRequest(message: "applied", timelineID: UUID(), clientTurnID: "applied")

        let cancelObserved = CompletionFlag()
        let turn = Task {
            try await coordinator.execute(request, runtimeInstanceID: runtimeInstanceID) {
                await probe.enter("original")
                // Observe cancellation only to synchronize the test; the
                // backend still applies the Turn instead of throwing.
                while !Task.isCancelled { await Task.yield() }
                await cancelObserved.mark()
                await gate.wait()
                return "applied"
            }
        }
        await probe.waitForStarts(1)
        let shutdown = Task { await coordinator.cancelAll() }
        while !(await cancelObserved.value) { await Task.yield() }
        await gate.release()
        let result = try await turn.value
        await shutdown.value
        await observer.waitForRecords(1)

        let records = await observer.records
        #expect(result.text == "applied")
        #expect(!result.replayed)
        #expect(records.count == 1)
        #expect(records[0].outcome == .succeeded)
        #expect(records[0].operationID.isEmpty == false)
        let counts = await coordinator.retainedStateCounts
        #expect(counts.completed == 1)
    }

    @Test("bounded shutdown fences a turn that outlives the settle window")
    func boundedShutdownFencesLateTerminalObservation() async throws {
        // TurnGate.wait() is not cancellable, so this turn models a backend
        // that ignores cancellation: it is still running when the settle
        // window expires and is therefore cut off by the fence. The 50ms
        // bound only limits test duration; the assertions are on state.
        let observer = TerminalTurnObservationProbe()
        let coordinator = TurnCoordinator(
            observers: [observer],
            observationDrainTimeout: .milliseconds(50)
        )
        let gate = TurnGate()
        let probe = TurnProbe()
        let timelineID = UUID()
        let runtimeInstanceID = UUID()

        let turn = Task {
            try await coordinator.execute(
                .init(message: "late", timelineID: timelineID),
                runtimeInstanceID: runtimeInstanceID
            ) {
                await probe.enter("original")
                await gate.wait()
                return "late-result"
            }
        }
        await probe.waitForStarts(1)
        await coordinator.cancelAll(waitForCompletion: false)
        await gate.release()
        let result = try await turn.value

        let records = await observer.records
        #expect(result.text == "late-result")
        #expect(records.isEmpty)
    }

    @Test("bounded shutdown observes a turn that honours cancellation")
    func boundedShutdownObservesCooperativeTurn() async throws {
        let observer = TerminalTurnObservationProbe()
        let coordinator = TurnCoordinator(observers: [observer])
        let probe = TurnProbe()
        let timelineID = UUID()

        let turn = Task {
            try await coordinator.execute(
                .init(message: "cooperative", timelineID: timelineID, clientTurnID: "cooperative"),
                runtimeInstanceID: UUID()
            ) {
                await probe.enter("original")
                while !Task.isCancelled { await Task.yield() }
                throw CancellationError()
            }
        }
        await probe.waitForStarts(1)

        // The bounded path cancels, then waits for settlement before closing
        // the fence, so this turn is admitted for observation.
        await coordinator.cancelAll(waitForCompletion: false)

        await #expect(throws: TurnError.self) { _ = try await turn.value }
        let records = await observer.records
        // #require keeps a regression failing cleanly instead of trapping on
        // an empty collection.
        let record = try #require(records.first)
        #expect(records.count == 1)
        #expect(record.outcome == .cancelled)
        #expect(record.clientTurnID == "cooperative")
    }

    @Test("overlapping bounded shutdowns both complete")
    func overlappingBoundedShutdownsComplete() async throws {
        let coordinator = TurnCoordinator(observationDrainTimeout: .milliseconds(50))
        let gate = TurnGate()
        let probe = TurnProbe()

        let turn = Task {
            try await coordinator.execute(
                .init(message: "late", timelineID: UUID()),
                runtimeInstanceID: UUID()
            ) {
                await probe.enter("original")
                await gate.wait()
                return "late-result"
            }
        }
        await probe.waitForStarts(1)

        let finished = CompletionFlag()
        Task {
            async let first: Void = coordinator.cancelAll(waitForCompletion: false)
            async let second: Void = coordinator.cancelAll(waitForCompletion: false)
            _ = await (first, second)
            await finished.mark()
        }
        // Poll rather than join: a shutdown whose settle continuation was
        // stranded by the overlapping call must fail this test, not hang it.
        for _ in 0..<200 {
            if await finished.value { break }
            try? await Task.sleep(for: .milliseconds(25))
        }

        #expect(await finished.value)
        await gate.release()
        _ = try? await turn.value
    }

    @Test("bounded shutdown does not wait for a contract-violating stuck observer")
    func boundedShutdownReleasesStuckObserver() async throws {
        // stuckSleep suspends in *cancellable* Task.sleep: the drain bound
        // (50ms here) cuts the wait, then scope disposal cancels the stuck
        // delivery and shutdown completes. The bound only limits test
        // duration; the test asserts post-conditions, never elapsed time.
        // A non-cancellable infinite wait would hang disposal itself, which
        // the observer contract forbids.
        let observer = TerminalTurnObservationProbe(stuckSleep: .seconds(3_600))
        let coordinator = TurnCoordinator(
            observers: [observer],
            observationDrainTimeout: .milliseconds(50)
        )
        let request = TurnRequest(message: "hello", timelineID: UUID(), clientTurnID: "stuck-observer")

        _ = try await coordinator.execute(request, runtimeInstanceID: UUID()) { "answer" }
        await observer.waitForRecords(1)
        await coordinator.cancelAll()

        #expect(await observer.records.count == 1)
        #expect((await coordinator.observationSnapshot()).state == .disposed)
    }

    @Test("shutdown awaits owned observation work before returning")
    func shutdownReachesObservationQuiescence() async throws {
        let gate = TurnGate()
        let observer = TerminalTurnObservationProbe(gate: gate)
        let coordinator = TurnCoordinator(observers: [observer])
        let request = TurnRequest(message: "hello", timelineID: UUID(), clientTurnID: "shutdown")

        _ = try await coordinator.execute(request, runtimeInstanceID: UUID()) { "answer" }
        await observer.waitForRecords(1)

        let shutdownFinished = CompletionFlag()
        let shutdown = Task {
            await coordinator.cancelAll()
            await shutdownFinished.mark()
        }
        await Task.yield()
        #expect(!(await shutdownFinished.value))

        await gate.release()
        await shutdown.value
        #expect(await shutdownFinished.value)
        #expect((await coordinator.observationSnapshot()).state == .disposed)
    }


private enum TestTurnError: Error {
    case failed
}

private actor TurnProbe {
    private(set) var starts = 0
    private(set) var active = 0
    private(set) var maxActive = 0
    private(set) var order: [String] = []
    private(set) var cancellationRequests = 0

    func cancelRequested() { cancellationRequests += 1 }

    func enter(_ label: String) {
        starts += 1
        active += 1
        maxActive = max(maxActive, active)
        order.append(label)
    }

    func leave() {
        active -= 1
    }

    func waitForStarts(_ expected: Int) async {
        for _ in 0..<100 {
            if starts >= expected { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}


/// A flag that a test waits for, for ten seconds at most.
private actor TurnSignal {
    private var isSet = false

    func set() { isSet = true }

    func wait() async {
        let deadline = ContinuousClock.now + .seconds(10)
        while !isSet, ContinuousClock.now < deadline {
            // A cancelled Turn's task must wait too.
            await Task { try? await Task.sleep(for: .milliseconds(5)) }.value
        }
        if !isSet { Issue.record("A signal was not set in ten seconds.") }
    }
}

private actor TurnGate {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false

    /// Opens the gate for the waiters and for each later call of ``waitUntilOpen()``.
    func open() {
        isOpen = true
        release()
    }

    func waitUntilOpen() async {
        if !isOpen { await wait() }
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func release() {
        waiters.forEach { $0.resume() }
        waiters.removeAll()
    }
}

private actor ObservationReplayCheck {
    private var coordinator: TurnCoordinator?
    private let request: TurnRequest
    private(set) var sawCommittedReplay = false
    private var didCheck = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(request: TurnRequest) {
        self.request = request
    }

    func install(coordinator: TurnCoordinator) {
        self.coordinator = coordinator
    }

    func check(_ record: TerminalTurnRecord) async {
        defer { finishCheck() }
        guard record.clientTurnID == request.clientTurnID, let coordinator else { return }
        do {
            let replay = try await coordinator.execute(request, runtimeInstanceID: record.runtimeInstanceID) { "must-not-run" }
            sawCommittedReplay = replay.replayed
        } catch {
            sawCommittedReplay = false
        }
    }

    private func finishCheck() {
        didCheck = true
        let continuations = waiters
        waiters.removeAll()
        continuations.forEach { $0.resume() }
    }

    func waitForCheck() async {
        if didCheck { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }
}

private actor ObservationTombstoneCheck {
    private var coordinator: TurnCoordinator?
    private let request: TurnRequest
    private(set) var sawCommittedTombstone = false
    private var waiter: CheckedContinuation<Void, Never>?

    init(request: TurnRequest) {
        self.request = request
    }

    func install(coordinator: TurnCoordinator) {
        self.coordinator = coordinator
    }

    func check(_ record: TerminalTurnRecord) async {
        guard record.clientTurnID == "second", let coordinator else { return }
        do {
            _ = try await coordinator.execute(request, runtimeInstanceID: record.runtimeInstanceID) { "must-not-run" }
        } catch let error as TurnError {
            sawCommittedTombstone = error == .replayUnavailable(
                timelineID: request.timelineID,
                clientTurnID: request.clientTurnID ?? ""
            )
        } catch {
            sawCommittedTombstone = false
        }
        waiter?.resume()
        waiter = nil
    }

    func waitForTombstone() async {
        if sawCommittedTombstone { return }
        await withCheckedContinuation { continuation in
            waiter = continuation
        }
    }
}

private actor TerminalTurnObservationProbe: TerminalTurnObserving {
    let label: String?
    let order: ObservationOrder?
    let fails: Bool
    let gate: TurnGate?
    let sleepsFirst: Bool
    let stuckSleep: Duration?
    private(set) var records: [TerminalTurnRecord] = []
    private var waiters: [Int: [CheckedContinuation<Void, Never>]] = [:]

    init(label: String? = nil, order: ObservationOrder? = nil, fails: Bool = false, gate: TurnGate? = nil, sleepsFirst: Bool = false, stuckSleep: Duration? = nil) {
        self.label = label
        self.order = order
        self.fails = fails
        self.gate = gate
        self.sleepsFirst = sleepsFirst
        self.stuckSleep = stuckSleep
        self.onObserve = nil
    }

    init(_ onObserve: @escaping @Sendable (TerminalTurnRecord) async -> Void) {
        label = nil
        order = nil
        fails = false
        gate = nil
        sleepsFirst = false
        stuckSleep = nil
        self.onObserve = onObserve
    }

    private var onObserve: (@Sendable (TerminalTurnRecord) async -> Void)?

    func observe(_ record: TerminalTurnRecord) async throws {
        // Cancellable work: aborts immediately when the observer inherits a
        // cancelled task context, which is exactly what the late-delivery
        // isolation must prevent.
        if sleepsFirst { try await Task.sleep(for: .milliseconds(10)) }
        records.append(record)
        let continuations = waiters.removeValue(forKey: records.count) ?? []
        continuations.forEach { $0.resume() }
        if let stuckSleep { try await Task.sleep(for: stuckSleep) }
        if let label, let order { await order.append(label) }
        if let onObserve { await onObserve(record) }
        if let gate { await gate.wait() }
        if fails { throw TestObserverError.failed }
    }

    func waitForRecords(_ expected: Int) async {
        guard records.count < expected else { return }
        await withCheckedContinuation { continuation in
            waiters[expected, default: []].append(continuation)
        }
    }
}

private enum TestObserverError: Error, Sendable {
    case failed
}

private actor ObservationOrder {
    private(set) var values: [String] = []

    func append(_ value: String) {
        values.append(value)
    }
}

private actor CompletionFlag {
    private(set) var value = false

    func mark() {
        value = true
    }
}
