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

    private static func fourOptions(turn: String, timelineID: UUID) -> BackendPermissionRequest {
        BackendPermissionRequest(
            correlationID: "options", timelineID: timelineID, clientTurnID: turn, toolCallID: "c1",
            title: "Write file", options: [
                .init(optionID: "allow-always", name: "Always allow", kind: "allow_always"),
                .init(optionID: "allow-once", name: "Allow once", kind: "allow_once"),
                .init(optionID: "reject-always", name: "Always reject", kind: "reject_always"),
                .init(optionID: "reject-once", name: "Reject once", kind: "reject_once"),
            ]
        )
    }

    private static func answer(
        _ optionID: String?, approved: Bool, turn: String, timelineID: UUID
    ) -> TurnPermissionResponse {
        TurnPermissionResponse(
            correlationID: "options", timelineID: timelineID, clientTurnID: turn, approved: approved,
            selectedOptionID: optionID
        )
    }

    @Test("an answer selects its option, and one that names no offered option leaves the request open")
    func namedOptionIsSelected() async throws {
        let updates = TurnUpdateStore()
        let coordinator = PermissionCoordinator(updates: updates)
        let timelineID = UUID(), turn = "named"
        let decision = try await waiting(Self.fourOptions(turn: turn, timelineID: timelineID), on: coordinator)

        #expect(!(await coordinator.respond(Self.answer("unknown", approved: true, turn: turn, timelineID: timelineID))))
        #expect(await coordinator.pendingCount == 1)
        #expect(await coordinator.respond(Self.answer("reject-always", approved: false, turn: turn, timelineID: timelineID)))

        #expect(await decision.value == .selected(optionID: "reject-always"))
        let states = try await updates.replay(timelineID: timelineID, clientTurnID: turn).updates
            .compactMap(\.permissionState)
        #expect(states.map(\.permissionStatus) == [.pending, .denied])
        #expect(states.first?.options?.map(\.optionID) == ["allow-always", "allow-once", "reject-always", "reject-once"])
        #expect(states.last?.selectedOptionID == "reject-always")
        #expect(states.last?.options == nil)
    }

    @Test("a yes or no selects the one-time option", arguments: [true, false])
    func yesOrNoSelectsTheOneTimeOption(approved: Bool) async throws {
        let updates = TurnUpdateStore()
        let coordinator = PermissionCoordinator(updates: updates)
        let timelineID = UUID(), turn = "one-time"
        let decision = try await waiting(Self.fourOptions(turn: turn, timelineID: timelineID), on: coordinator)

        #expect(await coordinator.respond(Self.answer(nil, approved: approved, turn: turn, timelineID: timelineID)))

        #expect(await decision.value == (approved ? .approved : .denied))
        let resolved = try await updates.replay(timelineID: timelineID, clientTurnID: turn).updates.last
        #expect(resolved?.permissionState?.selectedOptionID == (approved ? "allow-once" : "reject-once"))
    }

    @Test("a yes or no without a one-time option ends the request as unavailable")
    func lastingOptionsOnlyNeedAChoice() async throws {
        let updates = TurnUpdateStore()
        let coordinator = PermissionCoordinator(updates: updates)
        let timelineID = UUID(), turn = "lasting"
        let decision = try await waiting(BackendPermissionRequest(
            correlationID: "options", timelineID: timelineID, clientTurnID: turn, toolCallID: "c1", title: "Write file",
            options: [.init(optionID: "allow-always", name: "Always allow", kind: "allow_always")]
        ), on: coordinator)

        #expect(await coordinator.respond(Self.answer(nil, approved: true, turn: turn, timelineID: timelineID)))

        #expect(await decision.value == .unavailable(reason: "permissionOptionRequired"))
        let resolved = try await updates.replay(timelineID: timelineID, clientTurnID: turn).updates.last
        #expect(resolved?.permissionState?.permissionStatus == .unavailable)
    }

    @Test("many options with the longest names reach a client live and in replay, and the log keeps no name")
    func longestOptionsFitTheBudget() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = directory.appendingPathComponent("turn-events.jsonl")
        let updates = TurnUpdateStore(maxEvents: 4)
        try await updates.enableDurability(at: log)
        let coordinator = PermissionCoordinator(updates: updates)
        let timelineID = UUID(), turn = "longest"
        try await updates.start(timelineID: timelineID, clientTurnID: turn, message: "go")
        let name = "secret-command " + String(repeating: "\"", count: 300)
        let options = (0..<20).map { index in
            BackendPermissionOption(
                optionID: "\(index)-" + String(repeating: "i", count: 200), name: name, kind: "allow_always"
            )
        }
        let events = await updates.events()
        async let decision = coordinator.requestApproval(for: BackendPermissionRequest(
            correlationID: "options", timelineID: timelineID, clientTurnID: turn, toolCallID: "c1",
            title: "Write file", options: options
        ))
        var iterator = events.makeAsyncIterator()
        let event = try #require(await iterator.next())

        let state = try #require(event.update.permissionState)
        let offered = try #require(state.options)
        #expect(offered.count == 16)
        #expect(state.optionsTruncated == true)
        #expect(offered.allSatisfy { $0.nameTruncated == true && $0.optionID.hasPrefix("sha256:") })
        #expect(try JSONEncoder().encode(event).count > 2_048)
        _ = try TurnProvider.updateEvent(event)
        let replayed = try await updates.replay(timelineID: timelineID, clientTurnID: turn).updates
        #expect(replayed.compactMap(\.permissionState).first?.options == offered)
        let stored = try String(contentsOf: log, encoding: .utf8)
        #expect(!stored.contains("secret-command"))

        // A compacted snapshot keeps the request and says that it left the options out.
        for _ in 0..<6 {
            try await updates.append(timelineID: timelineID, clientTurnID: turn, kind: "assistant_text", text: "more")
        }
        let snapshot = try await updates.replay(timelineID: timelineID, clientTurnID: turn).updates.first
        let kept = try #require(snapshot?.permissionStates.first)
        #expect(kept.correlationID == "options")
        #expect(kept.options == nil)
        #expect(kept.optionsTruncated == true)

        // The client names an option by the ID that it saw.
        #expect(await coordinator.respond(Self.answer(offered[3].optionID, approved: true, turn: turn, timelineID: timelineID)))
        #expect(await decision == .selected(optionID: options[3].optionID))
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
            if case let .permissionDecision(correlationID, clientTurnID, decision, approved, _, _, _) = record.payload {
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

    /// Starts `request` and returns its decision once the request waits for an
    /// answer. A request that ends without waiting fails with its decision.
    private func waiting(
        _ request: BackendPermissionRequest, on coordinator: PermissionCoordinator
    ) async throws -> Task<PermissionDecision, Never> {
        let observed = ObservedDecision()
        let decision = Task {
            let value = await coordinator.requestApproval(for: request)
            await observed.record(value)
            return value
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            if await coordinator.pendingCount > 0 { return decision }
            if await observed.value != nil { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let ended = await observed.value
        decision.cancel()
        Issue.record("The request did not wait for an answer. Decision: \(ended.map { "\($0)" } ?? "none")")
        throw CancellationError()
    }

    private func waitUntil(_ condition: @escaping @Sendable () async -> Bool) async throws {
        for _ in 0..<100 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("condition was not satisfied")
    }
}

private actor ObservedDecision {
    private(set) var value: PermissionDecision?

    func record(_ decision: PermissionDecision) { value = decision }
}
