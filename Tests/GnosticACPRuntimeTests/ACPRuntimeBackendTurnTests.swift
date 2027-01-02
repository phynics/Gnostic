// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
@testable import GnosticACPRuntime
import GnosticACPWire
@_spi(RuntimeHost) import GnosticCore
@testable import GnosticCore
import GnosticEventLog
import GnosticProtocol
import Testing

extension ACPRuntimeBackendTests {
    // MARK: - ADR 0019 section 5 and ADR 0021 Turn semantics

    /// The ordered wire events the fixture recorded, for example
    /// `["prompt 4", "cancel_request 4"]`.
    func wireEvents(_ file: URL) -> [String] {
        ((try? String(contentsOf: file, encoding: .utf8)) ?? "")
            .split(whereSeparator: \.isNewline).map(String.init)
    }

    private func waitForWireEvents(_ file: URL, count: Int) async throws {
        for _ in 0..<500 where wireEvents(file).count < count {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// Runs `body`, or reports `nil` when it has not settled within `seconds`.
    /// A regression that waits on the fixture instead of cancelling fails fast
    /// rather than holding the suite for the fixture's own deadline.
    private func settle<T: Sendable>(
        _ task: Task<T, any Error>,
        seconds: Int = 8
    ) async -> Result<T, any Error>? {
        let box = SettleBox<T>()
        let watcher = Task {
            do { await box.set(.success(try await task.value)) } catch { await box.set(.failure(error)) }
        }
        for _ in 0..<(seconds * 100) {
            if let result = await box.value { return result }
            try? await Task.sleep(for: .milliseconds(10))
        }
        watcher.cancel()
        return await box.value
    }

    private actor SettleBox<T: Sendable> {
        private(set) var value: Result<T, any Error>?

        func set(_ result: Result<T, any Error>) { value = result }
    }

    @Test("cancelling while insertion is pending sends $/cancel_request and a -32800 answer ends the Turn cancelled without session/cancel")
    @MainActor
    func cancelRequestPreventsInsertion() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let wireLog = stateHome.url.appendingPathComponent("wire.log")
        let backend = try backend(
            settings: fixtureSettings(stateHome: stateHome.url, wireLogFile: wireLog),
            timelines: [.init(id: timelineID, title: "Cancel before insertion")]
        )
        let turn = Task {
            try await backend.runTurn(
                .init(timelineID: timelineID, message: "[fixture:hold-before-insertion]", clientTurnID: "hold-1"),
                updates: RecordingUpdateSink()
            )
        }
        try await waitForWireEvents(wireLog, count: 1)
        await backend.cancelTurn(timelineID: timelineID, clientTurnID: "hold-1")

        let outcome = await settle(turn)
        guard case let .failure(error)? = outcome, case RuntimeBackendError.cancelled = error else {
            Issue.record("Expected the Turn to end cancelled, observed \(String(describing: outcome)).")
            await backend.shutdown()
            return
        }
        let events = wireEvents(wireLog)
        let promptID = try #require(events.first?.split(separator: " ").last.map(String.init))
        #expect(events == ["prompt \(promptID)", "cancel_request \(promptID)"])
        await backend.shutdown()
    }

    @Test("a success answer to $/cancel_request is followed by session/cancel")
    @MainActor
    func insertedDespiteCancelRequestIsFollowedBySessionCancel() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let wireLog = stateHome.url.appendingPathComponent("wire.log")
        let backend = try backend(
            settings: fixtureSettings(stateHome: stateHome.url, wireLogFile: wireLog),
            timelines: [.init(id: timelineID, title: "Inserted despite cancel request")]
        )
        let turn = Task {
            try await backend.runTurn(
                .init(
                    timelineID: timelineID,
                    message: "[fixture:hold-before-insertion] [fixture:insert-despite-cancel-request] [fixture:wait]",
                    clientTurnID: "insert-anyway-1"
                ),
                updates: RecordingUpdateSink()
            )
        }
        try await waitForWireEvents(wireLog, count: 1)
        await backend.cancelTurn(timelineID: timelineID, clientTurnID: "insert-anyway-1")

        let outcome = await settle(turn)
        guard case let .failure(error)? = outcome, case RuntimeBackendError.cancelled = error else {
            Issue.record("Expected the Turn to end cancelled, observed \(String(describing: outcome)).")
            await backend.shutdown()
            return
        }
        try await waitForWireEvents(wireLog, count: 3)
        let events = wireEvents(wireLog)
        let promptID = try #require(events.first?.split(separator: " ").last.map(String.init))
        #expect(events.count == 3)
        #expect(events.first == "prompt \(promptID)")
        #expect(events.dropFirst().first == "cancel_request \(promptID)")
        #expect(events.last?.hasPrefix("session_cancel ") == true)
        await backend.shutdown()
    }

    /// Runs one Turn the way `TurnService` does: through the coordinator, whose
    /// cancel closure reaches the backend before the coordinator cancels the
    /// Turn's task.
    @MainActor
    private func coordinatedTurn(
        _ coordinator: TurnCoordinator,
        backend: ACPRuntimeBackend,
        timelineID: UUID,
        message: String,
        clientTurnID: String,
        updates: any RuntimeBackendUpdateSink = RecordingUpdateSink()
    ) -> Task<TurnResult, any Error> {
        Task {
            try await coordinator.execute(
                TurnRequest(message: message, timelineID: timelineID, clientTurnID: clientTurnID),
                runtimeInstanceID: UUID(),
                cancel: { await backend.cancelTurn(timelineID: timelineID, clientTurnID: clientTurnID) }
            ) {
                try await backend.runTurn(
                    .init(timelineID: timelineID, message: message, clientTurnID: clientTurnID),
                    updates: updates
                )
            }
        }
    }

    @Test("a coordinator cancel that finds the prompt inserted anyway sends $/cancel_request, then session/cancel")
    @MainActor
    func coordinatorCancelFollowsASuccessAnswerWithSessionCancel() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let wireLog = stateHome.url.appendingPathComponent("wire.log")
        let backend = try backend(
            settings: fixtureSettings(stateHome: stateHome.url, wireLogFile: wireLog),
            timelines: [.init(id: timelineID, title: "Coordinator cancel, inserted")]
        )
        let coordinator = TurnCoordinator()
        let turn = coordinatedTurn(
            coordinator, backend: backend, timelineID: timelineID,
            message: "[fixture:hold-before-insertion] [fixture:insert-despite-cancel-request] [fixture:wait]",
            clientTurnID: "coordinated-insert-1"
        )
        try await waitForWireEvents(wireLog, count: 1)
        #expect(await coordinator.cancelTurn(timelineID: timelineID, clientTurnID: "coordinated-insert-1"))

        let outcome = await settle(turn)
        guard case let .failure(error)? = outcome, case TurnError.cancelled = error else {
            Issue.record("Expected the Turn to end cancelled, observed \(String(describing: outcome)).")
            await backend.shutdown()
            return
        }
        try await waitForWireEvents(wireLog, count: 3)
        let events = wireEvents(wireLog)
        let promptID = try #require(events.first?.split(separator: " ").last.map(String.init))
        #expect(events.count == 3)
        #expect(events.first == "prompt \(promptID)")
        #expect(events.dropFirst().first == "cancel_request \(promptID)")
        #expect(events.last?.hasPrefix("session_cancel ") == true)
        await backend.shutdown()
    }

    @Test("a coordinator cancel answered -32800 ends the Turn cancelled with no session/cancel")
    @MainActor
    func coordinatorCancelAnsweredRequestCancelledSendsNoSessionCancel() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let wireLog = stateHome.url.appendingPathComponent("wire.log")
        let backend = try backend(
            settings: fixtureSettings(stateHome: stateHome.url, wireLogFile: wireLog),
            timelines: [.init(id: timelineID, title: "Coordinator cancel, not inserted")]
        )
        let coordinator = TurnCoordinator()
        let turn = coordinatedTurn(
            coordinator, backend: backend, timelineID: timelineID,
            message: "[fixture:hold-before-insertion]", clientTurnID: "coordinated-hold-1"
        )
        try await waitForWireEvents(wireLog, count: 1)
        #expect(await coordinator.cancelTurn(timelineID: timelineID, clientTurnID: "coordinated-hold-1"))

        let outcome = await settle(turn)
        guard case let .failure(error)? = outcome, case TurnError.cancelled = error else {
            Issue.record("Expected the Turn to end cancelled, observed \(String(describing: outcome)).")
            await backend.shutdown()
            return
        }
        // Give a misbehaving backend time to send the follow-up before asserting silence.
        try await Task.sleep(for: .milliseconds(500))
        let events = wireEvents(wireLog)
        let promptID = try #require(events.first?.split(separator: " ").last.map(String.init))
        #expect(events == ["prompt \(promptID)", "cancel_request \(promptID)"])
        await backend.shutdown()
    }

    /// Starts a distinct Turn on a Timeline whose earlier Turn ended, and
    /// returns how the coordinator answered it.
    @MainActor
    private func nextTurnError(
        _ coordinator: TurnCoordinator,
        backend: ACPRuntimeBackend,
        timelineID: UUID
    ) async -> TurnError? {
        let next = coordinatedTurn(
            coordinator, backend: backend, timelineID: timelineID, message: "next Turn", clientTurnID: "next-1"
        )
        guard case let .failure(error)? = await settle(next, seconds: 4) else { return nil }
        return error as? TurnError
    }

    @Test("a Runtime that ignores session/cancel cannot hold the Timeline busy past the cancellation bound")
    @MainActor
    func runtimeIgnoringSessionCancelReleasesTheTimeline() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let wireLog = stateHome.url.appendingPathComponent("wire.log")
        let backend = try backend(
            settings: fixtureSettings(stateHome: stateHome.url, wireLogFile: wireLog),
            timelines: [.init(id: timelineID, title: "Runtime ignores cancel")],
            cancellationSettleSeconds: 1
        )
        let coordinator = TurnCoordinator()
        let sink = RecordingUpdateSink()
        let turn = coordinatedTurn(
            coordinator, backend: backend, timelineID: timelineID,
            message: "[fixture:ignore-cancel]", clientTurnID: "ignore-cancel-1", updates: sink
        )
        try await waitForWireEvents(wireLog, count: 1)
        // Cancel only once the prompt's answer reached the backend, so the
        // cancel finds the prompt inserted and sends `session/cancel` alone.
        try await sink.waitForInsertion()
        #expect(await coordinator.cancelTurn(timelineID: timelineID, clientTurnID: "ignore-cancel-1"))

        // The Runtime never reports `idle`. The Turn ends without claiming it
        // stopped, and the failure retires the backend.
        let outcome = await settle(turn, seconds: 6)
        guard case let .failure(error)? = outcome, case TurnError.lifecycleUnusable = error else {
            Issue.record("Expected a lifecycleUnusable end within the bound, observed \(String(describing: outcome)).")
            await backend.shutdown()
            return
        }
        let events = wireEvents(wireLog)
        #expect(events.count == 2)
        #expect(events.first?.hasPrefix("prompt ") == true)
        #expect(events.last?.hasPrefix("session_cancel ") == true)

        // The Timeline is free: the next Turn is rejected by the retired
        // backend, not by `timelineBusy`, and nothing reaches the Runtime.
        let next = await nextTurnError(coordinator, backend: backend, timelineID: timelineID)
        guard case .lifecycleUnusable? = next else {
            Issue.record("Expected the next Turn to meet the retired backend, observed \(String(describing: next)).")
            await backend.shutdown()
            return
        }
        #expect(wireEvents(wireLog) == events)
        await backend.shutdown()
    }

    @Test("an update after session/cancel does not settle a cancelled Turn")
    @MainActor
    func trailingUpdateDoesNotSettleACancelledTurn() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let wireLog = stateHome.url.appendingPathComponent("wire.log")
        let backend = try backend(
            settings: fixtureSettings(stateHome: stateHome.url, wireLogFile: wireLog),
            timelines: [.init(id: timelineID, title: "Trailing update")],
            cancellationSettleSeconds: 1
        )
        let coordinator = TurnCoordinator()
        let sink = RecordingUpdateSink()
        let turn = coordinatedTurn(
            coordinator, backend: backend, timelineID: timelineID,
            message: "[fixture:trailing-update-ignore-cancel]", clientTurnID: "trailing-1", updates: sink
        )
        try await sink.waitForInsertion()
        #expect(await coordinator.cancelTurn(timelineID: timelineID, clientTurnID: "trailing-1"))

        // The Runtime answers `session/cancel` with an update and never reports
        // `idle`. It did not confirm that it stopped, and the next Turn must not
        // start beside its work, so the Turn does not end `cancelled`.
        let outcome = await settle(turn, seconds: 6)
        guard case let .failure(error)? = outcome, case TurnError.lifecycleUnusable = error else {
            Issue.record("Expected a lifecycleUnusable end within the bound, observed \(String(describing: outcome)).")
            await backend.shutdown()
            return
        }
        await backend.shutdown()
    }

    private actor RejectingUpdateSink: RuntimeBackendUpdateSink {
        private(set) var rejected = false

        func append(_ update: RuntimeBackendUpdate) async throws {
            guard update.kind == .assistantText else { return }
            rejected = true
            throw TurnUpdateStore.Error.capacityExceeded
        }
    }

    enum UnsettledPrompt: CaseIterable, Sendable {
        case noIdle, cancelled, updateRejected, updateRejectedBeforeLostResponse, malformedResponse
    }

    @Test("an unsettled prompt retires the backend even after cancellation or a failed append",
          arguments: UnsettledPrompt.allCases)
    @MainActor
    func promptTimeoutWithoutIdleRetiresTheBackend(_ scenario: UnsettledPrompt) async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let wireLog = stateHome.url.appendingPathComponent("wire.log")
        let backend = try backend(
            settings: fixtureSettings(stateHome: stateHome.url, wireLogFile: wireLog),
            timelines: [.init(id: timelineID, title: "No idle")],
            promptTimeoutSeconds: 2
        )
        let coordinator = TurnCoordinator()
        let sink = RecordingUpdateSink()
        let rejecting = RejectingUpdateSink()
        let reject = scenario == .updateRejected || scenario == .updateRejectedBeforeLostResponse
        let lostResponse = scenario == .updateRejectedBeforeLostResponse || scenario == .malformedResponse
        let message = switch scenario {
        case .noIdle, .cancelled: "[fixture:ignore-cancel]"
        case .updateRejected: "[fixture:as-received] [fixture:ignore-cancel]"
        case .updateRejectedBeforeLostResponse: "[fixture:as-received] [fixture:drop-prompt-response]"
        case .malformedResponse: "[fixture:malformed-prompt-response]"
        }
        let turn = coordinatedTurn(
            coordinator, backend: backend, timelineID: timelineID,
            message: message, clientTurnID: "no-idle-1",
            updates: reject ? rejecting : sink
        )
        if scenario == .cancelled {
            // The remaining prompt time is shorter than the cancellation bound.
            try await sink.waitForInsertion()
            #expect(await coordinator.cancelTurn(timelineID: timelineID, clientTurnID: "no-idle-1"))
        }
        let outcome = await settle(turn, seconds: 6)
        if reject { #expect(await rejecting.rejected) }
        if case let .failure(error as TurnError)? = outcome {
            #expect(error.reasonCode == (lostResponse ? "insertionUnknown" : "backendLifecycleUnusable"))
        } else {
            Issue.record("Unexpected prompt timeout outcome \(String(describing: outcome)).")
        }
        // The Runtime may still be working, so the next Turn meets the retired
        // backend and nothing reaches the Runtime.
        let events = wireEvents(wireLog)
        let next = await nextTurnError(coordinator, backend: backend, timelineID: timelineID)
        await backend.shutdown()
        #expect(wireEvents(wireLog) == events)
        guard case .lifecycleUnusable? = next else {
            Issue.record("Expected the next Turn to meet the retired backend, observed \(String(describing: next)).")
            return
        }
    }

    @Test("a failed append followed by idle keeps the storage error and the usable Runtime")
    @MainActor
    func updateRejectionWithIdleKeepsRuntime() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let backend = try backend(
            settings: fixtureSettings(stateHome: stateHome.url),
            timelines: [.init(id: timelineID, title: "Idle after rejection")]
        )
        let rejecting = RejectingUpdateSink()
        let failure = await #expect(throws: RuntimeBackendError.self) {
            _ = try await backend.runTurn(.init(timelineID: timelineID, message: "first"), updates: rejecting)
        }
        #expect(await rejecting.rejected)
        #expect(failure?.reasonCode == "acpAgentFailure")
        let reply = try await backend.runTurn(
            .init(timelineID: timelineID, message: "next"), updates: RecordingUpdateSink()
        )
        await backend.shutdown()
        #expect(reply == "fixture reply: next")
    }

    /// The fixture sends idle before the prompt response for a normal reply.
    /// Waiting for both insertion and a suspended append puts idle in the
    /// forwarding queue without relying on the speed of the consumer.
    private actor BlockedSink: RuntimeBackendUpdateSink {
        private let release = AsyncStream<Void>.makeStream()
        private var blocked = false
        private var inserted = false
        private(set) var terminal: RuntimeBackendUpdate?
        private var downstream: (any RuntimeBackendUpdateSink)?

        func connect(_ sink: any RuntimeBackendUpdateSink) { downstream = sink }

        func bindMessage(_ messageID: String) async {
            await downstream?.bindMessage(messageID)
            #expect(messageID == "fixture-user-1")
            inserted = true
        }

        func append(_ update: RuntimeBackendUpdate) async throws {
            if !blocked && (update.kind == .assistantText || update.kind == .thought) {
                blocked = true
                for await _ in release.stream {}
            }
            if update.terminal { terminal = update }
            try await downstream?.append(update)
        }

        func waitUntilInserted() async throws {
            for _ in 0..<500 where !inserted {
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(inserted)
        }

        func waitUntilBlocked(expectInsertion: Bool = true) async throws {
            for _ in 0..<500 where !blocked || inserted != expectInsertion {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(blocked && inserted == expectInsertion)
        }

        func resume() { release.continuation.finish() }
    }

    @Test("the prompt deadline fences other Timelines only if idle is missing, even during a blocked append",
          arguments: [false, true])
    @MainActor
    func blockedForwarding(idle: Bool) async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let first = UUID()
        let second = UUID()
        let wire = stateHome.url.appendingPathComponent("wire.log")
        let backend = try backend(
            settings: fixtureSettings(stateHome: stateHome.url, wireLogFile: wire),
            timelines: [.init(id: first, title: "Blocked"), .init(id: second, title: "Probe")],
            promptTimeoutSeconds: 1
        )
        let coordinator = TurnCoordinator()
        let sink = BlockedSink()
        let turn = coordinatedTurn(
            coordinator, backend: backend, timelineID: first,
            message: idle ? "first" : "[fixture:as-received] [fixture:ignore-cancel]",
            clientTurnID: "blocked", updates: sink
        )
        try await sink.waitUntilBlocked()
        try await Task.sleep(for: .milliseconds(1300))
        let next = await nextTurnError(coordinator, backend: backend, timelineID: second)
        #expect(wireEvents(wire).count == (idle ? 2 : 1))
        await sink.resume()
        let outcome = await settle(turn)
        await backend.shutdown()
        if idle {
            #expect(next == nil)
            #expect(try outcome?.get().text == "fixture reply: first")
        } else {
            #expect(next?.reasonCode == "backendLifecycleUnusable")
            guard case .failure(let error as TurnError)? = outcome else {
                Issue.record("Expected a lifecycle failure, observed \(String(describing: outcome)).")
                return
            }
            #expect(error.reasonCode == "backendLifecycleUnusable")
        }
    }

    @Test("the Runtime's idle determines the result even if cancellation races forwarding",
          arguments: ["normal", "[fixture:idle-without-stop-reason]", "[fixture:max-tokens]"])
    @MainActor
    func cancelRacingIdle(_ message: String) async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let backend = try backend(
            settings: fixtureSettings(stateHome: stateHome.url),
            timelines: [.init(id: timelineID, title: "Cancel race")],
            cancellationSettleSeconds: 1
        )
        let coordinator = TurnCoordinator()
        let sink = BlockedSink()
        let turn = coordinatedTurn(
            coordinator, backend: backend, timelineID: timelineID,
            message: message, clientTurnID: "race", updates: sink
        )
        try await sink.waitUntilBlocked()
        #expect(await coordinator.cancelTurn(timelineID: timelineID, clientTurnID: "race"))
        if message == "normal" { try await Task.sleep(for: .milliseconds(1300)) }
        await sink.resume()
        let outcome = await settle(turn)
        let terminal = await sink.terminal
        await backend.shutdown()
        let reasonCode: String? = switch message {
        case "normal": nil
        case "[fixture:max-tokens]": "maxTokens"
        default: "endedUnspecified"
        }
        #expect(terminal?.kind == .completion)
        #expect(terminal?.reasonCode == reasonCode)
        #expect(try outcome?.get().text == "fixture reply: \(message)")
    }

    @Test("end_turn after a cancellation request still completes an inserted Turn")
    @MainActor
    func cancelRacingIdleBeforeInsertion() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let wire = stateHome.url.appendingPathComponent("wire.log")
        let backend = try backend(
            settings: fixtureSettings(stateHome: stateHome.url, wireLogFile: wire),
            timelines: [.init(id: timelineID, title: "Pending cancellation")]
        )
        let coordinator = TurnCoordinator()
        let sink = RecordingUpdateSink()
        let message = "[fixture:hold-before-insertion] [fixture:insert-despite-cancel-request]"
        let turn = coordinatedTurn(
            coordinator, backend: backend, timelineID: timelineID,
            message: message, clientTurnID: "pending", updates: sink
        )
        try await waitForWireEvents(wire, count: 1)
        #expect(await coordinator.cancelTurn(timelineID: timelineID, clientTurnID: "pending"))
        let outcome = await settle(turn)
        try await waitForWireEvents(wire, count: 3)
        let retry = coordinatedTurn(
            coordinator, backend: backend, timelineID: timelineID,
            message: message, clientTurnID: "pending"
        )
        let replay = await settle(retry)
        await backend.shutdown()
        let methods = wireEvents(wire).map { String($0.prefix { $0 != " " }) }
        #expect(methods == ["prompt", "cancel_request", "session_cancel"])
        #expect(await sink.updates.last?.kind == .completion)
        #expect(try outcome?.get().clientTurnID == "pending")
        #expect(try outcome?.get().text == "fixture reply: \(message)")
        #expect(try replay?.get().text == "fixture reply: \(message)")
        #expect(await sink.updates.allSatisfy { $0.kind == .completion })
    }

    /// Passes updates to the Turn store as a Node does: the ledger publishes the
    /// last update, after the end record.
    private struct StoreUpdateSink: RuntimeBackendUpdateSink {
        let store: TurnUpdateStore
        let timelineID: UUID
        let clientTurnID: String

        func append(_ update: RuntimeBackendUpdate) async throws {
            if update.terminal {
                let validated = try await store.validatedClientTurnID(clientTurnID)
                await store.holdFinalUpdate(timelineID: timelineID, clientTurnID: validated, update)
            } else {
                _ = try await store.append(
                    timelineID: timelineID, clientTurnID: clientTurnID, kind: update.kind.rawValue, text: update.text
                )
            }
        }
    }

    /// What the journal must say for each way a Runtime ends a Turn. `idle` is
    /// `nil` when the Runtime refused the prompt and sent none.
    struct RecordedReason: Sendable, CustomTestStringConvertible {
        let prompt: String
        let idle: String?
        let outcome: String
        let reasonCode: String?

        var testDescription: String { prompt }
    }

    @Test("the idle record and the end record of a Turn agree, and the end names its reason", arguments: [
        RecordedReason(prompt: "plain", idle: "completed", outcome: "completed", reasonCode: nil),
        RecordedReason(prompt: "[fixture:max-tokens]", idle: "completed", outcome: "completed", reasonCode: "maxTokens"),
        RecordedReason(
            prompt: "[fixture:max-turn-requests]", idle: "completed", outcome: "completed", reasonCode: "maxTurnRequests"
        ),
        RecordedReason(prompt: "[fixture:refusal]", idle: "failed", outcome: "failed", reasonCode: "refusal"),
        RecordedReason(prompt: "[fixture:idle-error]", idle: "failed", outcome: "failed", reasonCode: "runtimeError"),
        RecordedReason(
            prompt: "[fixture:unknown-stop-reason]", idle: "endedUnspecified", outcome: "endedUnspecified",
            reasonCode: "endedUnspecified"
        ),
        RecordedReason(prompt: "[fixture:terminal-error]", idle: nil, outcome: "failed", reasonCode: "acpAgentFailure"),
    ])
    @MainActor
    func idleAndEndRecordAgree(_ expected: RecordedReason) async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let runtimeID = UUID()
        let journals = TimelineJournalStore(directoryURL: stateHome.url.appendingPathComponent("journals"))
        try await journals.ensureTimelineCreated(
            timelineID: timelineID, title: "Reason", runtimeInstanceID: runtimeID, attachments: []
        )
        let store = TurnUpdateStore(timelineJournals: journals)
        let backend = try backend(
            settings: fixtureSettings(stateHome: stateHome.url),
            timelines: [.init(id: timelineID, title: "Reason")],
            runtimeInstanceID: runtimeID,
            optionalCapabilities: [TimelineJournalRecorder(journals: journals)]
        )
        let turn = coordinatedTurn(
            TurnCoordinator(ledger: store), backend: backend, timelineID: timelineID,
            message: expected.prompt, clientTurnID: "reason",
            updates: StoreUpdateSink(store: store, timelineID: timelineID, clientTurnID: "reason")
        )
        let outcome = await settle(turn)
        let replay = try await store.replay(timelineID: timelineID, clientTurnID: "reason")
        await backend.shutdown()

        switch (expected.outcome, outcome) {
        case ("failed", .failure(let error as TurnError)?):
            #expect(error.reasonCode == expected.reasonCode)
        case ("completed", .success?), ("endedUnspecified", .success?):
            break
        default:
            Issue.record("Unexpected result \(String(describing: outcome)).")
        }
        #expect(replay.updates.last?.reasonCode == expected.reasonCode)

        let records = try await journals.journal(for: timelineID).replay()
        let idle = records.compactMap { record -> String? in
            guard case let .acpUpdate(_, update) = record.payload, update.terminal else { return nil }
            return update.terminalOutcome?.rawValue
        }
        #expect(idle == [expected.idle].compactMap { $0 })
        let ends = try records.compactMap { record -> [String: Any]? in
            let payload = try JSONSerialization.jsonObject(with: JSONEncoder().encode(record.payload)) as? [String: Any]
            return payload?["turnCompleted"] as? [String: Any]
        }
        let end = try #require(ends.first)
        #expect(ends.count == 1)
        #expect(end["outcome"] as? String == expected.outcome)
        #expect(end["reasonCode"] as? String == expected.reasonCode)
    }

    // MARK: - A Turn whose prompt was never sent (#1040)

    /// What a replay, the history and a retry say about a Turn that a restart
    /// left without an end.
    private static let recoveredAsNotSent = ["promptNotSent", "failed", "promptNotSent", "promptNotSent"]
    private static let recoveredAsUnknown = ["insertionUnknown", "insertionUnknown", "none", "insertionUnknown"]

    /// Reads the journals of `directory` as a restarted Node does. The retry
    /// must not run.
    private func recovered(
        _ directory: URL, timelineID: UUID, clientTurnID: String
    ) async throws -> [String] {
        let journals = TimelineJournalStore(directoryURL: directory)
        let store = TurnUpdateStore(timelineJournals: journals)
        let replay = try await store.replay(timelineID: timelineID, clientTurnID: clientTurnID, message: clientTurnID)
        let history = try await journals.history(.init(timelineID: timelineID, anchor: .newest, limit: 20))
        let end = try #require(history.entries.last { $0.clientTurnID == clientTurnID })
        let retry = await #expect(throws: TurnError.self) {
            _ = try await TurnCoordinator(ledger: store).execute(
                TurnRequest(message: clientTurnID, timelineID: timelineID, clientTurnID: clientTurnID),
                runtimeInstanceID: UUID()
            ) {
                Issue.record("A retry dispatched an admitted Turn.")
                return "duplicate"
            }
        }
        return [
            replay.updates.last?.reasonCode ?? "none", end.outcome?.rawValue ?? "none",
            end.reasonCode ?? "none", retry?.reasonCode ?? "none",
        ]
    }

    /// Runs one Turn of a Node whose backend promises dispatch records. The
    /// client Turn ID is also the prompt. `afterAdmission` runs before the
    /// backend has the Turn.
    @MainActor
    private func promisingTurn(
        _ coordinator: TurnCoordinator, backend: ACPRuntimeBackend, store: TurnUpdateStore,
        timelineID: UUID, clientTurnID: String,
        afterAdmission: @escaping @Sendable () throws -> Void = {}
    ) -> Task<TurnResult, any Error> {
        Task {
            try await coordinator.execute(
                TurnRequest(message: clientTurnID, timelineID: timelineID, clientTurnID: clientTurnID),
                runtimeInstanceID: UUID(), recordsDispatch: true
            ) {
                try afterAdmission()
                return try await backend.runTurn(
                    .init(timelineID: timelineID, message: clientTurnID, clientTurnID: clientTurnID),
                    updates: StoreUpdateSink(store: store, timelineID: timelineID, clientTurnID: clientTurnID)
                )
            }
        }
    }

    /// The end of `task`. A Turn that stalls is cancelled and fails the test.
    private func ended<T: Sendable>(
        _ task: Task<T, any Error>, seconds: Int = 8
    ) async throws -> Result<T, any Error> {
        let result = await settle(task, seconds: seconds)
        if result == nil { task.cancel() }
        return try #require(result, "The Turn did not end within \(seconds) seconds.")
    }

#if DEBUG
    @Test(
        "a Turn that stopped before its prompt was sent recovers as promptNotSent",
        .timeLimit(.minutes(1)), arguments: [false, true]
    )
    @MainActor
    func stoppedTurnSaysWhetherItsPromptCanHaveLeft(sessionWasUsed: Bool) async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let runtimeID = UUID()
        let journalDirectory = stateHome.url.appendingPathComponent("journals")
        let beforeBackend = stateHome.url.appendingPathComponent("before-backend")
        let beforePrompt = stateHome.url.appendingPathComponent("before-prompt")
        let journals = TimelineJournalStore(directoryURL: journalDirectory)
        try await journals.ensureTimelineCreated(
            timelineID: timelineID, title: "Dispatch", runtimeInstanceID: runtimeID, attachments: []
        )
        let store = TurnUpdateStore(timelineJournals: journals)
        let backend = try backend(
            settings: fixtureSettings(stateHome: stateHome.url),
            timelines: [.init(id: timelineID, title: "Dispatch")],
            runtimeInstanceID: runtimeID,
            optionalCapabilities: [TimelineJournalRecorder(journals: journals)]
        )
        let coordinator = TurnCoordinator(ledger: store)
        let journalFile = TimelineJournalStore.fileURL(for: timelineID, in: journalDirectory)
        // The file as a Node that stops here leaves it.
        @Sendable func copyJournal(to directory: URL) throws {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try FileManager.default.copyItem(
                at: journalFile, to: TimelineJournalStore.fileURL(for: timelineID, in: directory)
            )
        }
        if sessionWasUsed {
            let first = try await ended(promisingTurn(
                coordinator, backend: backend, store: store, timelineID: timelineID, clientTurnID: "earlier"
            ))
            _ = try first.get()
        }
        backend.testBeforePrompt = { try copyJournal(to: beforePrompt) }
        let outcome = try await ended(promisingTurn(
            coordinator, backend: backend, store: store, timelineID: timelineID, clientTurnID: "stopped",
            afterAdmission: { try copyJournal(to: beforeBackend) }
        ))
        await backend.shutdown()
        _ = try outcome.get()

        #expect(
            try await recovered(beforeBackend, timelineID: timelineID, clientTurnID: "stopped")
                == Self.recoveredAsNotSent
        )
        #expect(
            try await recovered(beforePrompt, timelineID: timelineID, clientTurnID: "stopped")
                == Self.recoveredAsUnknown
        )
    }
#endif

    @Test("a stopped Turn stays insertionUnknown without the promise, or when records can be missing")
    @MainActor
    func stoppedTurnIsUnknownByDefault() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let cases: [(name: String, promised: Bool, damaged: Bool)] = [
            ("no promise", false, false), ("promise", true, false), ("damaged", true, true),
        ]
        for entry in cases {
            let timelineID = UUID()
            let directory = stateHome.url.appendingPathComponent(UUID().uuidString)
            let journals = TimelineJournalStore(directoryURL: directory)
            try await journals.ensureTimelineCreated(
                timelineID: timelineID, title: "Default", runtimeInstanceID: UUID(), attachments: []
            )
            let store = TurnUpdateStore(timelineJournals: journals)
            _ = try await store.admit(
                timelineID: timelineID, clientTurnID: store.validatedClientTurnID("turn"), message: "turn",
                recordsDispatch: entry.promised
            )
            if entry.damaged {
                let file = try FileHandle(forWritingTo: TimelineJournalStore.fileURL(for: timelineID, in: directory))
                try file.seekToEnd()
                try file.write(contentsOf: Data("damaged\n".utf8))
                try file.close()
            }
            let expected = entry.promised && !entry.damaged ? Self.recoveredAsNotSent : Self.recoveredAsUnknown
            #expect(
                try await recovered(directory, timelineID: timelineID, clientTurnID: "turn") == expected,
                "\(entry.name)"
            )
        }
    }

    @Test("a quarantine leaves a Turn that an earlier epoch ended as promptNotSent")
    @MainActor
    func quarantineKeepsATurnThatAnEarlierEpochEnded() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let directory = stateHome.url.appendingPathComponent("journals")
        try await TimelineJournalStore(directoryURL: directory).ensureTimelineCreated(
            timelineID: timelineID, title: "Earlier", runtimeInstanceID: UUID(), attachments: []
        )
        // Each store is a Node process: its first record starts an epoch.
        for clientTurnID in ["earlier", "later"] {
            let store = TurnUpdateStore(timelineJournals: TimelineJournalStore(directoryURL: directory))
            _ = try await store.admit(
                timelineID: timelineID, clientTurnID: store.validatedClientTurnID(clientTurnID),
                message: clientTurnID, recordsDispatch: true
            )
        }
        let file = try FileHandle(forWritingTo: TimelineJournalStore.fileURL(for: timelineID, in: directory))
        try file.seekToEnd()
        try file.write(contentsOf: Data("damaged\n".utf8))
        try file.close()

        #expect(
            try await recovered(directory, timelineID: timelineID, clientTurnID: "earlier")
                == Self.recoveredAsNotSent
        )
        #expect(
            try await recovered(directory, timelineID: timelineID, clientTurnID: "later")
                == Self.recoveredAsUnknown
        )
    }

    @Test("a prompt leaves only after its dispatch record is on disk", .timeLimit(.minutes(1)))
    @MainActor
    func promptFollowsItsDispatchRecord() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let runtimeID = UUID()
        let wire = stateHome.url.appendingPathComponent("wire.log")
        let journalDirectory = stateHome.url.appendingPathComponent("journals")
        let journalFile = TimelineJournalStore.fileURL(for: timelineID, in: journalDirectory)
        let aside = stateHome.url.appendingPathComponent("journal-aside")
        let journals = TimelineJournalStore(directoryURL: journalDirectory)
        try await journals.ensureTimelineCreated(
            timelineID: timelineID, title: "Order", runtimeInstanceID: runtimeID, attachments: []
        )
        let store = TurnUpdateStore(timelineJournals: journals)
        var settings = try fixtureSettings(stateHome: stateHome.url, wireLogFile: wire)
        settings["env.GNOSTIC_ACP_FIXTURE_DISPATCH_JOURNAL_FILE"] = .string(journalFile.path)
        let backend = try backend(
            settings: settings,
            timelines: [.init(id: timelineID, title: "Order")],
            runtimeInstanceID: runtimeID,
            optionalCapabilities: [TimelineJournalRecorder(journals: journals)]
        )
        let coordinator = TurnCoordinator(ledger: store)
        // The first Turn opens the Session, and the second finds it used.
        for clientTurnID in ["first", "second"] {
            let outcome = try await ended(promisingTurn(
                coordinator, backend: backend, store: store, timelineID: timelineID, clientTurnID: clientTurnID
            ))
            #expect(try outcome.get().text == "fixture reply: \(clientTurnID)")
        }
        // A folder in the place of the file makes the next write fail.
        let refused = try await ended(promisingTurn(
            coordinator, backend: backend, store: store, timelineID: timelineID, clientTurnID: "third",
            afterAdmission: {
                try FileManager.default.moveItem(at: journalFile, to: aside)
                try FileManager.default.createDirectory(at: journalFile, withIntermediateDirectories: false)
            }
        ))
        await backend.shutdown()
        if case .success = refused { Issue.record("A Turn without a dispatch record completed.") }
        let received = wireEvents(wire).map { $0.hasPrefix("prompt ") ? "prompt" : $0 }
        #expect(
            received == ["dispatch_record first", "prompt", "dispatch_record second", "prompt"],
            "received: \(received)"
        )
        try FileManager.default.removeItem(at: journalFile)
        try FileManager.default.moveItem(at: aside, to: journalFile)
        // The journal that failed a write cannot tell. A restart reads a whole file.
        let live = try await journals.history(.init(timelineID: timelineID, anchor: .newest, limit: 1))
        #expect(live.entries.last?.outcome == .insertionUnknown)
        #expect(
            try await recovered(journalDirectory, timelineID: timelineID, clientTurnID: "third")
                == Self.recoveredAsNotSent
        )
    }

    @Test("a Node records the promise only for a backend kind that makes it", .timeLimit(.minutes(1)), arguments: [false, true])
    @MainActor
    func admissionCarriesThePromiseOfItsBackendKind(promises: Bool) async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let runtimeInstanceID = UUID()
        let timelineID = UUID()
        let configuration = RuntimeBackendConfiguration(
            kind: ACPRuntimeBackend.kind, settings: try fixtureSettings(stateHome: stateHome.url)
        )
        let manifest = NodeManifest(
            broker: .init(host: "127.0.0.1", port: 1883, namespace: "acp-promise-\(UUID().uuidString.lowercased())"),
            node: .init(id: UUID()),
            runtimeInstances: [.init(
                id: runtimeInstanceID, name: "Promise", defaultTimelineID: timelineID, backend: configuration
            )],
            timelines: [.init(
                id: timelineID, title: "Promise", runtimeInstanceID: runtimeInstanceID,
                project: .local(stateHome.url.path)
            )]
        )
        let journalDirectory = stateHome.url.appendingPathComponent("timeline-journals")
        let nodeDirectory = journalDirectory.appendingPathComponent(manifest.node.id.uuidString.lowercased())
        let journalFile = TimelineJournalStore.fileURL(for: timelineID, in: nodeDirectory)
        let admitted = stateHome.url.appendingPathComponent("admitted")
        var adapters = NodeRuntimeAdapters.default
        if promises {
            adapters.runtimeInstances.registerBackend(
                kind: ACPRuntimeBackend.kind, settings: ACPRuntimeBackend.settingsSchema, recordsDispatch: true
            ) { runtimeInstance, backendConfiguration, services, timelines in
                try ACPRuntimeBackend(
                    runtimeInstance: runtimeInstance, configuration: backendConfiguration,
                    services: services, timelines: timelines
                )
            }
        } else {
            // `recordsDispatch` is left out: this case is its default.
            adapters.runtimeInstances.registerBackend(
                kind: ACPRuntimeBackend.kind, settings: ACPRuntimeBackend.settingsSchema
            ) { runtimeInstance, backendConfiguration, services, timelines in
                let backend = try ACPRuntimeBackend(
                    runtimeInstance: runtimeInstance, configuration: backendConfiguration,
                    services: services, timelines: timelines
                )
                return UnrecordingBackend(backend) {
                    // The journal as a Node that stops after the admission leaves it.
                    try FileManager.default.createDirectory(at: admitted, withIntermediateDirectories: true)
                    try FileManager.default.copyItem(
                        at: journalFile, to: TimelineJournalStore.fileURL(for: timelineID, in: admitted)
                    )
                }
            }
        }
        let runtime = try await NodeRuntime(
            plan: manifest.compileLaunchPlan(), adapters: adapters, timelineJournalDirectory: journalDirectory
        )
        try await runtime.start()
        let turn = Task {
            try await runtime.turn(.init(message: "plain", timelineID: timelineID, clientTurnID: "plain"))
        }
        let outcome = try await ended(turn, seconds: 30)
        await runtime.shutdown()
        _ = try outcome.get()

        let records = try AppendOnlyEventLog<TimelineJournalRecord>(fileURL: journalFile)
            .scan().records.map(\.payload.payload)
        let promised = records.compactMap { payload -> Bool? in
            if case let .turnAdmitted(_, _, _, _, _, recordsDispatch) = payload { return recordsDispatch ?? false }
            return nil
        }
        let dispatched = records.compactMap { payload -> String? in
            if case let .sessionTransition(_, _, _, _, _, _, _, dispatchedTurnID) = payload { return dispatchedTurnID }
            return nil
        }
        #expect(promised == [promises])
        #expect(dispatched == (promises ? ["plain"] : []))
        if !promises {
            let restarted = try await recovered(admitted, timelineID: timelineID, clientTurnID: "plain")
            #expect(restarted == Self.recoveredAsUnknown, "replay, outcome, reason, retry: \(restarted)")
        }
    }

    @Test("a replay and a retry agree on the text of a Turn that completed despite a cancellation")
    @MainActor
    func restartedReplayKeepsTheTextOfACancelRace() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let runtimeID = UUID()
        let wire = stateHome.url.appendingPathComponent("wire.log")
        let journalDirectory = stateHome.url.appendingPathComponent("journals")
        let eventLog = stateHome.url.appendingPathComponent("turn-events.jsonl")
        let journals = TimelineJournalStore(directoryURL: journalDirectory)
        try await journals.ensureTimelineCreated(timelineID: timelineID, title: "Race", runtimeInstanceID: runtimeID, attachments: [])
        let writer = TurnUpdateStore(timelineJournals: journals)
        try await writer.enableDurability(at: eventLog)
        let backend = try backend(
            settings: fixtureSettings(stateHome: stateHome.url, wireLogFile: wire),
            timelines: [.init(id: timelineID, title: "Race")],
            runtimeInstanceID: runtimeID,
            optionalCapabilities: [TimelineJournalRecorder(journals: journals)]
        )
        let coordinator = TurnCoordinator(ledger: writer)
        let message = "[fixture:hold-before-insertion] [fixture:insert-despite-cancel-request]"
        let turn = coordinatedTurn(
            coordinator, backend: backend, timelineID: timelineID, message: message, clientTurnID: "raced",
            updates: StoreUpdateSink(store: writer, timelineID: timelineID, clientTurnID: "raced")
        )
        try await waitForWireEvents(wire, count: 1)
        #expect(await coordinator.cancelTurn(timelineID: timelineID, clientTurnID: "raced"))
        let outcome = await settle(turn)
        await backend.shutdown()
        let answer = "fixture reply: \(message)"
        #expect(try outcome?.get().text == answer)

        func check(_ label: Comment) async throws {
            let reader = TurnUpdateStore(timelineJournals: TimelineJournalStore(directoryURL: journalDirectory))
            try await reader.enableDurability(at: eventLog)
            let replay = try await reader.replay(timelineID: timelineID, clientTurnID: "raced", message: message)
            #expect(replay.updates.filter(\.carriesAssistantText).compactMap(\.text).joined() == answer, label)
            #expect(replay.updates.filter(\.terminal).count == 1, label)
            #expect(replay.updates.last?.kind == "completion", label)
            let retry = try await TurnCoordinator(ledger: reader).execute(
                TurnRequest(message: message, timelineID: timelineID, clientTurnID: "raced"), runtimeInstanceID: UUID()
            ) {
                Issue.record("A retry dispatched an admitted Turn.")
                return "duplicate"
            }
            #expect(retry.text == answer, label)
        }
        try await check("with the Turn log")
        try FileManager.default.removeItem(at: eventLog)
        try await check("without the Turn log")
    }

    /// Answers each Turn without the Runtime, so it stores no dispatch record.
    /// `onTurn` runs after the Node admitted the Turn.
    @MainActor
    private final class UnrecordingBackend: RuntimeBackend {
        let backend: ACPRuntimeBackend
        let onTurn: () throws -> Void
        var identity: RuntimeInstanceIdentity { backend.identity }
        nonisolated var capabilities: RuntimeBackendOptionalSurfaces { [] }

        init(_ backend: ACPRuntimeBackend, onTurn: @escaping () throws -> Void) {
            self.backend = backend
            self.onTurn = onTurn
        }

        func runTurn(_: RuntimeBackendTurnRequest, updates _: any RuntimeBackendUpdateSink) async throws -> String {
            try onTurn()
            return "unrecorded"
        }

        func validateConfiguration() throws { try backend.validateConfiguration() }
        func operatedTimelines() async throws -> [RuntimeInstanceTimeline] { try await backend.operatedTimelines() }
        func createTimeline(id: UUID, title: String) async throws -> RuntimeInstanceTimeline {
            try await backend.createTimeline(id: id, title: title)
        }
        func removeTimeline(id: UUID) async { await backend.removeTimeline(id: id) }
        func renameTimeline(id: UUID, title: String) async throws -> RuntimeInstanceTimeline {
            try await backend.renameTimeline(id: id, title: title)
        }
        func cancel() async { await backend.cancel() }
        func shutdown() async { await backend.shutdown() }
    }

    /// Control forwarding and the interval between cleanup cancellation and shutdown.
    @MainActor
    private final class DelayedForwardingBackend: RuntimeBackend, RuntimeBackendTurnCancellation {
        let backend: ACPRuntimeBackend
        let sink: BlockedSink
        let drainBeforeShutdown: Bool
        private var siblingRunning = false
        var identity: RuntimeInstanceIdentity { backend.identity }
        nonisolated var capabilities: RuntimeBackendOptionalSurfaces { [.turnCancellation] }

        init(_ backend: ACPRuntimeBackend, sink: BlockedSink, drainBeforeShutdown: Bool) {
            self.drainBeforeShutdown = drainBeforeShutdown
            self.backend = backend
            self.sink = sink
        }

        func runTurn(_ request: RuntimeBackendTurnRequest, updates: any RuntimeBackendUpdateSink) async throws -> String {
            guard request.clientTurnID == "sibling" else { return try await backend.runTurn(request, updates: updates) }
            siblingRunning = true
            defer { siblingRunning = false }
            await sink.connect(updates)
            return try await backend.runTurn(request, updates: sink)
        }

        func validateConfiguration() throws { try backend.validateConfiguration() }
        func operatedTimelines() async throws -> [RuntimeInstanceTimeline] { try await backend.operatedTimelines() }
        func createTimeline(id: UUID, title: String) async throws -> RuntimeInstanceTimeline {
            try await backend.createTimeline(id: id, title: title)
        }
        func removeTimeline(id: UUID) async { await backend.removeTimeline(id: id) }
        func renameTimeline(id: UUID, title: String) async throws -> RuntimeInstanceTimeline {
            try await backend.renameTimeline(id: id, title: title)
        }
        func cancelTurn(timelineID: UUID, clientTurnID: String) async {
            await backend.cancelTurn(timelineID: timelineID, clientTurnID: clientTurnID)
        }
        func cancel() async { await backend.cancel() }
        func shutdown() async {
            // Let the fixture answer cleanup cancellation before the pipe closes.
            if drainBeforeShutdown {
                for _ in 0..<100 where siblingRunning {
                    try? await Task.sleep(for: .milliseconds(10))
                }
                #expect(!siblingRunning)
            }
            await backend.shutdown()
        }
    }

    @Test("Runtime loss withdraws a permission request before the owning Turn settles", .timeLimit(.minutes(1)))
    @MainActor
    func permissionRequestAtRuntimeLoss() async throws {
        let home = try makeTemporaryStateHome()
        defer { home.cleanup() }
        let id = UUID(), sibling = UUID(), runtimeID = UUID()
        let updates = TurnUpdateStore()
        let turns = TurnCoordinator(ledger: updates)
        let permissions = PermissionCoordinator(updates: updates)
        let instance = try backend(
            settings: fixtureSettings(stateHome: home.url),
            timelines: [
                .init(id: id, title: "Calling"),
                .init(id: sibling, title: "Exiting"),
            ],
            runtimeInstanceID: runtimeID, permission: permissions, promptTimeoutSeconds: 15
        )
        defer { await instance.shutdown() }
        _ = try await turns.execute(.init(message: "go", timelineID: id, clientTurnID: "asking"), runtimeInstanceID: runtimeID) {
            let call = Task {
                try await instance.runTurn(
                    .init(timelineID: id, message: "[fixture:permission]", clientTurnID: "asking"),
                    updates: RecordingUpdateSink()
                )
            }
            defer { call.cancel() }
            let limit = ContinuousClock.now + .seconds(10)
            while await permissions.pendingCount == 0 && ContinuousClock.now < limit {
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(await turns.activity(for: id, permissions: permissions, journals: nil)?.activity == .waiting)
            do {
                _ = try await instance.runTurn(
                    .init(timelineID: sibling, message: "[fixture:exit-after-insertion]", clientTurnID: "exits"),
                    updates: RecordingUpdateSink()
                )
                Issue.record("The sibling survived Runtime exit")
            } catch RuntimeBackendError.lifecycleUnusable {}
            if case .success = await call.result { Issue.record("The interrupted Turn succeeded") }
            // Keep the outer Turn admitted until these reads complete.
            #expect(!Task.isCancelled)
            #expect(await turns.activity(for: id, permissions: permissions, journals: nil)?.activity == .running)
            #expect(!(await permissions.hasAnswerableRequest(timelineID: id, clientTurnID: "asking")))
            return "settled"
        }
    }

    enum ApprovalFence: CaseIterable, Sendable {
        case cancellation, siblingTimeout, terminalIdle, refusal
    }

    @Test("a late answer to a permission request has no effect after cancellation, Runtime failure, refusal or idle",
          .timeLimit(.minutes(1)), arguments: ApprovalFence.allCases)
    @MainActor
    func permissionRequestAtFence(fence: ApprovalFence) async throws {
        let timeout = fence == .siblingTimeout
        let home = try makeTemporaryStateHome()
        defer { home.cleanup() }
        let id = UUID(), sibling = UUID(), probe = UUID()
        let updates = TurnUpdateStore()
        let turns = TurnCoordinator(ledger: updates)
        let permissions = PermissionCoordinator(updates: updates)
        let refuse = home.url.appendingPathComponent("refuse")
        var settings = try fixtureSettings(stateHome: home.url)
        settings["env.GNOSTIC_ACP_FIXTURE_REFUSE_PROMPT_FILE"] = .string(refuse.path)
        let instance = try backend(
            settings: settings,
            timelines: [
                .init(id: id, title: "Calling"),
                .init(id: sibling, title: "Blocked"), .init(id: probe, title: "Probe"),
            ],
            permission: permissions, promptTimeoutSeconds: timeout ? 3 : 15
        )
        let sink = BlockedSink()
        defer {
            await sink.resume()
            await instance.shutdown()
        }
        var blocked: Task<TurnResult, any Error>?
        var afterTimeout: ContinuousClock.Instant?
        if timeout {
            blocked = coordinatedTurn(
                turns, backend: instance, timelineID: sibling,
                message: "[fixture:as-received] [fixture:ignore-cancel]", clientTurnID: "blocked", updates: sink
            )
            try await sink.waitUntilBlocked()
            afterTimeout = .now + .milliseconds(3200)
            // Keep the asking prompt's own insertion deadline later than the sibling's idle deadline.
            try await Task.sleep(for: .seconds(1))
        }
        let release = AsyncStream<Void>.makeStream()
        defer { release.continuation.finish() }
        var routed = false
        if fence == .refusal {
            instance.testRefusalRouted = {
                routed = true
                for await _ in release.stream {}
            }
        }
        let message = switch fence {
        case .refusal: "[fixture:permission] [fixture:refuse-while-asking]"
        case .terminalIdle: "[fixture:permission-cancelled]"
        default: "[fixture:permission]"
        }
        let destination: any RuntimeBackendUpdateSink = fence == .terminalIdle ? sink : RecordingUpdateSink()
        let call = coordinatedTurn(
            turns, backend: instance, timelineID: id,
            message: message,
            clientTurnID: "asking", updates: destination
        )
        defer { call.cancel() }
        func pendingID(for turnID: String) async throws -> String {
            let limit = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < limit {
                let replay = try await updates.replay(timelineID: id, clientTurnID: turnID)
                if let pending = replay.updates.compactMap({ $0.permissionState?.correlationID }).first {
                    return pending
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            throw CancellationError()
        }
        let pending = try await pendingID(for: "asking")
        try #require(await turns.activity(for: id, permissions: permissions, journals: nil)?.activity == .waiting)
        if fence == .terminalIdle {
            // Replay the transport callback while the Runtime waits for the
            // decision. The fixture answers the prompt only after it.
            let sessionID = try #require(instance.sessionBinding(for: id)?.sessionID)
            let text = ReceivedACPUpdate(frame: #"""
                {"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"\#(sessionID)",
                 "update":{"sessionUpdate":"agent_message_chunk","messageId":"first","content":{"type":"text","text":"confirmed"}}}}
                """#)
            let idle = ReceivedACPUpdate(frame: #"""
                {"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"\#(sessionID)",
                 "update":{"sessionUpdate":"state_update","state":"idle","stopReason":"end_turn"}}}
                """#)
            try await instance.receiveSessionUpdate(sessionID: sessionID, update: text, through: .max)
            try await sink.waitUntilBlocked(expectInsertion: false)
            try await instance.receiveSessionUpdate(sessionID: sessionID, update: idle, through: 0)
            #expect(await turns.activity(for: id, permissions: permissions, journals: nil)?.activity == .waiting)
            try await instance.receiveSessionUpdate(sessionID: sessionID, update: idle, through: .max)
            #expect(await turns.activity(for: id, permissions: permissions, journals: nil)?.activity == .running)
        } else if fence == .refusal {
            try Data().write(to: refuse)
            for _ in 0..<500 where !routed { try await Task.sleep(for: .milliseconds(10)) }
            try #require(routed)
            #expect(await turns.activity(for: id, permissions: permissions, journals: nil)?.activity == .running)
        } else if let afterTimeout {
            try await Task.sleep(until: afterTimeout, clock: .continuous)
            let failure = await nextTurnError(turns, backend: instance, timelineID: probe)
            try #require(failure?.reasonCode == "backendLifecycleUnusable")
        } else {
            try #require(await turns.cancelTurn(timelineID: id, clientTurnID: "asking"))
        }
        #expect(await turns.activity(for: id, permissions: permissions, journals: nil)?.activity != .waiting)
        #expect(!(await permissions.hasAnswerableRequest(timelineID: id, clientTurnID: "asking")))
        let accepted = await permissions.respond(
            correlationID: pending, timelineID: id, clientTurnID: "asking", approved: true
        )
        #expect(!accepted)
        release.continuation.finish()
        await sink.resume()
        if let blocked { _ = await settle(blocked) }
        let result = await settle(call)
        if fence == .terminalIdle { #expect(try result?.get().text == "confirmed") }
        if fence == .refusal {
            guard case .failure(let error as TurnError)? = result else {
                Issue.record("Expected a refused prompt")
                return
            }
            #expect(error.reasonCode == "acpAgentFailure")
        }
        if !timeout {
            // Scoped cancellation must leave permission requests usable by the next Turn.
            let next = coordinatedTurn(
                turns, backend: instance, timelineID: id, message: "[fixture:permission]", clientTurnID: "next"
            )
            defer { next.cancel() }
            let fresh = try await pendingID(for: "next")
            try #require(fresh != pending)
            #expect(await permissions.respond(
                correlationID: fresh, timelineID: id, clientTurnID: "next", approved: true
            ))
            let outcome = await settle(next)
            _ = try #require(try outcome?.get())
        }
    }

    enum SiblingState: CaseIterable, Sendable {
        case waiting, completed, refused, waitingAtCollision
    }

    @Test("a session/new failure preserves confirmed sibling outcomes in the client and journal",
          arguments: SiblingState.allCases)
    @MainActor
    func sessionFailureRetiresSiblingTurn(state: SiblingState) async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let runtimeID = UUID()
        let first = UUID()
        let second = UUID()
        let wire = stateHome.url.appendingPathComponent("wire.log")
        let slow = stateHome.url.appendingPathComponent("slow")
        let collision = state == .waitingAtCollision
        var settings = try fixtureSettings(
            stateHome: stateHome.url, supportsList: false, reuseID: collision, wireLogFile: wire
        )
        if !collision {
            settings["env.GNOSTIC_ACP_FIXTURE_SLOW_REQUEST"] = .string("new")
            settings["env.GNOSTIC_ACP_FIXTURE_SLOW_REQUEST_FILE"] = .string(slow.path)
            settings["env.GNOSTIC_ACP_FIXTURE_SLOW_REQUEST_MS"] = .string("30000")
        }
        let configuration = RuntimeBackendConfiguration(kind: ACPRuntimeBackend.kind, settings: settings)
        let manifest = NodeManifest(
            broker: .init(host: "127.0.0.1", port: 1883, namespace: "acp-retirement-\(runtimeID)"),
            node: .init(id: UUID()),
            runtimeInstances: [.init(id: runtimeID, name: "Shared", defaultTimelineID: first, backend: configuration)],
            timelines: [first, second].map {
                .init(id: $0, title: $0.uuidString, runtimeInstanceID: runtimeID, project: .local(stateHome.url.path))
            }
        )
        let sink = BlockedSink()
        var adapters = NodeRuntimeAdapters.default
        adapters.runtimeInstances.registerBackend(
            kind: ACPRuntimeBackend.kind, settings: ACPRuntimeBackend.settingsSchema
        ) { runtimeInstance, configuration, services, timelines in
            let backend = try ACPRuntimeBackend(
                runtimeInstance: runtimeInstance, configuration: configuration, services: services, timelines: timelines,
                protocolTimeoutSeconds: 3
            )
            if state != .waiting {
                return DelayedForwardingBackend(backend, sink: sink, drainBeforeShutdown: collision)
            }
            return backend
        }
        let journals = stateHome.url.appendingPathComponent("timeline-journals")
        let runtime = try await NodeRuntime(
            plan: manifest.compileLaunchPlan(), adapters: adapters, timelineJournalDirectory: journals
        )
        try await runtime.start()
        let directory = journals.appendingPathComponent(manifest.node.id.uuidString.lowercased())
        let log = AppendOnlyEventLog<TimelineJournalRecord>(fileURL: TimelineJournalStore.fileURL(for: first, in: directory))
        let message = switch state {
        case .waiting: "[fixture:silent-ignore-cancel]"
        case .waitingAtCollision: "[fixture:wait]"
        case .completed: "settled"
        case .refused: "[fixture:hold-before-insertion] [fixture:progress-before-insertion]"
        }
        let sibling = Task {
            try await runtime.turn(.init(message: message, timelineID: first, clientTurnID: "sibling"))
        }
        try await waitForWireEvents(wire, count: 1)
        if collision { try await sink.waitUntilInserted() }
        if state == .completed { try await sink.waitUntilBlocked() }
        if state == .refused {
            try await sink.waitUntilBlocked(expectInsertion: false)
            #expect(await runtime.cancelTurn(.init(timelineID: first, clientTurnID: "sibling")))
            // The unused marker is restored only after the prompt refusal.
            // Hold the sink until the sibling has retired the Runtime.
            func restoredUnusedMarker() throws -> Bool {
                let uses = try log.scan().records.compactMap { record -> Bool? in
                    guard case let .sessionTransition(_, _, .live, _, _, unused, _, _) = record.payload.payload else { return nil }
                    return unused == true
                }
                return uses.suffix(2).elementsEqual([false, true])
            }
            for _ in 0..<500 {
                if try restoredUnusedMarker() { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(try restoredUnusedMarker())
        }
        let failure = await #expect(throws: TurnError.self) {
            _ = try await runtime.turn(.init(message: "new Session", timelineID: second, clientTurnID: "new"))
        }
        if !collision { #expect(FileManager.default.fileExists(atPath: slow.path)) }
        #expect(failure?.reasonCode == "backendLifecycleUnusable")
        await sink.resume()
        let outcome = await settle(sibling)
        let statuses = try await runtime.listTimelines()
        let row = try #require(statuses.first { $0.timelineID == first })
        switch state {
        case .waiting, .waitingAtCollision: #expect(row.activity == nil)
        case .completed, .refused: #expect(row.activity == .idle)
        }
        await runtime.shutdown()
        if state == .refused {
            if case let .failure(error)? = outcome {
                #expect(error as? TurnError == .cancelled(timelineID: first, clientTurnID: "sibling"))
            } else {
                Issue.record("Expected confirmed cancellation, observed \(String(describing: outcome))")
            }
        } else if state == .completed {
            #expect((try? outcome?.get().text) == "fixture reply: settled", "Observed \(String(describing: outcome))")
        } else if case let .failure(error)? = outcome, case let TurnError.lifecycleUnusable(_, _, detail) = error {
            #expect(detail.contains(runtimeID.uuidString))
        } else {
            Issue.record("Expected the sibling to fail on retirement, observed \(String(describing: outcome)).")
        }
        let completions = try log.scan().records.compactMap { record -> TurnTerminalOutcome? in
            guard case let .turnCompleted("sibling", outcome, messageID, _) = record.payload.payload else { return nil }
            #expect(messageID == (state == .refused ? nil : "fixture-user-1"))
            return outcome
        }
        let expected: TurnTerminalOutcome = switch state {
        case .waiting, .waitingAtCollision: .failed
        case .completed: .completed
        case .refused: .cancelled
        }
        #expect(completions == [expected])
    }

    @Test("a Runtime that answers the prompt late still gets a full bound to idle after session/cancel")
    @MainActor
    func lateAnswerGetsAFreshBoundFromSessionCancel() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let wireLog = stateHome.url.appendingPathComponent("wire.log")
        // The answer follows the cancel by 3 s and the idle follows
        // `session/cancel` by 3 s: 6 s after the cancel, past a 4 s bound that
        // started at the cancel, and inside one that starts at `session/cancel`.
        let backend = try backend(
            settings: fixtureSettings(stateHome: stateHome.url, wireLogFile: wireLog),
            timelines: [.init(id: timelineID, title: "Late answer, late idle")],
            cancellationSettleSeconds: 4
        )
        let coordinator = TurnCoordinator()
        let sink = RecordingUpdateSink()
        let turn = coordinatedTurn(
            coordinator, backend: backend, timelineID: timelineID,
            message: "[fixture:answer-late] [fixture:wait] [fixture:idle-late]",
            clientTurnID: "late-answer-1", updates: sink
        )
        // The Runtime's progress reaches the backend while the prompt is still
        // unanswered, so the cancel finds the prompt pending.
        try await sink.waitForUpdate()
        #expect(await coordinator.cancelTurn(timelineID: timelineID, clientTurnID: "late-answer-1"))

        let outcome = await settle(turn, seconds: 12)
        guard case let .failure(error)? = outcome, case TurnError.cancelled = error else {
            Issue.record("Expected the Runtime's late idle to end the Turn cancelled, observed \(String(describing: outcome)).")
            await backend.shutdown()
            return
        }
        let events = wireEvents(wireLog)
        #expect(events.count == 3)
        #expect(events.first?.hasPrefix("prompt ") == true)
        #expect(events.dropFirst().first?.hasPrefix("cancel_request ") == true)
        #expect(events.last?.hasPrefix("session_cancel ") == true)
        await backend.shutdown()
    }

    @Test("an unconfirmed cancel reaches the Turn service and retires the backend")
    @MainActor
    func unconfirmedCancelRetiresTheBackendThroughTheTurnService() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let runtimeInstanceID = UUID()
        let timelineID = UUID()
        let wireLog = stateHome.url.appendingPathComponent("wire.log")
        let promptRequests = stateHome.url.appendingPathComponent("prompt-requests.txt")
        let configuration = RuntimeBackendConfiguration(
            kind: ACPRuntimeBackend.kind,
            settings: try fixtureSettings(stateHome: stateHome.url, wireLogFile: wireLog, promptRequestFile: promptRequests)
        )
        let manifest = NodeManifest(
            broker: .init(host: "127.0.0.1", port: 1883, namespace: "acp-unconfirmed-cancel-\(UUID().uuidString.lowercased())"),
            node: .init(id: UUID()),
            runtimeInstances: [.init(id: runtimeInstanceID, name: "Unconfirmed cancel", defaultTimelineID: timelineID, backend: configuration)],
            timelines: [.init(id: timelineID, title: "Unconfirmed cancel", runtimeInstanceID: runtimeInstanceID, project: .local(stateHome.url.path))]
        )
        var adapters = NodeRuntimeAdapters.default
        adapters.runtimeInstances.registerBackend(
            kind: ACPRuntimeBackend.kind,
            settings: ACPRuntimeBackend.settingsSchema
        ) { runtimeInstance, backendConfiguration, services, timelines in
            try ACPRuntimeBackend(
                runtimeInstance: runtimeInstance,
                configuration: backendConfiguration,
                services: services,
                timelines: timelines,
                cancellationSettleSeconds: 1
            )
        }
        let runtime = try await NodeRuntime(plan: manifest.compileLaunchPlan(), adapters: adapters)
        try await runtime.start()
        let turn = Task {
            try await runtime.turn(.init(
                message: "[fixture:silent-ignore-cancel]", timelineID: timelineID, clientTurnID: "unconfirmed-1"
            ))
        }
        // The Runtime holds the prompt and sends nothing, so the cancel finds
        // the prompt dispatched whether or not its answer has arrived.
        try await waitForWireEvents(wireLog, count: 1)
        #expect(await runtime.backendHealth(for: runtimeInstanceID) == .healthy)
        #expect(await runtime.cancelTurn(.init(timelineID: timelineID, clientTurnID: "unconfirmed-1")))

        let outcome = await settle(turn, seconds: 8)
        guard case let .failure(error)? = outcome, case TurnError.lifecycleUnusable = error else {
            Issue.record("Expected a lifecycleUnusable end within the bound, observed \(String(describing: outcome)).")
            await runtime.shutdown()
            return
        }
        // The Turn service retired the backend because the Runtime never
        // confirmed that it stopped.
        #expect(await runtime.backendHealth(for: runtimeInstanceID) == .failed)
        #expect(wireEvents(promptRequests).count == 1)
        await runtime.shutdown()
    }

    @Test("a Runtime that never answers $/cancel_request ends the Turn insertionUnknown within the cancellation bound")
    @MainActor
    func unansweredCancelRequestEndsInsertionUnknown() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let wireLog = stateHome.url.appendingPathComponent("wire.log")
        let backend = try backend(
            settings: fixtureSettings(stateHome: stateHome.url, wireLogFile: wireLog),
            timelines: [.init(id: timelineID, title: "Runtime ignores cancel request")],
            cancellationSettleSeconds: 1
        )
        let coordinator = TurnCoordinator()
        let turn = coordinatedTurn(
            coordinator, backend: backend, timelineID: timelineID,
            message: "[fixture:hold-before-insertion] [fixture:ignore-cancel-request]",
            clientTurnID: "unanswered-cancel-1"
        )
        try await waitForWireEvents(wireLog, count: 1)
        #expect(await coordinator.cancelTurn(timelineID: timelineID, clientTurnID: "unanswered-cancel-1"))

        let outcome = await settle(turn, seconds: 6)
        guard case let .failure(error)? = outcome, case TurnError.insertionUnknown = error else {
            Issue.record("Expected insertionUnknown within the bound, observed \(String(describing: outcome)).")
            await backend.shutdown()
            return
        }
        let events = wireEvents(wireLog)
        let promptID = try #require(events.first?.split(separator: " ").last.map(String.init))
        #expect(events == ["prompt \(promptID)", "cancel_request \(promptID)"])
        let next = await nextTurnError(coordinator, backend: backend, timelineID: timelineID)
        guard case .lifecycleUnusable? = next else {
            Issue.record("Expected the next Turn to meet the retired backend, observed \(String(describing: next)).")
            await backend.shutdown()
            return
        }
        await backend.shutdown()
    }

    @Test("the wait for the prompt answer and the wait for idle share one limit")
    @MainActor
    func promptAnswerAndIdleShareOneLimit() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        var settings = try fixtureSettings(stateHome: stateHome.url)
        settings["env.GNOSTIC_ACP_FIXTURE_PROMPT_DELAY_MS"] = .string("5000")
        let backend = try backend(
            settings: settings, timelines: [.init(id: timelineID, title: "One limit")], promptTimeoutSeconds: 6
        )
        // Opens the Session, so that the measured Turn contains only the prompt.
        _ = try await backend.operatedTimelines()
        let start = ContinuousClock.now
        await #expect(throws: RuntimeBackendError.self) {
            _ = try await backend.runTurn(
                .init(timelineID: timelineID, message: "[fixture:ignore-cancel]", clientTurnID: "one-limit"),
                updates: RecordingUpdateSink()
            )
        }
        let duration = ContinuousClock.now - start
        #expect(duration > .seconds(5), "The Runtime answered the prompt before the limit.")
        #expect(duration < .seconds(10), "Two limits would end the Turn after 11 seconds.")
        await backend.shutdown()
    }

    @Test("a prompt that times out without a response is insertionUnknown and is not sent again")
    @MainActor
    func promptTimeoutIsInsertionUnknown() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let promptRequests = stateHome.url.appendingPathComponent("prompt-requests.txt")
        let backend = try backend(
            settings: fixtureSettings(stateHome: stateHome.url, promptRequestFile: promptRequests),
            timelines: [.init(id: timelineID, title: "Prompt timeout")],
            promptTimeoutSeconds: 1
        )
        let turn = Task {
            try await backend.runTurn(
                .init(timelineID: timelineID, message: "[fixture:drop-prompt-response]", clientTurnID: "timeout-1"),
                updates: RecordingUpdateSink()
            )
        }
        let outcome = await settle(turn, seconds: 8)
        guard case let .failure(error)? = outcome, case let RuntimeBackendError.insertionUnknown(failure) = error else {
            Issue.record("Expected insertionUnknown, observed \(String(describing: outcome)).")
            await backend.shutdown()
            return
        }
        // The timeout also marks the connection unusable, so the host retires it.
        #expect(failure?.code == "acpTransportUnusable")
        #expect(wireEvents(promptRequests).count == 1)
        await backend.shutdown()
    }

    /// Reads the Timeline journal each time the backend forwards assistant text,
    /// so the test sees whether the update was already durable.
    private actor DurabilityProbeSink: RuntimeBackendUpdateSink {
        private let store: TimelineJournalStore
        private let timelineID: UUID
        private(set) var forwarded: [String] = []
        private(set) var notYetDurable: [String] = []

        init(store: TimelineJournalStore, timelineID: UUID) {
            self.store = store
            self.timelineID = timelineID
        }

        func append(_ update: RuntimeBackendUpdate) async throws {
            guard update.kind == .assistantText, let text = update.text else { return }
            forwarded.append(text)
            let records = try await store.journal(for: timelineID).replay()
            let durable = records.contains { record in
                if case let .acpUpdate(_, journaled) = record.payload,
                   case let .agentMessageChunk(chunk)? = journaled.update,
                   case let .text(content) = chunk.content {
                    return content.text == text
                }
                return false
            }
            if !durable { notYetDurable.append(text) }
        }
    }

    @Test("an ACP update is durable in the Timeline journal before the backend forwards it")
    @MainActor
    func acpUpdateIsDurableBeforeForwarding() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let runtimeID = UUID()
        let store = TimelineJournalStore(directoryURL: stateHome.url.appendingPathComponent("journals"))
        try await store.ensureTimelineCreated(timelineID: timelineID, title: "Durable", runtimeInstanceID: runtimeID, attachments: [])
        let instance = try backend(
            settings: fixtureSettings(stateHome: stateHome.url),
            timelines: [NodeManifest.Timeline(id: timelineID, title: "Durable")],
            runtimeInstanceID: runtimeID,
            optionalCapabilities: [TimelineJournalRecorder(journals: store)]
        )
        let sink = DurabilityProbeSink(store: store, timelineID: timelineID)
        _ = try await instance.runTurn(.init(timelineID: timelineID, message: "durable first", clientTurnID: "durable-1"), updates: sink)

        let forwarded = await sink.forwarded
        let notYetDurable = await sink.notYetDurable
        #expect(forwarded.count == 2, "observed \(forwarded)")
        #expect(notYetDurable.isEmpty, "Forwarded before it was durable: \(notYetDurable)")
        await instance.shutdown()
    }

    @Test("cancelling after insertion sends session/cancel and never $/cancel_request")
    @MainActor
    func cancelAfterInsertionSendsSessionCancelOnly() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let wireLog = stateHome.url.appendingPathComponent("wire.log")
        let promptStarted = stateHome.url.appendingPathComponent("prompt-started")
        let backend = try backend(
            settings: fixtureSettings(stateHome: stateHome.url, promptStartedFile: promptStarted, wireLogFile: wireLog),
            timelines: [.init(id: timelineID, title: "Cancel after insertion")]
        )
        let sink = RecordingUpdateSink()
        let turn = Task {
            try await backend.runTurn(
                .init(timelineID: timelineID, message: "[fixture:wait]", clientTurnID: "after-insertion-1"),
                updates: sink
            )
        }
        for _ in 0..<500 where !FileManager.default.fileExists(atPath: promptStarted.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        // Cancel only once the prompt response reached the backend, so the
        // cancel finds the prompt inserted.
        try await sink.waitForInsertion()
        await backend.cancelTurn(timelineID: timelineID, clientTurnID: "after-insertion-1")

        let outcome = await settle(turn)
        guard case let .failure(error)? = outcome, case RuntimeBackendError.cancelled = error else {
            Issue.record("Expected the Turn to end cancelled, observed \(String(describing: outcome)).")
            await backend.shutdown()
            return
        }
        let events = wireEvents(wireLog)
        #expect(events.count == 2)
        #expect(events.first?.hasPrefix("prompt ") == true)
        #expect(events.last?.hasPrefix("session_cancel ") == true)
        await backend.shutdown()
    }

    @Test("a Turn cancelled before dispatch never sends session/prompt")
    @MainActor
    func turnCancelledBeforeDispatchSendsNoPrompt() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let wireLog = stateHome.url.appendingPathComponent("wire.log")
        let backend = try backend(
            settings: fixtureSettings(
                stateHome: stateHome.url,
                initializeDelayMilliseconds: 600,
                wireLogFile: wireLog
            ),
            timelines: [.init(id: timelineID, title: "Cancel before dispatch")]
        )
        let turn = Task {
            try await backend.runTurn(
                .init(timelineID: timelineID, message: "never sent", clientTurnID: "before-dispatch-1"),
                updates: RecordingUpdateSink()
            )
        }
        // The Runtime is still initializing, so the prompt has not been dispatched.
        try await Task.sleep(for: .milliseconds(150))
        turn.cancel()

        let outcome = await settle(turn, seconds: 15)
        if case .success? = outcome { Issue.record("A Turn cancelled before dispatch completed.") }
        #expect(outcome != nil)
        // Give a misbehaving backend time to dispatch before asserting silence.
        try await Task.sleep(for: .milliseconds(900))
        #expect(wireEvents(wireLog).isEmpty)
        await backend.shutdown()
    }

    @Test("a prompt response lost to a Runtime crash is insertionUnknown and the Turn is never dispatched again")
    @MainActor
    func lostPromptResponseIsInsertionUnknown() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let runtimeInstanceID = UUID()
        let timelineID = UUID()
        let promptRequests = stateHome.url.appendingPathComponent("prompt-requests.txt")
        let configuration = RuntimeBackendConfiguration(
            kind: ACPRuntimeBackend.kind,
            settings: try fixtureSettings(stateHome: stateHome.url, crashOnPrompt: true, promptRequestFile: promptRequests)
        )
        let manifest = NodeManifest(
            broker: .init(host: "127.0.0.1", port: 1883, namespace: "acp-lost-prompt-\(UUID().uuidString.lowercased())"),
            node: .init(id: UUID()),
            runtimeInstances: [.init(id: runtimeInstanceID, name: "Lost response", defaultTimelineID: timelineID, backend: configuration)],
            timelines: [.init(id: timelineID, title: "Lost response", runtimeInstanceID: runtimeInstanceID, project: .local(stateHome.url.path))]
        )
        var adapters = NodeRuntimeAdapters.default
        adapters.runtimeInstances.registerBackend(
            kind: ACPRuntimeBackend.kind,
            settings: ACPRuntimeBackend.settingsSchema
        ) { runtimeInstance, backendConfiguration, services, timelines in
            try ACPRuntimeBackend(
                runtimeInstance: runtimeInstance,
                configuration: backendConfiguration,
                services: services,
                timelines: timelines
            )
        }
        let journalDirectory = stateHome.url.appendingPathComponent("timeline-journals")
        let request = TurnRequest(message: "lose the response", timelineID: timelineID, clientTurnID: "lost-response-1")
        var runtime = try await NodeRuntime(
            plan: manifest.compileLaunchPlan(), adapters: adapters, timelineJournalDirectory: journalDirectory
        )
        try await runtime.start()

        for attempt in 1...2 {
            do {
                _ = try await runtime.turn(request)
                Issue.record("Attempt \(attempt) unexpectedly returned a result.")
            } catch let error as TurnError {
                #expect(error.reasonCode == "insertionUnknown", "attempt \(attempt) observed \(error.reasonCode)")
                #expect(!error.retryable)
            }
        }
        await runtime.shutdown()

        // A restarted Node answers from the Timeline journal and still sends nothing.
        runtime = try await NodeRuntime(
            plan: manifest.compileLaunchPlan(), adapters: adapters, timelineJournalDirectory: journalDirectory
        )
        try await runtime.start()
        do {
            _ = try await runtime.turn(request)
            Issue.record("The restarted Node unexpectedly returned a result.")
        } catch let error as TurnError {
            #expect(error.reasonCode == "insertionUnknown", "after restart observed \(error.reasonCode)")
        }
        await runtime.shutdown()

        #expect(wireEvents(promptRequests).count == 1, "session/prompt was sent \(wireEvents(promptRequests).count) times")
        let nodeDirectory = journalDirectory.appendingPathComponent(manifest.node.id.uuidString.lowercased())
        let fileURL = TimelineJournalStore.fileURL(for: timelineID, in: nodeDirectory)
        let completions = try AppendOnlyEventLog<TimelineJournalRecord>(fileURL: fileURL)
            .scan().records.map(\.payload.payload)
            .compactMap { payload -> TurnTerminalOutcome? in
                if case let .turnCompleted("lost-response-1", outcome, _, _) = payload { return outcome }
                return nil
            }
        #expect(completions == [.insertionUnknown])
    }

    @Test("A buffered idle delivered after insertion keeps its pre-prompt journal attribution")
    @MainActor
    func delayedIdleRetainsReadOrder() async throws {
        let home = try makeTemporaryStateHome()
        defer { home.cleanup() }
        let timelineID = UUID(), runtimeID = UUID()
        let store = TimelineJournalStore(directoryURL: home.url.appendingPathComponent("journals"))
        try await store.ensureTimelineCreated(timelineID: timelineID, title: "Buffered", runtimeInstanceID: runtimeID, attachments: [])
        let instance = try backend(
            settings: fixtureSettings(stateHome: home.url),
            timelines: [.init(id: timelineID, title: "Buffered", project: .local(home.url.path))],
            runtimeInstanceID: runtimeID, optionalCapabilities: [TimelineJournalRecorder(journals: store)]
        )
        defer { Task { @MainActor in await instance.shutdown() } }
        let sink = BlockedSink()
        let turn = Task {
            try await instance.runTurn(
                .init(timelineID: timelineID, message: "[fixture:ignore-cancel]", clientTurnID: "buffered"), updates: sink
            )
        }
        try await sink.waitUntilInserted()
        let id = try #require(instance.sessionBinding(for: timelineID)?.sessionID)
        func idle(_ reason: String) -> ReceivedACPUpdate {
            ReceivedACPUpdate(frame: #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"\#(id)","update":{"sessionUpdate":"state_update","state":"idle","stopReason":"\#(reason)"}}}"#)
        }
        // Replay the transport callback with read stamps on either side of the write.
        try await instance.receiveSessionUpdate(sessionID: id, update: idle("cancelled"), through: 0)
        try await instance.receiveSessionUpdate(sessionID: id, update: idle("end_turn"), through: .max)
        #expect(try await settle(turn)?.get() == "")
        let records = try await store.journal(for: timelineID).replay()
        #expect(records.contains { record in
            guard case let .rawACPUpdate(_, nil, received) = record.payload else { return false }
            return received.frame?.contains("cancelled") == true
        })
        #expect(records.contains { record in
            guard case let .acpUpdate(_, update) = record.payload else { return false }
            return update.clientTurnID == "buffered" && update.terminal
        })
        await instance.shutdown()
    }

    @Test("A user message after idle still belongs to the Turn pending insertion")
    @MainActor
    func userMessageAfterIdleBeforeInsertion() async throws {
        let home = try makeTemporaryStateHome()
        defer { home.cleanup() }
        let timelineID = UUID(), runtimeID = UUID()
        let store = TimelineJournalStore(directoryURL: home.url.appendingPathComponent("journals"))
        try await store.ensureTimelineCreated(timelineID: timelineID, title: "Pending", runtimeInstanceID: runtimeID, attachments: [])
        let instance = try backend(
            settings: fixtureSettings(stateHome: home.url),
            timelines: [.init(id: timelineID, title: "Pending", project: .local(home.url.path))],
            runtimeInstanceID: runtimeID, optionalCapabilities: [TimelineJournalRecorder(journals: store)]
        )
        let message = "[fixture:user-after-idle]"
        let result = try await instance.runTurn(
            .init(timelineID: timelineID, message: message, clientTurnID: "pending"), updates: RecordingUpdateSink()
        )
        await instance.shutdown()
        #expect(result == "fixture reply: \(message)")
        let updates = try await store.journal(for: timelineID).replay().compactMap { record -> TurnSessionUpdate? in
            guard case let .acpUpdate(_, update) = record.payload, update.clientTurnID == "pending" else { return nil }
            return update
        }
        let idle = try #require(updates.firstIndex(where: { $0.terminal }))
        #expect(updates.dropFirst(idle + 1).contains { $0.receivedUpdate.frame?.contains("user_message") == true })
    }

#if DEBUG
    @Test("Only the first idle is terminal and the response ends pending journal attribution in read order")
    @MainActor
    func adjacentPromptResponseEndsAttribution() async throws {
        let home = try makeTemporaryStateHome()
        defer { home.cleanup() }
        let timelineID = UUID(), runtimeID = UUID()
        let store = TimelineJournalStore(directoryURL: home.url.appendingPathComponent("journals"))
        try await store.ensureTimelineCreated(timelineID: timelineID, title: "Adjacent", runtimeInstanceID: runtimeID, attachments: [])
        let journal = try await store.journal(for: timelineID)
        let instance = try backend(
            settings: fixtureSettings(stateHome: home.url),
            timelines: [.init(id: timelineID, title: "Adjacent", project: .local(home.url.path))],
            runtimeInstanceID: runtimeID, optionalCapabilities: [TimelineJournalRecorder(journals: store)]
        )
        defer { Task { @MainActor in await instance.shutdown() } }
        // Let the stdout reader journal the next frame before the Turn task continues.
        instance.testAfterPromptResponse = {
            let deadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < deadline {
                let seen = try await journal.replay().contains { record in
                    switch record.payload {
                    case let .rawACPUpdate(_, _, received): received.frame?.contains("unsolicited-chunk") == true
                    case let .acpUpdate(_, update): update.receivedUpdate.frame?.contains("unsolicited-chunk") == true
                    default: false
                    }
                }
                if seen { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            Issue.record("The frame after the prompt response never reached the journal")
        }
        let message = "[fixture:adjacent-prompt-response]"
        let result = try await instance.runTurn(
            .init(timelineID: timelineID, message: message, clientTurnID: "adjacent"), updates: RecordingUpdateSink()
        )
        #expect(result == "fixture reply: \(message)")
        let records = try await journal.replay()
        let updates = records.compactMap { record -> TurnSessionUpdate? in
            guard case let .acpUpdate(_, update) = record.payload, update.clientTurnID == "adjacent" else { return nil }
            return update
        }
        #expect(updates.filter { $0.terminal }.count == 1)
        #expect(updates.contains { !$0.terminal && $0.terminalOutcome == nil && $0.receivedUpdate.frame?.contains("cancelled") == true })
        #expect(records.contains { record in
            guard case let .rawACPUpdate(_, nil, received) = record.payload else { return false }
            return received.frame?.contains("unsolicited-chunk") == true
        })
        #expect(!updates.contains { $0.receivedUpdate.frame?.contains("unsolicited-chunk") == true })
        await instance.shutdown()
    }

    @Test("An idle after resume but before the prompt stays outside the new Turn")
    @MainActor
    func idleBeforePrompt() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID(), runtimeID = UUID()
        let trigger = stateHome.url.appendingPathComponent("release-idle")
        let store = TimelineJournalStore(directoryURL: stateHome.url.appendingPathComponent("journals"))
        try await store.ensureTimelineCreated(timelineID: timelineID, title: "Idle", runtimeInstanceID: runtimeID, attachments: [])
        @MainActor func instance() throws -> ACPRuntimeBackend {
            var settings = try fixtureSettings(stateHome: stateHome.url)
            settings["env.GNOSTIC_ACP_FIXTURE_RESUME_IDLE_TRIGGER"] = .string(trigger.path)
            return try backend(
                settings: settings,
                timelines: [.init(id: timelineID, title: "Idle", project: .local(stateHome.url.path))],
                runtimeInstanceID: runtimeID,
                optionalCapabilities: [TimelineJournalRecorder(journals: store)]
            )
        }
        let first = try instance()
        _ = try await first.operatedTimelines()
        _ = try await first.runTurn(
            .init(timelineID: timelineID, message: "first", clientTurnID: "first"), updates: RecordingUpdateSink()
        )
        await first.shutdown()

        let resumed = try instance()
        defer { Task { @MainActor in await resumed.shutdown() } }
        _ = try await resumed.operatedTimelines()
        let journal = try await store.journal(for: timelineID)
        resumed.testBeforePrompt = {
            let count = try await journal.replay().count
            try Data().write(to: trigger)
            let bound = ContinuousClock.now + .seconds(5)
            while try await journal.replay().count == count, ContinuousClock.now < bound {
                try await Task.sleep(for: .milliseconds(10))
            }
            let records = try await journal.replay()
            try #require(records.count > count, "The resumed Runtime did not send its old idle")
            if case let .rawACPUpdate(_, nil, received) = records[count].payload {
                #expect(received.frame?.contains("cancelled") == true)
            } else {
                Issue.record("A pre-prompt update was attributed to the next Turn")
            }
        }
        let text = try await resumed.runTurn(
            .init(timelineID: timelineID, message: "second", clientTurnID: "second"), updates: RecordingUpdateSink()
        )
        #expect(text == "fixture reply: second")
        await resumed.shutdown()
    }
#endif

    @Test("an idle update without a stop reason ends the Turn endedUnspecified in the journal")
    @MainActor
    func idleWithoutStopReasonIsEndedUnspecified() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let runtimeInstanceID = UUID()
        let timelineID = UUID()
        let configuration = RuntimeBackendConfiguration(
            kind: ACPRuntimeBackend.kind,
            settings: try fixtureSettings(stateHome: stateHome.url)
        )
        let manifest = NodeManifest(
            broker: .init(host: "127.0.0.1", port: 1883, namespace: "acp-unspecified-\(UUID().uuidString.lowercased())"),
            node: .init(id: UUID()),
            runtimeInstances: [.init(id: runtimeInstanceID, name: "Unspecified", defaultTimelineID: timelineID, backend: configuration)],
            timelines: [.init(id: timelineID, title: "Unspecified", runtimeInstanceID: runtimeInstanceID, project: .local(stateHome.url.path))]
        )
        var adapters = NodeRuntimeAdapters.default
        adapters.runtimeInstances.registerBackend(
            kind: ACPRuntimeBackend.kind,
            settings: ACPRuntimeBackend.settingsSchema
        ) { runtimeInstance, backendConfiguration, services, timelines in
            try ACPRuntimeBackend(
                runtimeInstance: runtimeInstance,
                configuration: backendConfiguration,
                services: services,
                timelines: timelines
            )
        }
        let journalDirectory = stateHome.url.appendingPathComponent("timeline-journals")
        let runtime = try await NodeRuntime(
            plan: manifest.compileLaunchPlan(), adapters: adapters, timelineJournalDirectory: journalDirectory
        )
        try await runtime.start()

        let result = try await runtime.turn(.init(
            message: "[fixture:idle-without-stop-reason]",
            timelineID: timelineID,
            clientTurnID: "unspecified-1"
        ))
        #expect(result.text.contains("reply"))
        await runtime.shutdown()

        let nodeDirectory = journalDirectory.appendingPathComponent(manifest.node.id.uuidString.lowercased())
        let fileURL = TimelineJournalStore.fileURL(for: timelineID, in: nodeDirectory)
        let completions = try AppendOnlyEventLog<TimelineJournalRecord>(fileURL: fileURL)
            .scan().records.map(\.payload.payload)
            .compactMap { payload -> TurnTerminalOutcome? in
                if case let .turnCompleted("unspecified-1", outcome, _, _) = payload { return outcome }
                return nil
            }
        #expect(completions == [.endedUnspecified])
    }

    @Test("a successful prompt response binds the Turn to the Runtime's messageId in the journal")
    @MainActor
    func promptResponseBindsTheRuntimeMessageID() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let runtimeInstanceID = UUID()
        let timelineID = UUID()
        let configuration = RuntimeBackendConfiguration(
            kind: ACPRuntimeBackend.kind,
            settings: try fixtureSettings(stateHome: stateHome.url)
        )
        let manifest = NodeManifest(
            broker: .init(host: "127.0.0.1", port: 1883, namespace: "acp-message-binding-\(UUID().uuidString.lowercased())"),
            node: .init(id: UUID()),
            runtimeInstances: [.init(id: runtimeInstanceID, name: "Binding", defaultTimelineID: timelineID, backend: configuration)],
            timelines: [.init(id: timelineID, title: "Binding", runtimeInstanceID: runtimeInstanceID, project: .local(stateHome.url.path))]
        )
        var adapters = NodeRuntimeAdapters.default
        adapters.runtimeInstances.registerBackend(
            kind: ACPRuntimeBackend.kind,
            settings: ACPRuntimeBackend.settingsSchema
        ) { runtimeInstance, backendConfiguration, services, timelines in
            try ACPRuntimeBackend(
                runtimeInstance: runtimeInstance,
                configuration: backendConfiguration,
                services: services,
                timelines: timelines
            )
        }
        let journalDirectory = stateHome.url.appendingPathComponent("timeline-journals")
        let runtime = try await NodeRuntime(
            plan: manifest.compileLaunchPlan(), adapters: adapters, timelineJournalDirectory: journalDirectory
        )
        try await runtime.start()
        _ = try await runtime.turn(.init(message: "bind me", timelineID: timelineID, clientTurnID: "bound-1"))
        await runtime.shutdown()

        let nodeDirectory = journalDirectory.appendingPathComponent(manifest.node.id.uuidString.lowercased())
        let fileURL = TimelineJournalStore.fileURL(for: timelineID, in: nodeDirectory)
        let completions = try AppendOnlyEventLog<TimelineJournalRecord>(fileURL: fileURL)
            .scan().records.map(\.payload.payload)
            .compactMap { payload -> String? in
                if case let .turnCompleted("bound-1", _, messageID, _) = payload { return messageID }
                return nil
            }
        #expect(completions == ["fixture-user-1"])
    }
}
