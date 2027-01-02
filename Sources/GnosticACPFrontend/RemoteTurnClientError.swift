// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation

/// Failures produced by the remote Turn client.
public enum RemoteTurnClientError: Error, Sendable, LocalizedError {
    case brokerUnreachable(String)
    case noRuntime
    case workspaceUnavailable
    case workspaceAmbiguous
    case timelineNotAttached
    case approvalRequired
    case toolNotAdvertised
    case invalidWorkspaceURI
    case ambiguousRuntime
    case runtimeUnavailable(UUID)
    case providerUnavailable(String)
    case providerOffline(String)
    /// The provider went offline after it was asked to create a Timeline, so the
    /// Timeline may exist.
    case timelineCreationInterrupted(String)
    case nodeUnavailable(UUID)
    case timelineUnavailable(UUID)
    case timelineAmbiguous(UUID)
    case providerMismatch
    case promptTooLarge
    /// The Timeline has an active Turn, so Gnostic rejected this one before it
    /// reached the Runtime. The prompt was not queued and not inserted.
    case timelineBusy
    /// The Runtime did not confirm whether it inserted the prompt, and Gnostic
    /// does not send it again.
    case insertionUnknown
    /// The Timeline's journal is quarantined read-only, so the Node admits no new
    /// Turn on it. Retrying cannot succeed until an operator repairs the journal.
    case timelineQuarantined
    /// The Session lost an option that the user chose, so the Node sent no prompt.
    case sessionOptionsChanged
    /// The Node could not read the Session options that the prompt depends on,
    /// so it sent no prompt.
    case sessionOptionsUnknown

    public var errorDescription: String? {
        switch self {
        case let .brokerUnreachable(detail): "Could not reach the broker or Zenoh router: \(detail)"
        case .noRuntime: "No Runtime instance was discovered. Start `gnostic serve` first."
        case .workspaceUnavailable: "The workspace is not currently available."
        case .workspaceAmbiguous: "The workspace is advertised by more than one provider."
        case .timelineNotAttached: "The workspace is not attached to the requested timeline."
        case .approvalRequired: "This tool requires explicit approval."
        case .toolNotAdvertised: "The requested tool is not advertised by the workspace."
        case .invalidWorkspaceURI: "The workspace advertised an invalid URI."
        case .ambiguousRuntime: "More than one Runtime instance was discovered; select one explicitly."
        case let .runtimeUnavailable(id): "Runtime instance \(id.uuidString.lowercased()) was not discovered."
        case let .providerUnavailable(id): "Provider \(id.lowercased()) was not discovered."
        case let .providerOffline(id): "Provider \(id.lowercased()) went offline."
        case let .timelineCreationInterrupted(id):
            "Provider \(id.lowercased()) went offline during Timeline creation. The Timeline may already exist. Check before retrying."
        case let .nodeUnavailable(id): "Node \(id.uuidString.lowercased()) was not discovered."
        case let .timelineUnavailable(id): "Timeline \(id.uuidString.lowercased()) was not discovered."
        case let .timelineAmbiguous(id): "Timeline \(id.uuidString.lowercased()) is advertised by more than one Node."
        case .providerMismatch: "The addressed provider does not own the requested target."
        case .promptTooLarge:
            "The prompt exceeds the maximum size the Turn wire accepts. Shorten it and retry."
        case .timelineBusy: "Timeline is busy"
        case .insertionUnknown:
            "The Runtime did not confirm whether it inserted the prompt, and Gnostic does not send it again."
        case .timelineQuarantined:
            "The Timeline journal is quarantined and read-only. Gnostic admits no new Turn on this Timeline."
        case .sessionOptionsChanged:
            "The Runtime no longer has an option that you chose, so the prompt was not sent. Check the options and send it again."
        case .sessionOptionsUnknown:
            "The Session options are unknown, so the prompt was not sent. Send it again, or close and resume the Session to go on with the values that the Runtime has."
        }
    }

    /// Stable machine-readable code for JSON-RPC clients.
    public var gnosticCode: String {
        switch self {
        case .brokerUnreachable: "brokerUnreachable"
        case .noRuntime: "noRuntime"
        case .workspaceUnavailable: "workspaceUnavailable"
        case .workspaceAmbiguous: "workspaceAmbiguous"
        case .timelineNotAttached: "timelineNotAttached"
        case .approvalRequired: "approvalRequired"
        case .toolNotAdvertised: "toolNotAdvertised"
        case .invalidWorkspaceURI: "invalidWorkspaceURI"
        case .ambiguousRuntime: "ambiguousRuntime"
        case .runtimeUnavailable: "runtimeUnavailable"
        case .providerUnavailable: "providerUnavailable"
        case .providerOffline, .timelineCreationInterrupted: "providerOffline"
        case .nodeUnavailable: "nodeUnavailable"
        case .timelineUnavailable: "timelineUnavailable"
        case .timelineAmbiguous: "timelineAmbiguous"
        case .providerMismatch: "providerMismatch"
        case .promptTooLarge: "promptTooLarge"
        case .timelineBusy: "timelineBusy"
        case .insertionUnknown: "insertionUnknown"
        case .timelineQuarantined: "timelineQuarantined"
        case .sessionOptionsChanged: "sessionOptionsChanged"
        case .sessionOptionsUnknown: "sessionOptionsUnknown"
        }
    }
}
