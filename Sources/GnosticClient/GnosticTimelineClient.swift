// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import Foundation
import GnosticCore
import GnosticProtocol

/// A public client that creates and renames remote Timelines.
///
/// The client shares the Axoloty transport owned by the
/// ``GnosticConsumerSession`` that created it. It opens no second connection,
/// hosts no Node, and advertises nothing. Each operation resolves the serving
/// provider from the session catalog and requires the operating Runtime instance
/// to be advertised by that provider, because the Node that hosts a Runtime
/// instance owns Timeline management.
///
/// Timeline deletion is not exposed because no delete operation exists in the
/// Gnostic wire contract.
@MainActor
public final class GnosticTimelineClient {
    private let resolver: CatalogTargetResolver
    private let channel: GnosticCallChannel<GnosticTimelineClientError>
    private let timeout: Duration
    /// The bound of a call for which the Node may first start a stopped Runtime
    /// again. A client that gives up earlier can miss a Timeline that the Node
    /// creates.
    private let runtimeStartTimeout: Duration

    init(
        manager: CommunicationManager,
        catalog: NetworkCatalog,
        subscription: GnosticSubscription,
        timeout: Duration,
        runtimeStartTimeout: Duration
    ) {
        resolver = CatalogTargetResolver(lookup: GnosticCatalogLookup(
            manager: manager,
            catalog: catalog,
            subscription: subscription,
            timeout: timeout
        ))
        channel = GnosticCallChannel(manager: manager)
        self.timeout = timeout
        self.runtimeStartTimeout = max(timeout, runtimeStartTimeout)
    }

    /// Creates a Timeline under a discovered Runtime instance.
    ///
    /// - Parameters:
    ///   - title: The new Timeline title.
    ///   - runtimeInstanceID: The Runtime instance that will operate the Timeline.
    ///   - project: The Project its Sessions start in, or `nil` for a clean
    ///     scratch folder. A local folder must lie inside one that
    ///     ``projectRoots(runtimeInstanceID:providerID:)`` lists. A missing folder
    ///     is created only when the operator configured no list. Otherwise the
    ///     Node refuses with `projectNotAllowed`, `projectUnavailable` or
    ///     `projectInvalid`, creates no Timeline, and never uses another folder.
    ///   - providerID: The expected provider of the Runtime instance, or `nil`
    ///     to resolve it from the session catalog.
    /// - Returns: The status returned by the serving Node, with the Project it
    ///   applied when `project` is set.
    /// - Throws: ``GnosticTimelineClientError`` when the Runtime instance
    ///   cannot be resolved, the addressed provider does not own it, or the serve
    ///   rejects the call.
    public func create(
        title: String,
        runtimeInstanceID: UUID,
        project: Project? = nil,
        providerID expectedProviderID: String? = nil
    ) async throws -> TimelineStatus {
        let providerID = try await resolvedRuntimeInstanceProvider(for: runtimeInstanceID, expected: expectedProviderID)
        return try await channel.call(
            TimelineManagementProvider.createOperation,
            request: TimelineCreateRequest(title: title, runtimeInstanceID: runtimeInstanceID, project: project),
            context: "timeline.create request",
            providerID: providerID,
            timeout: runtimeStartTimeout,
            returning: TimelineStatus.self
        )
    }

    /// Reads the folders in which a client may choose a Runtime's Project.
    ///
    /// The operator lists them for each Runtime. The paths name folders on the
    /// Runtime's Node, not on this machine.
    ///
    /// - Parameters:
    ///   - runtimeInstanceID: The Runtime instance to ask about.
    ///   - providerID: The expected provider of the Runtime instance, or `nil`
    ///     to resolve it from the session catalog.
    /// - Returns: The absolute folders. An empty list allows only scratch.
    /// - Throws: ``GnosticTimelineClientError`` when the Runtime instance cannot
    ///   be resolved or the serve rejects the call.
    public func projectRoots(runtimeInstanceID: UUID, providerID expectedProviderID: String? = nil) async throws -> [String] {
        let providerID = try await resolvedRuntimeInstanceProvider(for: runtimeInstanceID, expected: expectedProviderID)
        return try await channel.call(
            TimelineManagementProvider.projectRootsOperation,
            request: TimelineProjectRootsRequest(runtimeInstanceID: runtimeInstanceID),
            context: "timeline.project-roots request",
            providerID: providerID,
            timeout: runtimeStartTimeout,
            returning: TimelineProjectRootsResult.self
        ).roots
    }

    /// Renames a discovered Timeline.
    ///
    /// - Parameters:
    ///   - timelineID: The Timeline to rename.
    ///   - title: The replacement title.
    /// - Returns: The status returned by the serving Node.
    /// - Throws: ``GnosticTimelineClientError`` when the Timeline cannot be
    ///   resolved, its operating Runtime instance is not advertised by the
    ///   Timeline's provider (`runtimeInstanceUnavailable`), or the serve
    ///   rejects the call.
    public func update(timelineID: UUID, title: String) async throws -> TimelineStatus {
        let providerID = try await resolvedTimelineProvider(for: timelineID, requiringRuntimeInstance: true)
        return try await channel.call(
            TimelineManagementProvider.updateOperation,
            request: TimelineUpdateRequest(timelineID: timelineID, title: title),
            context: "timeline.update request",
            providerID: providerID,
            timeout: runtimeStartTimeout,
            returning: TimelineStatus.self
        )
    }

    /// Reads a Timeline's attachment state from its serving Node.
    ///
    /// Unlike the mutating operations, status does not need the operating Runtime instance to be advertised. When
    /// `providerID` is given the client asks that provider directly, without a
    /// catalog refresh, so a caller can probe a Timeline it no longer sees
    /// advertised; a Node that does not own the Timeline rejects the call.
    ///
    /// - Parameters:
    ///   - timelineID: The Timeline to read.
    ///   - providerID: The provider to ask, or `nil` to resolve the Timeline's
    ///     provider from the session catalog.
    /// - Returns: The status returned by the serving Node.
    /// - Throws: ``GnosticTimelineClientError`` when the Timeline cannot be
    ///   resolved or the serve rejects the call.
    public func status(timelineID: UUID, providerID explicitProviderID: String? = nil) async throws -> TimelineStatus {
        let providerID: String
        if let explicitProviderID {
            providerID = explicitProviderID
        } else {
            providerID = try await resolvedTimelineProvider(for: timelineID)
        }
        return try await channel.call(
            TimelineStatusProvider.statusOperation,
            request: TimelineStatusRequest(timelineID: timelineID),
            context: "timeline.status request",
            providerID: providerID,
            timeout: timeout,
            returning: TimelineStatus.self
        )
    }

    /// Lists all Timelines of a Node, also those that it does not advertise.
    ///
    /// A Node with many Timelines advertises only its newest ones, so the
    /// session catalog does not show the others. Every client operation accepts
    /// the identifiers from this list.
    ///
    /// - Parameter providerID: The Node to ask, or `nil` for the only one that
    ///   advertises a Runtime instance.
    /// - Returns: The Timelines, in the order of the Node.
    /// - Throws: ``GnosticTimelineClientError`` with reason code
    ///   `nodeUnavailable` or `nodeAmbiguous` when no single Node matches, with
    ///   `invalidResponse` when the Node cannot return the complete list, or
    ///   when the Node rejects the call.
    public func list(providerID expectedProviderID: String? = nil) async throws -> [TimelineStatus] {
        let providerID: String
        switch await resolver.resolveProviderAdvertisingRuntimeInstance(expectedProviderID: expectedProviderID) {
        case let .success(target): providerID = target.providerID
        case .failure(.ambiguous):
            throw GnosticTimelineClientError.callFailed(
                reasonCode: "nodeAmbiguous", statusCode: 409, retryable: false,
                message: "More than one Node is visible. Name one."
            )
        case .failure:
            throw GnosticTimelineClientError.callFailed(
                reasonCode: "nodeUnavailable", statusCode: 503, retryable: true, message: "The Node is not visible."
            )
        }
        var timelines: [TimelineStatus] = []
        // A new Timeline can move an entry to the next page while this reads.
        var listed: Set<UUID> = []
        var offset: Int? = 0
        while let start = offset {
            let page = try await channel.call(
                TimelineManagementProvider.listOperation,
                request: TimelineListRequest(offset: start),
                context: "timeline.list request",
                providerID: providerID,
                timeout: timeout,
                returning: TimelineListResult.self
            )
            timelines += page.timelines.filter { listed.insert($0.timelineID).inserted }
            offset = page.nextOffset
            if let offset, offset <= start {
                throw GnosticTimelineClientError.callFailed(
                    reasonCode: "invalidResponse", statusCode: 502, retryable: false,
                    message: "The Node did not return the rest of its Timelines."
                )
            }
        }
        return timelines
    }

    /// Reads one page of a Timeline's conversation from its owning Node.
    ///
    /// The caller needs no `clientTurnID`. Start at
    /// ``TimelineHistoryAnchor/newest``, then pass a page's `startCursor` in
    /// ``TimelineHistoryAnchor/before(cursor:)`` for older entries or its
    /// `endCursor` in ``TimelineHistoryAnchor/after(cursor:)`` for later ones. A
    /// cursor stays valid when the Node restarts, unless the restart recovered more
    /// of a Turn that a quarantined journal had cut off.
    ///
    /// Like ``status(timelineID:providerID:)``, a read does not need the operating
    /// Runtime instance to be advertised.
    ///
    /// - Parameters:
    ///   - timelineID: The Timeline to read.
    ///   - anchor: Where the page starts, and in which direction it goes.
    ///   - limit: The most entries to return, at least 1. A page holds at most
    ///     ``GnosticWirePayload/maximumListItems`` and fewer when they do not fit
    ///     one payload, so use ``TimelineHistoryPage/hasMore`` and not the count.
    ///   - providerID: The provider to ask, or `nil` to resolve the Timeline's
    ///     provider from the session catalog.
    /// - Returns: The page, with its entries oldest first.
    /// - Throws: ``GnosticTimelineClientError`` when the Timeline cannot be
    ///   resolved or the Node rejects the read. Reason code
    ///   `historyCursorInvalid` means the journal no longer holds the cursor's
    ///   entry with the same content: discard the entries you kept and read `newest` again.
    public func history(
        timelineID: UUID,
        from anchor: TimelineHistoryAnchor = .newest,
        limit: Int = GnosticWirePayload.maximumListItems,
        providerID explicitProviderID: String? = nil
    ) async throws -> TimelineHistoryPage {
        let providerID: String
        if let explicitProviderID {
            providerID = explicitProviderID
        } else {
            providerID = try await resolvedTimelineProvider(for: timelineID)
        }
        return try await channel.call(
            TimelineHistoryProvider.historyOperation,
            request: TimelineHistoryRequest(timelineID: timelineID, anchor: anchor, limit: limit),
            context: "timeline.history request",
            providerID: providerID,
            timeout: timeout,
            returning: TimelineHistoryPage.self
        )
    }

    private func resolvedRuntimeInstanceProvider(for runtimeInstanceID: UUID, expected: String?) async throws -> String {
        switch await resolver.resolve(
            .runtimeInstance,
            id: runtimeInstanceID,
            expectedProviderID: expected,
            requiringRuntimeInstance: true
        ) {
        case let .success(target): return target.providerID
        case let .failure(failure): throw Self.error(for: failure, runtimeInstance: runtimeInstanceID)
        }
    }

    /// Resolves the Timeline's provider and, when required, requires its
    /// operating Runtime instance to be advertised by it.
    private func resolvedTimelineProvider(for timelineID: UUID, requiringRuntimeInstance: Bool = false) async throws -> String {
        switch await resolver.resolve(.timeline, id: timelineID, requiringRuntimeInstance: requiringRuntimeInstance) {
        case let .success(target): return target.providerID
        case let .failure(failure): throw Self.error(for: failure, timeline: timelineID)
        }
    }

    /// The one mapping from catalog target failures to Runtime-instance-addressed
    /// Timeline client errors.
    static func error(for failure: CatalogTargetFailure, runtimeInstance runtimeInstanceID: UUID) -> GnosticTimelineClientError {
        switch failure {
        case .unavailable, .runtimeInstanceUnavailable: .runtimeInstanceUnavailable(runtimeInstanceID)
        case .ambiguous: .runtimeInstanceAmbiguous(runtimeInstanceID)
        case .providerMismatch: .providerMismatch
        }
    }

    /// The one mapping from catalog target failures to Timeline-addressed
    /// client errors.
    static func error(for failure: CatalogTargetFailure, timeline timelineID: UUID) -> GnosticTimelineClientError {
        switch failure {
        case .unavailable: .timelineUnavailable(timelineID)
        case .ambiguous: .timelineAmbiguous(timelineID)
        case .providerMismatch: .providerMismatch
        case let .runtimeInstanceUnavailable(id): .runtimeInstanceUnavailable(id)
        }
    }
}

extension GnosticTimelineClient {
    /// Transport for the in-package preview adapter. A continuation contains
    /// only the opaque snapshot ID. It cannot repeat a mutation or open.
    package func sessionConfig(
        _ target: SessionConfigTarget, providerID: String, change: SessionConfigChange? = nil,
        notice: SessionConfigNotice? = nil, existingOnly: Bool = false
    ) async throws -> SessionConfigObservation {
        let invalid = GnosticTimelineClientError.callFailed(reasonCode: "invalidConfigResponse", statusCode: 502, retryable: false)
        guard notice == nil || (notice?.target == target && change == nil) else { throw invalid }
        var request = SessionConfigRequest(
            target: target, change: change, snapshot: notice?.snapshot, existingOnly: existingOnly
        )
        var expected = notice
        var data = Data()
        while true {
            try Task.checkCancellation()
            let page: SessionConfigPage = try await channel.call(
                SessionConfigProvider.operation, request: request, context: "session.config request",
                providerID: providerID, timeout: request.snapshot == nil ? runtimeStartTimeout : timeout
            )
            try GnosticProtocol.validate(page.notice.protocolMajor)
            guard page.notice.target == target, page.offset == data.count,
                  request.snapshot == nil || page.notice.snapshot == request.snapshot,
                  expected == nil || page.notice == expected,
                  let bytes = Data(base64Encoded: page.bytes.replacingOccurrences(of: "_", with: "/")),
                  !bytes.isEmpty, bytes.count <= SessionConfigPage.pageBytes,
                  data.count + bytes.count <= SessionConfigPage.maximumBytes else { throw invalid }
            data.append(bytes)
            if !page.more {
                let options: [GnosticJSONValue]?
                var meta: [String: GnosticJSONValue]?
                switch try JSONDecoder().decode(GnosticJSONValue.self, from: data) {
                case .null: options = nil
                case let .array(values): options = values
                case let .dictionary(update):
                    guard case let .array(values)? = update["configOptions"],
                          case let .dictionary(fields)? = update["_meta"] else { throw invalid }
                    options = values
                    meta = fields
                default: throw invalid
                }
                return SessionConfigObservation(
                    generation: page.notice.generation, revision: page.notice.revision, options: options, meta: meta
                )
            }
            guard bytes.count == SessionConfigPage.pageBytes, data.count < SessionConfigPage.maximumBytes else { throw invalid }
            expected = page.notice
            request = SessionConfigRequest(target: target, snapshot: page.notice.snapshot, offset: data.count)
        }
    }

    package func sessionConfigNotices() async throws -> AsyncStream<(String, SessionConfigNotice)> {
        let events = try await channel.manager.observeChannelStream(channelId: SessionConfigProvider.updates)
        return AsyncStream(bufferingPolicy: .bufferingNewest(64)) { continuation in
            let task = Task {
                for await event in events {
                    guard let provider = event.sourceId, let raw = event.privateData,
                          let notice = try? JSONDecoder().decode(SessionConfigNotice.self, from: Data(raw.utf8)),
                          notice.protocolMajor == GnosticProtocol.currentMajor else { continue }
                    continuation.yield((provider, notice))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
