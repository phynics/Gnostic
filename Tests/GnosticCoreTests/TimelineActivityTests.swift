// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticACPWire
@_spi(RuntimeHost) @testable import GnosticCore
import GnosticProtocol
import Testing

@Suite("Owning Node Timeline activity", .timeLimit(.minutes(1)))
struct TimelineActivityTests {
    @Test("listing uses only the recovered index, including an interruption at the last epoch")
    func recovery() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let completed = UUID(), interrupted = UUID(), untouched = UUID()
        do {
            let journals = TimelineJournalStore(directoryURL: directory)
            let updates = TurnUpdateStore(timelineJournals: journals)
            for id in [completed, interrupted, untouched] {
                try await journals.ensureTimelineCreated(
                    timelineID: id, title: "History", runtimeInstanceID: UUID(), attachments: []
                )
            }
            let turn = try await updates.validatedClientTurnID("before-restart")
            for id in [completed, interrupted] {
                _ = try await updates.admit(timelineID: id, clientTurnID: turn, message: "go")
            }
            try await updates.recordOutcome(timelineID: completed, clientTurnID: turn, outcome: .succeeded(text: "done"))
        }

        let journals = TimelineJournalStore(directoryURL: directory)
        let updates = TurnUpdateStore(timelineJournals: journals)
        let turns = TurnCoordinator(ledger: updates)
        let permissions = PermissionCoordinator(updates: updates)
        func activity(_ id: UUID) async -> TimelineActivity? {
            await turns.activity(for: id, permissions: permissions, journals: journals)?.activity
        }
        let file = TimelineJournalStore.fileURL(for: completed, in: directory)
        let before = try Data(contentsOf: file)
        #expect(await activity(completed) == nil)
        #expect(try Data(contentsOf: file) == before)
        let missing = UUID()
        #expect(await activity(missing) == nil)
        #expect(!FileManager.default.fileExists(atPath: TimelineJournalStore.fileURL(for: missing, in: directory).path))

        _ = try await journals.timelineProjections()
        let recovered = try Data(contentsOf: file)
        #expect(await activity(completed) == .idle)
        #expect(await activity(untouched) == .idle)
        #expect(await activity(interrupted) == nil)
        #expect(try Data(contentsOf: file) == recovered)
        #expect(await turns.activity(for: completed, permissions: permissions, journals: nil) == nil)
    }

    private struct Unconfirmed: Error {}

    @Test("a Session with an unconfirmed resume is listed as blocked until a resume succeeds")
    func ambiguousSessionIsBlocked() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let journals = TimelineJournalStore(directoryURL: directory)
        let recorder = TimelineJournalRecorder(journals: journals)
        let id = UUID(), runtime = UUID()
        try await journals.ensureTimelineCreated(timelineID: id, title: "Test", runtimeInstanceID: runtime, attachments: [])
        let turns = TurnCoordinator(ledger: TurnUpdateStore(timelineJournals: journals))
        let permissions = PermissionCoordinator(updates: TurnUpdateStore())
        @Sendable func listed() async -> TimelineActivity? {
            await turns.activity(for: id, permissions: permissions, journals: journals)?.activity
        }
        // As the ACP backend does: uncertainty first, `live` once the Runtime confirms.
        @Sendable func record(_ state: TimelineJournalSessionState) async throws {
            try await recorder.appendSessionTransition(
                timelineID: id, sessionID: "runtime", runtimeInstanceID: runtime, state: state,
                projectKind: .scratch, cwd: "/session"
            )
        }

        await #expect(throws: (any Error).self) {
            _ = try await turns.execute(.init(message: "go", timelineID: id, clientTurnID: "first"), runtimeInstanceID: runtime) {
                try await record(.ambiguous)
                // The resume is not answered yet. The running Turn goes first.
                #expect(await listed() == .running)
                throw Unconfirmed()
            }
        }
        #expect(await listed() == .blocked)

        // A restart keeps the block, and the read stores nothing. It runs on a
        // copy, which avoids concurrent access to the journal of the running writer.
        let copy = directory.appendingPathExtension("restart")
        defer { try? FileManager.default.removeItem(at: copy) }
        try FileManager.default.copyItem(at: directory, to: copy)
        let recovered = TimelineJournalStore(directoryURL: copy)
        _ = try await recovered.timelineProjections()
        let file = TimelineJournalStore.fileURL(for: id, in: copy)
        let stored = try Data(contentsOf: file)
        let restarted = TurnCoordinator(ledger: TurnUpdateStore(timelineJournals: recovered))
        #expect(await restarted.activity(for: id, permissions: permissions, journals: recovered)?.activity == .blocked)
        #expect(try Data(contentsOf: file) == stored)

        _ = try await turns.execute(.init(message: "again", timelineID: id, clientTurnID: "second"), runtimeInstanceID: runtime) {
            try await record(.live)
            return "done"
        }
        #expect(await listed() == .idle)
    }

    @Test("a failed Turn needs its own confirmed idle, live and after restart", arguments: [false, true])
    func failedTurnActivity(interrupted: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let journals = TimelineJournalStore(directoryURL: directory)
        let id = UUID()
        try await journals.ensureTimelineCreated(timelineID: id, title: "History", runtimeInstanceID: UUID(), attachments: [])
        let updates = TurnUpdateStore(timelineJournals: journals)
        let journal = try await journals.journal(for: id)
        func idle(_ turn: String) async throws {
            try await journal.append(.acpUpdate(sessionID: "runtime", update: TurnSessionUpdate(
                timelineID: id, clientTurnID: turn, sequence: 1,
                update: .stateUpdate(.idle(stopReason: .error(nil), meta: nil)),
                terminal: true, terminalOutcome: .failed
            )))
        }
        for name in interrupted ? ["confirmed", "interrupted"] : ["confirmed"] {
            let turn = try await updates.validatedClientTurnID(name)
            _ = try await updates.admit(timelineID: id, clientTurnID: turn, message: "go")
            // A late idle from the previous admission cannot settle its successor.
            try await idle("confirmed")
            try await journal.append(.turnCompleted(clientTurnID: name, outcome: .failed, messageID: "inserted"))
            #expect(await journals.confirmsIdle(for: id) == (name == "confirmed"))
        }
        if interrupted {
            try await idle("interrupted")
            #expect(await journals.confirmsIdle(for: id) == false)
        }
        let recovered = TimelineJournalStore(directoryURL: directory)
        _ = try await recovered.timelineProjections()
        #expect(await recovered.confirmsIdle(for: id) == !interrupted)
    }

    enum Resolution: CaseIterable { case answer, expire, cancel, failedWrite }

    @Test("answerability follows the current Turn, even when recording its decision fails", arguments: Resolution.allCases)
    func permissionLifecycle(_ resolution: Resolution) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let journals = TimelineJournalStore(directoryURL: directory)
        let id = UUID(), runtime = UUID()
        try await journals.ensureTimelineCreated(timelineID: id, title: "Test", runtimeInstanceID: runtime, attachments: [])
        let updates = TurnUpdateStore(timelineJournals: journals)
        let turns = TurnCoordinator(ledger: updates)
        let permissions = PermissionCoordinator(
            updates: updates, unansweredBound: resolution == .expire ? .seconds(1) : .seconds(10)
        )
        @Sendable func activity() async -> TimelineActivity? {
            await turns.activity(for: id, permissions: permissions, journals: journals)?.activity
        }
        @Sendable func namedTurn() async -> String? {
            await turns.activity(for: id, permissions: permissions, journals: journals)?.activeClientTurnID
        }
        let request = BackendPermissionRequest(timelineID: id, clientTurnID: "first", toolCallID: "t", title: "Write")
        let turn = Task {
            try await turns.execute(.init(message: "go", timelineID: id, clientTurnID: "first"), runtimeInstanceID: runtime) {
                #expect(await activity() == .running)
                #expect(await namedTurn() == "first")
                let decision = Task { await permissions.requestApproval(for: request) }
                try await Self.waitForPending(1, on: permissions)
                #expect(await activity() == .waiting)
                #expect(await namedTurn() == "first")
                switch resolution {
                case .answer, .failedWrite:
                    if resolution == .failedWrite {
                        let file = TimelineJournalStore.fileURL(for: id, in: directory)
                        try FileManager.default.removeItem(at: file)
                        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
                    }
                    let accepted = await permissions.respond(
                        correlationID: request.correlationID, timelineID: id, clientTurnID: "first", approved: true
                    )
                    #expect(accepted == (resolution == .answer))
                case .cancel: decision.cancel()
                case .expire: break
                }
                let result = await decision.value
                #expect(result.isApproved == (resolution == .answer))
                try await Self.waitForPending(0, on: permissions)
                #expect(await activity() == .running)
                return "done"
            }
        }
        if resolution == .failedWrite {
            // The end record cannot be stored, so the Turn ends insertionUnknown.
            await #expect(throws: TurnError.insertionUnknown(timelineID: id, clientTurnID: "first")) {
                _ = try await turn.value
            }
            #expect(await activity() == nil)
        } else {
            _ = try await turn.value
            #expect(await activity() == .idle)
        }
        #expect(await namedTurn() == nil)
    }

    @Test("a Runtime can withdraw a permission while its Turn is still settling")
    func withdrawnPermission() async throws {
        let updates = TurnUpdateStore()
        let turns = TurnCoordinator(ledger: updates)
        let permissions = PermissionCoordinator(updates: updates)
        let id = UUID()
        let request = BackendPermissionRequest(timelineID: id, clientTurnID: "asking", toolCallID: "t", title: "Write")
        _ = try await turns.execute(.init(message: "go", timelineID: id, clientTurnID: "asking"), runtimeInstanceID: UUID()) {
            let approval = Task { await permissions.requestApproval(for: request) }
            defer { approval.cancel() }
            try await Self.waitForPending(1, on: permissions)
            #expect(await turns.activity(for: id, permissions: permissions, journals: nil)?.activity == .waiting)
            await Self.withdraw(approval, for: request, on: permissions)
            #expect(!Task.isCancelled)
            #expect(await turns.activity(for: id, permissions: permissions, journals: nil)?.activity == .running)
            #expect(!(await approval.value).isApproved)
            try await Self.waitForPending(0, on: permissions)
            return "done"
        }
    }

    // Keep the actor occupied across cancellation and the list predicate.
    // The asynchronous removal cannot run until both checks have finished.
    private static func withdraw(
        _ task: Task<PermissionDecision, Never>,
        for request: BackendPermissionRequest,
        on permissions: isolated PermissionCoordinator
    ) {
        task.cancel()
        #expect(permissions.pendingCount == 1)
        let answerable = permissions.hasAnswerableRequest(timelineID: request.timelineID, clientTurnID: request.clientTurnID)
        #expect(!answerable)
    }

    @Test("listing after cancel stops offering a permission before the Turn settles")
    @MainActor
    func cancellationWithdrawsWaitingActivity() async throws {
        let id = UUID(), instance = UUID()
        let manifest = NodeManifest(
            broker: .init(host: "127.0.0.1", port: 1883, namespace: "cancel-activity-\(id)"),
            node: .init(id: UUID()),
            runtimeInstances: [.init(id: instance, name: "Echo", defaultTimelineID: id, kind: "example-echo")],
            timelines: [.init(id: id, title: "Waiting", runtimeInstanceID: instance)]
        )
        let cleanup = AsyncStream<Void>.makeStream()
        var adapters = NodeRuntimeAdapters.default
        adapters.runtimeInstances.registerBackend(kind: "example-echo") { runtimeInstance, _, services, timelines in
            let backend = EchoRuntimeBackend(runtimeInstance: runtimeInstance, timelines: timelines)
            backend.onTurn = { timelineID in
                // Hold the permission entry and the Turn open until after the
                // list read. This models a delayed cancellation cleanup task.
                let approval = Task {
                    await services.permission.requestApproval(for: BackendPermissionRequest(
                        timelineID: timelineID, clientTurnID: "asking", toolCallID: "tool", title: "Write"
                    ))
                }
                let release = Task { for await _ in cleanup.stream {} }
                await release.value
                approval.cancel()
                _ = await approval.value
            }
            return backend
        }
        let runtime = try await NodeRuntime(plan: manifest.compileLaunchPlan(), adapters: adapters)
        try await runtime.start()
        let turn = Task { try await runtime.turn(.init(message: "go", timelineID: id, clientTurnID: "asking")) }
        do {
            let deadline = ContinuousClock.now + .seconds(5)
            while try await runtime.listTimelines().first?.activity != .waiting, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(try await runtime.listTimelines().first?.activity == .waiting)
            #expect(try await runtime.listTimelines().first?.activeClientTurnID == "asking")
            #expect(await runtime.cancelTurn(.init(timelineID: id, clientTurnID: "other")) == false)
            #expect(try await runtime.listTimelines().first?.activity == .waiting)
            try #require(await runtime.cancelTurn(.init(timelineID: id, clientTurnID: "asking")))
            #expect(try await runtime.listTimelines().first?.activity == .running)
            #expect(try await runtime.listTimelines().first?.activeClientTurnID == "asking")
        } catch {
            cleanup.continuation.finish()
            _ = await turn.result
            await runtime.shutdown()
            throw error
        }
        cleanup.continuation.finish()
        _ = await turn.result
        await runtime.shutdown()
    }

    @Test("a Turn whose end is in history is not listed as running before its release")
    func endInHistory() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let journals = TimelineJournalStore(directoryURL: directory)
        let id = UUID(), runtime = UUID()
        try await journals.ensureTimelineCreated(timelineID: id, title: "Test", runtimeInstanceID: runtime, attachments: [])
        let updates = TurnUpdateStore(timelineJournals: journals)
        let turns = TurnCoordinator(ledger: updates)
        let permissions = PermissionCoordinator(updates: updates)
        let recorded = AsyncStream<Void>.makeStream(), release = AsyncStream<Void>.makeStream()
        await turns.pauseAfterOutcome {
            recorded.continuation.yield()
            for await _ in release.stream {}
        }
        let turn = Task {
            try await turns.execute(.init(message: "go", timelineID: id, clientTurnID: "first"), runtimeInstanceID: runtime) {
                "done"
            }
        }
        for await _ in recorded.stream { break }
        let page = try await journals.history(.init(timelineID: id))
        #expect(page.entries.last?.outcome == .completed)
        #expect(await turns.retainedTimelineCount == 1)
        let observed = await turns.activity(for: id, permissions: permissions, journals: journals)
        #expect(observed?.activity == nil)
        #expect(observed?.activeClientTurnID == nil)
        release.continuation.finish()
        _ = try await turn.value
        #expect(await turns.activity(for: id, permissions: permissions, journals: journals)?.activity == .idle)
    }

    @Test("a list read that the end of its Turn overtakes does not name the Turn")
    func endOvertakesRead() async throws {
        let updates = TurnUpdateStore()
        let turns = TurnCoordinator(ledger: updates)
        let permissions = PermissionCoordinator(updates: updates)
        let id = UUID()
        let started = AsyncStream<Void>.makeStream(), finish = AsyncStream<Void>.makeStream()
        let looked = AsyncStream<Void>.makeStream(), resume = AsyncStream<Void>.makeStream()
        let recorded = AsyncStream<Void>.makeStream(), release = AsyncStream<Void>.makeStream()
        await turns.pauseAfterPermissionLookup {
            looked.continuation.yield()
            for await _ in resume.stream {}
        }
        await turns.pauseAfterOutcome {
            recorded.continuation.yield()
            for await _ in release.stream {}
        }
        let turn = Task {
            try await turns.execute(.init(message: "go", timelineID: id, clientTurnID: "first"), runtimeInstanceID: UUID()) {
                started.continuation.yield()
                for await _ in finish.stream {}
                return "done"
            }
        }
        for await _ in started.stream { break }
        let read = Task { await turns.activity(for: id, permissions: permissions, journals: nil) }
        for await _ in looked.stream { break }
        finish.continuation.finish()
        for await _ in recorded.stream { break }
        resume.continuation.finish()
        let observed = await read.value
        #expect(observed?.activity == nil)
        #expect(observed?.activeClientTurnID == nil)
        release.continuation.finish()
        _ = try await turn.value
    }

    @Test("a permission left by an earlier Turn cannot make its successor wait")
    func successor() async throws {
        let updates = TurnUpdateStore()
        let turns = TurnCoordinator(ledger: updates)
        let permissions = PermissionCoordinator(updates: updates, unansweredBound: .seconds(10))
        let id = UUID(), runtime = UUID()
        let request = BackendPermissionRequest(timelineID: id, clientTurnID: "previous", toolCallID: "x", title: "Write")
        _ = try await turns.execute(.init(message: "first", timelineID: id, clientTurnID: "previous"), runtimeInstanceID: runtime) {
            "done"
        }
        let stale = Task { await permissions.requestApproval(for: request) }
        defer { stale.cancel() }
        try await Self.waitForPending(1, on: permissions)
        _ = try await turns.execute(.init(message: "next", timelineID: id, clientTurnID: "next"), runtimeInstanceID: runtime) {
            let observed = await turns.activity(for: id, permissions: permissions, journals: nil)
            #expect(observed?.activity == .running)
            #expect(observed?.activeClientTurnID == "next")
            return "done"
        }
    }

    private static func waitForPending(_ count: Int, on permissions: PermissionCoordinator) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while await permissions.pendingCount != count, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(await permissions.pendingCount == count)
    }
}
