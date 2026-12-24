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
/// ## Approved attach
///
/// Attachment is a user-approved operation. ``attach(workspaceID:to:approved:providerID:)``
/// refuses an unapproved request with
/// ``GnosticWorkspaceClientError/approvalRequired`` before touching the
/// transport, and it requires the Workspace to be uniquely advertised as
/// available. The attach and detach calls run on the provider that advertised
/// the addressed Timeline, which is the Node that owns attachment intent.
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
    private let channel: GnosticCallChannel<GnosticWorkspaceClientError>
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

    /// Attaches a discovered Workspace to a Timeline through the approved path.
    ///
    /// - Parameters:
    ///   - workspaceID: The discovered Workspace identifier.
    ///   - timelineID: The Timeline that will own the attachment.
    ///   - approved: The caller's explicit user approval. `false` is refused
    ///     locally without a wire call.
    ///   - providerID: The expected provider that owns the Timeline, or `nil` to
    ///     resolve it from the session catalog.
    /// - Throws: ``GnosticWorkspaceClientError`` when approval is missing, the
    ///   Workspace or Timeline cannot be resolved, the addressed provider does
    ///   not own the Timeline, or the Node rejected the attach.
    public func attach(
        workspaceID: UUID,
        to timelineID: UUID,
        approved: Bool,
        providerID: String? = nil
    ) async throws {
        guard approved else { throw GnosticWorkspaceClientError.approvalRequired }
        try await requireAvailable(workspaceID)
        let target = try await resolvedTimelineProvider(
            providerID,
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
            throw GnosticWorkspaceClientError.callFailed(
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
    ///   - providerID: The expected provider that owns the Timeline, or `nil` to
    ///     resolve it from the session catalog.
    /// - Throws: ``GnosticWorkspaceClientError`` when the Timeline cannot be
    ///   resolved, the addressed provider does not own it, or the Node
    ///   rejected the detach.
    public func detach(
        workspaceID: UUID,
        from timelineID: UUID,
        providerID: String? = nil
    ) async throws {
        let target = try await resolvedTimelineProvider(
            providerID,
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
            throw GnosticWorkspaceClientError.callFailed(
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
            throw GnosticWorkspaceClientError.workspaceUnavailable(workspaceID)
        case .ambiguous:
            throw GnosticWorkspaceClientError.workspaceAmbiguous(workspaceID)
        case .malformed, .unsupported:
            throw GnosticWorkspaceClientError.workspaceUnsupported(workspaceID)
        }
    }

    /// Resolves the Timeline's provider.
    private func resolvedTimelineProvider(
        _ explicitProviderID: String?,
        for timelineID: UUID
    ) async throws -> String {
        switch await resolver.resolve(
            .timeline,
            id: timelineID,
            expectedProviderID: explicitProviderID
        ) {
        case let .success(target): return target.providerID
        case let .failure(failure): throw Self.error(for: failure, timeline: timelineID)
        }
    }

    /// The one mapping from catalog target failures to Workspace client errors
    /// addressed by Timeline.
    static func error(for failure: CatalogTargetFailure, timeline timelineID: UUID) -> GnosticWorkspaceClientError {
        switch failure {
        // Workspace operations do not require the operating Runtime instance, so
        // the resolver never reports it; the case maps to the Timeline anyway.
        case .unavailable, .runtimeInstanceUnavailable: .timelineUnavailable(timelineID)
        case .ambiguous: .timelineAmbiguous(timelineID)
        case .providerMismatch: .providerMismatch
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
