// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation

/// Terminal failures retained by the serve-lifetime turn coordinator.
public enum TurnError: Error, Sendable, Equatable, LocalizedError {
    case capacityExceeded(timelineID: UUID, clientTurnID: String)
    case conflict(timelineID: UUID, clientTurnID: String)
    case failed(timelineID: UUID, clientTurnID: String, detail: String)
    case terminal(timelineID: UUID, clientTurnID: String, code: String, detail: String, retryable: Bool, statusCode: Int = 500)
    case cancelled(timelineID: UUID, clientTurnID: String)
    case lifecycleUnusable(timelineID: UUID, clientTurnID: String, detail: String)
    case backendUnavailable(timelineID: UUID, clientTurnID: String, detail: String)
    case replayUnavailable(timelineID: UUID, clientTurnID: String)
    /// A distinct Turn arrived while another Turn was active on the Timeline.
    /// Gnostic rejects it before it is admitted and does not queue it.
    case timelineBusy(timelineID: UUID, clientTurnID: String)
    /// The Runtime's response to `session/prompt` was lost, so whether the
    /// prompt was inserted is unknown. Gnostic never retries or guesses.
    case insertionUnknown(timelineID: UUID, clientTurnID: String)

    public var errorDescription: String? {
        switch self {
        case let .capacityExceeded(_, clientTurnID):
            "the serve has reached its identified turn capacity; turn \(clientTurnID) was not admitted"
        case let .conflict(timelineID, clientTurnID):
            "clientTurnID \(clientTurnID) was already used with different content on Timeline \(timelineID.uuidString.lowercased())"
        case let .failed(_, _, detail):
            detail
        case let .terminal(_, _, _, detail, _, _):
            detail
        case let .cancelled(_, clientTurnID):
            "turn \(clientTurnID) was cancelled"
        case let .lifecycleUnusable(_, _, detail):
            detail
        case let .backendUnavailable(_, _, detail):
            detail
        case let .replayUnavailable(_, clientTurnID):
            "the replay result for turn \(clientTurnID) is no longer retained; the turn will not be rerun"
        case .timelineBusy:
            "Timeline is busy"
        case let .insertionUnknown(_, clientTurnID):
            "the Runtime did not confirm whether it inserted the prompt of turn \(clientTurnID); the prompt will not be sent again"
        }
    }

    public var statusCode: Int {
        switch self {
        case .capacityExceeded: 429
        case .conflict: 409
        case .failed: 500
        case let .terminal(_, _, _, _, _, statusCode): Self.boundedStatusCode(statusCode)
        case .cancelled: 499
        case .lifecycleUnusable, .backendUnavailable: 503
        case .replayUnavailable: 410
        case .timelineBusy: 409
        case .insertionUnknown: 502
        }
    }

    public var reasonCode: String {
        switch self {
        case .capacityExceeded: "turnCapacityExceeded"
        case .conflict: "turnConflict"
        case .failed: "turnFailed"
        case let .terminal(_, _, code, _, _, _): code
        case .cancelled: "turnCancelled"
        case .lifecycleUnusable: "backendLifecycleUnusable"
        case .backendUnavailable: "backendUnavailable"
        case .replayUnavailable: "replayUnavailable"
        case .timelineBusy: "timelineBusy"
        case .insertionUnknown: "insertionUnknown"
        }
    }

    /// Whether an identical retry could succeed. A busy Timeline or a
    /// full Node can accept the Turn once an active Turn ends. A Turn whose insertion is unknown is
    /// never sent again.
    public var retryable: Bool {
        switch self {
        case let .terminal(_, _, _, _, retryable, _): retryable
        case .timelineBusy, .capacityExceeded: true
        default: false
        }
    }

    /// What a client shows for a prompt that was refused with
    /// `sessionOptionsUnknown`. A 0.6.0 `gnostic acp` does not know the code and
    /// shows this text, so it says how to go on.
    package static let sessionOptionsUnknownMessage = "The Session options are unknown, so the prompt was not sent. "
        + "Send a new prompt to read them again. If that fails too, restart gnostic acp, or close and resume the Session."

    /// A stable message for public protocol failures. Detail associated values
    /// remain available to local diagnostics but never cross the wire.
    public var publicMessage: String {
        switch self {
        case let .capacityExceeded(_, clientTurnID):
            "the serve has reached its identified turn capacity; turn \(clientTurnID) was not admitted"
        case let .conflict(_, clientTurnID):
            "clientTurnID \(clientTurnID) was already used with different content"
        case .terminal(_, _, "sessionOptionsUnknown", _, _, _):
            Self.sessionOptionsUnknownMessage
        case .failed, .terminal:
            "The Turn failed."
        case .cancelled:
            "The Turn was cancelled."
        case .lifecycleUnusable:
            "The Runtime lifecycle is unavailable."
        case .backendUnavailable:
            "The Runtime is unavailable."
        case .replayUnavailable:
            "The replay result for the Turn is no longer retained."
        case .timelineBusy:
            "Timeline is busy"
        case .insertionUnknown:
            "The Runtime did not confirm whether it inserted the prompt, and Gnostic does not send it again."
        }
    }
    private static func boundedStatusCode(_ value: Int) -> Int {
        guard (100...599).contains(value) else { return 500 }
        return value
    }

}
