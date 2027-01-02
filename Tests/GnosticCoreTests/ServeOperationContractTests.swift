// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import AxolotyWire
import Foundation
import GnosticACPWire
@testable import GnosticCore
import GnosticProtocol
import Testing

@Suite("Serve network operation contracts")
struct ServeOperationContractTests {
    // The providers are thin wire adapters: decode a JSON payload, invoke an
    // injected closure (the serve runtime's logic), and encode the result. These
    // tests pin the wire contract without a broker or an LLM.

    private func payload<T: Encodable>(_ value: T) -> String {
        String(decoding: try! JSONEncoder().encode(value), as: UTF8.self)
    }

    private func resultText(_ response: CallHandlerResult) throws -> String {
        guard case let .success(result: text, executionInfo: _) = response else {
            Issue.record("expected success result, got \(response)")
            return ""
        }
        return text
    }

    /// Encodes the provider result through Axoloty's complete ReturnEvent
    /// payload shape, rather than validating only the nested application value.
    private func validateReturnEvent(_ result: String) throws {
        var storage = [UInt8](repeating: 0, count: GnosticWirePayload.maximumBytes)
        try storage.withUnsafeMutableBufferPointer { buffer in
            var writer = WireWriter(buffer: buffer.baseAddress!, capacity: buffer.count)
            let returnData = try OwnedReturnWireData(
                result: Array(result.utf8),
                executionInfo: nil,
                error: nil
            )
            try OwnedWireEvent.returnEvent(returnData).encode(to: &writer)
            try GnosticWirePayload.validateEvent(
                Data(buffer[..<writer.position]),
                context: "workspace.list ReturnEvent"
            )
        }
    }

    @Test("workspace list embedded budget survives the complete ReturnEvent envelope")
    func workspaceListEmbeddedBudgetIncludesReturnEnvelope() throws {
        let prefix = Array(#"{"value":""#.utf8)
        let suffix = Array(#""}"#.utf8)
        let inner = prefix + Array(repeating: 0x78, count: GnosticWirePayload.maximumEmbeddedValueBytes - prefix.count - suffix.count) + suffix
        #expect(inner.count == GnosticWirePayload.maximumEmbeddedValueBytes)
        try validateReturnEvent(String(decoding: inner, as: UTF8.self))
    }

    @Test("turn decodes the request, runs the closure, and encodes the result")
    func turnContract() async throws {
        let provider = TurnProvider { request in
            TurnResult(clientTurnID: request.clientTurnID, text: "echo: \(request.message)")
        }
        let request = TurnRequest(message: "hello over mqtt", timelineID: UUID(), clientTurnID: "pi:entry-1")
        let response = try await provider.handle(operation: TurnProvider.turnOperation, parameters: payload(request))
        let result = try JSONDecoder().decode(TurnResult.self, from: Data(try resultText(response).utf8))
        #expect(result.text == "echo: hello over mqtt")
        #expect(result.clientTurnID == request.clientTurnID)
        #expect(!result.replayed)
    }

    @Test("turn hides unexpected executor details at the wire seam")
    func turnUnexpectedFailureDoesNotLeakDetails() async throws {
        struct SentinelFailure: Error { let detail = "sentinel-secret-turn" }
        let provider = TurnProvider { _ in throw SentinelFailure() }
        let response = try await provider.handle(
            operation: TurnProvider.turnOperation,
            parameters: payload(TurnRequest(message: "hello", timelineID: UUID()))
        )
        guard case let .failure(code, message, _) = response else {
            Issue.record("expected a structured turn failure")
            return
        }
        #expect(code == 500)
        let failure = try JSONDecoder().decode(GnosticProtocolFailure.self, from: Data(message.utf8))
        #expect(failure.reasonCode == "internalError")
        #expect(failure.message == "The Turn failed.")
        #expect(!message.contains("sentinel-secret-turn"))
    }

    @Test("turn coordinator redacts sentinel details in replay updates")
    func turnCoordinatorReplayFailureDoesNotLeakDetails() async throws {
        let timelineID = UUID()
        let store = TurnUpdateStore()
        let coordinator = TurnCoordinator(ledger: store)
        let provider = TurnProvider(
            execute: { request in
                try await coordinator.execute(request, runtimeInstanceID: UUID()) {
                    throw NodeRuntimeError.turnFailed("sentinel-secret-coordinator")
                }
            },
            replayStore: store
        )
        let request = TurnRequest(message: "hello", timelineID: timelineID, clientTurnID: "coordinator-sentinel")
        let response = try await provider.handle(operation: TurnProvider.turnOperation, parameters: payload(request))
        guard case let .failure(code, message, _) = response else {
            Issue.record("expected a structured coordinator failure")
            return
        }
        #expect(code == 500)
        #expect(message.contains("turnFailed"))
        #expect(!message.contains("sentinel-secret-coordinator"))

        let replay = try await store.replay(timelineID: timelineID, clientTurnID: "coordinator-sentinel")
        #expect(replay.updates.last?.text == "The Turn failed.")
        #expect(!replay.updates.contains { $0.text?.contains("sentinel-secret-coordinator") == true })
    }

    @Test("turn preserves backend status, reason, retry, and safe replay metadata")
    func turnBackendFailuresPreserveStructuredMetadata() async throws {
        let failures: [(String, RuntimeBackendError, Int, String, Bool)] = [
            ("invalid", .invalidConfiguration("secret invalid configuration"), 400, "invalidConfiguration", false),
            ("missing", .timelineNotFound(UUID()), 404, "timelineNotFound", false),
            ("lifecycle", .lifecycleUnusable(.init(code: "lifecycleDown", message: "secret lifecycle detail")), 503, "backendLifecycleUnusable", false),
            ("retryable", .terminal(.init(code: "providerUnavailable", message: "secret provider detail", retryable: true)), 500, "providerUnavailable", true)
        ]
        for (id, backendError, status, reason, retryable) in failures {
            let timelineID = UUID()
            let store = TurnUpdateStore()
            let coordinator = TurnCoordinator(ledger: store)
            let provider = TurnProvider(
                execute: { request in
                    try await coordinator.execute(request, runtimeInstanceID: UUID()) { throw backendError }
                },
                replayStore: store
            )
            let request = TurnRequest(message: id, timelineID: timelineID, clientTurnID: "turn-\(id)")
            let response = try await provider.handle(operation: TurnProvider.turnOperation, parameters: payload(request))
            guard case let .failure(code, message, _) = response else {
                Issue.record("expected backend failure for \(id)")
                continue
            }
            #expect(code == status)
            let failure = try JSONDecoder().decode(GnosticProtocolFailure.self, from: Data(message.utf8))
            #expect(failure.reasonCode == reason)
            #expect(failure.statusCode == status)
            #expect(failure.retryable == retryable)
            #expect(!message.contains("secret"))
            let replay = try await store.replay(timelineID: timelineID, clientTurnID: request.clientTurnID!)
            let update = replay.updates.last
            #expect(update?.kind == "error")
            #expect(update?.reasonCode == reason)
            #expect(update?.statusCode == status)
            #expect(update?.retryable == retryable)
            #expect(update?.text?.contains("secret") == false)
        }
    }

    @Test("turn preserves direct cancellation")
    func turnCancellationIsRethrown() async throws {
        let provider = TurnProvider { _ in throw CancellationError() }
        await #expect(throws: CancellationError.self) {
            _ = try await provider.handle(
                operation: TurnProvider.turnOperation,
                parameters: payload(TurnRequest(message: "hello", timelineID: UUID()))
            )
        }
    }

    @Test("turn conflict is a structured failure")
    func turnConflictContract() async throws {
        let coordinator = TurnCoordinator()
        let provider = TurnProvider { request in
            try await coordinator.execute(request, runtimeInstanceID: UUID()) { "echo: \(request.message)" }
        }
        let timelineID = UUID()
        let first = TurnRequest(message: "first", timelineID: timelineID, clientTurnID: "turn-1")
        let conflict = TurnRequest(message: "second", timelineID: timelineID, clientTurnID: "turn-1")

        _ = try await provider.handle(operation: TurnProvider.turnOperation, parameters: payload(first))
        let response = try await provider.handle(operation: TurnProvider.turnOperation, parameters: payload(conflict))
        guard case let .failure(code, message, _) = response else {
            Issue.record("expected a structured conflict failure")
            return
        }
        #expect(code == 409)
        #expect(message.contains("clientTurnID turn-1"))
    }

    @Test("capacity rejection does not create or evict replay updates")
    func turnCapacityDoesNotTouchReplayStore() async throws {
        let store = TurnUpdateStore(maxEntries: 1, identityCapacity: 1)
        let coordinator = TurnCoordinator(ledger: store)
        let provider = TurnProvider(
            execute: { request in
                try await coordinator.execute(request, runtimeInstanceID: UUID()) { "echo: \(request.message)" }
            },
            replayStore: store
        )
        let first = TurnRequest(message: "first", timelineID: UUID(), clientTurnID: "first")
        _ = try await provider.handle(operation: TurnProvider.turnOperation, parameters: payload(first))

        let rejected = TurnRequest(message: "rejected", timelineID: UUID(), clientTurnID: "rejected")
        let response = try await provider.handle(operation: TurnProvider.turnOperation, parameters: payload(rejected))
        guard case let .failure(code, _, _) = response else {
            Issue.record("expected a structured capacity failure")
            return
        }
        #expect(code == 429)
        let firstReplay = try await store.replay(timelineID: first.timelineID, clientTurnID: "first")
        #expect(firstReplay.updates.map(\.kind) == ["assistant_text", "completion"])
        let rejectedReplay = try await store.replay(timelineID: rejected.timelineID, clientTurnID: "rejected")
        #expect(rejectedReplay.updates.isEmpty)
    }

    @Test("active terminal updates are not evicted during completion pressure")
    func activeTerminalUpdateSurvivesPressure() async throws {
        let store = TurnUpdateStore(maxEntries: 2)
        let coordinator = TurnCoordinator(ledger: store)
        let timelineID = UUID()
        let provider = TurnProvider(
            execute: { request in
                try await coordinator.execute(request, runtimeInstanceID: UUID()) {
                    _ = try await store.append(
                        timelineID: request.timelineID,
                        clientTurnID: request.clientTurnID!,
                        kind: "cancellation",
                        terminal: true
                    )
                    try await store.start(timelineID: UUID(), clientTurnID: "other")
                    try await store.start(timelineID: UUID(), clientTurnID: "overflow")
                    return "must not run"
                }
            },
            replayStore: store
        )
        _ = try await provider.handle(operation: TurnProvider.turnOperation, parameters: payload(
            TurnRequest(message: "cancel", timelineID: timelineID, clientTurnID: "active-terminal")
        ))

        let replay = try await store.replay(timelineID: timelineID, clientTurnID: "active-terminal")
        #expect(replay.updates.filter(\.terminal).count == 1)
        #expect(replay.updates.first?.kind == "cancellation")
    }

    @Test("turn.replay names a Turn that the Node does not hold, one that runs and one that ended")
    func turnReplayState() async throws {
        struct Wire: Decodable { let state: String? }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let journals = TimelineJournalStore(directoryURL: directory)
        let store = TurnUpdateStore(maxEntries: 1, timelineJournals: journals)
        let coordinator = TurnCoordinator(ledger: store)
        let provider = TurnProvider(execute: { _ in TurnResult(text: "unused") }, replayStore: store)
        @Sendable func replay(_ timelineID: UUID, _ clientTurnID: String, message: String? = nil) async throws
            -> (page: TurnReplay, state: String?) {
            let response = try await provider.handle(
                operation: TurnProvider.replayOperation,
                parameters: payload(TurnReplayRequest(timelineID: timelineID, clientTurnID: clientTurnID, message: message))
            )
            let data = Data(try resultText(response).utf8)
            let decoder = JSONDecoder()
            return try (decoder.decode(TurnReplay.self, from: data), decoder.decode(Wire.self, from: data).state)
        }
        let timelineID = UUID()
        func run(_ clientTurnID: String, answer: String, duringTurn: @escaping @Sendable () async throws -> Void = {}) async throws {
            let request = TurnRequest(message: "hello", timelineID: timelineID, clientTurnID: clientTurnID)
            _ = try await coordinator.execute(request, runtimeInstanceID: UUID()) {
                try await TimelineJournalRecorder(journals: journals).appendTurnUpdate(
                    sessionID: "session", update: TurnSessionUpdate(
                        timelineID: timelineID, clientTurnID: clientTurnID, sequence: 1,
                        update: .agentMessageChunk(.init(messageId: "m1", content: .text(.init(text: answer))))
                    )
                )
                try await duringTurn()
                return answer
            }
        }

        try await run("first", answer: "the first answer") {
            let running = try await replay(timelineID, "first")
            #expect(running.state == "running")
            #expect(!running.page.terminal)
        }
        #expect(try await replay(timelineID, "first").state == "ended")
        // The store holds one Turn, so the second one evicts the first.
        try await run("second", answer: "the second answer")

        let evicted = try await replay(timelineID, "first")
        #expect(evicted.state == "ended")
        #expect(evicted.page.terminal)
        #expect(evicted.page.compacted)
        #expect(evicted.page.nextSequence == nil)
        #expect(evicted.page.updates.map(\.kind) == ["assistant_text_snapshot", "completion"])
        #expect(evicted.page.updates.first?.text == "the first answer")

        let unknown = try await replay(timelineID, "unknown")
        #expect(unknown.state == "notHeld")
        #expect(!unknown.page.terminal)
        #expect(unknown.page.updates.isEmpty)
        let otherTimelineID = UUID()
        #expect(try await replay(otherTimelineID, "unknown").state == "notHeld")
        #expect(!FileManager.default.fileExists(
            atPath: TimelineJournalStore.fileURL(for: otherTimelineID, in: directory).path
        ))

        // The journal knows the prompt of a Turn that left memory.
        let conflict = try await provider.handle(
            operation: TurnProvider.replayOperation,
            parameters: payload(TurnReplayRequest(timelineID: timelineID, clientTurnID: "first", message: "different"))
        )
        guard case let .failure(code, _, _) = conflict else {
            Issue.record("A different prompt under an evicted ID did not conflict: \(conflict)")
            return
        }
        #expect(code == 409)
    }

    @Test("a replay page decodes without a state and with an unknown one", arguments: [
        (#""#, nil, nil),
        (#","state":"notHeld""#, "notHeld", TurnReplayState.notHeld),
        (#","state":"future_value""#, "future_value", nil),
    ] as [(String, String?, TurnReplayState?)])
    func turnReplayStateIsOpen(key: String, state: String?, typed: TurnReplayState?) throws {
        let page = #"{"protocolMajor":3,"updates":[],"compacted":false,"terminal":false,"conflict":false\#(key)}"#
        let replay = try JSONDecoder().decode(TurnReplay.self, from: Data(page.utf8))
        #expect(replay.state == state)
        #expect(replay.replayState == typed)
    }

    @Test("turn.replay returns bounded identified-turn updates")
    func turnReplayContract() async throws {
        let timelineID = UUID()
        let store = TurnUpdateStore()
        let coordinator = TurnCoordinator(ledger: store)
        let provider = TurnProvider(
            execute: { request in
                try await coordinator.execute(request, runtimeInstanceID: UUID()) {
                    "echo: \(request.message)"
                }
            },
            replayStore: store
        )
        let request = TurnRequest(message: "hello", timelineID: timelineID, clientTurnID: "turn-replay")
        _ = try await provider.handle(operation: TurnProvider.turnOperation, parameters: payload(request))

        let replayRequest = TurnReplayRequest(timelineID: timelineID, clientTurnID: "turn-replay")
        let response = try await provider.handle(operation: TurnProvider.replayOperation, parameters: payload(replayRequest))
        let replay = try JSONDecoder().decode(
            TurnReplay.self,
            from: Data(try resultText(response).utf8)
        )
        #expect(replay.updates.map(\.kind) == ["assistant_text", "completion"])
        #expect(replay.terminal)
        #expect(replay.updates.last?.text == "echo: hello")
    }

    @Test("turn keeps streamed text without appending a duplicate final message")
    func turnStreamReplayContract() async throws {
        let timelineID = UUID()
        let store = TurnUpdateStore()
        let coordinator = TurnCoordinator(ledger: store)
        let provider = TurnProvider(
            execute: { request in
                try await coordinator.execute(request, runtimeInstanceID: UUID()) {
                    _ = try await store.append(
                        timelineID: request.timelineID,
                        clientTurnID: request.clientTurnID!,
                        kind: "assistant_text",
                        text: "hel"
                    )
                    _ = try await store.append(
                        timelineID: request.timelineID,
                        clientTurnID: request.clientTurnID!,
                        kind: "assistant_text",
                        text: "lo"
                    )
                    return "hello"
                }
            },
            replayStore: store
        )
        _ = try await provider.handle(operation: TurnProvider.turnOperation, parameters: payload(
            TurnRequest(message: "hello", timelineID: timelineID, clientTurnID: "turn-stream")
        ))

        let replay = try await store.replay(timelineID: timelineID, clientTurnID: "turn-stream")
        #expect(replay.updates.map(\.kind) == ["assistant_text", "assistant_text", "completion"])
        #expect(replay.updates.compactMap(\.text) == ["hel", "lo", "hello"])
    }

    @Test("cancellation emits one terminal update")
    func cancellationEmitsOneTerminalUpdate() async throws {
        let timelineID = UUID()
        let clientTurnID = "turn-cancellation"
        let store = TurnUpdateStore()
        let coordinator = TurnCoordinator(ledger: store)
        let provider = TurnProvider(
            execute: { request in
                try await coordinator.execute(request, runtimeInstanceID: UUID()) {
                    throw TurnError.cancelled(timelineID: timelineID, clientTurnID: clientTurnID)
                }
            },
            replayStore: store
        )
        _ = try await provider.handle(operation: TurnProvider.turnOperation, parameters: payload(
            TurnRequest(message: "cancel", timelineID: timelineID, clientTurnID: clientTurnID)
        ))

        let replay = try await store.replay(timelineID: timelineID, clientTurnID: clientTurnID)
        #expect(replay.updates.filter(\.terminal).count == 1)
        #expect(replay.updates.last?.kind == "cancellation")
    }

    @Test("turn result decoder rejects a missing protocol major")
    func turnResultRejectsMissingProtocolMajor() {
        #expect(throws: GnosticProtocolError.self) {
            _ = try JSONDecoder().decode(TurnResult.self, from: Data(#"{"text":"legacy"}"#.utf8))
        }
    }

    @Test("turn rejects a malformed payload")
    func turnRejectsMalformed() async throws {
        let provider = TurnProvider { _ in TurnResult(text: "unused") }
        let response = try await provider.handle(operation: TurnProvider.turnOperation, parameters: "not-json")
        guard case .failure(let code, _, _) = response else {
            Issue.record("expected failure for malformed payload")
            return
        }
        #expect(code == 400)
    }

    @Test("turn rejects a blank client turn id")
    func turnRejectsBlankTurnID() async throws {
        let provider = TurnProvider { _ in TurnResult(text: "unused") }
        let request = TurnRequest(message: "hello", timelineID: UUID(), clientTurnID: "  ")
        let response = try await provider.handle(operation: TurnProvider.turnOperation, parameters: payload(request))
        guard case let .failure(code, _, _) = response else {
            Issue.record("expected failure for a blank client turn id")
            return
        }
        #expect(code == 400)
    }

    @Test("permission responses reject stale or mismatched correlations")
    func permissionResponseContract() async throws {
        let updates = TurnUpdateStore()
        let coordinator = PermissionCoordinator(updates: updates)
        let provider = PermissionProvider(coordinator: coordinator)
        let timelineID = UUID()
        let request = BackendPermissionRequest(
            correlationID: "permission-contract",
            timelineID: timelineID,
            clientTurnID: "turn-contract",
            toolCallID: "call-contract",
            title: "Write file"
        )
        let decision = Task { await coordinator.requestApproval(for: request) }
        for _ in 0..<100 {
            if await coordinator.pendingCount == 1 { break }
            try await Task.sleep(for: .milliseconds(5))
        }

        let accepted = try await provider.handle(parameters: payload(TurnPermissionResponse(
            correlationID: request.correlationID,
            timelineID: timelineID,
            clientTurnID: request.clientTurnID,
            approved: true
        )))
        guard case .success = accepted else {
            Issue.record("expected permission response acceptance")
            return
        }
        #expect(await decision.value == .approved)

        let duplicate = try await provider.handle(parameters: payload(TurnPermissionResponse(
            correlationID: request.correlationID,
            timelineID: timelineID,
            clientTurnID: request.clientTurnID,
            approved: true
        )))
        guard case let .failure(code, _, _) = duplicate else {
            Issue.record("expected stale permission response failure")
            return
        }
        #expect(code == 409)
    }

    @Test("timeline.status preserves direct cancellation")
    func timelineStatusCancellationIsRethrown() async throws {
        let provider = TimelineStatusProvider { _ in throw CancellationError() }
        await #expect(throws: CancellationError.self) {
            _ = try await provider.handle(parameters: payload(TimelineStatusRequest(timelineID: UUID())))
        }
    }

    @Test("timeline.status hides unexpected executor details at the wire seam")
    func timelineStatusUnexpectedFailureDoesNotLeakDetails() async throws {
        struct SentinelFailure: Error { let detail = "sentinel-secret-status" }
        let provider = TimelineStatusProvider { _ in throw SentinelFailure() }
        let response = try await provider.handle(parameters: payload(TimelineStatusRequest(timelineID: UUID())))
        guard case let .failure(code, message, _) = response else {
            Issue.record("expected a structured timeline status failure")
            return
        }
        #expect(code == 500)
        let failure = try JSONDecoder().decode(GnosticProtocolFailure.self, from: Data(message.utf8))
        #expect(failure.reasonCode == "internalError")
        #expect(failure.message == "The timeline status operation failed.")
        #expect(!message.contains("sentinel-secret-status"))
    }

    @Test("timeline.status decodes the timeline id and returns the status")
    func timelineStatusContract() async throws {
        let timelineID = UUID()
        let provider = TimelineStatusProvider { request in
            TimelineStatus(timelineID: request.timelineID, title: "Serviced timeline", attachedWorkspaceIDs: [])
        }
        let response = try await provider.handle(parameters: payload(TimelineStatusRequest(timelineID: timelineID)))
        let status = try JSONDecoder().decode(TimelineStatus.self, from: Data(try resultText(response).utf8))
        #expect(status.title == "Serviced timeline")
        #expect(status.timelineID == timelineID)
    }

    @Test("timeline management preserves direct cancellation for create, list, and update")
    func timelineManagementCancellationIsRethrown() async throws {
        let provider = TimelineManagementProvider(
            create: { _ in throw CancellationError() },
            list: { throw CancellationError() },
            update: { _ in throw CancellationError() }
        )
        let timelineID = UUID()
        let requests: [(String, String)] = [
            (TimelineManagementProvider.createOperation, payload(TimelineCreateRequest(title: "Research"))),
            (TimelineManagementProvider.listOperation, payload(TimelineListRequest())),
            (TimelineManagementProvider.updateOperation, payload(TimelineUpdateRequest(timelineID: timelineID, title: "Updated")))
        ]
        for (operation, parameters) in requests {
            await #expect(throws: CancellationError.self) {
                _ = try await provider.handle(operation: operation, parameters: parameters)
            }
        }
    }

    @Test("timeline management hides unexpected executor details at the wire seam")
    func timelineManagementUnexpectedFailureDoesNotLeakDetails() async throws {
        struct SentinelFailure: Error { let detail = "sentinel-secret-management" }
        let provider = TimelineManagementProvider(
            create: { _ in throw SentinelFailure() },
            list: { throw SentinelFailure() },
            update: { _ in throw SentinelFailure() }
        )
        let response = try await provider.handle(
            operation: TimelineManagementProvider.createOperation,
            parameters: payload(TimelineCreateRequest(title: "Research"))
        )
        guard case let .failure(code, message, _) = response else {
            Issue.record("expected a structured timeline management failure")
            return
        }
        #expect(code == 500)
        let failure = try JSONDecoder().decode(GnosticProtocolFailure.self, from: Data(message.utf8))
        #expect(failure.reasonCode == "internalError")
        #expect(failure.message == "The timeline operation failed.")
        #expect(!message.contains("sentinel-secret-management"))
    }

    @Test("workspace ops preserves direct cancellation for list, attach, and detach")
    func workspaceOpsCancellationIsRethrown() async throws {
        let provider = WorkspaceOpsProvider(
            list: { throw CancellationError() },
            attach: { _ in throw CancellationError() },
            detach: { _ in throw CancellationError() }
        )
        let request = payload(WorkspaceOpsRequest(workspaceID: UUID(), timelineID: UUID()))
        for operation in [WorkspaceOpsProvider.listOperation, WorkspaceOpsProvider.attachOperation, WorkspaceOpsProvider.detachOperation] {
            await #expect(throws: CancellationError.self) {
                _ = try await provider.handle(operation: operation, parameters: request)
            }
        }
    }

    @Test("workspace ops route to list, attach, and detach closures")
    func workspaceOpsContract() async throws {
        let workspaceID = UUID()
        let recorder = AttachRecorder()
        let provider = WorkspaceOpsProvider(
            list: { [WorkspaceListing(id: UUID(), name: "Atlas")] },
            attach: { request in await recorder.record(request.workspaceID); return true },
            detach: { request in await recorder.remove(request.workspaceID); return true }
        )

        let listResponse = try await provider.handle(operation: WorkspaceOpsProvider.listOperation, parameters: payload(WorkspaceOpsRequest(workspaceID: UUID(), timelineID: UUID())))
        let list = try JSONDecoder().decode(WorkspaceListResult.self, from: Data(try resultText(listResponse).utf8))
        #expect(list.workspaces.first?.name == "Atlas")
        #expect(list.workspaces.first?.status == .available)
        #expect(list.nextOffset == nil)

        let attachRequest = WorkspaceOpsRequest(workspaceID: workspaceID, timelineID: UUID())
        let attachResponse = try await provider.handle(operation: WorkspaceOpsProvider.attachOperation, parameters: payload(attachRequest))
        #expect(try JSONDecoder().decode(WorkspaceMutationResult.self, from: Data(try resultText(attachResponse).utf8)).accepted)
        #expect(await recorder.attached == [workspaceID])

        let detachResponse = try await provider.handle(operation: WorkspaceOpsProvider.detachOperation, parameters: payload(attachRequest))
        #expect(try JSONDecoder().decode(WorkspaceMutationResult.self, from: Data(try resultText(detachResponse).utf8)).accepted)
        #expect(await recorder.attached.isEmpty)
    }

    @Test("workspace list returns a complete result to a legacy request when it fits")
    func workspaceListLegacySmallResult() async throws {
        let listings = [
            WorkspaceListing(id: UUID(), name: "Atlas"),
            WorkspaceListing(id: UUID(), name: "Borealis")
        ]
        let provider = WorkspaceOpsProvider(
            list: { listings },
            attach: { _ in true },
            detach: { _ in true }
        )

        let response = try await provider.handle(
            operation: WorkspaceOpsProvider.listOperation,
            parameters: payload(WorkspaceOpsRequest(workspaceID: UUID(), timelineID: UUID()))
        )
        let result = try resultText(response)
        try validateReturnEvent(result)
        let decoded = try JSONDecoder().decode(WorkspaceListResult.self, from: Data(result.utf8))
        #expect(decoded.workspaces.map(\.id) == listings.map(\.id))
        #expect(decoded.nextOffset == nil)
    }

    @Test("workspace list pages oversized provider results without truncating")
    func workspaceListBoundsOversizedResults() async throws {
        let listings = (0..<20).map { index in
            WorkspaceListing(id: UUID(), name: String(repeating: "workspace-\(index)-", count: 20))
        }
        let provider = WorkspaceOpsProvider(
            list: { listings },
            attach: { _ in true },
            detach: { _ in true }
        )

        var offset = 0
        var returnedIDs: [UUID] = []
        var firstPageCount: Int?
        while true {
            let request: String
            request = payload(WorkspaceListRequest(offset: offset))
            let response = try await provider.handle(
                operation: WorkspaceOpsProvider.listOperation,
                parameters: request
            )
            let result = try resultText(response)
            try validateReturnEvent(result)
            #expect(Data(result.utf8).count <= GnosticWirePayload.maximumEmbeddedValueBytes)
            let page = try JSONDecoder().decode(
                WorkspaceListResult.self,
                from: Data(result.utf8)
            )
            if firstPageCount == nil { firstPageCount = page.workspaces.count }
            returnedIDs += page.workspaces.map(\.id)
            guard let nextOffset = page.nextOffset else { break }
            #expect(nextOffset > offset)
            offset = nextOffset
        }

        #expect(firstPageCount != listings.count)
        #expect(returnedIDs == listings.map(\.id))
    }

    @Test("workspace list rejects legacy requests when pagination is required")
    func workspaceListLegacyOversizedResultRequiresPagination() async throws {
        let listings = (0..<20).map { index in
            WorkspaceListing(id: UUID(), name: String(repeating: "workspace-\(index)-", count: 20))
        }
        let provider = WorkspaceOpsProvider(
            list: { listings },
            attach: { _ in true },
            detach: { _ in true }
        )

        let response = try await provider.handle(
            operation: WorkspaceOpsProvider.listOperation,
            parameters: payload(WorkspaceOpsRequest(workspaceID: UUID(), timelineID: UUID()))
        )
        guard case let .failure(code, message, _) = response else {
            Issue.record("expected pagination-required failure")
            return
        }
        #expect(code == 400)
        let failure = try JSONDecoder().decode(GnosticProtocolFailure.self, from: Data(message.utf8))
        #expect(failure.reasonCode == "paginationRequired")
        #expect(failure.message.contains("WorkspaceListRequest"))
    }

    @Test("workspace ops convert domain and unexpected errors to structured failures")
    func workspaceOpsFailureContract() async throws {
        struct InjectedFailure: Error { let detail = "sentinel-secret-workspace-ops" }
        let request = WorkspaceOpsRequest(workspaceID: UUID(), timelineID: UUID())
        let provider = WorkspaceOpsProvider(
            list: { throw InjectedFailure() },
            attach: { _ in throw DiscoveredWorkspaceAttachmentError.invalidURI },
            detach: { _ in throw NodeRuntimeError.notRunning }
        )

        guard case let .failure(listCode, listMessage, _) = try await provider.handle(
            operation: WorkspaceOpsProvider.listOperation,
            parameters: payload(WorkspaceOpsRequest(workspaceID: UUID(), timelineID: UUID()))
        ) else {
            Issue.record("expected structured list failure")
            return
        }
        #expect(listCode == 500)
        let listFailure = try JSONDecoder().decode(GnosticProtocolFailure.self, from: Data(listMessage.utf8))
        #expect(listFailure.protocolMajor == GnosticProtocol.currentMajor)
        #expect(listFailure.reasonCode == "workspaceOperationFailed")
        #expect(listFailure.message == "The workspace operation failed.")
        #expect(!listMessage.contains("sentinel-secret-workspace-ops"))

        guard case let .failure(attachCode, attachMessage, _) = try await provider.handle(
            operation: WorkspaceOpsProvider.attachOperation,
            parameters: payload(request)
        ) else {
            Issue.record("expected structured attach failure")
            return
        }
        #expect(attachCode == 422)
        let attachFailure = try JSONDecoder().decode(GnosticProtocolFailure.self, from: Data(attachMessage.utf8))
        #expect(attachFailure.protocolMajor == GnosticProtocol.currentMajor)
        #expect(attachFailure.reasonCode == "invalidWorkspaceURI")

        guard case let .failure(detachCode, detachMessage, _) = try await provider.handle(
            operation: WorkspaceOpsProvider.detachOperation,
            parameters: payload(request)
        ) else {
            Issue.record("expected structured detach failure")
            return
        }
        #expect(detachCode == 503)
        let detachFailure = try JSONDecoder().decode(GnosticProtocolFailure.self, from: Data(detachMessage.utf8))
        #expect(detachFailure.protocolMajor == GnosticProtocol.currentMajor)
        #expect(detachFailure.reasonCode == "notRunning")
    }

    @Test("timeline create/list/update route to the injected closures")
    func timelineManagementContract() async throws {
        let createdID = UUID()
        let provider = TimelineManagementProvider(
            create: { request in TimelineStatus(timelineID: createdID, title: request.title, attachedWorkspaceIDs: []) },
            list: {
                [TimelineStatus(timelineID: createdID, title: "Existing", attachedWorkspaceIDs: [])]
            },
            update: { request in TimelineStatus(timelineID: request.timelineID, title: request.title, attachedWorkspaceIDs: []) }
        )

        // create
        let createResponse = try await provider.handle(operation: TimelineManagementProvider.createOperation, parameters: payload(TimelineCreateRequest(title: "Research")))
        let created = try JSONDecoder().decode(TimelineStatus.self, from: Data(try resultText(createResponse).utf8))
        #expect(created.title == "Research")
        #expect(created.timelineID == createdID)

        // list
        let listResponse = try await provider.handle(operation: TimelineManagementProvider.listOperation, parameters: payload(TimelineListRequest()))
        let list = try JSONDecoder().decode(TimelineListResult.self, from: Data(try resultText(listResponse).utf8))
        #expect(list.timelines.count == 1)
        #expect(list.timelines.first?.title == "Existing")

        // update (rename)
        let updateResponse = try await provider.handle(operation: TimelineManagementProvider.updateOperation, parameters: payload(TimelineUpdateRequest(timelineID: createdID, title: "Renamed")))
        let updated = try JSONDecoder().decode(TimelineStatus.self, from: Data(try resultText(updateResponse).utf8))
        #expect(updated.title == "Renamed")
        #expect(updated.timelineID == createdID)
    }

    @Test("timeline ops reject malformed payloads")
    func timelineManagementRejectsMalformed() async throws {
        let provider = TimelineManagementProvider(
            create: { _ in TimelineStatus(timelineID: UUID(), title: "x", attachedWorkspaceIDs: []) },
            list: { [] },
            update: { _ in TimelineStatus(timelineID: UUID(), title: "x", attachedWorkspaceIDs: []) }
        )
        let bad = try await provider.handle(operation: TimelineManagementProvider.createOperation, parameters: "not-json")
        guard case .failure(let code, _, _) = bad else {
            Issue.record("expected failure for malformed create payload")
            return
        }
        #expect(code == 400)
    }

    @Test("timeline ops wrap arbitrary backend failures in protocol envelopes")
    func timelineManagementUnexpectedFailureContract() async throws {
        struct InjectedFailure: Error {}
        let provider = TimelineManagementProvider(
            create: { _ in throw InjectedFailure() },
            list: { throw InjectedFailure() },
            update: { _ in throw InjectedFailure() }
        )

        let response = try await provider.handle(
            operation: TimelineManagementProvider.createOperation,
            parameters: payload(TimelineCreateRequest(title: "Fails"))
        )
        guard case let .failure(code, message, _) = response else {
            Issue.record("expected a structured timeline failure")
            return
        }
        let failure = try JSONDecoder().decode(GnosticProtocolFailure.self, from: Data(message.utf8))
        #expect(code == 500)
        #expect(failure.protocolMajor == GnosticProtocol.currentMajor)
        #expect(failure.reasonCode == "internalError")
    }
}

/// Records attach/detach calls across the Sendable closures.
private actor AttachRecorder {
    private(set) var attached: [UUID] = []
    func record(_ id: UUID) { attached.append(id) }
    func remove(_ id: UUID) { attached.removeAll { $0 == id } }
}
