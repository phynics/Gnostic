// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import Foundation
import GnosticProtocol

/// Serializes turns independently of the node's transport/lifecycle shell.
@MainActor
public final class TurnService {
    private let registry: NodeRegistry
    private let coordinator: TurnCoordinator
    private let updates: TurnUpdateStore
    private let backendProvider: any BackendSessionProviding
    /// Report the start and the end of a Turn on a local Timeline.
    private let turnStarts: @MainActor (_ timelineID: UUID) async -> Void
    private let turnEnds: @MainActor (_ timelineID: UUID) -> Void

    init(
        registry: NodeRegistry,
        coordinator: TurnCoordinator,
        updates: TurnUpdateStore,
        backendProvider: any BackendSessionProviding,
        turnStarts: @escaping @MainActor (_ timelineID: UUID) async -> Void,
        turnEnds: @escaping @MainActor (_ timelineID: UUID) -> Void
    ) {
        self.registry = registry
        self.coordinator = coordinator
        self.updates = updates
        self.backendProvider = backendProvider
        self.turnStarts = turnStarts
        self.turnEnds = turnEnds
    }

    func turn(_ request: TurnRequest) async throws -> TurnResult {
        try GnosticProtocol.validate(request.protocolMajor)
        let turnRequest: TurnRequest
        if let rawClientTurnID = request.clientTurnID {
            let clientTurnID = try GnosticWirePayload.canonicalClientTurnID(rawClientTurnID)
            var canonical = TurnRequest(
                message: request.message,
                timelineID: request.timelineID,
                clientTurnID: clientTurnID,
                protocolMajor: request.protocolMajor
            )
            canonical.expectedOptions = request.expectedOptions
            turnRequest = canonical
        } else {
            turnRequest = request
        }
        guard let record = await registry.timeline(id: turnRequest.timelineID) else {
            // Only the owner of a Timeline runs its Turns.
            throw NodeRuntimeError.missingTimeline(turnRequest.timelineID)
        }
        guard let runtimeInstanceID = record.operatorID else {
            throw NodeRuntimeError.noOperatingRuntimeInstance(turnRequest.timelineID)
        }
        guard backendProvider.isRunning else { throw NodeRuntimeError.notRunning }
        let generation = backendProvider.lifecycleGeneration
        let validatedClientTurnID: TurnUpdateStore.ValidatedClientTurnID?
        if let rawClientTurnID = turnRequest.clientTurnID {
            validatedClientTurnID = try await updates.validatedClientTurnID(rawClientTurnID)
        } else {
            validatedClientTurnID = nil
        }
        if await updates.requiresDurableTimelineAdmission, validatedClientTurnID == nil {
            throw NodeRuntimeError.turnFailed(
                "An identified clientTurnID is required for durable Timeline admission."
            )
        }
        let sink = BackendTurnUpdateSink(store: updates, request: turnRequest, clientTurnID: validatedClientTurnID)
        return try await coordinator.execute(
            turnRequest,
            runtimeInstanceID: runtimeInstanceID,
            recordsDispatch: backendProvider.recordsDispatch(runtimeInstanceID),
            cancel: {
                await self.cancelScopedTurn(
                    runtimeInstanceID: runtimeInstanceID,
                    timelineID: turnRequest.timelineID,
                    clientTurnID: turnRequest.clientTurnID ?? ""
                )
            }
        ) {
            try await self.runBackendTurn(turnRequest, runtimeInstanceID: runtimeInstanceID, generation: generation, updates: sink)
        }
    }

    private func runBackendTurn(
        _ request: TurnRequest, runtimeInstanceID: UUID, generation: UInt64, updates sink: BackendTurnUpdateSink
    ) async throws -> String {
        defer { turnEnds(request.timelineID) }
        await turnStarts(request.timelineID)
        // A Turn that was cancelled in that time must not start a stopped Runtime.
        try Task.checkCancellation()
        // Identified Turns were admitted to the Turn ledger before this
        // operation was enqueued, so the backend runs at most once per identity.
        let session: RuntimeBackendSession
        do {
            session = try await backendProvider.sessionForTurn(runtimeInstanceID)
        } catch let error as TurnError {
            throw error
        } catch {
            throw TurnError.backendUnavailable(
                timelineID: request.timelineID,
                clientTurnID: request.clientTurnID ?? "",
                detail: error.localizedDescription
            )
        }
        var backendRequest = RuntimeBackendTurnRequest(
            timelineID: request.timelineID, message: request.message, clientTurnID: request.clientTurnID
        )
        backendRequest.expectedOptions = request.expectedOptions
        do {
            let result = try await session.backend.runTurn(backendRequest, updates: sink)
            // A retired backend's return value alone cannot settle a Turn.
            // Keep a bound completion that the Turn's sink already accepted.
            if !backendProvider.isCurrentSession(session) {
                guard let clientTurnID = sink.clientTurnID,
                      await updates.hasBoundCompletion(timelineID: request.timelineID, clientTurnID: clientTurnID) else {
                    throw CancellationError()
                }
            }
            guard backendProvider.isRunning, backendProvider.lifecycleGeneration == generation else {
                throw CancellationError()
            }
            return result
        } catch let error as RuntimeBackendError {
            if case let .lifecycleUnusable(failure) = error {
                await backendProvider.markLifecycleFailure(session, failure: failure)
            }
            // A lost prompt response can also mean the Runtime is gone.
            // The Turn still ends insertionUnknown; the host retires the
            // backend as it does for any other unusable lifecycle.
            if case let .insertionUnknown(failure?) = error {
                await backendProvider.markLifecycleFailure(session, failure: failure)
            }
            // So can a request that failed before the prompt.
            if case let .terminal(terminal) = error, let failure = terminal.lifecycleFailure {
                await backendProvider.markLifecycleFailure(session, failure: failure)
            }
            throw error
        }
    }

    /// Best-effort scoped cancellation. A backend without the surface has
    /// nothing to cancel, so absence is a deliberate no-op.
    private func cancelScopedTurn(runtimeInstanceID: UUID, timelineID: UUID, clientTurnID: String) async {
        guard let session = backendProvider.session(for: runtimeInstanceID),
              let cancellable = session.backend.optionalCapability(.turnCancellation, as: (any RuntimeBackendTurnCancellation).self) else { return }
        await cancellable.cancelTurn(timelineID: timelineID, clientTurnID: clientTurnID)
    }

    func cancelTurn(timelineID: UUID, clientTurnID: String) async -> Bool {
        await coordinator.cancelTurn(timelineID: timelineID, clientTurnID: clientTurnID)
    }
}

private struct BackendTurnUpdateSink: RuntimeBackendUpdateSink {
    let store: TurnUpdateStore
    let request: TurnRequest
    let clientTurnID: TurnUpdateStore.ValidatedClientTurnID?

    func append(_ update: RuntimeBackendUpdate) async throws {
        guard let clientTurnID else { return }
        // The Turn has not ended until its end record is stored. The ledger
        // publishes the final update after that.
        if update.terminal {
            await store.holdFinalUpdate(timelineID: request.timelineID, clientTurnID: clientTurnID, update)
            return
        }
        _ = try await store.append(
            timelineID: request.timelineID,
            clientTurnID: clientTurnID,
            kind: update.kind.rawValue,
            text: update.text,
            toolState: update.toolState,
            permissionState: update.permissionState,
            plan: update.plan,
            reasonCode: update.reasonCode,
            statusCode: update.statusCode,
            retryable: update.retryable
        )
    }

    func bindMessage(_ messageID: String) async {
        guard let clientTurnID else { return }
        await store.bindMessageID(timelineID: request.timelineID, clientTurnID: clientTurnID, messageID: messageID)
    }
}
