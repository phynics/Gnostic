// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation

/// Whether a Timeline is discoverable on the live Gnostic network.
///
/// ADR 0008 lets ACP end a durable session record only on positive evidence
/// that the Timeline is gone. ``absent`` carries that evidence; ``indeterminate``
/// means discovery did not find the Node that owns the Timeline. That Node can
/// just be offline, which is never grounds for ending a record.
public enum TimelinePresence: Sendable, Equatable {
    case present(providerID: String)
    case ambiguous
    case absent
    case indeterminate
}

/// One discovery refresh, reusable for every Timeline identifier in a registry.
public struct TimelinePresenceSnapshot: Sendable, Equatable {
    private let providersByTimeline: [UUID: Set<String>]
    private let nodeIDs: Set<UUID>

    /// - Parameters:
    ///   - providersByTimeline: The providers that advertise each Timeline.
    ///   - nodeIDs: The Nodes that advertise a Runtime instance.
    public init(providersByTimeline: [UUID: Set<String>], nodeIDs: Set<UUID>) {
        self.providersByTimeline = providersByTimeline
        self.nodeIDs = nodeIDs
    }

    /// Classifies one Timeline against this snapshot.
    ///
    /// - Parameter nodeID: The Node that owns the Timeline. Without it, a missing
    ///   Timeline is ``TimelinePresence/indeterminate``.
    public func presence(of timelineID: UUID, ownedBy nodeID: UUID?) -> TimelinePresence {
        guard let providers = providersByTimeline[timelineID], !providers.isEmpty else {
            guard let nodeID, nodeIDs.contains(nodeID) else { return .indeterminate }
            return .absent
        }
        guard providers.count == 1, let providerID = providers.first else { return .ambiguous }
        return .present(providerID: providerID)
    }
}
