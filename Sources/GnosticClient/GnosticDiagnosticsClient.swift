// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import Foundation
import GnosticCore
import GnosticProtocol

/// A public client that reads payload-free live diagnostics from a discovered Node.
///
/// The client shares the Axoloty transport owned by the
/// ``GnosticConsumerSession`` that created it. It opens no second connection,
/// hosts no Node, and advertises nothing. Every call resolves its target from
/// the session catalog; discovery is refreshed only when the target is absent.
///
/// ## Runtime instance requirement
///
/// A provider offers diagnostics when it advertises at least one Runtime
/// instance at the current protocol major. The rule reads the catalog, not a
/// capability list: the Node that hosts a Runtime instance serves diagnostics
/// for it. A Timeline is diagnosable when it names its operating Runtime
/// instance and that instance is advertised by the Timeline's provider. When no
/// discovered provider advertises a Runtime instance, ``node(nodeID:)``
/// fails with ``GnosticClientError/nodeUnavailable`` before any wire
/// call. A Timeline whose operating instance its provider does not advertise
/// fails with ``GnosticClientError/runtimeInstanceUnavailable(_:)``.
/// A session that talks to a Node with no Runtime instance, or to a peer at
/// another protocol major, therefore degrades clearly instead of receiving an
/// unknown-operation error.
///
/// ## Node and provider
///
/// A caller names a Node by its `nodeID`, which stays the same across restarts,
/// or names none. The forms with `providerID` address one process of a Node.
/// When two providers of one Node advertise the target, for example an old and a
/// new process, the client asks each one and waits for at most 2 seconds. A Node
/// that sends no `nodeID` cannot be found by one: the error is
/// ``GnosticClientError/nodeUnavailable``, and the form with `providerID` still
/// reaches it.
///
/// ## Payload safety
///
/// Every result carries counts, identifiers, health, and effective status. It
/// never carries a Turn body, a secret, or provider-native state. The calls
/// are read-only and never mutate the Node.
///
/// ## Lifetime
///
/// The client is valid only while its session is running. After
/// ``GnosticConsumerSession/stop()`` the shared transport is gone and later
/// calls fail by transport timeout; create a new client from a new session
/// instead.
@MainActor
public final class GnosticDiagnosticsClient {
    private let catalog: NetworkCatalog
    private let resolver: CatalogTargetResolver
    private let channel: GnosticCallChannel
    private let timeout: Duration

    init(
        manager: CommunicationManager,
        catalog: NetworkCatalog,
        subscription: GnosticSubscription,
        timeout: Duration
    ) {
        self.catalog = catalog
        resolver = CatalogTargetResolver(lookup: GnosticCatalogLookup(
            manager: manager,
            catalog: catalog,
            subscription: subscription,
            timeout: timeout
        ))
        channel = GnosticCallChannel(manager: manager)
        self.timeout = timeout
    }

    /// Reads payload-free live diagnostics for the whole Node.
    ///
    /// - Parameter nodeID: The Node to read, or `nil` for the only one that
    ///   advertises a Runtime instance.
    /// - Returns: The payload-free Node snapshot. Display its optional label
    ///   or fall back to the Node UUID. A failed read leaves the label unknown.
    /// - Throws: ``GnosticClientError`` when no provider advertises a
    ///   Runtime instance (`nodeUnavailable`), more than one does, or the serve
    ///   rejected the call.
    @_disfavoredOverload
    public func node(nodeID: UUID? = nil) async throws -> NodeDiagnostics {
        try await node(at: NodeAddress(nodeID: nodeID))
    }

    /// Reads the live diagnostics of one provider.
    ///
    /// Prefer the form with `nodeID`. A provider ID changes with each start of the Node.
    public func node(providerID: String?) async throws -> NodeDiagnostics {
        try await node(at: NodeAddress(providerID: providerID))
    }

    private func node(at address: NodeAddress) async throws -> NodeDiagnostics {
        let target = try await resolvedDiagnosticsProvider(address)
        return try await readPages(
            DiagnosticsProvider.nodeOperation, id: nil, providerID: target, returning: NodeDiagnostics.self
        )
    }

    /// Reads payload-free live diagnostics for one Runtime instance.
    ///
    /// - Parameters:
    ///   - runtimeInstanceID: The discovered Runtime instance identifier.
    ///   - nodeID: The Node of the Runtime instance, or `nil` to resolve it from
    ///     the session catalog.
    /// - Returns: The payload-free Runtime instance diagnostics snapshot.
    /// - Throws: ``GnosticClientError`` when the Runtime instance
    ///   cannot be resolved, or the serve rejected the call.
    @_disfavoredOverload
    public func runtimeInstance(_ runtimeInstanceID: UUID, nodeID: UUID? = nil) async throws -> RuntimeInstanceDiagnostics {
        try await runtimeInstance(runtimeInstanceID, at: NodeAddress(nodeID: nodeID))
    }

    /// Reads the diagnostics of a Runtime instance from one provider.
    ///
    /// Prefer the form with `nodeID`. A provider ID changes with each start of the Node.
    /// It fails with `providerMismatch` when that provider does not own the target.
    public func runtimeInstance(_ runtimeInstanceID: UUID, providerID: String?) async throws -> RuntimeInstanceDiagnostics {
        try await runtimeInstance(runtimeInstanceID, at: NodeAddress(providerID: providerID))
    }

    private func runtimeInstance(_ runtimeInstanceID: UUID, at address: NodeAddress) async throws -> RuntimeInstanceDiagnostics {
        let target: CatalogTarget
        switch await resolver.resolve(
            .runtimeInstance,
            id: runtimeInstanceID,
            at: address,
            requiringRuntimeInstance: true
        ) {
        case let .success(resolved): target = resolved
        case let .failure(failure): throw Self.error(for: failure, runtimeInstance: runtimeInstanceID)
        }
        return try await readPages(
            DiagnosticsProvider.runtimeInstanceOperation, id: runtimeInstanceID,
            providerID: target.providerID, returning: RuntimeInstanceDiagnostics.self
        )
    }

    /// Reads payload-free live diagnostics for one Timeline.
    ///
    /// - Parameters:
    ///   - timelineID: The discovered Timeline identifier.
    ///   - nodeID: The Node that has the Timeline, or `nil` to resolve the
    ///     Timeline from the session catalog.
    /// - Returns: The payload-free Timeline diagnostics snapshot.
    /// - Throws: ``GnosticClientError`` when the Timeline cannot be
    ///   resolved or names no operating Runtime instance
    ///   (`timelineUnavailable`), its operating Runtime instance is not
    ///   advertised by the Timeline's provider (`runtimeInstanceUnavailable`), or the
    ///   serve rejected the call.
    @_disfavoredOverload
    public func timeline(_ timelineID: UUID, nodeID: UUID? = nil) async throws -> TimelineDiagnostics {
        try await timeline(timelineID, at: NodeAddress(nodeID: nodeID))
    }

    /// Reads the diagnostics of a Timeline from one provider.
    ///
    /// Prefer the form with `nodeID`. A provider ID changes with each start of the Node.
    /// It fails with `providerMismatch` when that provider does not own the target.
    public func timeline(_ timelineID: UUID, providerID: String?) async throws -> TimelineDiagnostics {
        try await timeline(timelineID, at: NodeAddress(providerID: providerID))
    }

    private func timeline(_ timelineID: UUID, at address: NodeAddress) async throws -> TimelineDiagnostics {
        let target: CatalogTarget
        switch await resolver.resolve(
            .timeline,
            id: timelineID,
            at: address,
            requiringRuntimeInstance: true
        ) {
        case let .success(resolved): target = resolved
        case let .failure(failure): throw Self.error(for: failure, timeline: timelineID)
        }
        return try await channel.call(
            DiagnosticsProvider.timelineOperation,
            request: DiagnosticsTargetRequest(id: timelineID),
            context: "diagnostics.timeline request",
            providerID: target.providerID,
            timeout: timeout,
            returning: TimelineDiagnostics.self
        )
    }

    private func readPages<Snapshot: PagedDiagnostics>(
        _ operation: String, id: UUID?, providerID: String, returning _: Snapshot.Type
    ) async throws -> Snapshot {
        let deadline = ContinuousClock.now + timeout
        var pages: [Snapshot] = []
        var receivedItems = 0
        var expectedItems: Int?
        var cursor: String?
        var seenCursors: Set<String> = []
        repeat {
            try Task.checkCancellation()
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else {
                throw GnosticClientError.callFailed(reasonCode: "callTimedOut", statusCode: 504, retryable: true)
            }
            let response = try await channel.call(
                operation, request: DiagnosticsPageRequest(id: id, cursor: cursor),
                context: "diagnostics page request", providerID: providerID,
                timeout: remaining, returning: DiagnosticsPage<Snapshot>.self
            )
            guard response.diagnosticsPageVersion != nil else {
                throw GnosticClientError.callFailed(
                    reasonCode: "diagnosticsPagingUnavailable", statusCode: 502, retryable: false
                )
            }
            guard response.diagnosticsPageVersion == DiagnosticsPageRequest.version,
                  let page = response.snapshot, GnosticProtocol.isCompatible(page.protocolMajor),
                  let total = response.totalItems, total >= receivedItems,
                  expectedItems == nil || expectedItems == total,
                  page.pageItemCount <= GnosticWirePayload.maximumListItems,
                  page.pageItemCount <= total - receivedItems,
                  page.pageItemCount > 0 || total == 0,
                  id == nil || page.diagnosticsSubjectID == id else {
                throw Self.invalidPage
            }
            if let first = pages.first, !page.continues(first) {
                throw Self.invalidPage
            }
            receivedItems += page.pageItemCount
            expectedItems = total
            guard (response.nextCursor == nil) == (receivedItems == total) else { throw Self.invalidPage }
            if let next = response.nextCursor {
                guard !next.isEmpty, next.utf8.count <= DiagnosticsPageRequest.maximumCursorBytes,
                      seenCursors.insert(next).inserted else {
                    throw GnosticClientError.callFailed(
                        reasonCode: "invalidDiagnosticsCursor", statusCode: 502, retryable: false
                    )
                }
            }
            pages.append(page)
            cursor = response.nextCursor
        } while cursor != nil

        let snapshot = Snapshot.combine(pages: pages, first: pages[0])
        guard snapshot.hasOrderedCollections else { throw Self.invalidPage }
        return snapshot
    }

    private static var invalidPage: GnosticClientError {
        .callFailed(reasonCode: "invalidDiagnosticsPage", statusCode: 502, retryable: false)
    }

    /// Resolves the node-wide diagnostics provider. A named provider that
    /// does not serve diagnostics is ``GnosticClientError/nodeUnavailable``
    /// rather than ``GnosticClientError/providerMismatch``: no
    /// object is addressed, so there is no ownership to mismatch.
    private func resolvedDiagnosticsProvider(_ address: NodeAddress) async throws -> String {
        switch await resolver.resolveProviderAdvertisingRuntimeInstance(at: address) {
        case let .success(target): return target.providerID
        case let .failure(failure): throw Self.nodeError(for: failure)
        }
    }

    /// The one mapping from catalog target failures to diagnostics client errors
    /// addressed by Runtime instance.
    static func error(for failure: CatalogTargetFailure, runtimeInstance runtimeInstanceID: UUID) -> GnosticClientError {
        switch failure {
        case .unavailable, .runtimeInstanceUnavailable: .runtimeInstanceUnavailable(runtimeInstanceID)
        case .ambiguous: .runtimeInstanceAmbiguous(runtimeInstanceID)
        case .providerMismatch: .providerMismatch
        case .nodeUnavailable: .nodeUnavailable
        case .nodeAmbiguous: .nodeAmbiguous
        }
    }

    /// The one mapping from catalog target failures to diagnostics client errors
    /// addressed by Timeline.
    static func error(for failure: CatalogTargetFailure, timeline timelineID: UUID) -> GnosticClientError {
        switch failure {
        case .unavailable: .timelineUnavailable(timelineID)
        case .ambiguous: .timelineAmbiguous(timelineID)
        case .providerMismatch: .providerMismatch
        case let .runtimeInstanceUnavailable(id): .runtimeInstanceUnavailable(id)
        case .nodeUnavailable: .nodeUnavailable
        case .nodeAmbiguous: .nodeAmbiguous
        }
    }

    /// The one mapping from node-wide catalog target failures to diagnostics
    /// client errors.
    static func nodeError(for failure: CatalogTargetFailure) -> GnosticClientError {
        switch failure {
        case .unavailable, .runtimeInstanceUnavailable, .nodeUnavailable: .nodeUnavailable
        case .ambiguous, .nodeAmbiguous: .nodeAmbiguous
        case .providerMismatch: .providerMismatch
        }
    }
}
