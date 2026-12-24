// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
@testable import GnosticACPRuntime
import GnosticACPWire
@_spi(RuntimeHost) import GnosticCore
@testable import GnosticCore
import GnosticProtocol
import Testing

extension ACPAscendantBackendTests {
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
        guard case let .failure(error)? = outcome, case AscendantBackendError.cancelled = error else {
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
        guard case let .failure(error)? = outcome, case AscendantBackendError.cancelled = error else {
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
        _ coordinator: AscendantTurnCoordinator,
        backend: ACPAscendantBackend,
        timelineID: UUID,
        message: String,
        clientTurnID: String,
        updates: RecordingUpdateSink = RecordingUpdateSink()
    ) -> Task<TurnResult, any Error> {
        Task {
            try await coordinator.execute(
                TurnRequest(message: message, timelineID: timelineID, clientTurnID: clientTurnID),
                ascendantID: UUID(),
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
        let coordinator = AscendantTurnCoordinator()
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
        let coordinator = AscendantTurnCoordinator()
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
        _ coordinator: AscendantTurnCoordinator,
        backend: ACPAscendantBackend,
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
        let coordinator = AscendantTurnCoordinator()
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
        let coordinator = AscendantTurnCoordinator()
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

    @Test("a Turn that reaches the prompt timeout without idle retires the backend")
    @MainActor
    func promptTimeoutWithoutIdleRetiresTheBackend() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let wireLog = stateHome.url.appendingPathComponent("wire.log")
        let backend = try backend(
            settings: fixtureSettings(stateHome: stateHome.url, wireLogFile: wireLog),
            timelines: [.init(id: timelineID, title: "No idle")],
            promptTimeoutSeconds: 1
        )
        let coordinator = AscendantTurnCoordinator()
        let turn = coordinatedTurn(
            coordinator, backend: backend, timelineID: timelineID,
            message: "[fixture:ignore-cancel]", clientTurnID: "no-idle-1", updates: RecordingUpdateSink()
        )
        let outcome = await settle(turn, seconds: 6)
        guard case let .failure(error)? = outcome, case TurnError.lifecycleUnusable = error else {
            Issue.record("Expected a lifecycleUnusable end at the prompt timeout, observed \(String(describing: outcome)).")
            await backend.shutdown()
            return
        }
        // The Runtime may still be working, so the next Turn meets the retired
        // backend and nothing reaches the Runtime.
        let events = wireEvents(wireLog)
        let next = await nextTurnError(coordinator, backend: backend, timelineID: timelineID)
        guard case .lifecycleUnusable? = next else {
            Issue.record("Expected the next Turn to meet the retired backend, observed \(String(describing: next)).")
            await backend.shutdown()
            return
        }
        #expect(wireEvents(wireLog) == events)
        await backend.shutdown()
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
        let coordinator = AscendantTurnCoordinator()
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
        let ascendantID = UUID()
        let timelineID = UUID()
        let wireLog = stateHome.url.appendingPathComponent("wire.log")
        let promptRequests = stateHome.url.appendingPathComponent("prompt-requests.txt")
        let configuration = AscendantBackendConfiguration(
            kind: ACPAscendantBackend.kind,
            settings: try fixtureSettings(stateHome: stateHome.url, wireLogFile: wireLog, promptRequestFile: promptRequests)
        )
        let manifest = NodeManifest(
            broker: .init(host: "127.0.0.1", port: 1883, namespace: "acp-unconfirmed-cancel-\(UUID().uuidString.lowercased())"),
            node: .init(id: UUID()),
            ascendants: [.init(id: ascendantID, name: "Unconfirmed cancel", defaultTimelineID: timelineID, backend: configuration)],
            timelines: [.init(id: timelineID, title: "Unconfirmed cancel", operatingAscendantID: ascendantID, project: .local(stateHome.url.path))]
        )
        var adapters = NodeRuntimeAdapters.default
        adapters.ascendants.registerBackend(
            kind: ACPAscendantBackend.kind,
            settings: ACPAscendantBackend.settingsSchema
        ) { ascendant, backendConfiguration, services, timelines in
            try ACPAscendantBackend(
                ascendant: ascendant,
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
        #expect(await runtime.backendHealth(for: ascendantID) == .healthy)
        #expect(await runtime.cancelTurn(.init(timelineID: timelineID, clientTurnID: "unconfirmed-1")))

        let outcome = await settle(turn, seconds: 8)
        guard case let .failure(error)? = outcome, case TurnError.lifecycleUnusable = error else {
            Issue.record("Expected a lifecycleUnusable end within the bound, observed \(String(describing: outcome)).")
            await runtime.shutdown()
            return
        }
        // The Turn service retired the backend because the Runtime never
        // confirmed that it stopped.
        #expect(await runtime.backendHealth(for: ascendantID) == .failed)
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
        let coordinator = AscendantTurnCoordinator()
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
        await #expect(throws: AscendantBackendError.self) {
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
        guard case let .failure(error)? = outcome, case let AscendantBackendError.insertionUnknown(failure) = error else {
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
    private actor DurabilityProbeSink: AscendantBackendUpdateSink {
        private let store: TimelineJournalStore
        private let timelineID: UUID
        private(set) var forwarded: [String] = []
        private(set) var notYetDurable: [String] = []

        init(store: TimelineJournalStore, timelineID: UUID) {
            self.store = store
            self.timelineID = timelineID
        }

        func append(_ update: AscendantBackendUpdate) async throws {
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
            ascendantID: runtimeID,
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
        guard case let .failure(error)? = outcome, case AscendantBackendError.cancelled = error else {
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
        let ascendantID = UUID()
        let timelineID = UUID()
        let promptRequests = stateHome.url.appendingPathComponent("prompt-requests.txt")
        let configuration = AscendantBackendConfiguration(
            kind: ACPAscendantBackend.kind,
            settings: try fixtureSettings(stateHome: stateHome.url, crashOnPrompt: true, promptRequestFile: promptRequests)
        )
        let manifest = NodeManifest(
            broker: .init(host: "127.0.0.1", port: 1883, namespace: "acp-lost-prompt-\(UUID().uuidString.lowercased())"),
            node: .init(id: UUID()),
            ascendants: [.init(id: ascendantID, name: "Lost response", defaultTimelineID: timelineID, backend: configuration)],
            timelines: [.init(id: timelineID, title: "Lost response", operatingAscendantID: ascendantID, project: .local(stateHome.url.path))]
        )
        var adapters = NodeRuntimeAdapters.default
        adapters.ascendants.registerBackend(
            kind: ACPAscendantBackend.kind,
            settings: ACPAscendantBackend.settingsSchema
        ) { ascendant, backendConfiguration, services, timelines in
            try ACPAscendantBackend(
                ascendant: ascendant,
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
                if case let .turnCompleted("lost-response-1", outcome, _) = payload { return outcome }
                return nil
            }
        #expect(completions == [.insertionUnknown])
    }

    @Test("an idle update without a stop reason ends the Turn endedUnspecified in the journal")
    @MainActor
    func idleWithoutStopReasonIsEndedUnspecified() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let ascendantID = UUID()
        let timelineID = UUID()
        let configuration = AscendantBackendConfiguration(
            kind: ACPAscendantBackend.kind,
            settings: try fixtureSettings(stateHome: stateHome.url)
        )
        let manifest = NodeManifest(
            broker: .init(host: "127.0.0.1", port: 1883, namespace: "acp-unspecified-\(UUID().uuidString.lowercased())"),
            node: .init(id: UUID()),
            ascendants: [.init(id: ascendantID, name: "Unspecified", defaultTimelineID: timelineID, backend: configuration)],
            timelines: [.init(id: timelineID, title: "Unspecified", operatingAscendantID: ascendantID, project: .local(stateHome.url.path))]
        )
        var adapters = NodeRuntimeAdapters.default
        adapters.ascendants.registerBackend(
            kind: ACPAscendantBackend.kind,
            settings: ACPAscendantBackend.settingsSchema
        ) { ascendant, backendConfiguration, services, timelines in
            try ACPAscendantBackend(
                ascendant: ascendant,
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
                if case let .turnCompleted("unspecified-1", outcome, _) = payload { return outcome }
                return nil
            }
        #expect(completions == [.endedUnspecified])
    }

    @Test("a successful prompt response binds the Turn to the Runtime's messageId in the journal")
    @MainActor
    func promptResponseBindsTheRuntimeMessageID() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let ascendantID = UUID()
        let timelineID = UUID()
        let configuration = AscendantBackendConfiguration(
            kind: ACPAscendantBackend.kind,
            settings: try fixtureSettings(stateHome: stateHome.url)
        )
        let manifest = NodeManifest(
            broker: .init(host: "127.0.0.1", port: 1883, namespace: "acp-message-binding-\(UUID().uuidString.lowercased())"),
            node: .init(id: UUID()),
            ascendants: [.init(id: ascendantID, name: "Binding", defaultTimelineID: timelineID, backend: configuration)],
            timelines: [.init(id: timelineID, title: "Binding", operatingAscendantID: ascendantID, project: .local(stateHome.url.path))]
        )
        var adapters = NodeRuntimeAdapters.default
        adapters.ascendants.registerBackend(
            kind: ACPAscendantBackend.kind,
            settings: ACPAscendantBackend.settingsSchema
        ) { ascendant, backendConfiguration, services, timelines in
            try ACPAscendantBackend(
                ascendant: ascendant,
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
                if case let .turnCompleted("bound-1", _, messageID) = payload { return messageID }
                return nil
            }
        #expect(completions == ["fixture-user-1"])
    }
}
