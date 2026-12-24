// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import Foundation
import GnosticProtocol

/// Failures raised while materializing or running a validated node plan.
public enum NodeRuntimeError: Error, Sendable, Equatable, LocalizedError {
    case unsupportedAscendantKind(String)
    case unsupportedWorkspaceKind(String)
    case invalidWorkspaceURI(UUID)
    case missingTimeline(UUID)
    case missingWorkspace(UUID)
    case noOperatingAscendant(UUID)
    case unknownAscendant(UUID)
    /// The Node knows the Runtime instance, but its Runtime did not start in time.
    case runtimeInstanceUnavailable(UUID, detail: String)
    case noConfiguredAscendant
    case ambiguousAscendant
    case workspaceCapabilityUnavailable(UUID)
    case turnFailed(String)
    case startInProgress
    case notRunning
    /// The Node advertises as many objects as its transport allows.
    case timelineLimitReached(Int)

    public var errorDescription: String? {
        switch self {
        case let .unsupportedAscendantKind(kind) where kind == "positronic" || kind == "letta":
            "Backend kind '\(kind)' was removed. Configure an ACP v2 Runtime process; historical execution state is not converted."
        case let .unsupportedAscendantKind(kind): "No Runtime instance adapter is registered for '\(kind)'."
        case let .unsupportedWorkspaceKind(kind): "No Workspace adapter is registered for '\(kind)'."
        case let .invalidWorkspaceURI(id): "Workspace \(id.uuidString) has an invalid URI."
        case let .missingTimeline(id): "Timeline \(id.uuidString) is not in the launch plan."
        case let .missingWorkspace(id): "Workspace \(id.uuidString) is not in the launch plan."
        case let .noOperatingAscendant(id): "Timeline \(id.uuidString) has no operating Runtime instance."
        case let .unknownAscendant(id): "Runtime instance \(id.uuidString) is not in the launch plan."
        case let .runtimeInstanceUnavailable(id, detail): "Runtime instance \(id.uuidString) is unavailable: \(detail)"
        case .noConfiguredAscendant: "The node has no configured Runtime instance."
        case .ambiguousAscendant: "The node has multiple Runtime instances; select one explicitly."
        case let .workspaceCapabilityUnavailable(id): "Runtime instance operating Timeline \(id.uuidString) does not support Workspace operations."
        case let .turnFailed(detail): detail
        case .startInProgress: "The node runtime is already starting."
        case .notRunning: "The node runtime is not running."
        case let .timelineLimitReached(limit): "The Node cannot offer another Timeline over Zenoh: its Runtime instances, Workspaces and Timelines already use all \(limit) places, or other participants use the shared ones."
        }
    }

    public var reasonCode: String {
        switch self {
        case .unsupportedAscendantKind: "unsupportedRuntimeInstanceKind"
        case .unsupportedWorkspaceKind: "unsupportedWorkspaceKind"
        case .invalidWorkspaceURI: "invalidWorkspaceURI"
        case .missingTimeline: "missingTimeline"
        case .missingWorkspace: "missingWorkspace"
        case .noOperatingAscendant: "noOperatingRuntimeInstance"
        case .unknownAscendant: "unknownRuntimeInstance"
        case .runtimeInstanceUnavailable: "runtimeInstanceUnavailable"
        case .noConfiguredAscendant: "noConfiguredRuntimeInstance"
        case .ambiguousAscendant: "ambiguousRuntimeInstance"
        case .workspaceCapabilityUnavailable: "workspaceCapabilityUnavailable"
        case .turnFailed: "turnFailed"
        case .startInProgress: "startInProgress"
        case .notRunning: "notRunning"
        case .timelineLimitReached: "timelineLimitReached"
        }
    }

    public var statusCode: Int {
        switch self {
        case .missingTimeline, .missingWorkspace, .unknownAscendant: 404
        case .noOperatingAscendant, .timelineLimitReached: 409
        case .startInProgress, .notRunning, .runtimeInstanceUnavailable: 503
        case .workspaceCapabilityUnavailable: 501
        case .turnFailed: 500
        default: 400
        }
    }

    /// Whether the same request can succeed later. The start of the Runtime goes
    /// on after the refusal, and the refused operation has changed nothing.
    var retryable: Bool {
        if case .runtimeInstanceUnavailable = self { return true }
        return false
    }

    /// A stable message for public protocol failures. Associated values remain
    /// available to local diagnostics but never cross the wire.
    public var publicMessage: String {
        switch self {
        case .unsupportedAscendantKind: "The Runtime instance kind is not supported."
        case .unsupportedWorkspaceKind: "The Workspace kind is not supported."
        case .invalidWorkspaceURI: "The Workspace URI is invalid."
        case .missingTimeline: "The Timeline was not found."
        case .missingWorkspace: "The Workspace was not found."
        case .noOperatingAscendant: "The Timeline has no operating Runtime instance."
        case .unknownAscendant: "The Runtime instance was not found."
        case .runtimeInstanceUnavailable: "The Runtime of this Runtime instance did not start in time."
        case .noConfiguredAscendant: "The node has no configured Runtime instance."
        case .ambiguousAscendant: "The node has multiple Runtime instances."
        case .workspaceCapabilityUnavailable: "Workspace operations are unavailable."
        case .turnFailed: "The Turn failed."
        case .startInProgress: "The node runtime is already starting."
        case .notRunning: "The node runtime is not running."
        case .timelineLimitReached: errorDescription ?? ""
        }
    }
}

/// The observable, stable identity graph materialized by ``NodeRuntime``.
public struct NodeRuntimeSnapshot: Sendable, Equatable {
    public let nodeID: UUID
    public let ascendantIDs: [UUID]
    public let timelineIDs: [UUID]
    public let operatedTimelineIDs: [UUID]
    public let workspaceIDs: [UUID]

    public init(nodeID: UUID, ascendantIDs: [UUID], timelineIDs: [UUID], operatedTimelineIDs: [UUID], workspaceIDs: [UUID]) {
        self.nodeID = nodeID
        self.ascendantIDs = ascendantIDs
        self.timelineIDs = timelineIDs
        self.operatedTimelineIDs = operatedTimelineIDs
        self.workspaceIDs = workspaceIDs
    }
}

/// The runtime's bounded in-memory accounting, for soak resource tracking.
///
/// PositronicKit's `InMemoryMessageStore` exposes no count, so the retained
/// Turn ledger is the in-memory store Gnostic owns and bounds; it is the
/// recorded growth proxy for GNO-PLAT-062 (#454).
public struct NodeRuntimeMetrics: Codable, Sendable, Equatable {
    /// Identified Turns currently running.
    public let inFlightTurns: Int
    /// Timelines the coordinator currently holds a lane for.
    public let retainedTimelineCount: Int
    /// Admitted identified Turns retained until runtime shutdown.
    public let retainedIdentityCount: Int
    /// Terminal outcomes retained for replay.
    public let retainedCompletedCount: Int
    /// Terminal tombstones retained for replay.
    public let retainedTombstoneCount: Int
    /// Bytes of retained terminal payloads.
    public let retainedCompletedBytes: Int
    /// The bound on ``retainedIdentityCount``.
    public let identityCapacity: Int
    /// The bound on ``retainedCompletedCount``.
    public let completedCapacity: Int

    public init(
        inFlightTurns: Int,
        retainedTimelineCount: Int,
        retainedIdentityCount: Int,
        retainedCompletedCount: Int,
        retainedTombstoneCount: Int,
        retainedCompletedBytes: Int,
        identityCapacity: Int,
        completedCapacity: Int
    ) {
        self.inFlightTurns = inFlightTurns
        self.retainedTimelineCount = retainedTimelineCount
        self.retainedIdentityCount = retainedIdentityCount
        self.retainedCompletedCount = retainedCompletedCount
        self.retainedTombstoneCount = retainedTombstoneCount
        self.retainedCompletedBytes = retainedCompletedBytes
        self.identityCapacity = identityCapacity
        self.completedCapacity = completedCapacity
    }
}

/// Gnostic's stable, provider-independent projection of an Ascendant identity.
/// These aliases keep the runtime's existing projection seams independent of
/// any provider-native type while the backend contract remains canonical.
public typealias AscendantRuntimeIdentity = RuntimeInstanceIdentity
public typealias AscendantRuntimeTimeline = RuntimeInstanceTimeline
