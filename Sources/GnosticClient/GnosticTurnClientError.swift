// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticCore
import GnosticProtocol

/// Failures produced by the public turn client.
public enum GnosticTurnClientError: Error, Sendable, Equatable, LocalizedError {
    /// No live provider advertised the addressed Timeline.
    case timelineUnavailable(UUID)

    /// More than one provider advertised the addressed Timeline.
    case timelineAmbiguous(UUID)

    /// The addressed provider does not own the Timeline, or the response came
    /// from a different provider than the addressed one.
    case providerMismatch

    /// The Runtime instance that operates the Timeline is not advertised by
    /// the Timeline's provider.
    case runtimeInstanceUnavailable(UUID)

    /// The serve rejected the operation with a structured protocol failure.
    ///
    /// `reasonCode` is the serve's stable code, `statusCode` its HTTP-like
    /// status, and `retryable` whether the serve marked the failure retryable.
    /// `message` is the serve's explanation for a person, when it sent one.
    case callFailed(reasonCode: String, statusCode: Int, retryable: Bool, message: String? = nil)

    /// A stable, machine-readable reason label.
    public var reasonCode: String {
        switch self {
        case .timelineUnavailable: "timelineUnavailable"
        case .timelineAmbiguous: "timelineAmbiguous"
        case .providerMismatch: "providerMismatch"
        case .runtimeInstanceUnavailable: "runtimeInstanceUnavailable"
        case let .callFailed(reasonCode, _, _, _): reasonCode
        }
    }

    /// A stable, human-readable description of the failure.
    public var errorDescription: String? {
        switch self {
        case let .timelineUnavailable(id):
            "Timeline \(id.uuidString.lowercased()) was not discovered."
        case let .timelineAmbiguous(id):
            "Timeline \(id.uuidString.lowercased()) is advertised by more than one provider."
        case .providerMismatch:
            "The provider does not own the requested Timeline, or the response came from another provider."
        case let .runtimeInstanceUnavailable(id):
            "Runtime instance \(id.uuidString.lowercased()) was not discovered, or is not advertised by the Timeline's provider."
        case let .callFailed(reasonCode, statusCode, _, message):
            "The serve rejected the operation: \(message.map { "\($0) (\(reasonCode), status \(statusCode))" } ?? "\(reasonCode) (status \(statusCode))")."
        }
    }
}
