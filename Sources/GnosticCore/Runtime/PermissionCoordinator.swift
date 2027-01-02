// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticProtocol
import Logging
import Synchronization

public enum TurnPermissionContext {
    public struct Value: Sendable {
        public let timelineID: UUID
        public let clientTurnID: String

        public init(timelineID: UUID, clientTurnID: String) {
            self.timelineID = timelineID
            self.clientTurnID = clientTurnID
        }
    }

    @TaskLocal public static var current: Value?
}

/// What the coordinator did with one answer to a permission request.
enum PermissionAnswerOutcome: Sendable, Equatable {
    /// The decision is committed, and the Turn got it.
    case recorded
    /// No such request is open.
    case notPending
    /// The answer names an option that the request does not offer. It stays open.
    case unknownOption
    /// A yes or no answer matched no one-time option. The request ended without
    /// the decision.
    case optionRequired
    /// The decision could not be committed.
    case journalFailed
    /// The Node stopped before it took the answer.
    case stopped
    /// The Node stopped after it committed the decision. The Turn can have got no
    /// decision.
    case stoppedAfterRecord
}

public actor PermissionCoordinator {
    /// A Runtime can withdraw a permission without cancelling the Turn.
    /// Cancellation must be visible before the actor resumes for cleanup.
    private final class RequestLifetime: Sendable {
        private let withdrawn = Atomic<Bool>(false)

        var isWithdrawn: Bool { withdrawn.load(ordering: .acquiring) }
        func withdraw() { withdrawn.store(true, ordering: .releasing) }
    }

    private struct Pending {
        let lifetime: RequestLifetime
        let request: BackendPermissionRequest
        let clientTurnID: TurnUpdateStore.ValidatedClientTurnID
        /// Whether the request opened the Turn's entry in the update store. The
        /// ledger finishes only the entries of the Turns that it admitted.
        let ownsEntry: Bool
        let continuation: AsyncStream<PermissionDecision>.Continuation
    }

    /// Commits the decision about a request.
    typealias DecisionRecorder = @Sendable (BackendPermissionRequest, PermissionDecision) async throws -> Void

    private let updates: TurnUpdateStore
    private let recordDecision: DecisionRecorder
    private let willRelease: @Sendable () async -> Void
    private let logger: Logger
    private var pending: [String: Pending] = [:]
    private let unansweredBound: Duration
    private var acceptingResponses = true

    /// The default wait for a client answer. It leaves a person time to decide,
    /// and it is much shorter than the time limit of a Turn.
    public static let defaultUnansweredBound: Duration = .seconds(120)

    /// Creates a coordinator.
    ///
    /// - Parameters:
    ///   - updates: The Turn update store that carries permission state.
    ///   - unansweredBound: How long to wait for a client answer before the
    ///     request resolves as unavailable (ADR 0019 §4).
    public init(updates: TurnUpdateStore, unansweredBound: Duration = defaultUnansweredBound) {
        self.init(updates: updates, unansweredBound: unansweredBound, recordDecision: {
            try await updates.recordPermissionDecision(request: $0, decision: $1)
        })
    }

    /// A test passes its own `recordDecision` to fail the write, and either
    /// closure to stop the Node there. `willRelease` is the last suspension before
    /// the Turn gets a committed decision.
    init(
        updates: TurnUpdateStore, unansweredBound: Duration = defaultUnansweredBound,
        recordDecision: @escaping DecisionRecorder, willRelease: @escaping @Sendable () async -> Void = {}
    ) {
        self.updates = updates
        self.recordDecision = recordDecision
        self.willRelease = willRelease
        self.unansweredBound = unansweredBound
        self.logger = ServeLogging.makeLogger(label: "\(ServeLogging.subsystem).permission")
    }

    public var pendingCount: Int { pending.count }

    /// A decision removes the request before any journal or update write.
    func hasAnswerableRequest(timelineID: UUID, clientTurnID: String) -> Bool {
        acceptingResponses && pending.values.contains {
            $0.request.timelineID == timelineID && $0.request.clientTurnID == clientTurnID
                && !$0.lifetime.isWithdrawn
        }
    }

    /// Puts one permission request to the client and awaits its decision.
    ///
    /// - Parameter request: The correlated request to mediate.
    /// - Returns: ``PermissionDecision/approved`` or
    ///   ``PermissionDecision/denied`` when the client answered, and
    ///   ``PermissionDecision/unavailable(reason:)`` when the host
    ///   could not ask or no client answered within the bound. Neither is
    ///   reported as a denial.
    public func requestApproval(for request: BackendPermissionRequest) async -> PermissionDecision {
        guard acceptingResponses else {
            return .unavailable(reason: "permissionMediationStopped")
        }
        guard let clientTurnID = try? await updates.validatedClientTurnID(request.clientTurnID) else {
            logger.warning("permission request rejected: invalid client turn ID")
            return .unavailable(reason: "invalidClientTurnID")
        }
        let ownsEntry: Bool
        do {
            ownsEntry = try await updates.startIfNeeded(timelineID: request.timelineID, clientTurnID: clientTurnID)
        } catch {
            logger.warning("permission request rejected: update retention capacity is full")
            return .unavailable(reason: "retentionCapacityExceeded")
        }
        guard pending[request.correlationID] == nil else {
            if ownsEntry { await updates.finish(timelineID: request.timelineID, clientTurnID: clientTurnID) }
            return .unavailable(reason: "duplicateCorrelationID")
        }
        let lifetime = RequestLifetime()
        let correlationID = request.correlationID
        return await withTaskCancellationHandler {
            let (decisions, continuation) = AsyncStream<PermissionDecision>.makeStream()
            pending[correlationID] = Pending(
                lifetime: lifetime, request: request, clientTurnID: clientTurnID,
                ownsEntry: ownsEntry, continuation: continuation
            )
            await append(request, clientTurnID: clientTurnID, status: .pending)
            let bound = unansweredBound
            let expiry = Task { [weak self] in
                try await Task.sleep(for: bound)
                await self?.expire(correlationID: correlationID, lifetime: lifetime)
            }
            defer { expiry.cancel() }
            var iterator = decisions.makeAsyncIterator()
            if let decision = await iterator.next() { return decision }
            await expire(correlationID: correlationID, lifetime: lifetime, reason: "turnCancelled")
            return .unavailable(reason: "decisionStreamEnded")
        } onCancel: {
            lifetime.withdraw()
        }
    }

    private func expire(
        correlationID: String, lifetime: RequestLifetime, reason: String = "permissionUnanswered"
    ) async {
        guard let value = pending[correlationID], value.lifetime === lifetime else { return }
        pending[correlationID] = nil
        logger.warning("permission request ended without a decision: \(reason)")
        await resolveUnavailable(value, reason: reason, status: .unavailable)
    }

    /// Ends `value` without a decision.
    ///
    /// - Returns: Whether that end is committed. The request ends either way.
    @discardableResult
    private func resolveUnavailable(_ value: Pending, reason: String, status: TurnPermissionStatus) async -> Bool {
        var committed = true
        do {
            try await recordDecision(value.request, .unavailable(reason: reason))
        } catch {
            committed = false
        }
        await append(value.request, clientTurnID: value.clientTurnID, status: status)
        await finishOwnedEntry(of: value)
        await willRelease()
        value.continuation.yield(.unavailable(reason: reason))
        value.continuation.finish()
        return committed
    }

    @discardableResult
    public func respond(
        correlationID: String,
        timelineID: UUID,
        clientTurnID: String,
        approved: Bool,
        unavailableReason: String? = nil
    ) async -> Bool {
        await respond(TurnPermissionResponse(
            correlationID: correlationID, timelineID: timelineID, clientTurnID: clientTurnID,
            approved: approved, unavailableReason: unavailableReason
        ))
    }

    /// Ends the pending request that `response` answers.
    ///
    /// - Returns: `false` when no such request is open, when the response names an
    ///   option that the request does not offer, which leaves it open, or when
    ///   the decision could not be committed.
    @discardableResult
    public func respond(_ response: TurnPermissionResponse) async -> Bool {
        switch await settle(response) {
        case .recorded, .optionRequired: true
        case .notPending, .unknownOption, .journalFailed, .stopped, .stoppedAfterRecord: false
        }
    }

    /// Ends the pending request that `response` answers, and says what happened.
    func settle(_ response: TurnPermissionResponse) async -> PermissionAnswerOutcome {
        let (correlationID, timelineID, clientTurnID) = (response.correlationID, response.timelineID, response.clientTurnID)
        guard let responseClientTurnID = try? await updates.validatedClientTurnID(clientTurnID) else {
            logger.warning("permission response rejected: invalid client turn ID")
            return .notPending
        }
        // Read after the await: the Node can stop meanwhile.
        guard acceptingResponses else { return .stopped }
        guard let value = pending[correlationID], !value.lifetime.isWithdrawn,
              value.request.timelineID == timelineID,
              value.request.clientTurnID == responseClientTurnID.rawValue else { return .notPending }
        let decision: PermissionDecision
        if response.unavailableReason == nil, let selected = response.selectedOptionID {
            // A client names an option by the ID that it was shown.
            guard let option = value.request.options.prefix(TurnPermissionOption.maximumCount)
                .first(where: { TurnUpdateStore.displayOptionID($0.optionID) == selected }) else { return .unknownOption }
            decision = .selected(optionID: option.optionID)
        } else {
            decision = response.approved ? .approved : .denied
        }
        pending[correlationID] = nil
        if let unavailableReason = response.unavailableReason {
            guard await resolveUnavailable(value, reason: unavailableReason, status: .unavailable) else {
                return .journalFailed
            }
            return acceptingResponses ? .recorded : .stoppedAfterRecord
        }
        guard let resolution = value.request.resolution(of: decision) else {
            let committed = await resolveUnavailable(value, reason: "permissionOptionRequired", status: .unavailable)
            return committed ? .optionRequired : .journalFailed
        }
        do {
            try await recordDecision(value.request, decision)
        } catch {
            await append(value.request, clientTurnID: value.clientTurnID, status: .unavailable)
            await finishOwnedEntry(of: value)
            value.continuation.yield(.unavailable(reason: "journalUnavailable"))
            value.continuation.finish()
            return .journalFailed
        }
        guard acceptingResponses else { return endAsStopped(value) }
        await append(
            value.request, clientTurnID: value.clientTurnID, status: resolution.status,
            selectedOptionID: resolution.option?.optionID
        )
        await finishOwnedEntry(of: value)
        await willRelease()
        // The Node can stop during the writes above.
        guard acceptingResponses else { return endAsStopped(value) }
        value.continuation.yield(decision)
        value.continuation.finish()
        return .recorded
    }

    /// Keeps a committed decision from the Turn of a stopped Node.
    private func endAsStopped(_ value: Pending) -> PermissionAnswerOutcome {
        value.continuation.yield(.unavailable(reason: "permissionMediationStopped"))
        value.continuation.finish()
        return .stoppedAfterRecord
    }

    public func denyAll(reason: TurnPermissionStatus) async {
        acceptingResponses = false
        let values = Array(pending.values)
        pending.removeAll()
        for value in values {
            await resolveUnavailable(value, reason: reason.rawValue, status: reason)
        }
    }

    /// The Turn goes on after an answer, and the store can drop a finished entry.
    /// So the entry of an admitted Turn stays active until the Turn ends.
    private func finishOwnedEntry(of value: Pending) async {
        guard value.ownsEntry else { return }
        await updates.finish(timelineID: value.request.timelineID, clientTurnID: value.clientTurnID)
    }

    private func append(
        _ request: BackendPermissionRequest,
        clientTurnID: TurnUpdateStore.ValidatedClientTurnID,
        status: TurnPermissionStatus,
        selectedOptionID: String? = nil
    ) async {
        // The store bounds the options and marks what it left out.
        let options = status == .pending && !request.options.isEmpty
            ? request.options.map { TurnPermissionOption(optionID: $0.optionID, name: $0.name, kind: $0.kind) }
            : nil
        do {
            _ = try await updates.append(
            timelineID: request.timelineID,
            clientTurnID: clientTurnID,
            kind: TurnUpdateKind.permissionState.rawValue,
            permissionState: TurnPermissionState(
                correlationID: request.correlationID,
                toolCallID: request.toolCallID,
                title: request.title,
                status: status.rawValue,
                detail: status == .pending ? request.detail : nil,
                options: options,
                selectedOptionID: selectedOptionID
            )
        )
        } catch {
            logger.warning("permission update rejected: update retention capacity is full")
        }
    }
}

extension PermissionCoordinator: RuntimeBackendPermissionService {}
