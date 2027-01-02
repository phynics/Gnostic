// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import Foundation
import GnosticCore
import GnosticProtocol

/// A public client that runs Turns, streams their updates, replays them by
/// client turn ID, and answers permission requests.
///
/// The client shares the Axoloty transport owned by the
/// ``GnosticConsumerSession`` that created it. It opens no second connection,
/// hosts no Node, and advertises nothing. A caller names the Node of the
/// Timeline by its `nodeID`, which stays the same across restarts, or names no
/// Node and lets the client resolve the Timeline from the session catalog. The
/// forms with `providerID` address one process of a Node.
///
/// ## Target validation
///
/// Every call resolves the addressed Timeline from the catalog and requires its
/// operating Runtime instance to be advertised by the resolving provider; ACP
/// v2 requires every Runtime to answer `session/prompt`. An explicit provider
/// must be the one the catalog attributes to the Timeline.
///
/// A Node ID stands for the provider that serves the Node now. When two
/// providers advertise it, for example an old and a new process, the client asks
/// each one for the Timeline and waits for at most 2 seconds. A call without
/// `nodeID` and `providerID` does the same when two providers of one Node
/// advertise the Timeline. A Node that sends no `nodeID` cannot be found by one:
/// the error is ``GnosticClientError/nodeUnavailable``, and the form with
/// `providerID` still reaches it. The catalog is
/// consulted first; the client issues an active discover request only when the
/// Timeline is absent.
///
/// A refresh is keyed on the Timeline alone. When the Timeline is present but
/// its operating Runtime instance is absent, resolution reports
/// ``GnosticClientError/runtimeInstanceUnavailable(_:)`` without a second refresh; a
/// caller can retry after the next catalog change.
///
/// ## Lifetime
///
/// The client is valid only while its session is running. After
/// ``GnosticConsumerSession/stop()`` the shared transport is gone and later
/// calls fail by transport timeout; create a new client from a new session
/// instead.
///
/// ## Cancellation
///
/// `cancel(timelineID:clientTurnID:nodeID:)` sends an explicit, identified
/// cancellation request. Cancelling the surrounding Swift `Task` alone stops
/// only the local wait; the serve continues to own the admitted Turn.
@MainActor
public final class GnosticTurnClient {
    private let manager: CommunicationManager
    private let catalog: NetworkCatalog
    private let resolver: CatalogTargetResolver
    private let channel: GnosticCallChannel
    private let timeout: Duration
    private let turnTimeout: Duration
    var promptTimeout: Duration { turnTimeout }

    init(
        manager: CommunicationManager,
        catalog: NetworkCatalog,
        subscription: GnosticSubscription,
        timeout: Duration,
        promptTimeout: Duration
    ) {
        self.manager = manager
        self.catalog = catalog
        resolver = CatalogTargetResolver(lookup: GnosticCatalogLookup(
            manager: manager,
            catalog: catalog,
            subscription: subscription,
            timeout: timeout
        ))
        channel = GnosticCallChannel(manager: manager)
        self.timeout = timeout
        turnTimeout = promptTimeout
    }

    /// Runs an identified Turn and returns its result.
    ///
    /// - Parameters:
    ///   - message: The text prompt.
    ///   - timelineID: The addressed Timeline.
    ///   - clientTurnID: The identifier of this Turn. Use a new one for each new
    ///     Turn. Keep it to cancel the Turn, to subscribe to its updates first,
    ///     or to retry or replay it after an error. A call with another one is a
    ///     new Turn, also when the first Turn ran and only its answer was lost.
    ///   - nodeID: The Node that has the Timeline, or `nil` to resolve the
    ///     Timeline from the session catalog.
    /// - Returns: The Turn result.
    /// - Throws: ``GnosticClientError`` when the target cannot be resolved or
    ///   the serve rejected the call. ``GnosticWirePayload/Error/tooLarge(context:actualBytes:maximumBytes:)``
    ///   when the prompt exceeds ``GnosticWirePayload/maximumTurnMessageBytes``;
    ///   the prompt is rejected before the call, never truncated.
    @_disfavoredOverload
    public func run(
        message: String,
        timelineID: UUID,
        clientTurnID: String,
        nodeID: UUID? = nil
    ) async throws -> TurnResult {
        try await run(
            TurnRequest(message: message, timelineID: timelineID, clientTurnID: clientTurnID),
            at: NodeAddress(nodeID: nodeID)
        )
    }

    /// Runs an identified Turn on one provider.
    ///
    /// Prefer the form with `nodeID`. A provider ID changes with each start of the Node.
    /// It fails with `providerMismatch` when that provider does not own the target.
    ///
    /// - Parameter providerID: The expected provider, or `nil` to resolve the
    ///   Timeline's provider from the session catalog. The other parameters are
    ///   those of ``run(message:timelineID:clientTurnID:nodeID:)``.
    public func run(
        message: String,
        timelineID: UUID,
        clientTurnID: String,
        providerID: String?
    ) async throws -> TurnResult {
        try await run(
            TurnRequest(message: message, timelineID: timelineID, clientTurnID: clientTurnID),
            at: NodeAddress(providerID: providerID)
        )
    }

    package func run(_ request: TurnRequest, providerID: String?) async throws -> TurnResult {
        try await run(request, at: NodeAddress(providerID: providerID))
    }

    private func run(_ request: TurnRequest, at address: NodeAddress) async throws -> TurnResult {
        let target = try await resolvedTurnTarget(address, forTimeline: request.timelineID)
        return try await callWithProviderEviction(providerID: target) {
            try await self.channel.call(
                TurnProvider.turnOperation,
                request: request,
                context: "turn request",
                providerID: target,
                timeout: self.turnTimeout,
                returning: TurnResult.self
            )
        }
    }

    /// Requests cancellation of one admitted identified Turn.
    ///
    /// The request is scoped by both Timeline and client Turn identity. A
    /// `true` result means the serving coordinator accepted cancellation for
    /// the matching in-flight Turn; it does not guarantee that the backend or
    /// external agent will stop if it ignores cancellation.
    ///
    /// - Parameter nodeID: The Node that has the Timeline, or `nil` to resolve
    ///   the Timeline from the session catalog.
    @_disfavoredOverload
    public func cancel(
        timelineID: UUID,
        clientTurnID: String,
        nodeID: UUID? = nil
    ) async throws -> Bool {
        try await cancel(timelineID: timelineID, clientTurnID: clientTurnID, at: NodeAddress(nodeID: nodeID))
    }

    /// Requests cancellation of a Turn on one provider.
    ///
    /// Prefer the form with `nodeID`. A provider ID changes with each start of the Node.
    /// It fails with `providerMismatch` when that provider does not own the target.
    public func cancel(
        timelineID: UUID,
        clientTurnID: String,
        providerID: String?
    ) async throws -> Bool {
        try await cancel(timelineID: timelineID, clientTurnID: clientTurnID, at: NodeAddress(providerID: providerID))
    }

    private func cancel(timelineID: UUID, clientTurnID: String, at address: NodeAddress) async throws -> Bool {
        let target = try await resolvedTurnTarget(address, forTimeline: timelineID)
        return try await callWithProviderEviction(providerID: target) {
            try await self.channel.call(
                TurnProvider.cancelOperation,
                request: TurnCancellationRequest(timelineID: timelineID, clientTurnID: clientTurnID),
                context: "turn.cancel request",
                providerID: target,
                timeout: self.timeout,
                returning: TurnCancellationResult.self
            ).cancelled
        }
    }

    /// Reads the retained updates for an identified Turn.
    ///
    /// This call applies the same target resolution and operating Runtime
    /// instance check as ``run(message:timelineID:clientTurnID:nodeID:)``.
    ///
    /// - Parameters:
    ///   - timelineID: The Timeline the Turn ran on.
    ///   - clientTurnID: The identifier the Turn was run with.
    ///   - message: The original prompt, when the caller wants a content
    ///     conflict to be reported instead of replayed.
    ///   - afterSequence: The last sequence the caller already observed.
    ///   - nodeID: The Node that has the Timeline, or `nil` to resolve the
    ///     Timeline from the session catalog.
    /// - Returns: The bounded replay, including the updates the serve retained.
    ///   Its ``TurnReplay/replayState`` says whether the Node holds the Turn.
    ///   For a Turn that only the Timeline journal has, the answer is one
    ///   ``TurnUpdateKind/assistantTextSnapshot``, which replaces the text you
    ///   have, and the last update.
    /// - Throws: ``GnosticClientError`` when the target cannot be resolved or
    ///   the serve rejected the call. ``GnosticWirePayload/Error/tooLarge(context:actualBytes:maximumBytes:)``
    ///   when a supplied `message` exceeds
    ///   ``GnosticWirePayload/maximumTurnMessageBytes``; the message is
    ///   rejected before the call, never truncated.
    @_disfavoredOverload
    public func replay(
        timelineID: UUID,
        clientTurnID: String,
        message: String? = nil,
        afterSequence: Int = 0,
        nodeID: UUID? = nil
    ) async throws -> TurnReplay {
        try await replay(
            timelineID: timelineID, clientTurnID: clientTurnID, message: message,
            afterSequence: afterSequence, at: NodeAddress(nodeID: nodeID)
        )
    }

    /// Reads the retained updates of a Turn from one provider.
    ///
    /// Prefer the form with `nodeID`. A provider ID changes with each start of the Node.
    /// It fails with `providerMismatch` when that provider does not own the target.
    public func replay(
        timelineID: UUID,
        clientTurnID: String,
        message: String? = nil,
        afterSequence: Int = 0,
        providerID: String?
    ) async throws -> TurnReplay {
        try await replay(
            timelineID: timelineID, clientTurnID: clientTurnID, message: message,
            afterSequence: afterSequence, at: NodeAddress(providerID: providerID)
        )
    }

    private func replay(
        timelineID: UUID, clientTurnID: String, message: String?, afterSequence: Int, at address: NodeAddress
    ) async throws -> TurnReplay {
        let target = try await resolvedTurnTarget(address, forTimeline: timelineID)
        return try await callWithProviderEviction(providerID: target) {
            try await self.channel.call(
                TurnProvider.replayOperation,
                request: TurnReplayRequest(
                    timelineID: timelineID,
                    clientTurnID: clientTurnID,
                    message: message,
                    afterSequence: afterSequence
                ),
                context: "turn.replay request",
                providerID: target,
                timeout: self.timeout,
                returning: TurnReplay.self
            )
        }
    }

    /// Streams the live updates for one identified Turn.
    ///
    /// Subscribe before running the Turn so no update is missed. The two ways
    /// the stream ends mean different things:
    ///
    /// - It **finishes normally** only after it yields the Turn's terminal
    ///   update. That is the one live signal that the Turn ended.
    /// - It **throws** a ``GnosticClientError`` when observation is lost.
    ///   The Timeline owner left the network and the catalog evicted it:
    ///   `callFailed(reasonCode: "providerOffline", statusCode: 503, retryable: true)`,
    ///   the error ``run(message:timelineID:clientTurnID:nodeID:)`` throws
    ///   for the same eviction. The observed transport ended before a terminal
    ///   update: `callFailed(reasonCode: "observationEnded", statusCode: 503, retryable: true)`.
    ///
    /// A thrown error is not a ``TurnUpdate``. It has no sequence and never
    /// moves a replay cursor, and it does not prove the Turn ended: the owner
    /// can still run the Turn. To resume, keep the cursor (the highest sequence
    /// you processed), replace the session, and replay with
    /// ``replay(timelineID:clientTurnID:message:afterSequence:nodeID:)``.
    ///
    /// The bounded buffer is latest-biased: under backpressure it drops the
    /// oldest pending update. A caller that must observe every update reliably
    /// should recover from replay instead of trusting the live stream to be
    /// lossless. See `Documentation/Compatibility/0.5.0.md`, "Observe a Turn and
    /// reconnect".
    ///
    /// - Parameters:
    ///   - clientTurnID: The identifier used to run the Turn.
    ///   - timelineID: The Timeline the Turn runs on.
    ///   - nodeID: The Node that has the Timeline, or `nil` to find the provider
    ///     in the session catalog. When several providers advertise the Timeline,
    ///     the client chooses as for a Turn, and takes the updates of that one
    ///     only. Otherwise it takes updates from every provider. The client
    ///     chooses a provider once, so the stream does not follow the Node to a
    ///     new process.
    /// - Returns: A bounded stream of Turn updates that finishes on the
    ///   terminal update and throws ``GnosticClientError`` when observation
    ///   is lost.
    /// - Throws: ``GnosticWirePayload`` validation errors for an invalid
    ///   `clientTurnID`, and ``GnosticClientError`` when no one provider can be
    ///   chosen, or when the chosen one left during the choice.
    @_disfavoredOverload
    public func updates(
        for clientTurnID: String,
        timelineID: UUID,
        nodeID: UUID? = nil
    ) async throws -> AsyncThrowingStream<TurnUpdate, any Error> {
        guard let nodeID else {
            return try await updates(for: clientTurnID, timelineID: timelineID, providerID: nil)
        }
        let expected = try GnosticWirePayload.canonicalClientTurnID(clientTurnID)
        switch await resolver.provider(ofNode: nodeID, asking: .timeline(timelineID)) {
        case let .success(providerID):
            return try await turnUpdates(of: expected, timelineID: timelineID, chosen: providerID) { $0.nodeID == nodeID }
        case let .failure(failure):
            throw Self.error(for: failure, timeline: timelineID)
        }
    }

    /// Streams the live updates of a Turn from one provider.
    ///
    /// Prefer the form with `nodeID`. A provider ID changes with each start of the Node.
    ///
    /// - Parameter providerID: The provider to filter on, or `nil` for the
    ///   choice that ``updates(for:timelineID:nodeID:)`` makes without a Node.
    public func updates(
        for clientTurnID: String,
        timelineID: UUID,
        providerID: String?
    ) async throws -> AsyncThrowingStream<TurnUpdate, any Error> {
        let expected = try GnosticWirePayload.canonicalClientTurnID(clientTurnID)
        if providerID == nil {
            switch await resolver.selection(of: .timeline, id: timelineID) {
            case let .success(chosen):
                return try await turnUpdates(of: expected, timelineID: timelineID, chosen: chosen) { $0.objectID == timelineID }
            case let .failure(failure): throw Self.error(for: failure, timeline: timelineID)
            case nil: break
            }
        }
        let events = try await updateEvents(providerID: providerID)
        var watchedProvider = providerID
        if watchedProvider == nil { watchedProvider = await catalog.timelineOwnerID(id: timelineID) }
        if watchedProvider == nil {
            var nodes = TimelineOwnerLookup(communication: manager, catalog: catalog)
            switch await nodes.ask(about: timelineID) {
            case let .owner(owner, _): watchedProvider = owner
            case .ambiguous: throw GnosticClientError.timelineAmbiguous(timelineID)
            case .unknown, .noAnswer: break
            }
        }
        // An empty identity names no provider: with an unknown owner, only the
        // loss of the connection ends the stream.
        let evictions = await catalog.providerEvictionStream(for: watchedProvider ?? "")
        return Self.turnUpdates(of: expected, timelineID: timelineID, events: events, evictions: evictions)
    }

    /// The updates of a Turn from a provider that the client chose. The provider
    /// can have left while the client waited for another one.
    private func turnUpdates(
        of expected: String, timelineID: UUID, chosen providerID: String,
        stillListed: @Sendable (NetworkCatalogEntry) -> Bool
    ) async throws -> AsyncThrowingStream<TurnUpdate, any Error> {
        guard let evictions = await catalog.providerEvictionStream(for: providerID, whileAdvertising: stillListed) else {
            throw GnosticClientError.callFailed(reasonCode: "providerOffline", statusCode: 503, retryable: true)
        }
        let events = try await updateEvents(providerID: providerID)
        return Self.turnUpdates(of: expected, timelineID: timelineID, events: events, evictions: evictions)
    }

    /// The updates of one Turn, until its last one or the loss of observation.
    private static func turnUpdates(
        of expected: String, timelineID: UUID,
        events: AsyncStream<TurnUpdateStore.Event>, evictions: AsyncStream<String>
    ) -> AsyncThrowingStream<TurnUpdate, any Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingNewest(64)) { continuation in
            let eventTask = Task { @MainActor in
                for await event in events {
                    guard event.timelineID == timelineID,
                          event.clientTurnID == expected else { continue }
                    // A 0.6.0 Node that routes a Turn reports that it lost the owner.
                    // It is not a Turn update.
                    if event.update.sequence == TurnUpdate.observationLostSequence {
                        continuation.finish(throwing: GnosticClientError.callFailed(
                            reasonCode: event.update.reasonCode ?? "observationEnded",
                            statusCode: event.update.statusCode ?? 503,
                            retryable: event.update.retryable ?? true
                        ))
                        return
                    }
                    continuation.yield(event.update)
                    if event.update.terminal {
                        continuation.finish()
                        return
                    }
                }
                // The transport ended without a terminal update: the Turn may
                // still be running, so this is a lost observation, not an end.
                continuation.finish(throwing: GnosticClientError.callFailed(
                    reasonCode: "observationEnded",
                    statusCode: 503,
                    retryable: true
                ))
            }
            let evictionTask = Task { @MainActor in
                for await _ in evictions {
                    // No update is fabricated: a synthetic sequence could equal
                    // a real one that the owner still holds for replay.
                    continuation.finish(throwing: GnosticClientError.callFailed(
                        reasonCode: "providerOffline",
                        statusCode: 503,
                        retryable: true
                    ))
                    return
                }
            }
            continuation.onTermination = { _ in
                eventTask.cancel()
                evictionTask.cancel()
            }
        }
    }

    /// Runs one provider-addressed call and fails as soon as the catalog
    /// evicts that provider, instead of waiting for the call timeout.
    private func callWithProviderEviction<Value: Sendable>(
        providerID: String,
        _ operation: @escaping @MainActor @Sendable () async throws -> Value
    ) async throws -> Value {
        let evictions = await catalog.providerEvictionStream(for: providerID)
        let evicted = ProviderEvictionFlag()
        let call = Task { @MainActor in try await operation() }
        let eviction = Task { @MainActor in
            for await _ in evictions {
                evicted.mark()
                call.cancel()
                return
            }
        }
        defer { eviction.cancel() }
        do {
            return try await withTaskCancellationHandler {
                try await call.value
            } onCancel: {
                call.cancel()
            }
        } catch {
            if evicted.isMarked {
                throw GnosticClientError.callFailed(
                    reasonCode: "providerOffline",
                    statusCode: 503,
                    retryable: true
                )
            }
            throw error
        }
    }

    /// Answers a pending permission request and reports what happened to the
    /// answer.
    ///
    /// Build `response` from an ``TurnUpdate/permissionState`` yielded by
    /// ``updates(for:timelineID:nodeID:)``. The client sends it once and
    /// never again by itself.
    ///
    /// ``TurnPermissionAnswerResult/accepted`` means that the Node recorded this
    /// decision. It does not prove that the Runtime acted on it, or which client
    /// answered first. A Node up to 0.6.0 gives one reason for every refusal, so
    /// its refusal reads as ``TurnPermissionAnswerResult/unknown``, and so does a
    /// lost reply. Such a Node also accepts an answer with
    /// ``TurnPermissionResponse/unavailableReason`` that it did not record, so its
    /// yes to such an answer reads as unknown too. Read the updates of the Turn
    /// then.
    ///
    /// - Parameters:
    ///   - response: The correlated permission decision.
    ///   - nodeID: The Node that has the Timeline, or `nil` to resolve the
    ///     Timeline from the session catalog.
    /// - Returns: What the Node did with the answer.
    /// - Throws: ``GnosticClientError`` when the target cannot be resolved, when
    ///   the call was not sent, or when the Node did not record the decision:
    ///   `permissionOptionUnknown` (the request stays open),
    ///   `permissionOptionRequired` (the request ended, because a yes or no
    ///   answer matched no one-time option), `journalUnavailable`, or
    ///   `permissionMediationStopped`. A cancelled task throws
    ///   `CancellationError` or returns
    ///   ``TurnPermissionAnswerResult/unknown``; the answer can already be
    ///   recorded in both cases.
    @_disfavoredOverload
    public func answer(
        _ response: TurnPermissionResponse,
        nodeID: UUID? = nil
    ) async throws -> TurnPermissionAnswerResult {
        try await answer(response, at: NodeAddress(nodeID: nodeID))
    }

    /// Answers a pending permission request on one provider.
    ///
    /// Prefer the form with `nodeID`. A provider ID changes with each start of the Node.
    /// It fails with `providerMismatch` when that provider does not own the target.
    public func answer(
        _ response: TurnPermissionResponse,
        providerID: String?
    ) async throws -> TurnPermissionAnswerResult {
        try await answer(response, at: NodeAddress(providerID: providerID))
    }

    private func answer(
        _ response: TurnPermissionResponse, at address: NodeAddress
    ) async throws -> TurnPermissionAnswerResult {
        let target = try await resolvedTurnTarget(address, forTimeline: response.timelineID)
        do {
            let reply = try await callWithProviderEviction(providerID: target) {
                try await self.channel.call(
                    PermissionProvider.responseOperation,
                    request: response.targeted(to: target),
                    context: "permission.respond request",
                    providerID: target,
                    timeout: self.timeout,
                    returning: PermissionAnswerReply.self
                )
            }
            // A Node up to 0.6.0 does not confirm the record, and accepts an
            // answer without a decision also when it could not record it.
            let confirmed = response.unavailableReason == nil || reply.recorded == true
            return reply.accepted && confirmed ? .accepted : .unknown
        } catch let error as GnosticClientError {
            return try Self.answerResult(for: error)
        }
    }

    /// Reads the failure of a sent or unsent answer. It rethrows each failure
    /// that shows that the Node did not record the decision.
    static func answerResult(for error: GnosticClientError) throws -> TurnPermissionAnswerResult {
        guard case let .callFailed(reasonCode, _, _, _) = error else { throw error }
        switch reasonCode {
        case "permissionNotPending":
            return .noLongerPending
        case "permissionOutcomeUnknown",
             // A Node up to 0.6.0 uses this for every refusal.
             "permissionCorrelationStale",
             // No readable reply.
             "callTimedOut", "callCancelled", "providerOffline", "transportFailure", "invalidResponse", "callFailed":
            return .unknown
        default:
            throw error
        }
    }

    /// Answers a pending permission request, without a result.
    ///
    /// Use ``answer(_:nodeID:)`` to learn what happened to the answer.
    ///
    /// Read `correlationID`, `timelineID`, and `clientTurnID` from an
    /// ``TurnUpdate/permissionState`` yielded by ``updates(for:timelineID:nodeID:)``.
    /// The decision travels one way over the permission response channel, so
    /// this call reports only that the event was published, not that the serve
    /// accepted it. The result of the decision arrives on the update stream:
    /// the serve records the resolution and resumes or terminates the Turn.
    ///
    /// - Parameters:
    ///   - permission: The correlated permission decision.
    ///   - providerID: The serving provider that must accept the response.
    /// - Throws: A validation error when the response cannot be encoded.
    public func respond(to permission: TurnPermissionResponse, providerID: String) throws {
        manager.publishChannel(try PermissionProvider.responseEvent(permission.targeted(to: providerID)))
    }

    private func updateEvents(providerID: String?) async throws -> AsyncStream<TurnUpdateStore.Event> {
        let snapshots = try await manager.observeChannelStream(channelId: TurnProvider.updateChannel)
        return AsyncStream(bufferingPolicy: .bufferingNewest(64)) { continuation in
            let task = Task {
                for await snapshot in snapshots {
                    if let providerID,
                       snapshot.sourceId?.lowercased() != providerID.lowercased() { continue }
                    guard let raw = snapshot.privateData,
                          let event = try? JSONDecoder().decode(
                              TurnUpdateStore.Event.self,
                              from: Data(raw.utf8)
                          ) else { continue }
                    continuation.yield(event)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func resolvedTurnTarget(_ address: NodeAddress, forTimeline timelineID: UUID) async throws -> String {
        switch await resolver.resolve(
            .timeline,
            id: timelineID,
            at: address,
            requiringRuntimeInstance: true
        ) {
        case let .success(target): return target.providerID
        case let .failure(failure): throw Self.error(for: failure, timeline: timelineID)
        }
    }

    /// The one mapping from catalog target failures to Turn client errors.
    static func error(for failure: CatalogTargetFailure, timeline timelineID: UUID) -> GnosticClientError {
        switch failure {
        case .unavailable: .timelineUnavailable(timelineID)
        case .ambiguous: .timelineAmbiguous(timelineID)
        case .providerMismatch: .providerMismatch
        case let .runtimeInstanceUnavailable(id): .runtimeInstanceUnavailable(id)
        case .nodeUnavailable: .nodeUnavailable
        case .nodeAmbiguous: .nodeAmbiguous
        }
    }
}

private struct PermissionAnswerReply: Decodable, Sendable {
    let accepted: Bool
    /// A Node from 0.7.0 confirms that it recorded the answer.
    let recorded: Bool?

    private enum CodingKeys: String, CodingKey { case protocolMajor, accepted, recorded }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        _ = try GnosticProtocol.decodeMajor(from: container, key: .protocolMajor)
        accepted = try container.decode(Bool.self, forKey: .accepted)
        recorded = try container.decodeIfPresent(Bool.self, forKey: .recorded)
    }
}

@MainActor
private final class ProviderEvictionFlag {
    private(set) var isMarked = false

    func mark() { isMarked = true }
}
