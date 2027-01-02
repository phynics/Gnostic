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
/// A caller names a Node by its `nodeID`, which stays the same across restarts,
/// or names none. The forms with `providerID` address one process of a Node.
/// When two providers of one Node advertise the target, for example an old and a
/// new process, the client asks each one and waits for at most 2 seconds. A Node
/// that sends no `nodeID` cannot be found by one: the error is
/// ``GnosticClientError/nodeUnavailable``, and the form with `providerID` still
/// reaches it.
///
/// Timeline deletion is not exposed because no delete operation exists in the
/// Gnostic wire contract.
@MainActor
public final class GnosticTimelineClient {
    private let resolver: CatalogTargetResolver
    private let channel: GnosticCallChannel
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
    ///     ``projectRoots(runtimeInstanceID:nodeID:)`` lists. A missing folder
    ///     is created only when the operator configured no list. Otherwise the
    ///     Node refuses with `projectNotAllowed`, `projectUnavailable` or
    ///     `projectInvalid`, creates no Timeline, and never uses another folder.
    ///   - nodeID: The Node of the Runtime instance, or `nil` to resolve it from
    ///     the session catalog.
    /// - Returns: The status returned by the serving Node, with the Project it
    ///   applied when `project` is set.
    /// - Throws: ``GnosticClientError`` when the Runtime instance
    ///   cannot be resolved or the serve rejects the call.
    @_disfavoredOverload
    public func create(
        title: String,
        runtimeInstanceID: UUID,
        project: Project? = nil,
        nodeID: UUID? = nil
    ) async throws -> TimelineStatus {
        try await create(
            title: title, runtimeInstanceID: runtimeInstanceID, project: project, at: NodeAddress(nodeID: nodeID)
        )
    }

    /// Creates a Timeline on one provider.
    ///
    /// Prefer the form with `nodeID`. A provider ID changes with each start of the Node.
    /// It fails with `providerMismatch` when that provider does not own the target.
    public func create(
        title: String,
        runtimeInstanceID: UUID,
        project: Project? = nil,
        providerID expectedProviderID: String?
    ) async throws -> TimelineStatus {
        try await create(
            title: title, runtimeInstanceID: runtimeInstanceID, project: project,
            at: NodeAddress(providerID: expectedProviderID)
        )
    }

    private func create(
        title: String, runtimeInstanceID: UUID, project: Project?, at address: NodeAddress
    ) async throws -> TimelineStatus {
        let providerID = try await resolvedRuntimeInstanceProvider(for: runtimeInstanceID, at: address)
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
    ///   - nodeID: The Node of the Runtime instance, or `nil` to resolve it from
    ///     the session catalog.
    /// - Returns: The absolute folders. An empty list allows only scratch.
    /// - Throws: ``GnosticClientError`` when the Runtime instance cannot
    ///   be resolved or the serve rejects the call.
    @_disfavoredOverload
    public func projectRoots(runtimeInstanceID: UUID, nodeID: UUID? = nil) async throws -> [String] {
        try await projectRoots(runtimeInstanceID: runtimeInstanceID, at: NodeAddress(nodeID: nodeID))
    }

    /// Reads the Project folders of a Runtime on one provider.
    ///
    /// Prefer the form with `nodeID`. A provider ID changes with each start of the Node.
    /// It fails with `providerMismatch` when that provider does not own the target.
    public func projectRoots(runtimeInstanceID: UUID, providerID expectedProviderID: String?) async throws -> [String] {
        try await projectRoots(runtimeInstanceID: runtimeInstanceID, at: NodeAddress(providerID: expectedProviderID))
    }

    private func projectRoots(runtimeInstanceID: UUID, at address: NodeAddress) async throws -> [String] {
        let providerID = try await resolvedRuntimeInstanceProvider(for: runtimeInstanceID, at: address)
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
    /// - Throws: ``GnosticClientError`` when the Timeline cannot be
    ///   resolved, its operating Runtime instance is not advertised by the
    ///   Timeline's provider (`runtimeInstanceUnavailable`), or the serve
    ///   rejects the call.
    public func update(timelineID: UUID, title: String) async throws -> TimelineStatus {
        try await update(timelineID: timelineID, title: title, at: .unnamed)
    }

    /// Renames a Timeline of a named Node.
    ///
    /// - Parameters:
    ///   - timelineID: The Timeline to rename.
    ///   - title: The replacement title.
    ///   - nodeID: The Node that has the Timeline, or `nil` for the same
    ///     resolution as ``update(timelineID:title:)``.
    /// - Returns: The status returned by the serving Node.
    /// - Throws: ``GnosticClientError`` as ``update(timelineID:title:)`` does.
    @_disfavoredOverload
    public func update(timelineID: UUID, title: String, nodeID: UUID? = nil) async throws -> TimelineStatus {
        try await update(timelineID: timelineID, title: title, at: NodeAddress(nodeID: nodeID))
    }

    private func update(timelineID: UUID, title: String, at address: NodeAddress) async throws -> TimelineStatus {
        let providerID = try await resolvedTimelineProvider(for: timelineID, at: address, requiringRuntimeInstance: true)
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
    /// `nodeID` is given the client asks the provider of that Node directly, so a
    /// caller can probe a Timeline it no longer sees advertised; a Node that does
    /// not own the Timeline rejects the call.
    ///
    /// - Parameters:
    ///   - timelineID: The Timeline to read.
    ///   - nodeID: The Node to ask, or `nil` to resolve the Timeline's provider
    ///     from the session catalog.
    /// - Returns: The status returned by the serving Node.
    /// - Throws: ``GnosticClientError`` when the Timeline cannot be
    ///   resolved or the serve rejects the call.
    @_disfavoredOverload
    public func status(timelineID: UUID, nodeID: UUID? = nil) async throws -> TimelineStatus {
        let providerID = try await provider(ofNode: nodeID, timeline: timelineID)
        return try await status(timelineID: timelineID, providerID: providerID)
    }

    /// Reads a Timeline's attachment state from one provider.
    ///
    /// Prefer the form with `nodeID`. A provider ID changes with each start of the Node.
    ///
    /// - Parameters:
    ///   - timelineID: The Timeline to read.
    ///   - providerID: The provider to ask, without a catalog refresh, or `nil`
    ///     to resolve the Timeline's provider from the session catalog.
    public func status(timelineID: UUID, providerID explicitProviderID: String?) async throws -> TimelineStatus {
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
    /// - Parameter nodeID: The Node to ask, or `nil` for the only one that
    ///   advertises a Runtime instance.
    /// - Returns: The Timelines, in the order of the Node.
    /// - Throws: ``GnosticClientError/nodeUnavailable`` or
    ///   ``GnosticClientError/nodeAmbiguous`` when no single Node matches, or
    ///   ``GnosticClientError`` with reason code `invalidResponse` when the Node
    ///   cannot return the complete list, or when the Node rejects the call.
    @_disfavoredOverload
    public func list(nodeID: UUID? = nil) async throws -> [TimelineStatus] {
        try await list(at: NodeAddress(nodeID: nodeID))
    }

    /// Lists all Timelines of one provider.
    ///
    /// Prefer the form with `nodeID`. A provider ID changes with each start of the Node.
    public func list(providerID expectedProviderID: String?) async throws -> [TimelineStatus] {
        try await list(at: NodeAddress(providerID: expectedProviderID))
    }

    private func list(at address: NodeAddress) async throws -> [TimelineStatus] {
        let providerID: String
        switch await resolver.resolveProviderAdvertisingRuntimeInstance(at: address) {
        case let .success(target): providerID = target.providerID
        case .failure(.ambiguous), .failure(.nodeAmbiguous):
            throw GnosticClientError.nodeAmbiguous
        case .failure:
            throw GnosticClientError.nodeUnavailable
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
                throw GnosticClientError.callFailed(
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
    /// Like ``status(timelineID:nodeID:)``, a read does not need the operating
    /// Runtime instance to be advertised.
    ///
    /// - Parameters:
    ///   - timelineID: The Timeline to read.
    ///   - anchor: Where the page starts, and in which direction it goes.
    ///   - limit: The most entries to return, at least 1. A page holds at most
    ///     ``GnosticWirePayload/maximumListItems`` and fewer when they do not fit
    ///     one payload, so use ``TimelineHistoryPage/hasMore`` and not the count.
    ///   - nodeID: The Node to ask, or `nil` to resolve the Timeline's provider
    ///     from the session catalog.
    /// - Returns: The page, with its entries oldest first.
    /// - Throws: ``GnosticClientError`` when the Timeline cannot be
    ///   resolved or the Node rejects the read. Reason code
    ///   `historyCursorInvalid` means the journal no longer holds the cursor's
    ///   entry with the same content: discard the entries you kept and read `newest` again.
    @_disfavoredOverload
    public func history(
        timelineID: UUID,
        from anchor: TimelineHistoryAnchor = .newest,
        limit: Int = GnosticWirePayload.maximumListItems,
        nodeID: UUID? = nil
    ) async throws -> TimelineHistoryPage {
        let providerID = try await provider(ofNode: nodeID, timeline: timelineID)
        return try await history(timelineID: timelineID, from: anchor, limit: limit, providerID: providerID)
    }

    /// Reads one page of a Timeline's conversation from one provider.
    ///
    /// Prefer the form with `nodeID`. A provider ID changes with each start of the Node.
    public func history(
        timelineID: UUID,
        from anchor: TimelineHistoryAnchor = .newest,
        limit: Int = GnosticWirePayload.maximumListItems,
        providerID explicitProviderID: String?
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

    /// Reads the options of a Timeline's Runtime Session, such as its model.
    ///
    /// The Node opens or resumes the Session first. That can start a stopped
    /// Runtime and take as long as its start.
    ///
    /// - Parameters:
    ///   - timelineID: The Timeline whose Session to read.
    ///   - nodeID: The Node to ask, or `nil` to resolve the Timeline's provider
    ///     from the session catalog.
    /// - Returns: The options. They are `nil` when the Node does not know them.
    /// - Throws: ``GnosticClientError`` when the Timeline cannot be resolved or
    ///   the Node rejects the read. A Node up to 0.6.0 has no such operation and
    ///   does not answer: the call ends with `callTimedOut`.
    public func sessionOptions(timelineID: UUID, nodeID: UUID? = nil) async throws -> GnosticSessionOptions {
        try await sessionOptions(SessionOptionsRequest(timelineID: timelineID), nodeID: nodeID)
    }

    /// Changes one option of a Timeline's Runtime Session.
    ///
    /// The Node opens or resumes the Session first. That can start a stopped
    /// Runtime and take as long as its start. A change can also change the
    /// choices of other options.
    ///
    /// The client and the Node send a change at most once. After reason code
    /// `configOutcomeUnknown` or `callTimedOut`, the Runtime may have applied it:
    /// read the options again with ``sessionOptions(timelineID:nodeID:)``, and do
    /// not repeat the change by itself.
    ///
    /// - Parameters:
    ///   - id: The ``GnosticSessionOption/id``.
    ///   - value: The new value.
    ///   - timelineID: The Timeline whose Session to change.
    ///   - nodeID: The Node to ask, or `nil` to resolve the Timeline's provider
    ///     from the session catalog.
    /// - Returns: The options after the change.
    /// - Throws: ``GnosticClientError`` when the Timeline cannot be resolved or
    ///   the change is not confirmed. Reason codes include `invalidOption`,
    ///   `runtimeConfigRejected.<code>` with the Runtime's message,
    ///   `timelineBusy`, `configUnavailable`, `sessionUnavailable`,
    ///   `configOutcomeUnknown`, and `callNotSent` for a value that is longer
    ///   than any choice a Node can advertise.
    public func setSessionOption(
        _ id: String, to value: GnosticSessionOptionValue, timelineID: UUID, nodeID: UUID? = nil
    ) async throws -> GnosticSessionOptions {
        try await sessionOptions(
            SessionOptionsRequest(timelineID: timelineID, change: .init(id: id, value: value)), nodeID: nodeID
        )
    }

    private func sessionOptions(_ request: SessionOptionsRequest, nodeID: UUID?) async throws -> GnosticSessionOptions {
        let providerID = try await resolvedTimelineProvider(
            for: request.timelineID, at: NodeAddress(nodeID: nodeID), requiringRuntimeInstance: true
        )
        let reply: SessionOptionsReply
        do {
            reply = try await channel.call(
                SessionConfigProvider.optionsOperation, request: request, context: "session.options request",
                providerID: providerID, timeout: runtimeStartTimeout
            )
        } catch is GnosticWirePayload.Error {
            throw GnosticClientError.callFailed(
                reasonCode: "callNotSent", statusCode: 400, retryable: false,
                message: "The Session option request is too large."
            )
        }
        guard reply.protocolMajor == GnosticProtocol.currentMajor, reply.timelineID == request.timelineID else {
            throw GnosticClientError.callFailed(reasonCode: "invalidResponse", statusCode: 502, retryable: false)
        }
        return GnosticSessionOptions(timelineID: reply.timelineID, revision: reply.revision, options: reply.options)
    }

    /// The provider that serves a named Node now, or `nil` when none is named.
    private func provider(ofNode nodeID: UUID?, timeline timelineID: UUID) async throws -> String? {
        guard let nodeID else { return nil }
        switch await resolver.provider(ofNode: nodeID, asking: .timeline(timelineID)) {
        case let .success(providerID): return providerID
        case let .failure(failure): throw Self.error(for: failure, timeline: timelineID)
        }
    }

    private func resolvedRuntimeInstanceProvider(for runtimeInstanceID: UUID, at address: NodeAddress) async throws -> String {
        switch await resolver.resolve(
            .runtimeInstance,
            id: runtimeInstanceID,
            at: address,
            requiringRuntimeInstance: true
        ) {
        case let .success(target): return target.providerID
        case let .failure(failure): throw Self.error(for: failure, runtimeInstance: runtimeInstanceID)
        }
    }

    /// Resolves the Timeline's provider and, when required, requires its
    /// operating Runtime instance to be advertised by it.
    private func resolvedTimelineProvider(
        for timelineID: UUID, at address: NodeAddress = .unnamed, requiringRuntimeInstance: Bool = false
    ) async throws -> String {
        switch await resolver.resolve(
            .timeline, id: timelineID, at: address, requiringRuntimeInstance: requiringRuntimeInstance
        ) {
        case let .success(target): return target.providerID
        case let .failure(failure): throw Self.error(for: failure, timeline: timelineID)
        }
    }

    /// The one mapping from catalog target failures to Runtime-instance-addressed
    /// Timeline client errors.
    static func error(for failure: CatalogTargetFailure, runtimeInstance runtimeInstanceID: UUID) -> GnosticClientError {
        switch failure {
        case .unavailable, .runtimeInstanceUnavailable: .runtimeInstanceUnavailable(runtimeInstanceID)
        case .ambiguous: .runtimeInstanceAmbiguous(runtimeInstanceID)
        case .providerMismatch: .providerMismatch
        case .nodeUnavailable: .nodeUnavailable
        case .nodeAmbiguous: .nodeAmbiguous
        }
    }

    /// The one mapping from catalog target failures to Timeline-addressed
    /// client errors.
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
}

extension GnosticTimelineClient {
    /// Reads the options of a Runtime Session, changes one, or reads the `revision`
    /// that a notice named. Later pages name a revision, so they never repeat a change.
    package func sessionConfig(
        _ target: SessionConfigTarget, providerID: String, change: SessionConfigChange? = nil, revision: UInt64? = nil
    ) async throws -> SessionConfigSnapshot {
        var request = SessionConfigRequest(target: target, change: change, revision: revision)
        var data = Data()
        let invalid = GnosticClientError.callFailed(reasonCode: "invalidConfigResponse", statusCode: 502, retryable: false)
        while true {
            let page: SessionConfigPage = try await channel.call(
                SessionConfigProvider.operation, request: request, context: "session.config request",
                providerID: providerID, timeout: request.revision == nil ? runtimeStartTimeout : timeout
            )
            try GnosticProtocol.validate(page.notice.protocolMajor)
            guard page.notice.target == target, page.offset == data.count,
                  request.revision == nil || page.notice.revision == request.revision,
                  let bytes = Data(base64Encoded: page.bytes.replacingOccurrences(of: "_", with: "/")),
                  !bytes.isEmpty, data.count + bytes.count <= SessionConfigPage.maximumBytes else { throw invalid }
            data.append(bytes)
            if !page.more {
                let options = try JSONDecoder().decode([GnosticJSONValue]?.self, from: data)
                return SessionConfigSnapshot(revision: page.notice.revision, options: options)
            }
            request = SessionConfigRequest(target: target, revision: page.notice.revision, offset: data.count)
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
