// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation

/// The one error type of ``GnosticConsumerSession`` and its clients.
///
/// Handle the cases that the app can act on, and use ``reasonCode`` or
/// ``errorDescription`` for the rest. A later version can add a case, so keep a
/// `default` branch.
public enum GnosticClientError: Error, Sendable, Equatable, LocalizedError {
    /// The session could not reach the broker. The text gives the cause.
    case brokerUnreachable(String)

    /// The session could not establish its transport or subscription.
    case connectionFailed(String)

    /// A password was supplied without a username, which MQTT forbids on the wire.
    case invalidCredentials

    /// An operation required a running session.
    case notStarted

    /// The session was already stopped; a session is single-use.
    case alreadyStopped

    /// No live provider advertises the named Node ID, no live provider offers a
    /// Runtime instance, or the named Node or provider does not. A Node without
    /// a Runtime instance serves no Timeline list and no diagnostics. A Node
    /// that sends no Node ID cannot be found by one: name its `providerID`.
    case nodeUnavailable

    /// More than one live provider offers a Runtime instance and none was named,
    /// or no single provider of the named Node answered.
    case nodeAmbiguous

    /// No live provider advertised the Runtime instance, or the Runtime instance
    /// that operates the addressed Timeline is not advertised by the Timeline's
    /// provider.
    case runtimeInstanceUnavailable(UUID)

    /// More than one provider advertised the Runtime instance, and none was named.
    case runtimeInstanceAmbiguous(UUID)

    /// No live provider has the Timeline, or the Timeline names no operating
    /// Runtime instance.
    case timelineUnavailable(UUID)

    /// More than one provider has the Timeline and no provider was named, or no
    /// single one of them answered.
    case timelineAmbiguous(UUID)

    /// No live provider advertises the Workspace as available.
    case workspaceUnavailable(UUID)

    /// More than one provider advertises the Workspace.
    case workspaceAmbiguous(UUID)

    /// The Workspace is advertised but cannot be safely used.
    case workspaceUnsupported(UUID)

    /// The named provider does not own the target.
    case providerMismatch

    /// The call failed after the target was resolved.
    ///
    /// `reasonCode` is a stable code, from the Node when it rejected the call.
    /// `statusCode` is an HTTP-like status, and `retryable` says whether the same
    /// call can succeed later. `message` is the Node's explanation for a person,
    /// when it sent one.
    case callFailed(reasonCode: String, statusCode: Int, retryable: Bool, message: String? = nil)

    /// A stable, machine-readable reason label.
    public var reasonCode: String {
        switch self {
        case .brokerUnreachable: "brokerUnreachable"
        case .connectionFailed: "connectionFailed"
        case .invalidCredentials: "invalidCredentials"
        case .notStarted: "notStarted"
        case .alreadyStopped: "alreadyStopped"
        case .nodeUnavailable: "nodeUnavailable"
        case .nodeAmbiguous: "nodeAmbiguous"
        case .runtimeInstanceUnavailable: "runtimeInstanceUnavailable"
        case .runtimeInstanceAmbiguous: "runtimeInstanceAmbiguous"
        case .timelineUnavailable: "timelineUnavailable"
        case .timelineAmbiguous: "timelineAmbiguous"
        case .workspaceUnavailable: "workspaceUnavailable"
        case .workspaceAmbiguous: "workspaceAmbiguous"
        case .workspaceUnsupported: "workspaceUnsupported"
        case .providerMismatch: "providerMismatch"
        case let .callFailed(reasonCode, _, _, _): reasonCode
        }
    }

    /// A human-readable description of the failure.
    public var errorDescription: String? {
        switch self {
        case let .brokerUnreachable(detail):
            "Could not reach the broker or Zenoh router: \(detail)"
        case let .connectionFailed(detail):
            "Connection failed: \(detail)"
        case .invalidCredentials:
            "A broker password requires a username."
        case .notStarted:
            "The consumer session is not started."
        case .alreadyStopped:
            "The consumer session was already stopped."
        case .nodeUnavailable:
            "No discovered Node has that Node ID, or advertises a Runtime instance."
        case .nodeAmbiguous:
            "More than one discovered provider matches, and no single one could be chosen. Name a Node or a provider."
        case let .runtimeInstanceUnavailable(id):
            "Runtime instance \(id.uuidString.lowercased()) was not discovered, or is not advertised by the Timeline's provider."
        case let .runtimeInstanceAmbiguous(id):
            "Runtime instance \(id.uuidString.lowercased()) is advertised by more than one provider."
        case let .timelineUnavailable(id):
            "Timeline \(id.uuidString.lowercased()) was not discovered, or names no operating Runtime instance."
        case let .timelineAmbiguous(id):
            "Timeline \(id.uuidString.lowercased()) is advertised by more than one provider."
        case let .workspaceUnavailable(id):
            "Workspace \(id.uuidString.lowercased()) is not available."
        case let .workspaceAmbiguous(id):
            "Workspace \(id.uuidString.lowercased()) is advertised by more than one provider."
        case let .workspaceUnsupported(id):
            "Workspace \(id.uuidString.lowercased()) cannot be safely used."
        case .providerMismatch:
            "The provider does not own the requested target."
        case let .callFailed(reasonCode, statusCode, _, message):
            "The serve rejected the operation: \(message.map { "\($0) (\(reasonCode), status \(statusCode))" } ?? "\(reasonCode) (status \(statusCode))")."
        }
    }
}
