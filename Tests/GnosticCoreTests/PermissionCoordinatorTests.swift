// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import Testing

@testable import GnosticCore

@Suite("Permission coordination")
struct PermissionCoordinatorTests {
    @Test("a host-side failure is not reported as a client denial")
    func hostFailureIsDistinctFromDenial() async throws {
        // One retention slot, already occupied, so the permission request
        // cannot be recorded and the client never sees a choice.
        let updates = TurnUpdateStore(maxEntries: 1)
        try await updates.start(timelineID: UUID(), clientTurnID: "occupying-turn")
        let coordinator = PermissionCoordinator(updates: updates)

        let unavailable = await coordinator.requestApproval(for: BackendPermissionRequest(
            correlationID: "permission-capacity",
            timelineID: UUID(),
            clientTurnID: "turn-capacity",
            toolCallID: "call-capacity",
            title: "Write file"
        ))

        // The client was never asked, so this must not read as a denial.
        #expect(unavailable != .denied)
        guard case let .unavailable(reason) = unavailable else {
            Issue.record("Expected an unavailable decision, got \(unavailable).")
            return
        }
        #expect(reason == "retentionCapacityExceeded")
        #expect(!unavailable.isApproved)
    }

    @Test("a request nobody answers resolves as unavailable within the bound, and a late answer is refused")
    func unansweredRequestIsBounded() async throws {
        let updates = TurnUpdateStore()
        let coordinator = PermissionCoordinator(updates: updates, unansweredBound: .milliseconds(50))
        let timelineID = UUID()
        let request = BackendPermissionRequest(
            correlationID: "permission-unanswered",
            timelineID: timelineID,
            clientTurnID: "turn-unanswered",
            toolCallID: "call-unanswered",
            title: "Write file"
        )

        let decision = await coordinator.requestApproval(for: request)

        guard case let .unavailable(reason) = decision else {
            Issue.record("Expected an unavailable decision, got \(decision).")
            return
        }
        #expect(reason == "permissionUnanswered")
        #expect(await coordinator.pendingCount == 0)
        let lateAnswer = await coordinator.respond(
            correlationID: request.correlationID,
            timelineID: timelineID,
            clientTurnID: "turn-unanswered",
            approved: true
        )
        #expect(!lateAnswer)
    }

    /// The control never asks for approval, so it differs only in that step.
    @Test("a running Turn keeps its updates while other Turns fill the store", arguments: [false, true])
    func runningTurnIsNotEvicted(approval: Bool) async throws {
        let updates = TurnUpdateStore()
        let coordinator = PermissionCoordinator(updates: updates)
        let timelineID = UUID(), turn = "long-turn"
        try await updates.start(timelineID: timelineID, clientTurnID: turn, message: "go")
        for index in 1...5 {
            try await updates.append(timelineID: timelineID, clientTurnID: turn, kind: "assistant_text", text: "part \(index) ")
        }
        if approval {
            let request = BackendPermissionRequest(
                correlationID: "p1", timelineID: timelineID, clientTurnID: turn, toolCallID: "c1", title: "Write file"
            )
            async let decision = coordinator.requestApproval(for: request)
            while await coordinator.pendingCount == 0 { await Task.yield() }
            #expect(await coordinator.respond(correlationID: "p1", timelineID: timelineID, clientTurnID: turn, approved: true))
            #expect(await decision == .approved)
        }
        let before = try await updates.replay(timelineID: timelineID, clientTurnID: turn).updates.last?.sequence ?? 0
        let text = String(repeating: "x", count: 780)
        for other in 0..<6 {
            let id = UUID()
            try await updates.start(timelineID: id, clientTurnID: "other-\(other)", message: "m")
            for _ in 0..<400 { try await updates.append(timelineID: id, clientTurnID: "other-\(other)", kind: "assistant_text", text: text) }
        }
        let after = try await updates.append(timelineID: timelineID, clientTurnID: turn, kind: "assistant_text", text: "after")
        let replayed = try await updates.replay(timelineID: timelineID, clientTurnID: turn).updates.count
        #expect(after.sequence == before + 1, "approval=\(approval) before=\(before) after=\(after.sequence) replayed=\(replayed)")
    }

    @Test("a request that the Turn event log cannot store still reaches a client, which can answer it")
    func unwritableLogKeepsTheRequestAnswerable() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("turn-events.jsonl")
        let updates = TurnUpdateStore()
        try await updates.enableDurability(at: url)
        let coordinator = PermissionCoordinator(updates: updates)
        let timelineID = UUID(), turn = "unwritable-log"
        try await updates.start(timelineID: timelineID, clientTurnID: turn, message: "go")
        // Every write fails while a directory is in the place of the log.
        let saved = directory.appendingPathComponent("saved.jsonl")
        try FileManager.default.moveItem(at: url, to: saved)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)

        var events = await updates.events().makeAsyncIterator()
        async let decision = coordinator.requestApproval(for: BackendPermissionRequest(
            correlationID: "p1", timelineID: timelineID, clientTurnID: turn, toolCallID: "c1", title: "Write file"
        ))
        let event = await events.next()
        let request = try #require(event).update
        #expect(request.permissionState?.correlationID == "p1")
        #expect(request.permissionState?.permissionStatus == .pending)
        #expect(await coordinator.respond(correlationID: "p1", timelineID: timelineID, clientTurnID: turn, approved: true))
        #expect(await decision == .approved)

        // A restarted Node has no trace of the request.
        try FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: saved, to: url)
        let reader = TurnUpdateStore()
        try await reader.enableDurability(at: url)
        let recovered = try await reader.replay(timelineID: timelineID, clientTurnID: turn)
        #expect(recovered.updates.allSatisfy { $0.permissionState == nil && $0.permissionStates.isEmpty })
    }

    enum Eviction: CaseIterable, Sendable {
        /// The store keeps the identity of the evicted Turn.
        case keepsTheIdentity
        /// The identity left memory too, and only the journal knows the Turn.
        case losesTheIdentity
        /// There are no Timeline journals.
        case withoutJournals
    }

    @Test("a late permission cleanup leaves no entry for an evicted Turn", arguments: Eviction.allCases)
    func lateCleanupAfterEviction(_ eviction: Eviction) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let updates = TurnUpdateStore(
            maxEntries: 1,
            identityCapacity: eviction == .losesTheIdentity ? 1 : TurnUpdateStore.defaultIdentityCapacity,
            timelineJournals: eviction == .withoutJournals ? nil : TimelineJournalStore(directoryURL: directory)
        )
        let coordinator = PermissionCoordinator(updates: updates)
        let turns = TurnCoordinator(ledger: updates)
        let timelineID = UUID(), turn = "evicted"
        let request = BackendPermissionRequest(
            correlationID: "p1", timelineID: timelineID, clientTurnID: turn, toolCallID: "c1", title: "Write file"
        )
        let (started, start) = AsyncStream<Void>.makeStream()
        let (ends, end) = AsyncStream<Void>.makeStream()
        let running = Task {
            try await turns.execute(
                TurnRequest(message: "go", timelineID: timelineID, clientTurnID: turn), runtimeInstanceID: UUID()
            ) {
                start.finish()
                for await _ in ends {}
                return "done"
            }
        }
        for await _ in started {}
        let decision = Task { await coordinator.requestApproval(for: request) }
        try await waitUntil { await coordinator.pendingCount == 1 }
        end.finish()
        _ = try await running.value
        // The next Turn takes the only entry.
        _ = try await turns.execute(
            TurnRequest(message: "next", timelineID: UUID(), clientTurnID: "next"), runtimeInstanceID: UUID()
        ) { "next" }

        await coordinator.denyAll(reason: .unavailable)
        #expect(!(await decision.value).isApproved)
        if eviction != .losesTheIdentity {
            await #expect(throws: TurnUpdateStore.Error.self) {
                _ = try await updates.start(timelineID: timelineID, clientTurnID: turn)
            }
        }

        let replay = try await updates.replay(timelineID: timelineID, clientTurnID: turn)
        if eviction == .withoutJournals {
            #expect(replay.updates.isEmpty)
            #expect(replay.replayState == .notHeld)
        } else {
            #expect(replay.updates.map(\.kind) == ["completion"])
            #expect(replay.replayState == .ended)
        }
    }

    @Test("a request outside an admitted Turn leaves no entry that stays active")
    func unadmittedTurnIsFinished() async throws {
        let updates = TurnUpdateStore(maxEntries: 2)
        let coordinator = PermissionCoordinator(updates: updates)
        let request = BackendPermissionRequest(
            correlationID: "p1", timelineID: UUID(), clientTurnID: "unadmitted", toolCallID: "c1", title: "Write file"
        )
        async let decision = coordinator.requestApproval(for: request)
        while await coordinator.pendingCount == 0 { await Task.yield() }
        // A second request with the same correlation ID is refused, and keeps no slot.
        let duplicate = await coordinator.requestApproval(for: BackendPermissionRequest(
            correlationID: "p1", timelineID: UUID(), clientTurnID: "other", toolCallID: "c1", title: "Write file"
        ))
        #expect(duplicate == .unavailable(reason: "duplicateCorrelationID"))
        #expect(await coordinator.respond(
            correlationID: "p1", timelineID: request.timelineID, clientTurnID: "unadmitted", approved: true
        ))
        #expect(await decision == .approved)
        // Both slots are free again.
        for turn in ["next", "last"] { try await updates.start(timelineID: UUID(), clientTurnID: turn, message: "go") }
    }

    @Test("an answer inside the bound wins and the bound does not fire afterwards")
    func answerInsideTheBound() async throws {
        let updates = TurnUpdateStore()
        let coordinator = PermissionCoordinator(updates: updates, unansweredBound: .seconds(30))
        let timelineID = UUID()
        let request = BackendPermissionRequest(
            correlationID: "permission-answered",
            timelineID: timelineID,
            clientTurnID: "turn-answered",
            toolCallID: "call-answered",
            title: "Write file"
        )

        let decision = Task { await coordinator.requestApproval(for: request) }
        try await waitUntil { await coordinator.pendingCount == 1 }
        #expect(await coordinator.respond(
            correlationID: request.correlationID,
            timelineID: timelineID,
            clientTurnID: "turn-answered",
            approved: true
        ))
        #expect(await decision.value == .approved)
    }

    @Test("a cancelled caller clears its request, so its correlation ID can be used again")
    func cancelledCallerClearsPending() async throws {
        let updates = TurnUpdateStore()
        let coordinator = PermissionCoordinator(updates: updates, unansweredBound: .seconds(30))
        let request = BackendPermissionRequest(
            correlationID: "permission-cancelled",
            timelineID: UUID(),
            clientTurnID: "turn-cancelled",
            toolCallID: "call-cancelled",
            title: "Write file"
        )

        let waiting = Task { await coordinator.requestApproval(for: request) }
        try await waitUntil { await coordinator.pendingCount == 1 }
        waiting.cancel()
        #expect(!(await waiting.value).isApproved)
        try await waitUntil { await coordinator.pendingCount == 0 }

        let reused = Task { await coordinator.requestApproval(for: request) }
        try await waitUntil { await coordinator.pendingCount == 1 }
        #expect(await coordinator.respond(
            correlationID: request.correlationID,
            timelineID: request.timelineID,
            clientTurnID: "turn-cancelled",
            approved: true
        ))
        #expect(await reused.value == .approved)
    }

    @Test("a client that makes no decision settles the request at once as unavailable")
    func clientWithheldDecision() async throws {
        let updates = TurnUpdateStore()
        let coordinator = PermissionCoordinator(updates: updates, unansweredBound: .seconds(30))
        let timelineID = UUID()
        let request = BackendPermissionRequest(
            correlationID: "permission-withheld",
            timelineID: timelineID,
            clientTurnID: "turn-withheld",
            toolCallID: "call-withheld",
            title: "Write file"
        )

        let decision = Task { await coordinator.requestApproval(for: request) }
        try await waitUntil { await coordinator.pendingCount == 1 }
        #expect(await coordinator.respond(
            correlationID: request.correlationID,
            timelineID: timelineID,
            clientTurnID: "turn-withheld",
            approved: false,
            unavailableReason: "clientCancelled"
        ))

        #expect(await decision.value == .unavailable(reason: "clientCancelled"))
    }

    @Test("the provider forwards a withheld decision from the wire")
    func providerForwardsWithheldDecision() async throws {
        let updates = TurnUpdateStore()
        let coordinator = PermissionCoordinator(updates: updates, unansweredBound: .seconds(30))
        let provider = PermissionProvider(coordinator: coordinator)
        let timelineID = UUID()
        let request = BackendPermissionRequest(
            correlationID: "permission-wire",
            timelineID: timelineID,
            clientTurnID: "turn-wire",
            toolCallID: "call-wire",
            title: "Write file"
        )

        let decision = Task { await coordinator.requestApproval(for: request) }
        try await waitUntil { await coordinator.pendingCount == 1 }
        let parameters = try String(decoding: JSONEncoder().encode(TurnPermissionResponse(
            correlationID: request.correlationID,
            timelineID: timelineID,
            clientTurnID: "turn-wire",
            approved: false,
            unavailableReason: "clientCancelled"
        )), as: UTF8.self)
        _ = try await provider.handle(parameters: parameters)

        #expect(await decision.value == .unavailable(reason: "clientCancelled"))
    }

    @Test("an explicit client denial is reported as a denial")
    func explicitDenialIsADenial() async throws {
        let updates = TurnUpdateStore()
        let coordinator = PermissionCoordinator(updates: updates)
        let timelineID = UUID()
        let request = BackendPermissionRequest(
            correlationID: "permission-deny",
            timelineID: timelineID,
            clientTurnID: "turn-deny",
            toolCallID: "call-deny",
            title: "Write file"
        )

        let decision = Task { await coordinator.requestApproval(for: request) }
        try await waitUntil {
            (try? await updates.replay(timelineID: timelineID, clientTurnID: "turn-deny").updates
                .contains { $0.permissionState?.status == "pending" }) ?? false
        }
        #expect(await coordinator.respond(
            correlationID: "permission-deny",
            timelineID: timelineID,
            clientTurnID: "turn-deny",
            approved: false
        ))

        #expect(await decision.value == .denied)
    }

    @Test("a correlated permission response is single-use and replayable")
    func correlatedResponse() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let journals = TimelineJournalStore(directoryURL: directory)
        let updates = TurnUpdateStore(timelineJournals: journals)
        let coordinator = PermissionCoordinator(updates: updates)
        let timelineID = UUID()
        let request = BackendPermissionRequest(
            correlationID: "permission-1",
            timelineID: timelineID,
            clientTurnID: "turn-1",
            toolCallID: "call-1",
            title: "Write file"
        )

        let decision = Task { await coordinator.requestApproval(for: request) }
        try await waitUntil {
            (try? await updates.replay(timelineID: timelineID, clientTurnID: "turn-1").updates
                .contains { $0.permissionState?.status == "pending" }) ?? false
        }

        #expect(await coordinator.respond(
            correlationID: "permission-1",
            timelineID: timelineID,
            clientTurnID: "turn-1",
            approved: true
        ))
        #expect(await decision.value == .approved)
        let journal = try await journals.journal(for: timelineID)
        #expect(try await journal.replay().contains { record in
            if case let .permissionDecision(correlationID, clientTurnID, decision, approved) = record.payload {
                return correlationID == "permission-1" && clientTurnID == "turn-1" && decision == "approved" && approved
            }
            return false
        })
        #expect(!(await coordinator.respond(
            correlationID: "permission-1",
            timelineID: timelineID,
            clientTurnID: "turn-1",
            approved: true
        )))

        let replay = try await updates.replay(timelineID: timelineID, clientTurnID: "turn-1")
        #expect(replay.updates.compactMap(\.permissionState?.status) == ["pending", "selected"])
    }

    @Test("invalid permission identity is rejected before pending admission")
    func invalidPermissionIdentityIsRejected() async {
        let updates = TurnUpdateStore()
        let coordinator = PermissionCoordinator(updates: updates)
        let request = BackendPermissionRequest(
            correlationID: "invalid-permission",
            timelineID: UUID(),
            clientTurnID: "   ",
            toolCallID: "call-1",
            title: "Write file"
        )
        #expect(await coordinator.requestApproval(for: request) == .unavailable(reason: "invalidClientTurnID"))
        #expect(await coordinator.pendingCount == 0)
        #expect((await updates.retainedStateCounts).entries == 0)
    }

    @Test("connection loss withdraws every pending permission rather than denying it")
    func connectionLossWithdrawsPendingPermissions() async throws {
        let updates = TurnUpdateStore()
        let coordinator = PermissionCoordinator(updates: updates)
        let timelineID = UUID()
        let request = BackendPermissionRequest(
            correlationID: "permission-loss",
            timelineID: timelineID,
            clientTurnID: "turn-loss",
            toolCallID: "call-loss",
            title: "Delete file"
        )

        let decision = Task { await coordinator.requestApproval(for: request) }
        try await waitUntil { await coordinator.pendingCount == 1 }
        await coordinator.denyAll(reason: .connectionLost)

        // The client was never asked, so this is a withdrawal, not a denial.
        #expect(await decision.value == .unavailable(reason: "connection_lost"))
        let replay = try await updates.replay(timelineID: timelineID, clientTurnID: "turn-loss")
        #expect(replay.updates.last?.permissionState?.status == "connection_lost")
    }

    @Test("responses after connection loss cannot reopen a permission")
    func lateResponseAfterConnectionLossIsRejected() async throws {
        let updates = TurnUpdateStore()
        let coordinator = PermissionCoordinator(updates: updates)
        let timelineID = UUID()
        let request = BackendPermissionRequest(
            correlationID: "permission-late",
            timelineID: timelineID,
            clientTurnID: "turn-late",
            toolCallID: "call-late",
            title: "Delete file"
        )

        let decision = Task { await coordinator.requestApproval(for: request) }
        try await waitUntil { await coordinator.pendingCount == 1 }
        await coordinator.denyAll(reason: .connectionLost)

        #expect(await coordinator.requestApproval(for: request) == .unavailable(reason: "permissionMediationStopped"))
        #expect(!(await coordinator.respond(
            correlationID: request.correlationID,
            timelineID: timelineID,
            clientTurnID: request.clientTurnID,
            approved: true
        )))
        #expect(!(await decision.value.isApproved))
    }

    private func waitUntil(_ condition: @escaping @Sendable () async -> Bool) async throws {
        for _ in 0..<100 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("condition was not satisfied")
    }
}
