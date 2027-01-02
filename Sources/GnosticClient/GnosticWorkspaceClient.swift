// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import Foundation
import GnosticCore
import GnosticProtocol

/// A public client that attaches discovered Workspaces to Timelines, detaches
/// them, and reports effective status. Only a Runtime can call the tools of a
/// Workspace, through the gateway of its Node.
///
/// The client shares the Axoloty transport owned by the
/// ``GnosticConsumerSession`` that created it. It opens no second connection,
/// hosts no Node, and advertises nothing. Every call resolves its target from
/// the session catalog; discovery is refreshed only when the target is absent.
///
/// ## Consent
///
/// To attach a Workspace is to consent to its use: the Runtime of the Timeline can
/// then read all of it (ADR 0023). Ask the user before you call
/// ``attach(workspaceID:to:nodeID:)``. It requires the Workspace to be uniquely
/// advertised as available. The attach and detach calls run on the provider that
/// advertised the addressed Timeline, which is the Node that owns attachment intent.
/// The `nodeID` of a call names that Node of the Timeline, not the Node of the
/// Workspace.
///
/// ## Lifetime
///
/// The client is valid only while its session is running. After
/// ``GnosticConsumerSession/stop()`` the shared transport is gone and later
/// calls fail by transport timeout; create a new client from a new session
/// instead.
@MainActor
public final class GnosticWorkspaceClient {
    private let catalog: NetworkCatalog
    private let lookup: GnosticCatalogLookup
    private let resolver: CatalogTargetResolver
    private let channel: GnosticCallChannel
    /// The bound of an attach or a detach, for which the Node may first start a
    /// stopped Runtime again.
    private let runtimeStartTimeout: Duration

    init(
        manager: CommunicationManager,
        catalog: NetworkCatalog,
        subscription: GnosticSubscription,
        timeout: Duration,
        runtimeStartTimeout: Duration
    ) {
        self.catalog = catalog
        lookup = GnosticCatalogLookup(manager: manager, catalog: catalog, subscription: subscription, timeout: timeout)
        resolver = CatalogTargetResolver(lookup: lookup)
        channel = GnosticCallChannel(manager: manager)
        self.runtimeStartTimeout = max(timeout, runtimeStartTimeout)
    }

    /// Returns whether a discovered Workspace can be attached without ambiguity.
    ///
    /// - Parameter workspaceID: The Workspace identifier.
    /// - Returns: The provider-independent attachment status.
    public func attachmentStatus(workspaceID: UUID) async -> WorkspaceAttachmentStatus {
        await catalog.workspaceAttachmentStatus(id: workspaceID)
    }

    /// Returns the Gnostic-owned effective usability of a discovered Workspace.
    ///
    /// - Parameter workspaceID: The Workspace identifier.
    /// - Returns: `available`, `unavailable`, or `unsupported`.
    public func effectiveStatus(workspaceID: UUID) async -> GnosticWorkspaceEffectiveStatus {
        Self.effectiveStatus(await attachmentStatus(workspaceID: workspaceID))
    }

    /// Attaches a discovered Workspace to a Timeline. This is the user's consent.
    ///
    /// - Parameters:
    ///   - workspaceID: The discovered Workspace identifier.
    ///   - timelineID: The Timeline that will own the attachment.
    ///   - nodeID: The Node that owns the Timeline, or `nil` to resolve the
    ///     Timeline from the session catalog.
    /// - Throws: ``GnosticClientError`` when the Workspace
    ///   or Timeline cannot be resolved, or the Node rejected the attach.
    @_disfavoredOverload
    public func attach(
        workspaceID: UUID,
        to timelineID: UUID,
        nodeID: UUID? = nil
    ) async throws {
        try await attach(workspaceID: workspaceID, to: timelineID, at: NodeAddress(nodeID: nodeID))
    }

    /// Attaches a Workspace to a Timeline of one provider.
    ///
    /// Prefer the form with `nodeID`. A provider ID changes with each start of the Node.
    /// It fails with `providerMismatch` when that provider does not own the target.
    public func attach(
        workspaceID: UUID,
        to timelineID: UUID,
        providerID: String?
    ) async throws {
        try await attach(workspaceID: workspaceID, to: timelineID, at: NodeAddress(providerID: providerID))
    }

    private func attach(workspaceID: UUID, to timelineID: UUID, at address: NodeAddress) async throws {
        try await requireAvailable(workspaceID)
        let target = try await resolvedTimelineProvider(
            address,
            for: timelineID
        )
        let result = try await channel.call(
            WorkspaceOpsProvider.attachOperation,
            request: WorkspaceOpsRequest(workspaceID: workspaceID, timelineID: timelineID),
            context: "workspace.attach request",
            providerID: target,
            timeout: runtimeStartTimeout,
            returning: WorkspaceMutationResult.self
        )
        guard result.accepted else {
            throw GnosticClientError.callFailed(
                reasonCode: "workspaceAttachRejected",
                statusCode: 409,
                retryable: false
            )
        }
    }

    /// Detaches an attached Workspace from a Timeline.
    ///
    /// - Parameters:
    ///   - workspaceID: The attached Workspace identifier.
    ///   - timelineID: The Timeline that owns the attachment.
    ///   - nodeID: The Node that owns the Timeline, or `nil` to resolve the
    ///     Timeline from the session catalog.
    /// - Throws: ``GnosticClientError`` when the Timeline cannot be
    ///   resolved or the Node rejected the detach.
    @_disfavoredOverload
    public func detach(
        workspaceID: UUID,
        from timelineID: UUID,
        nodeID: UUID? = nil
    ) async throws {
        try await detach(workspaceID: workspaceID, from: timelineID, at: NodeAddress(nodeID: nodeID))
    }

    /// Detaches a Workspace from a Timeline of one provider.
    ///
    /// Prefer the form with `nodeID`. A provider ID changes with each start of the Node.
    /// It fails with `providerMismatch` when that provider does not own the target.
    public func detach(
        workspaceID: UUID,
        from timelineID: UUID,
        providerID: String?
    ) async throws {
        try await detach(workspaceID: workspaceID, from: timelineID, at: NodeAddress(providerID: providerID))
    }

    private func detach(workspaceID: UUID, from timelineID: UUID, at address: NodeAddress) async throws {
        let target = try await resolvedTimelineProvider(
            address,
            for: timelineID
        )
        let result = try await channel.call(
            WorkspaceOpsProvider.detachOperation,
            request: WorkspaceOpsRequest(workspaceID: workspaceID, timelineID: timelineID),
            context: "workspace.detach request",
            providerID: target,
            timeout: runtimeStartTimeout,
            returning: WorkspaceMutationResult.self
        )
        guard result.accepted else {
            throw GnosticClientError.callFailed(
                reasonCode: "workspaceDetachRejected",
                statusCode: 409,
                retryable: false
            )
        }
    }

    /// Fails unless exactly one provider advertises the Workspace as available.
    private func requireAvailable(_ workspaceID: UUID) async throws {
        var status = await catalog.workspaceAttachmentStatus(id: workspaceID)
        if case .unavailable = status {
            await lookup.refresh()
            status = await catalog.workspaceAttachmentStatus(id: workspaceID)
        }
        switch status {
        case .available:
            return
        case .unavailable:
            throw GnosticClientError.workspaceUnavailable(workspaceID)
        case .ambiguous:
            throw GnosticClientError.workspaceAmbiguous(workspaceID)
        case .malformed, .unsupported:
            throw GnosticClientError.workspaceUnsupported(workspaceID)
        }
    }

    /// Resolves the Timeline's provider.
    private func resolvedTimelineProvider(
        _ address: NodeAddress,
        for timelineID: UUID
    ) async throws -> String {
        switch await resolver.resolve(
            .timeline,
            id: timelineID,
            at: address
        ) {
        case let .success(target): return target.providerID
        case let .failure(failure): throw Self.error(for: failure, timeline: timelineID)
        }
    }

    /// The one mapping from catalog target failures to Workspace client errors
    /// addressed by Timeline.
    static func error(for failure: CatalogTargetFailure, timeline timelineID: UUID) -> GnosticClientError {
        switch failure {
        // Workspace operations do not require the operating Runtime instance, so
        // the resolver never reports it; the case maps to the Timeline anyway.
        case .unavailable, .runtimeInstanceUnavailable: .timelineUnavailable(timelineID)
        case .ambiguous: .timelineAmbiguous(timelineID)
        case .providerMismatch: .providerMismatch
        case .nodeUnavailable: .nodeUnavailable
        case .nodeAmbiguous: .nodeAmbiguous
        }
    }

    private static func effectiveStatus(
        _ status: WorkspaceAttachmentStatus
    ) -> GnosticWorkspaceEffectiveStatus {
        switch status {
        case .available: .available
        case .unavailable: .unavailable
        case .malformed, .ambiguous, .unsupported: .unsupported
        }
    }
}
