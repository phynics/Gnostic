// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticProtocol

// The failure mapping stays in GnosticCore because it names kernel-domain
// errors (`NodeRuntimeError`, `RuntimeBackendError`,
// `DiscoveredWorkspaceAttachmentError`). The wire envelope and its structured
// protocol failures live in `GnosticProtocol`.
extension GnosticProtocol {
    /// Maps an error to a bounded public failure without exposing arbitrary
    /// implementation details from an injected executor or transport.
    ///
    /// Structured domain failures retain their established status and reason
    /// code. Unknown failures use the supplied safe fallback message.
    public static func publicFailure(
        for error: Error,
        fallbackCode: Int,
        fallbackReasonCode: String,
        fallbackMessage: String
    ) -> GnosticPublicFailure {
        if let error = error as? GnosticProtocolError {
            return GnosticPublicFailure(code: error.statusCode, message: error.failureMessage)
        }
        if let error = error as? NodeRuntimeError {
            return GnosticPublicFailure(
                code: error.statusCode,
                message: failureMessage(
                    reasonCode: error.reasonCode, message: error.publicMessage, statusCode: error.statusCode,
                    retryable: error.retryable
                ),
                retryable: error.retryable
            )
        }
        if let error = error as? TurnError {
            return GnosticPublicFailure(
                code: error.statusCode,
                message: failureMessage(reasonCode: error.reasonCode, message: error.publicMessage, statusCode: error.statusCode, retryable: error.retryable),
                retryable: error.retryable
            )
        }
        if let error = error as? RuntimeBackendError {
            return GnosticPublicFailure(
                code: error.statusCode,
                message: failureMessage(reasonCode: error.reasonCode, message: backendPublicMessage(for: error), statusCode: error.statusCode),
                retryable: false
            )
        }
        // A quarantined journal admits no Turn (ADR 0021). The reason string
        // can name a path or frame, so the wire carries only the fixed text.
        if case .quarantined? = error as? TimelineJournalError {
            return GnosticPublicFailure(
                code: 423,
                message: failureMessage(
                    reasonCode: "timelineQuarantined",
                    message: TimelineJournalError.quarantinedPublicMessage,
                    statusCode: 423
                ),
                retryable: false
            )
        }
        if let error = error as? TimelineHistoryError {
            return GnosticPublicFailure(
                code: error.statusCode,
                message: failureMessage(
                    reasonCode: error.reasonCode, message: error.localizedDescription, statusCode: error.statusCode
                ),
                retryable: false
            )
        }
        if let error = error as? ProjectSelectionError {
            return GnosticPublicFailure(
                code: error.statusCode,
                message: failureMessage(
                    reasonCode: error.reasonCode, message: error.localizedDescription, statusCode: error.statusCode
                ),
                retryable: false
            )
        }
        if case .busy? = error as? WorkspaceServiceError {
            return GnosticPublicFailure(
                code: 503,
                message: failureMessage(
                    reasonCode: "workspaceBusy", message: WorkspaceServiceError.busy.localizedDescription,
                    statusCode: 503, retryable: true
                ),
                retryable: true
            )
        }
        if case .bindingChanged? = error as? WorkspaceServiceError {
            return GnosticPublicFailure(
                code: 409,
                message: failureMessage(
                    reasonCode: WorkspaceInvocation.bindingChangedReasonCode,
                    message: WorkspaceServiceError.bindingChanged.localizedDescription,
                    statusCode: 409
                )
            )
        }
        if case .outcomeUnknown? = error as? WorkspaceServiceError {
            return GnosticPublicFailure(
                code: 504,
                message: failureMessage(
                    reasonCode: WorkspaceInvocation.outcomeUnknownReasonCode,
                    message: WorkspaceServiceError.outcomeUnknown.localizedDescription,
                    statusCode: 504
                )
            )
        }
        if let error = error as? DiscoveredWorkspaceAttachmentError {
            switch error {
            case .approvalRequired:
                return GnosticPublicFailure(code: 403, message: failureMessage(reasonCode: "approvalRequired", message: "Workspace attachment requires approval.", statusCode: 403))
            case let .unavailable(status):
                return GnosticPublicFailure(code: 409, message: failureMessage(reasonCode: "workspaceUnavailable", message: "Workspace is not uniquely available (\(status)).", statusCode: 409))
            case .invalidURI:
                return GnosticPublicFailure(code: 422, message: failureMessage(reasonCode: "invalidWorkspaceURI", message: "Workspace advertised an invalid URI.", statusCode: 422))
            case let .timelineNotOwned(id):
                return GnosticPublicFailure(code: 404, message: failureMessage(reasonCode: "timelineNotOwned", message: "Timeline \(id.uuidString.lowercased()) is not owned by this Node.", statusCode: 404))
            }
        }
        return GnosticPublicFailure(code: fallbackCode, message: failureMessage(reasonCode: fallbackReasonCode, message: fallbackMessage, statusCode: fallbackCode))
    }

    private static func backendPublicMessage(for error: RuntimeBackendError) -> String {
        switch error {
        case .invalidConfiguration:
            "The Runtime instance backend configuration is invalid."
        case .timelineNotFound:
            "The Timeline was not found."
        case .terminal:
            "The Runtime instance backend reported a terminal failure."
        case .cancelled:
            "The Turn was cancelled."
        case .lifecycleUnusable:
            "The Runtime instance backend lifecycle is unavailable."
        case .insertionUnknown:
            "The Runtime did not confirm whether it inserted the prompt."
        case .capabilityUnavailable:
            "The Runtime instance backend does not provide the requested optional capability."
        }
    }
}
