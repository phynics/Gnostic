// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation

/// Whether a Timeline is discoverable on the live Gnostic network.
///
/// ADR 0008 lets ACP end a durable session record only on positive evidence
/// that the Timeline is gone. ``absent`` carries that evidence: the Node that
/// owns the Timeline answered that it does not have it. ``indeterminate`` means
/// that this Node did not answer. It can just be offline, which is never grounds
/// for ending a record.
public enum TimelinePresence: Sendable, Equatable {
    case present(providerID: String)
    case ambiguous
    case absent
    case indeterminate
}

/// One discovery refresh, reusable for every Timeline identifier in a registry.
public struct TimelinePresenceSnapshot: Sendable, Equatable {
    private let providersByTimeline: [UUID: Set<String>]
    private let providersByNode: [UUID: Set<String>]

    /// - Parameters:
    ///   - providersByTimeline: The providers that advertise each Timeline.
    ///   - providersByNode: The providers that advertise a Runtime instance of
    ///     each Node.
    public init(providersByTimeline: [UUID: Set<String>], providersByNode: [UUID: Set<String>]) {
        self.providersByTimeline = providersByTimeline
        self.providersByNode = providersByNode
    }

    /// Classifies one Timeline from its advertisements.
    ///
    /// - Returns: `nil` when no Node advertises the Timeline. A Node with many
    ///   Timelines advertises only its newest ones, so ask ``providers(of:)``.
    func advertisedPresence(of timelineID: UUID) -> TimelinePresence? {
        guard let providers = providersByTimeline[timelineID], let providerID = providers.first else { return nil }
        return providers.count == 1 ? .present(providerID: providerID) : .ambiguous
    }

    /// The visible providers of a Node. A Node that started again can have an
    /// old one for a short time.
    func providers(of nodeID: UUID?) -> Set<String> {
        nodeID.flatMap { providersByNode[$0] } ?? []
    }
}
