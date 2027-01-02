// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticClient
import GnosticCore
import GnosticProtocol

/// The ACP adapter over the public consumer facade.
///
/// Connection, discovery, Turns, and Timeline calls go through one
/// ``GnosticConsumerSession`` and its clients. This type adds only what ACP
/// needs on top: Runtime selection, Timeline presence for the session
/// registry, fast failure once a provider is evicted, and the ACP error
/// vocabulary.
@MainActor
public final class RemoteTurnClient: Sendable {
    public struct DiscoveredRuntimeInstance: Sendable, Equatable {
        public let runtimeID: UUID
        public let name: String
        public let providerID: String
        /// The serving node identity, when the serve advertises one. It is
        /// stable across serve processes; `providerID` is not.
        public let nodeID: UUID?

        public init(
            runtimeID: UUID,
            name: String,
            providerID: String,
            nodeID: UUID? = nil
        ) {
            self.runtimeID = runtimeID
            self.name = name
            self.providerID = providerID
            self.nodeID = nodeID
        }
    }
    public let host: String
    public let port: Int
    public let namespace: String
    public let username: String?
    public let password: String?
    private let session: GnosticConsumerSession
    var transport: GnosticTransport { session.broker.transport }
    private let timeout: Duration
    private let promptTimeout: Duration?
    private var turns: GnosticTurnClient?
    private var timelines: GnosticTimelineClient?
    private var providerEvictionTask: Task<Void, Never>?
    private var evictionGeneration: UInt64 = 0
    private var offlineProviders: Set<String> = []
    private var inFlightCalls: [String: [UUID: @MainActor () -> Void]] = [:]
    private var cancellations: [UUID: Task<Void, Never>] = [:]
    private(set) var runtimeDiscoveryDiagnostics = "Discovery has not run."

    /// Creates a client bound to a broker namespace.
    ///
    /// Empty credential strings are treated as absent so the client never asks
    /// the broker to authenticate with a blank username or password.
    ///
    /// - Parameters:
    ///   - timeout: The bounded window for discovery and short calls.
    ///   - promptTimeout: The bounded window for a whole Turn. By default the
    ///     client waits as ``GnosticConsumerSession/turnClient(timeout:promptTimeout:)``
    ///     does.
    public init(
        host: String,
        port: Int,
        namespace: String,
        transport: GnosticTransport,
        username: String? = nil,
        password: String? = nil,
        timeout: Duration = .seconds(5),
        promptTimeout: Duration? = nil
    ) throws {
        let broker = GnosticBrokerSettings(
            host: host,
            port: port,
            namespace: namespace,
            transport: transport,
            username: username,
            password: password
        )
        self.host = host
        self.port = port
        self.namespace = namespace
        self.username = broker.username
        self.password = broker.password
        self.timeout = timeout
        self.promptTimeout = promptTimeout
        session = try GnosticConsumerSession(
            broker: broker,
            identityName: "gnostic-turn-client",
            connectTimeout: Self.connectTimeout,
            discoverTimeout: timeout
        )
    }

    /// The bounded window in which the broker must come online.
    static let connectTimeout: Duration = .seconds(10)

    /// Connects and subscribes to Gnostic object advertisements.
    public func connect() async throws {
        startProviderEvictionMonitor(await session.catalogUpdates())
        do {
            try await session.start()
        } catch let error as GnosticClientError {
            providerEvictionTask?.cancel()
            switch error {
            case let .brokerUnreachable(detail), let .connectionFailed(detail):
                throw RemoteTurnClientError.brokerUnreachable(detail)
            default:
                throw RemoteTurnClientError.brokerUnreachable(error.errorDescription ?? error.reasonCode)
            }
        }
        turns = try session.turnClient(timeout: timeout, promptTimeout: promptTimeout)
        timelines = try session.timelineClient(timeout: timeout)
    }

    /// Stops the client's session with ordered cleanup.
    public func stop() async {
        // The Node would go on with a Turn whose cancellation is lost here. The
        // call timeout bounds the wait.
        if !hasLostConnection {
            for cancellation in cancellations.values { await cancellation.value }
        }
        providerEvictionTask?.cancel()
        providerEvictionTask = nil
        await session.stop()
    }

    /// Follows which providers are online, so that the calls to a provider that
    /// left fail without waiting for the call or prompt timeout.
    private func startProviderEvictionMonitor(_ changes: AsyncStream<NetworkCatalogChange>) {
        providerEvictionTask?.cancel()
        providerEvictionTask = Task { @MainActor [weak self] in
            for await change in changes {
                self?.apply(change)
            }
        }
    }

    func apply(_ change: NetworkCatalogChange) {
        switch change {
        case let .providerEvicted(providerID): providerEvicted(providerID)
        // The provider was unreachable for a while and advertises again.
        case let .advertised(entry): offlineProviders.remove(entry.providerID.lowercased())
        // A lost eviction leaves a call to end at its timeout. A lost
        // advertisement is reconciled with the catalog before the next call.
        case .deadvertised, .changesLost: break
        }
    }

    private func providerEvicted(_ providerID: String) {
        let normalized = providerID.lowercased()
        evictionGeneration &+= 1
        offlineProviders.insert(normalized)
        inFlightCalls[normalized]?.values.forEach { $0() }
    }

    // The bounded change stream can drop a return advertisement. Reconcile
    // new calls with the catalog, unless a newer eviction raced the read.
    private func currentCatalog() async -> [NetworkCatalogEntry] {
        let generation = evictionGeneration
        let entries = await session.networkObjects()
        if generation == evictionGeneration, !offlineProviders.isEmpty {
            offlineProviders.subtract(entries.lazy.map { $0.providerID.lowercased() })
        }
        return entries
    }

    private func ensureProviderOnline(_ providerID: String?) throws {
        guard let providerID, offlineProviders.contains(providerID.lowercased()) else { return }
        throw RemoteTurnClientError.providerOffline(providerID)
    }

    /// Whether the underlying broker connection has been lost since connect.
    public var hasLostConnection: Bool { session.hasLostConnection }

    /// Providers that left or were lost, and did not advertise again.
    /// Not part of the ACP contract.
    var evictedProviderIDs: Set<String> { offlineProviders }

    /// Returns provider-scoped discovered objects after one active refresh.
    public func listNetworkObjects() async -> [NetworkCatalogEntry] {
        try? await session.discover()
        return await session.networkObjects()
    }

    static func discoveredRuntimes(from entries: [NetworkCatalogEntry]) -> [DiscoveredRuntimeInstance] {
        entries
            .filter { $0.objectType == GnosticObjectType.runtimeInstance }
            .map { entry in
                DiscoveredRuntimeInstance(
                    runtimeID: entry.objectID,
                    name: entry.name,
                    providerID: entry.providerID,
                    nodeID: Self.nodeID(of: entry)
                )
            }
            .sorted { ($0.runtimeID.uuidString, $0.providerID) < ($1.runtimeID.uuidString, $1.providerID) }
    }

    /// Runs an identified Turn. Supplying a stable id enables serve-lifetime
    /// deduplication; `nil` preserves the non-idempotent request shape.
    public func turn(
        message: String,
        timelineID: UUID,
        clientTurnID: String?,
        providerID: String? = nil,
        expectedOptions: [String: GnosticJSONValue]? = nil
    ) async throws -> TurnResult {
        let turns = try connectedTurns()
        var request = TurnRequest(message: message, timelineID: timelineID, clientTurnID: clientTurnID)
        request.expectedOptions = expectedOptions
        return try await tracked(providerID, isTurn: true) { [request] in
            try await turns.run(request, providerID: providerID)
        }
    }

    /// Sends an explicit cancellation for one identified Timeline Turn.
    public func cancelTurn(
        timelineID: UUID,
        clientTurnID: String,
        providerID: String
    ) async throws -> Bool {
        let turns = try connectedTurns()
        return try await tracked(providerID, isTurn: true) {
            try await turns.cancel(
                timelineID: timelineID,
                clientTurnID: clientTurnID,
                providerID: providerID
            )
        }
    }

    /// Sends a cancellation without a wait for the answer. ``stop()`` waits for it.
    func requestCancellation(
        timelineID: UUID, clientTurnID: String, providerID: String, onFailure: @escaping @MainActor () -> Void
    ) {
        let id = UUID()
        cancellations[id] = Task { @MainActor in
            defer { cancellations[id] = nil }
            do {
                _ = try await cancelTurn(timelineID: timelineID, clientTurnID: clientTurnID, providerID: providerID)
            } catch { onFailure() }
        }
    }

    /// Reads bounded identified-turn updates retained by the serve runtime.
    /// ACP adapters use this operation to replay updates after a stdio or
    /// broker reconnect without re-running the Timeline turn.
    public func replay(
        timelineID: UUID,
        clientTurnID: String,
        message: String? = nil,
        afterSequence: Int = 0,
        providerID: String? = nil
    ) async throws -> TurnReplay {
        let turns = try connectedTurns()
        return try await tracked(providerID, isTurn: true) {
            try await turns.replay(
                timelineID: timelineID,
                clientTurnID: clientTurnID,
                message: message,
                afterSequence: afterSequence,
                providerID: providerID
            )
        }
    }

    /// Streams the live updates for one identified Turn until its terminal
    /// update. The stream throws when observation is lost, which does not mean
    /// the Turn ended (see ``GnosticTurnClient/updates(for:timelineID:providerID:)``).
    public func turnUpdates(
        for clientTurnID: String,
        timelineID: UUID,
        providerID: String
    ) async throws -> AsyncThrowingStream<TurnUpdate, any Error> {
        try await connectedTurns().updates(for: clientTurnID, timelineID: timelineID, providerID: providerID)
    }

    public func respondToPermission(_ permission: TurnPermissionResponse, providerID: String) throws {
        try connectedTurns().respond(to: permission, providerID: providerID)
    }

    /// Reads a Timeline's attachment state from the given provider.
    public func timelineStatus(timelineID: UUID, providerID: String? = nil) async throws -> TimelineStatus {
        let timelines = try connectedTimelines()
        return try await tracked(providerID, isTurn: false) {
            try await timelines.status(timelineID: timelineID, providerID: providerID)
        }
    }

    /// Creates a new Timeline for the selected Runtime instance.
    public func createTimeline(
        title: String,
        runtimeID: UUID,
        providerID: String? = nil
    ) async throws -> TimelineStatus {
        let timelines = try connectedTimelines()
        return try await tracked(providerID, isTurn: false) {
            try await timelines.create(title: title, runtimeInstanceID: runtimeID, providerID: providerID)
        }
    }

    func createTimeline(
        title: String,
        runtimeID: UUID,
        project: Project?,
        providerID: String
    ) async throws -> TimelineStatus {
        let timelines = try connectedTimelines()
        var isRequested = false
        do {
            return try await tracked(providerID, isTurn: false) {
                if project != nil {
                    // Pre-D40 Nodes ignore the Project field and create a scratch
                    // Timeline. Probe the same provider before any write. The Node
                    // still authorizes the path at creation.
                    do {
                        _ = try await timelines.projectRoots(runtimeInstanceID: runtimeID, providerID: providerID)
                    } catch GnosticClientError.callFailed("callTimedOut", _, _, _),
                        GnosticClientError.callFailed("unsupportedOperation", _, _, _) {
                        throw JSONRPCMethodError.invalidState(
                            "Could not confirm Project selection support. No Timeline create request was sent."
                        )
                    }
                }
                try Task.checkCancellation()
                isRequested = true
                do {
                    return try await timelines.create(
                        title: title, runtimeInstanceID: runtimeID, project: project, providerID: providerID
                    )
                } catch GnosticClientError.callFailed("callTimedOut", _, _, _) {
                    throw JSONRPCMethodError.invalidState(
                        "Timeline creation timed out. The Timeline may already exist. Check before retrying."
                    )
                }
            }
        } catch let RemoteTurnClientError.providerOffline(id) where isRequested {
            throw RemoteTurnClientError.timelineCreationInterrupted(id)
        }
    }

    /// Selects one compatible Runtime advertisement; Timeline creation happens separately.
    public func selectRuntime(
        id runtimeID: UUID? = nil,
        providerID: String? = nil,
        nodeID: UUID? = nil
    ) async throws -> DiscoveredRuntimeInstance {
        try await session.discover()
        let entries = await session.networkObjects(includeIncompatible: true)
        runtimeDiscoveryDiagnostics = Self.discoverySummary(entries)
        return try Self.selectCandidate(
            from: Self.discoveredRuntimes(from: entries.filter(\.isProtocolCompatible)),
            id: runtimeID,
            providerID: providerID,
            nodeID: nodeID
        )
    }

    /// The catalog may already have replaced a provider before the separate
    /// eviction monitor has observed the change. Refresh only on a cache miss.
    func promptRuntime(id: UUID, nodeID: UUID) async throws -> DiscoveredRuntimeInstance? {
        let entries = await currentCatalog()
        if let current = Self.promptCandidate(
            from: Self.discoveredRuntimes(from: entries), id: id, nodeID: nodeID, evicted: offlineProviders
        ) { return current }
        try await session.discover()
        let refreshed = await currentCatalog()
        return Self.promptCandidate(
            from: Self.discoveredRuntimes(from: refreshed), id: id, nodeID: nodeID, evicted: offlineProviders
        )
    }

    static func promptCandidate(
        from candidates: [DiscoveredRuntimeInstance], id: UUID, nodeID: UUID, evicted: Set<String>
    ) -> DiscoveredRuntimeInstance? {
        try? selectCandidate(
            from: candidates.filter { !evicted.contains($0.providerID.lowercased()) }, id: id, nodeID: nodeID
        )
    }

    static func discoverySummary(_ entries: [NetworkCatalogEntry]) -> String {
        let entryLimit = 8
        let fieldLimit = 64
        let objectTypes = Dictionary(grouping: entries.prefix(entryLimit), by: \.objectType)
            .map { "\(safeDiagnosticField($0.key, limit: fieldLimit)):\($0.value.count)" }
            .sorted()
            .joined(separator: ",")
        let runtimeCount = entries.reduce(into: 0) { count, entry in
            if entry.objectType == GnosticObjectType.runtimeInstance { count += 1 }
        }
        let runtimeEntries = entries.lazy.filter { $0.objectType == GnosticObjectType.runtimeInstance }
        let summaries = runtimeEntries.prefix(entryLimit).map { entry in
            let kind: String
            if case let .string(raw)? = entry.knownProperties["runtimeKind"] {
                kind = safeDiagnosticField(raw, limit: fieldLimit)
            } else {
                kind = "missing"
            }
            let node = Self.nodeID(of: entry)?.uuidString.lowercased() ?? "missing"
            let protocolMajor = entry.protocolMajor.map { String($0) } ?? "missing"
            let capabilityCount: Int
            if case let .object(capabilities)? = entry.knownProperties["rawCapabilities"] {
                capabilityCount = capabilities.count
            } else {
                capabilityCount = 0
            }
            let capabilityCountText = capabilityCount > 999 ? "999+" : String(capabilityCount)
            return "id=\(entry.objectID.uuidString.lowercased()),provider=\(safeDiagnosticField(entry.providerID, limit: fieldLimit)),node=\(node),kind=\(kind),protocol=\(protocolMajor),capabilityCount=\(capabilityCountText),compatible=\(entry.isProtocolCompatible)"
        }
        let omittedEntries = max(0, entries.count - entryLimit)
        let omittedRuntimes = max(0, runtimeCount - entryLimit)
        let summary = "catalogObjectTypes=[\(objectTypes)]; catalogRuntimes=[\(summaries.joined(separator: "; "))]; omittedEntries=\(omittedEntries); omittedRuntimes=\(omittedRuntimes)\(omittedEntries > 0 || omittedRuntimes > 0 ? "; truncated=true" : "")"
        guard summary.count > 1_024 else { return summary }
        return String(summary.prefix(1_008)) + "; truncated=true"
    }

    static func discoveryFailureDescription(error: Error, diagnostics: String) -> String {
        let message = safeDiagnosticField(error.localizedDescription, limit: 256)
        let details = safeDiagnosticField(diagnostics, limit: 1_024)
        let response = "\(message) Discovery details: \(details)"
        guard response.count <= 1_320 else {
            return String(response.prefix(1_304)) + "; truncated=true"
        }
        return response
    }

    private static func safeDiagnosticField(_ value: String, limit: Int) -> String {
        var scalars = value.unicodeScalars.makeIterator()
        var characters: [Character] = []
        characters.reserveCapacity(limit)
        while characters.count < limit, let scalar = scalars.next() {
            characters.append(CharacterSet.controlCharacters.contains(scalar) ? " " : Character(scalar))
        }
        let truncated = scalars.next() != nil
        return String(characters) + (truncated ? "…" : "")
    }

    static func selectCandidate(
        from candidates: [DiscoveredRuntimeInstance],
        id runtimeID: UUID? = nil,
        providerID: String? = nil,
        nodeID: UUID? = nil
    ) throws -> DiscoveredRuntimeInstance {
        if runtimeID != nil || providerID != nil || nodeID != nil {
            let matches = candidates.filter {
                (runtimeID == nil || $0.runtimeID == runtimeID)
                    && (providerID == nil || $0.providerID.lowercased() == providerID?.lowercased())
                    && (nodeID == nil || $0.nodeID == nodeID)
            }
            guard let candidate = matches.first else {
                if let nodeID, candidates.contains(where: { runtimeID == nil || $0.runtimeID == runtimeID }) {
                    throw RemoteTurnClientError.nodeUnavailable(nodeID)
                }
                if let runtimeID { throw RemoteTurnClientError.runtimeUnavailable(runtimeID) }
                throw RemoteTurnClientError.providerUnavailable(providerID ?? "")
            }
            guard matches.count == 1 else { throw RemoteTurnClientError.ambiguousRuntime }
            return candidate
        }
        guard !candidates.isEmpty else { throw RemoteTurnClientError.noRuntime }
        guard candidates.count == 1 else {
            throw RemoteTurnClientError.ambiguousRuntime
        }
        return candidates[0]
    }

    /// Refreshes discovery once and returns a snapshot that answers Timeline
    /// presence for any number of identifiers.
    ///
    /// ACP reconciles a durable session registry against the live environment,
    /// so it needs one catalog refresh for the whole registry rather than one
    /// per record.
    public func timelinePresenceSnapshot() async -> TimelinePresenceSnapshot {
        let entries = await listNetworkObjects()
        var providersByTimeline: [UUID: Set<String>] = [:]
        for entry in entries where entry.objectType == GnosticObjectType.timeline {
            providersByTimeline[entry.objectID, default: []].insert(entry.providerID)
        }
        var providersByNode: [UUID: Set<String>] = [:]
        for entry in entries where entry.objectType == GnosticObjectType.runtimeInstance {
            guard let nodeID = Self.nodeID(of: entry) else { continue }
            providersByNode[nodeID, default: []].insert(entry.providerID)
        }
        return TimelinePresenceSnapshot(providersByTimeline: providersByTimeline, providersByNode: providersByNode)
    }

    /// Reads the stable serving node identity from a catalog entry.
    public nonisolated static func nodeID(of entry: NetworkCatalogEntry) -> UUID? {
        guard case let .string(raw) = entry.knownProperties["nodeID"] else { return nil }
        return UUID(uuidString: raw)
    }

    /// Reports whether a live Node has one Timeline.
    ///
    /// - Parameters:
    ///   - nodeID: The Node that owns the Timeline. Without it, a Timeline that
    ///     is not advertised is ``TimelinePresence/indeterminate``.
    ///   - snapshot: A discovery refresh to reuse, or `nil` for a new one.
    public func timelinePresence(
        of timelineID: UUID, ownedBy nodeID: UUID?, in snapshot: TimelinePresenceSnapshot? = nil
    ) async -> TimelinePresence {
        var silent: Set<String> = []
        return await timelinePresence(of: timelineID, ownedBy: nodeID, in: snapshot, silentProviders: &silent)
    }

    /// - Parameter silentProviders: The providers that did not answer an earlier
    ///   call in time. They are not asked again, so that one of them delays a check
    ///   of many Timelines only once.
    func timelinePresence(
        of timelineID: UUID, ownedBy nodeID: UUID?, in snapshot: TimelinePresenceSnapshot?,
        silentProviders: inout Set<String>
    ) async -> TimelinePresence {
        let snapshot = if let snapshot { snapshot } else { await timelinePresenceSnapshot() }
        if let advertised = snapshot.advertisedPresence(of: timelineID) { return advertised }
        // After a restart, a Node can have an old provider that does not answer.
        // Only the answer of every provider shows that the Timeline is gone.
        let providers = snapshot.providers(of: nodeID)
        var missing = 0
        for providerID in providers.sorted() where !silentProviders.contains(providerID) {
            do {
                _ = try await timelineStatus(timelineID: timelineID, providerID: providerID)
                return .present(providerID: providerID)
            } catch let GnosticClientError.callFailed(reasonCode, _, _, _) where reasonCode == "missingTimeline" {
                missing += 1
            } catch {
                if Self.gaveNoAnswer(error) { silentProviders.insert(providerID) }
            }
        }
        // A provider that did not answer earlier can be gone from the snapshot by
        // now. It still proves nothing.
        return silentProviders.isEmpty && missing > 0 && missing == providers.count ? .absent : .indeterminate
    }

    /// Whether a Timeline call failed because its provider did not answer in time
    /// or left before it answered.
    static func gaveNoAnswer(_ error: any Error) -> Bool {
        if case RemoteTurnClientError.providerOffline = error { return true }
        if case GnosticClientError.callFailed("callTimedOut", _, _, _) = error { return true }
        return false
    }

    private func connectedTurns() throws -> GnosticTurnClient {
        guard let turns else { throw RemoteTurnClientError.brokerUnreachable("not connected") }
        return turns
    }

    private func connectedTimelines() throws -> GnosticTimelineClient {
        guard let timelines else { throw RemoteTurnClientError.brokerUnreachable("not connected") }
        return timelines
    }

    /// Runs one provider-addressed operation so a provider eviction cancels it
    /// and reports ``RemoteTurnClientError/providerOffline(_:)``.
    ///
    /// - Parameter isTurn: Whether the operation is a Turn call. See ``remoteError(_:ofTurn:)``.
    func tracked<Value: Sendable>(
        _ providerID: String?,
        isTurn: Bool,
        _ operation: @escaping @MainActor () async throws -> Value
    ) async throws -> Value {
        if let providerID, offlineProviders.contains(providerID.lowercased()) {
            _ = await currentCatalog()
        }
        try ensureProviderOnline(providerID)
        let task = Task { @MainActor in try await operation() }
        var wasEvicted = false
        let normalized = providerID?.lowercased()
        let callID = UUID()
        if let normalized {
            inFlightCalls[normalized, default: [:]][callID] = {
                wasEvicted = true
                task.cancel()
            }
        }
        defer {
            if let normalized {
                inFlightCalls[normalized]?[callID] = nil
                if inFlightCalls[normalized]?.isEmpty == true {
                    inFlightCalls[normalized] = nil
                }
            }
        }
        do {
            return try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
        } catch {
            // A provider eviction cancels this call. Report the typed offline
            // error instead of the generic cancellation it produces, also when
            // the provider is back already.
            if wasEvicted, let providerID { throw RemoteTurnClientError.providerOffline(providerID) }
            try ensureProviderOnline(providerID)
            // The Turn client watches for the same loss and can see it first.
            // A Node that rejects a call sends a message, so it has none here.
            if isTurn, case GnosticClientError.callFailed("providerOffline", _, _, nil) = error, let providerID {
                throw RemoteTurnClientError.providerOffline(providerID)
            }
            throw Self.remoteError(error, ofTurn: isTurn)
        }
    }

    /// Maps the public client failures onto the ACP error vocabulary. Serve
    /// rejections and transport failures keep their public client error.
    ///
    /// - Parameter ofTurn: Whether a Turn call failed. A Node uses some reason codes,
    ///   such as `projectUnavailable`, for Turns and for Timeline calls. Only the
    ///   Timeline call has an ACP error of its own for them.
    static func remoteError(_ error: any Error, ofTurn: Bool) -> any Error {
        switch error {
        case let error as GnosticClientError:
            switch error {
            case let .runtimeInstanceUnavailable(id): RemoteTurnClientError.runtimeUnavailable(id)
            case .runtimeInstanceAmbiguous: RemoteTurnClientError.ambiguousRuntime
            case let .timelineUnavailable(id): RemoteTurnClientError.timelineUnavailable(id)
            case let .timelineAmbiguous(id): RemoteTurnClientError.timelineAmbiguous(id)
            case .providerMismatch: RemoteTurnClientError.providerMismatch
            case let .callFailed(reasonCode, _, _, _):
                (ofTurn ? turnRejection(reasonCode) : timelineRejection(reasonCode)) ?? error
            default: error
            }
        case let error as GnosticWirePayload.Error:
            if case .tooLarge = error { RemoteTurnClientError.promptTooLarge } else { error }
        default:
            error
        }
    }

    private static func turnRejection(_ reasonCode: String) -> (any Error)? {
        switch reasonCode {
        case "promptTooLarge": RemoteTurnClientError.promptTooLarge
        case "timelineBusy": RemoteTurnClientError.timelineBusy
        case "insertionUnknown": RemoteTurnClientError.insertionUnknown
        case "timelineQuarantined": RemoteTurnClientError.timelineQuarantined
        case "sessionOptionsChanged": RemoteTurnClientError.sessionOptionsChanged
        case "sessionOptionsUnknown": RemoteTurnClientError.sessionOptionsUnknown
        default: nil
        }
    }

    private static func timelineRejection(_ reasonCode: String) -> (any Error)? {
        switch reasonCode {
        case "projectInvalid": ProjectSelectionError.invalid
        case "projectNotAllowed": ProjectSelectionError.notAllowed
        case "projectUnavailable": ProjectSelectionError.unavailable
        case "capabilityUnavailable":
            JSONRPCMethodError.invalidState("The Runtime does not support this Timeline operation.")
        default: nil
        }
    }
}

extension RemoteTurnClient {
    func sessionConfigNotices() async throws -> AsyncStream<(String, SessionConfigNotice)> {
        try await connectedTimelines().sessionConfigNotices()
    }

    func sessionConfig(
        _ target: SessionConfigTarget, providerID: String, change: SessionConfigChange? = nil, revision: UInt64? = nil
    ) async throws -> SessionConfigSnapshot {
        let timelines = try connectedTimelines()
        do {
            return try await tracked(providerID, isTurn: false) {
                try await timelines.sessionConfig(target, providerID: providerID, change: change, revision: revision)
            }
        } catch let GnosticClientError.callFailed(reason, _, _, message) {
            let prefix = "runtimeConfigRejected."
            if reason.hasPrefix(prefix), let code = Int(reason.dropFirst(prefix.count)) {
                throw SessionConfigError.rejected(code: code, message: message ?? "The Runtime refused the Session option.")
            }
            switch reason {
            case "timelineBusy": throw RemoteTurnClientError.timelineBusy
            case "invalidOption": throw JSONRPCMethodError.invalidParams(message ?? "Unsupported Session option.")
            default: throw JSONRPCMethodError.invalidState(message ?? "The Node did not confirm the Session options. The outcome is unknown.")
            }
        } catch RemoteTurnClientError.promptTooLarge {
            throw JSONRPCMethodError.invalidParams("The Session configuration request exceeds the wire limit.")
        }
    }
}
