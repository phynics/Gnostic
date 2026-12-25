// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import Foundation
import GnosticProtocol

/// Routes a Turn for a Timeline this Node does not own to the owner that the
/// network catalog attributes to it.
///
/// The router never admits, journals, or replays the Turn. It forwards the
/// existing provider operations and relays matching update events back under
/// this Node's provider identity so a caller can observe the remote Turn
/// through the router.
@MainActor
final class RemoteTurnRouter {
    private let communication: CommunicationManager
    private let catalog: NetworkCatalog
    private let subscription: GnosticSubscription
    private let localProviderID: String
    private let timeout: Duration
    private let turnTimeout: Duration
    private let isRunning: @MainActor () -> Bool
    private var closed = false
    private var turns: [UUID: Task<TurnResult, Error>] = [:]
    private var cancellations: [UUID: Task<Bool, Never>] = [:]
    private struct Key: Hashable {
        let timelineID: UUID
        let clientTurnID: String
    }
    private final class Relay {
        let observation: Task<RemoteTurnObservation, Error>
        var callers = 0
        var ownerResponded = false
        var owner: String?
        var failure: (any Error)?
        var finishing: Task<Void, Never>?

        init(observation: Task<RemoteTurnObservation, Error>) {
            self.observation = observation
        }
    }
    private var relays: [Key: Relay] = [:]

    /// The owner ends a Turn at its own limit, and the caller waits longer than
    /// this, so each side reports the failure of the side behind it.
    static let defaultTurnTimeout: Duration = GnosticWirePayload.maximumTurnDuration + .seconds(120)

    init(
        communication: CommunicationManager,
        catalog: NetworkCatalog,
        subscription: GnosticSubscription,
        isRunning: @escaping @MainActor () -> Bool,
        timeout: Duration = .seconds(60),
        turnTimeout: Duration = RemoteTurnRouter.defaultTurnTimeout
    ) {
        self.communication = communication
        self.catalog = catalog
        self.subscription = subscription
        localProviderID = communication.identity.objectId.string
        self.timeout = timeout
        self.turnTimeout = turnTimeout
        self.isRunning = isRunning
    }

    func turn(_ request: TurnRequest) async throws -> TurnResult {
        guard !closed, isRunning() else { throw NodeRuntimeError.notRunning }
        let id = UUID()
        let task = Task { @MainActor in try await self.performTurn(request) }
        turns[id] = task
        defer { turns[id] = nil }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: { task.cancel() }
    }

    func shutdown() async {
        closed = true
        let pendingTurns = Array(turns.values)
        let pendingCancellations = Array(cancellations.values)
        let pendingRelays = Array(relays.values)
        pendingTurns.forEach { $0.cancel() }
        pendingCancellations.forEach { $0.cancel() }
        for relay in pendingRelays {
            relay.finishing?.cancel()
            relay.observation.cancel()
            if let observation = try? await relay.observation.value {
                await observation.stopAndWait()
            }
        }
        for task in pendingTurns { _ = await task.result }
        for task in pendingCancellations { _ = await task.result }
    }

    private func performTurn(_ request: TurnRequest) async throws -> TurnResult {
        try Task.checkCancellation()
        guard let clientTurnID = request.clientTurnID else {
            throw TurnError.terminal(
                timelineID: request.timelineID,
                clientTurnID: "",
                code: "identifiedTurnRequired",
                detail: "A routed Turn requires a clientTurnID so its updates can be observed.",
                retryable: false,
                statusCode: 400
            )
        }
        let key = Key(timelineID: request.timelineID, clientTurnID: clientTurnID)
        let relay: Relay
        if let existing = relays[key] {
            if let finishing = existing.finishing {
                await finishing.value
                return try await turn(request)
            }
            relay = existing
        } else {
            relay = Relay(observation: Task { @MainActor in
                try await RemoteTurnObservation.start(
                    communication: self.communication,
                    timelineID: request.timelineID,
                    clientTurnID: clientTurnID
                )
            })
            relays[key] = relay
        }
        relay.callers += 1
        do {
            let observation = try await relay.observation.value
            let owner = try await resolveOwner(for: request.timelineID, clientTurnID: clientTurnID)
            try Task.checkCancellation()
            relay.owner = owner
            observation.bind(owner: owner) { [weak self] afterSequence in
                guard let self else { throw CancellationError() }
                return try await self.replay(key, owner: owner, afterSequence: afterSequence, timeout: .seconds(5))
            }
            let result = try await callWithOwnerEviction(
                owner: owner,
                timelineID: request.timelineID,
                clientTurnID: request.clientTurnID
            ) {
                try await self.call(
                    owner: owner,
                    operation: AscendantTurnProvider.turnOperation,
                    request: request,
                    context: "turn request",
                    timeout: self.turnTimeout,
                    returning: TurnResult.self
                )
            }
            relay.ownerResponded = true
            await finish(relay, key: key)
            return result
        } catch {
            let mapped: any Error = if let failure = error as? RemoteTurnRouteFailure {
                Self.turnFailure(failure, request: request)
            } else { error }
            // A rejected request does not determine the admitted Turn's outcome.
            // In particular a conflicting retry cannot finish its shared relay.
            // A busy or full Node admitted no Turn at all (ADR 0021), so the relay
            // publishes no terminal update for an identity that never ran.
            let rejection = (mapped as? TurnError)?.reasonCode
            if !["turnConflict", "timelineBusy", "turnCapacityExceeded"].contains(rejection) {
                relay.failure = mapped
                if let failure = error as? RemoteTurnRouteFailure, case .remote = failure {
                    relay.ownerResponded = true
                }
            }
            await finish(relay, key: key)
            throw mapped
        }
    }

    private func finish(_ relay: Relay, key: Key) async {
        relay.callers -= 1
        guard relay.callers == 0 else { return }
        let finishing = Task { @MainActor in
            if let observation = try? await relay.observation.value {
                if self.closed {
                    await observation.stopAndWait()
                } else if relay.ownerResponded, let owner = relay.owner {
                    do {
                        try await observation.finish { try await self.replay(key, owner: owner, afterSequence: $0) }
                    } catch {
                        await observation.finish(error: relay.failure ?? error)
                    }
                } else if let failure = relay.failure {
                    await observation.finish(error: failure)
                } else {
                    observation.stop()
                }
            }
            self.relays[key] = nil
        }
        relay.finishing = finishing
        await finishing.value
    }

    private func replay(_ key: Key, owner: String, afterSequence: Int, timeout: Duration? = nil) async throws -> TurnReplay {
        try Task.checkCancellation()
        return try await call(
            owner: owner,
            operation: AscendantTurnProvider.replayOperation,
            request: TurnReplayRequest(
                timelineID: key.timelineID, clientTurnID: key.clientTurnID, afterSequence: afterSequence
            ),
            context: "turn.replay request",
            timeout: timeout,
            returning: TurnReplay.self
        )
    }

    func cancel(timelineID: UUID, clientTurnID: String) async -> Bool {
        guard !closed, isRunning() else { return false }
        let id = UUID()
        let task = Task { @MainActor in
            await self.performCancellation(timelineID: timelineID, clientTurnID: clientTurnID)
        }
        cancellations[id] = task
        defer { cancellations[id] = nil }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: { task.cancel() }
    }

    private func performCancellation(timelineID: UUID, clientTurnID: String) async -> Bool {
        guard !Task.isCancelled, let owner = try? await resolveOwner(for: timelineID, clientTurnID: clientTurnID) else { return false }
        let request = TurnCancellationRequest(timelineID: timelineID, clientTurnID: clientTurnID)
        do {
            let result = try await call(
                owner: owner,
                operation: AscendantTurnProvider.cancelOperation,
                request: request,
                context: "turn.cancel request",
                returning: TurnCancellationResult.self
            )
            return result.cancelled
        } catch {
            return false
        }
    }

    private func resolveOwner(for timelineID: UUID, clientTurnID: String) async throws -> String {
        if let owner = await catalog.timelineOwnerID(id: timelineID) {
            return try remoteOwner(owner, for: timelineID)
        }
        // A Node with many Timelines advertises only its newest ones.
        var nodes = TimelineOwnerLookup(communication: communication, catalog: catalog, excluding: localProviderID)
        let first = await nodes.ask(about: timelineID)
        if let owner = Self.owner(in: first) { return owner }
        // A Node that answered is not asked again, so this answer is final.
        if case .ambiguous = first { throw Self.ambiguousOwner(of: timelineID, clientTurnID: clientTurnID) }
        await subscription.discover(using: communication, timeout: .seconds(3))
        if let owner = await catalog.timelineOwnerID(id: timelineID) {
            return try remoteOwner(owner, for: timelineID)
        }
        let answer = await nodes.ask(about: timelineID)
        if case .ambiguous = answer { throw Self.ambiguousOwner(of: timelineID, clientTurnID: clientTurnID) }
        if case .noAnswer = answer {
            throw TurnError.terminal(
                timelineID: timelineID, clientTurnID: clientTurnID,
                code: "providerOffline", detail: "No Node advertises the Timeline, and a Node that was visible did not answer.",
                retryable: true, statusCode: 503
            )
        }
        guard let owner = Self.owner(in: answer) else { throw NodeRuntimeError.missingTimeline(timelineID) }
        return owner
    }

    private static func ambiguousOwner(of timelineID: UUID, clientTurnID: String) -> TurnError {
        .terminal(
            timelineID: timelineID, clientTurnID: clientTurnID,
            code: "timelineAmbiguous", detail: "More than one Node has the Timeline.",
            retryable: false, statusCode: 409
        )
    }

    private static func owner(in answer: TimelineOwnerLookup.Answer) -> String? {
        guard case let .owner(providerID, status) = answer, !status.isArchived else { return nil }
        return providerID
    }

    /// Whether the owner that a Turn was resolved to is still there. The catalog
    /// names no owner for a Timeline that is not advertised.
    private func isCurrentOwner(_ owner: String, of timelineID: UUID) async -> Bool {
        if let advertised = await catalog.timelineOwnerID(id: timelineID) {
            return advertised.caseInsensitiveCompare(owner) == .orderedSame
        }
        return await catalog.networkObjects().contains { $0.providerID.caseInsensitiveCompare(owner) == .orderedSame }
    }

    private func remoteOwner(_ owner: String, for timelineID: UUID) throws -> String {
        guard owner.caseInsensitiveCompare(localProviderID) != .orderedSame else {
            throw NodeRuntimeError.turnFailed(
                "Timeline \(timelineID.uuidString.lowercased()) is local but has no operating Runtime instance; refusing to route to self."
            )
        }
        return owner
    }

    private func call<Request: Encodable, Response: Decodable>(
        owner: String,
        operation: String,
        request: Request,
        context: String,
        timeout: Duration? = nil,
        returning _: Response.Type = Response.self
    ) async throws -> Response {
        let payload = try GnosticWirePayload.encode(request, context: context)
        let response: UnaryCallResult
        do {
            response = try await communication.call(
                operation: operation,
                parameters: String(decoding: payload, as: UTF8.self),
                context: .provider(owner),
                answeredBy: owner,
                timeout: timeout ?? self.timeout
            )
        } catch let failure as RemoteCallFailure {
            throw RemoteTurnRouteFailure.remote(failure)
        } catch let error as RequestNotSentError {
            throw RemoteTurnRouteFailure.notSent(error)
        } catch let error as AxolotyError {
            throw RemoteTurnRouteFailure.transport(error)
        }
        guard response.sourceId?.caseInsensitiveCompare(owner) == .orderedSame else {
            throw RemoteTurnRouteFailure.providerMismatch
        }
        do {
            return try JSONDecoder().decode(Response.self, from: Data(response.result.utf8))
        } catch {
            throw RemoteTurnRouteFailure.invalidResponse
        }
    }

    private func callWithOwnerEviction<Value: Sendable>(
        owner: String,
        timelineID: UUID,
        clientTurnID: String?,
        _ operation: @escaping @MainActor @Sendable () async throws -> Value
    ) async throws -> Value {
        let evictions = await catalog.providerEvictionStream()
        guard await isCurrentOwner(owner, of: timelineID) else {
            throw TurnError.terminal(
                timelineID: timelineID, clientTurnID: clientTurnID ?? "",
                code: "providerOffline", detail: "The Timeline owner left before dispatch.",
                retryable: true, statusCode: 503
            )
        }
        let evicted = RemoteEvictionFlag()
        let call = Task { @MainActor in try await operation() }
        let eviction = Task { @MainActor in
            for await evictedID in evictions
            where evictedID.caseInsensitiveCompare(owner) == .orderedSame {
                evicted.mark()
                call.cancel()
                return
            }
        }
        do {
            let result = try await withTaskCancellationHandler {
                try await call.value
            } onCancel: {
                call.cancel()
            }
            eviction.cancel()
            await eviction.value
            return result
        } catch {
            eviction.cancel()
            await eviction.value
            if Task.isCancelled { throw CancellationError() }
            if evicted.isMarked {
                throw TurnError.terminal(
                    timelineID: timelineID,
                    clientTurnID: clientTurnID ?? "",
                    code: "providerOffline",
                    detail: "The Timeline owner left the network before the Turn completed.",
                    retryable: true,
                    statusCode: 503
                )
            }
            throw error
        }
    }

    private static func turnFailure(
        _ failure: RemoteTurnRouteFailure,
        request: TurnRequest
    ) -> TurnError {
        let clientTurnID = request.clientTurnID ?? ""
        switch failure {
        case let .remote(remote):
            let decoded = try? JSONDecoder().decode(
                GnosticProtocolFailure.self,
                from: Data(remote.message.utf8)
            )
            return .terminal(
                timelineID: request.timelineID,
                clientTurnID: clientTurnID,
                code: decoded?.reasonCode ?? "callFailed",
                detail: decoded?.message ?? remote.message,
                retryable: decoded?.retryable ?? false,
                statusCode: decoded?.statusCode ?? remote.code
            )
        case let .notSent(error):
            return .terminal(
                timelineID: request.timelineID,
                clientTurnID: clientTurnID,
                code: "callNotSent",
                detail: "The Turn was not sent to its owner.",
                retryable: error.retryable,
                statusCode: error.retryable ? 503 : 400
            )
        case let .transport(error):
            if case let .runtime(code, _) = error {
                switch code {
                case .timedOut:
                    return .terminal(
                        timelineID: request.timelineID,
                        clientTurnID: clientTurnID,
                        code: "callTimedOut",
                        detail: "The remote Turn call timed out.",
                        retryable: true,
                        statusCode: 504
                    )
                case .cancelled:
                    return .cancelled(timelineID: request.timelineID, clientTurnID: clientTurnID)
                default:
                    break
                }
            }
            return .terminal(
                timelineID: request.timelineID,
                clientTurnID: clientTurnID,
                code: "transportFailure",
                detail: "The remote Turn transport failed.",
                retryable: true,
                statusCode: 503
            )
        case .providerMismatch:
            return .terminal(
                timelineID: request.timelineID,
                clientTurnID: clientTurnID,
                code: "providerMismatch",
                detail: "The remote owner responded with a different provider identity.",
                retryable: false,
                statusCode: 502
            )
        case .invalidResponse:
            return .terminal(
                timelineID: request.timelineID,
                clientTurnID: clientTurnID,
                code: "invalidResponse",
                detail: "The remote owner returned an invalid result.",
                retryable: false,
                statusCode: 502
            )
        }
    }
}

private enum RemoteTurnRouteFailure: Error {
    case remote(RemoteCallFailure)
    case notSent(RequestNotSentError)
    case transport(AxolotyError)
    case providerMismatch
    case invalidResponse
}

@MainActor
private final class RemoteEvictionFlag {
    private(set) var isMarked = false

    func mark() { isMarked = true }
}

/// Relays one remote Turn's update events under the router's provider identity.
@MainActor
private final class RemoteTurnObservation {
    private let communication: CommunicationManager
    private var owner: String?
    private var recover: (@MainActor (Int) async throws -> TurnReplay)?
    private let timelineID: UUID
    private let clientTurnID: String
    private let stream: AsyncStream<ChannelEventSnapshot>
    private var task: Task<Void, Never>?
    private var lastSequence = 0
    private var terminalSeen = false

    static func start(
        communication: CommunicationManager,
        timelineID: UUID,
        clientTurnID: String
    ) async throws -> RemoteTurnObservation {
        let stream = try await communication.observeChannelStream(
            channelId: AscendantTurnProvider.updateChannel
        )
        let observation = RemoteTurnObservation(
            communication: communication,
            timelineID: timelineID,
            clientTurnID: clientTurnID,
            stream: stream
        )
        observation.run()
        return observation
    }

    private init(
        communication: CommunicationManager,
        timelineID: UUID,
        clientTurnID: String,
        stream: AsyncStream<ChannelEventSnapshot>
    ) {
        self.communication = communication
        self.timelineID = timelineID
        self.clientTurnID = clientTurnID
        self.stream = stream
    }

    func bind(owner: String, recover: @escaping @MainActor (Int) async throws -> TurnReplay) {
        self.owner = owner
        self.recover = recover
    }

    func stop() { task?.cancel() }

    func stopAndWait() async {
        task?.cancel()
        await task?.value
    }

    private func run() {
        task = Task { @MainActor [weak self] in
            guard let self else { return }
            for await snapshot in stream {
                guard let owner, snapshot.sourceId?.caseInsensitiveCompare(owner) == .orderedSame,
                      let raw = snapshot.privateData,
                      let event = try? JSONDecoder().decode(
                          AscendantTurnUpdateStore.Event.self,
                          from: Data(raw.utf8)
                      ),
                      event.timelineID == timelineID,
                      event.clientTurnID == clientTurnID,
                      event.update.sequence > lastSequence else { continue }
                if event.update.sequence > lastSequence + 1 {
                    // A later update would hide the gap. The next live update
                    // or the end of the Turn asks for all of them again.
                    guard await relayMissed(before: event.update.sequence) else { continue }
                }
                relay(event.update)
                if terminalSeen { return }
            }
        }
    }

    /// Relays an update that this observation has not relayed yet.
    private func relay(_ update: TurnUpdate) {
        guard update.sequence > lastSequence, !terminalSeen else { return }
        lastSequence = update.sequence
        terminalSeen = update.terminal
        let event = AscendantTurnUpdateStore.Event(timelineID: timelineID, clientTurnID: clientTurnID, update: update)
        if let channelEvent = try? AscendantTurnProvider.updateEvent(event) {
            communication.publishChannel(channelEvent)
        }
    }

    /// Asks the owner for the updates that the live events skipped.
    ///
    /// - Returns: `false` if the owner did not answer.
    private func relayMissed(before sequence: Int) async -> Bool {
        guard let recover else { return false }
        while lastSequence + 1 < sequence, !terminalSeen {
            let cursor = lastSequence
            guard !Task.isCancelled, let replay = try? await recover(cursor) else { return false }
            let missed = replay.updates.filter { $0.sequence > cursor && $0.sequence < sequence }
            // The owner no longer keeps them.
            guard !missed.isEmpty else { return true }
            // `finish` can relay some of these first; `relay` skips those.
            for update in missed.sorted(by: { $0.sequence < $1.sequence }) { relay(update) }
        }
        return true
    }

    func finish(
        recover: @MainActor (Int) async throws -> TurnReplay
    ) async throws {
        await waitForTerminal()
        var cursor = lastSequence
        // Fetch retained pages to relay the updates that the live events missed.
        // Never invent a success event or replay the prompt.
        while !terminalSeen {
            try Task.checkCancellation()
            let replay = try await recover(cursor)
            if terminalSeen { break }
            for update in replay.updates.sorted(by: { $0.sequence < $1.sequence }) { relay(update) }
            if terminalSeen { break }
            guard let next = replay.nextSequence, next > cursor else {
                throw TurnError.replayUnavailable(timelineID: timelineID, clientTurnID: clientTurnID)
            }
            cursor = next
        }
        await stopAndWait()
    }

    func finish(error: Error) async {
        if error is CancellationError {
            task?.cancel()
            return
        }
        await waitForTerminal()
        if !terminalSeen {
            let reason = (error as? TurnError)?.reasonCode
                ?? (error as? NodeRuntimeError)?.reasonCode
                ?? "remoteTurnFailed"
            let status = (error as? TurnError)?.statusCode
                ?? (error as? NodeRuntimeError)?.statusCode
                ?? 500
            let retryable = (error as? TurnError)?.retryable ?? false
            // The owner's terminal update was not seen, so this is a lost
            // observation. Sequence 0 is never a real update: a client can't save
            // it as a replay cursor, and it reports this as an error.
            publishTerminal(
                sequence: TurnUpdate.observationLostSequence,
                kind: TurnUpdateKind.error.rawValue,
                text: "The remote Turn failed.",
                reasonCode: reason,
                statusCode: status,
                retryable: retryable
            )
            terminalSeen = true
        }
        task?.cancel()
    }

    private func waitForTerminal() async {
        guard owner != nil else { return }
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(1)
        while !terminalSeen && !Task.isCancelled && clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    private func publishTerminal(
        sequence: Int,
        kind: String,
        text: String?,
        reasonCode: String?,
        statusCode: Int?,
        retryable: Bool?
    ) {
        let update = TurnUpdate(
            sequence: sequence,
            kind: kind,
            text: text,
            terminal: true,
            reasonCode: reasonCode,
            statusCode: statusCode,
            retryable: retryable
        )
        let event = AscendantTurnUpdateStore.Event(
            timelineID: timelineID,
            clientTurnID: clientTurnID,
            update: update
        )
        if let channelEvent = try? AscendantTurnProvider.updateEvent(event) {
            communication.publishChannel(channelEvent)
        }
    }
}
