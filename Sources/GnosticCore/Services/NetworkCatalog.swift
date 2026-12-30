// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import Foundation
import GnosticProtocol

public actor NetworkCatalog {
    private static let anonymousProviderID = "<unknown-provider>"
    private static let corePropertyNames: Set<String> = [
        "objectId", "coreType", "objectType", "name", "externalId", "parentObjectId", "locationId", "isDeactivated",
    ]
    private static let knownPropertyNames: [String: Set<String>] = [
        GnosticObjectType.runtimeInstance: ["protocolMajor", "runtimeID", "nodeID", "runtimeKind", "runtimeVersion", "launchFingerprint", "health", "rawCapabilities"],
        GnosticObjectType.timeline: ["protocolMajor", "title", "isArchived", "isPrivate", "runtimeInstanceID", "attachedWorkspaceIDs", "nodeID", "createdAt", "updatedAt"],
        GnosticObjectType.workspace: ["protocolMajor", "uri", "isAvailable", "trustLevel", "status", "effectiveStatus", "tools", "toolsComplete", "createdAt"],
        GnosticObjectType.workspaceTool: ["protocolMajor", "workspaceID", "toolID", "toolName", "toolDescription", "parametersSchema", "usageExample", "requiresPermission", "page"],
    ]

    private enum PresenceObservation {
        case untracked
        /// This clock stops while the machine sleeps, as Axoloty's lease clock
        /// does. A sleep must not make live peers look lost.
        case provisional(receivedAt: SuspendingClock.Instant)
        case leased(receivedAt: SuspendingClock.Instant)

        var tracksLease: Bool {
            switch self {
            case .untracked: false
            case .provisional, .leased: true
            }
        }
    }

    /// A full sample covers both existing records and advertisements still
    /// queued for delivery. Only the first free sample ends that interval.
    private enum ZenohTablePressure {
        case none
        case full
        case ended(at: SuspendingClock.Instant)

        func affects(_ receivedAt: SuspendingClock.Instant) -> Bool {
            switch self {
            case .none: false
            case .full: true
            case let .ended(at): receivedAt <= at
            }
        }
    }

    private enum ObjectPresence<Entry, Instant: Comparable> {
        case brokerTracked(Entry)
        case provisional(Entry, until: Instant)
        case leased(Entry)

        var entry: Entry {
            switch self {
            case let .brokerTracked(entry), let .provisional(entry, _), let .leased(entry):
                entry
            }
        }

        // Untracked updates replace the payload while retaining earlier lease
        // evidence. Resolve cannot take expiry authority back from Axoloty.
        func observing(_ next: Self) -> Self {
            switch next {
            case .leased:
                next
            case let .provisional(entry, _):
                switch self {
                case .leased: .leased(entry)
                case .brokerTracked, .provisional: next
                }
            case let .brokerTracked(entry):
                switch self {
                case .leased: .leased(entry)
                case let .provisional(_, deadline): .provisional(entry, until: deadline)
                case .brokerTracked: next
                }
            }
        }

        func provisionalExpired(at now: Instant) -> Bool {
            guard case let .provisional(_, until: deadline) = self else { return false }
            return deadline <= now
        }
    }

    private enum PresenceLoss {
        case objectsWithdrawn(providerID: String, objectIDs: [UUID])
        case leasesExpired(providerID: String, objectIDs: [UUID])
        case providerIdentityLost(String)
        case provisionalDeadline(SuspendingClock.Instant)
        case transportLost
    }

    private typealias Presence = ObjectPresence<NetworkCatalogEntry, SuspendingClock.Instant>
    private var records: [UUID: [String: Presence]] = [:]
    /// Providers reported as lost by an expiry. The lease of their identity can
    /// run out later and must not report the same loss again.
    private var providersLostByExpiry: [String: SuspendingClock.Instant] = [:]
    /// A Resolve or tracked advertisement can overtake the first untracked
    /// advertisement. Remember the newest evidence even before arming expiry.
    private struct ProviderEvidence {
        var deadline: SuspendingClock.Instant
        var armed: Bool
    }
    private var providerEvidence: [String: ProviderEvidence] = [:]
    private var zenohTablePressure = ZenohTablePressure.none
    private var lastTransportLoss: SuspendingClock.Instant?
    private static let lease = Duration.milliseconds(Int64(CommunicationManager.zenohLeaseMS))
    private var workspaceTools: [UUID: [String: [String: GnosticWorkspaceTool]]] = [:]
    private var completeWorkspaceToolCatalogs: [UUID: Set<String>] = [:]
    private var workspaceToolCatalogEpochs: [UUID: [String: UInt64]] = [:]
    private struct WorkspaceKey: Hashable {
        let id: UUID
        let provider: String
    }
    private var workspaceGeneration: UInt64 = 0
    private var workspaceAdvertisementGenerations: [WorkspaceKey: UInt64] = [:]
    private var withdrawnWorkspaces: [WorkspaceKey: UInt64] = [:]
    private var workspaceProviderLosses: [String: UInt64] = [:]
    private var oldestSafeSweep: UInt64 = 0
    private var workspaceToolOwners: [UUID: (workspaceID: UUID, providerID: String, toolID: String)] = [:]
    private struct EvictionObserver {
        let providerID: String?
        let continuation: AsyncStream<String>.Continuation
    }

    private var providerEvictionContinuations: [UUID: EvictionObserver] = [:]
    private var changeContinuations: [UUID: AsyncStream<NetworkCatalogChange>.Continuation] = [:]

    /// Creates an empty catalog.
    public init() {}

    /// Observes catalog advertisements, deadvertisements and provider evictions.
    /// An unchanged Zenoh refresh renews presence without emitting a change.
    ///
    /// The stream is latest-biased and bounded at 64 pending changes; slow
    /// observers drop the oldest pending change instead of stalling ingest.
    /// It does not end with the catalog, so callers cancel their iteration at
    /// shutdown.
    ///
    /// - Returns: A stream of catalog changes in ingest order.
    public func changes() -> AsyncStream<NetworkCatalogChange> {
        let pair = AsyncStream<NetworkCatalogChange>.makeStream(bufferingPolicy: .bufferingNewest(64))
        let id = UUID()
        changeContinuations[id] = pair.continuation
        pair.continuation.onTermination = { [weak self] _ in
            Task { await self?.removeChangeContinuation(id) }
        }
        return pair.stream
    }

    private func removeChangeContinuation(_ id: UUID) {
        changeContinuations[id] = nil
    }

    private func emitChange(_ change: NetworkCatalogChange) {
        for continuation in changeContinuations.values {
            continuation.yield(change)
        }
    }

    /// Observes providers that left the network or were lost.
    ///
    /// The stream yields the provider identity when an identity deadvertisement,
    /// the expiry of its last record, or the loss of this client's own connection
    /// removes that provider's catalog state. It does not end with the catalog;
    /// callers cancel their iteration at shutdown.
    public func providerEvictionStream() -> AsyncStream<String> {
        providerEvictionStream(for: nil)
    }

    // An addressed operation needs only the first loss of its provider.
    // Filter before buffering so a mass expiry cannot displace that loss.
    package func providerEvictionStream(for providerID: String?) -> AsyncStream<String> {
        let pair = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(providerID == nil ? 16 : 1))
        let id = UUID()
        providerEvictionContinuations[id] = EvictionObserver(
            providerID: providerID?.lowercased(), continuation: pair.continuation
        )
        pair.continuation.onTermination = { [weak self] _ in
            Task { await self?.removeProviderEvictionContinuation(id) }
        }
        return pair.stream
    }

    private func removeProviderEvictionContinuation(_ id: UUID) {
        providerEvictionContinuations[id] = nil
    }

    /// Ingests an advertisement or readvertisement for a supported Gnostic object type.
    ///
    /// - Parameter event: The immutable Axoloty advertisement snapshot.
    public func ingest(_ event: AdvertiseEventSnapshot) {
        ingestAdvertisement(event, isLiveAdvertisement: true)
    }

    func ingestLeasedAdvertisement(_ event: AdvertiseEventSnapshot, receivedAt: SuspendingClock.Instant = .now) {
        if let lastTransportLoss, receivedAt < lastTransportLoss { return }
        ingestAdvertisement(event, isLiveAdvertisement: true, observation: .leased(receivedAt: receivedAt))
    }

    private func ingestAdvertisement(
        _ event: AdvertiseEventSnapshot, isLiveAdvertisement: Bool, observation: PresenceObservation = .untracked
    ) {
        let snapshot = event.object
        guard GnosticObjectType.isSupported(snapshot.objectType),
              let objectID = UUID(uuidString: snapshot.objectId) else {
            return
        }

        let providerID = event.sourceId ?? Self.anonymousProviderID
        if let existing = records[objectID]?[providerID]?.entry,
           Self.isMetadataOnly(snapshot), existing.isProtocolCompatible {
            // Keep the full projection while still accepting lease evidence
            // from a metadata-only advertisement.
            retain(existing, observedAs: observation)
            return
        }
        let knownProperties = knownProperties(from: snapshot)
        let dynamicProperties = dynamicProperties(from: snapshot)
        if snapshot.objectType != GnosticObjectType.workspace,
           records[objectID]?[providerID]?.entry.objectType == GnosticObjectType.workspace {
            forgetWorkspace(objectID, providerID: providerID)
            removeWorkspaceToolPages(workspaceID: objectID, providerID: providerID)
        }
        if snapshot.objectType == GnosticObjectType.workspace {
            let key = WorkspaceKey(id: objectID, provider: providerID.lowercased())
            // Resolve retains the cutoff for a live record across history compaction.
            // Only a live advertisement supersedes other in-flight replies.
            if isLiveAdvertisement { workspaceGeneration += 1 }
            workspaceAdvertisementGenerations[key] = isLiveAdvertisement ? workspaceGeneration : workspaceCutoff(for: key)
            withdrawnWorkspaces[key] = nil
        }
        if observation.tracksLease, let existing = records[objectID]?[providerID]?.entry,
           existing.objectType == snapshot.objectType, existing.name == snapshot.name,
           existing.knownProperties == knownProperties, existing.dynamicProperties == dynamicProperties {
            retain(existing, observedAs: observation)
            return // Refresh evidence without a catalog change or loss of Workspace tools.
        }
        if snapshot.objectType == GnosticObjectType.workspace {
            advanceWorkspaceToolCatalogGeneration(workspaceID: objectID, providerID: providerID)
            removeWorkspaceToolPages(workspaceID: objectID, providerID: providerID)
            completeWorkspaceToolCatalogs[objectID]?.remove(providerID)
            if completeWorkspaceToolCatalogs[objectID]?.isEmpty == true {
                completeWorkspaceToolCatalogs[objectID] = nil
            }
        }
        let protocolMajor = Self.protocolMajor(from: snapshot)
        let isProtocolCompatible = GnosticProtocol.isCompatible(protocolMajor)
        let toolObject = workspaceToolObject(from: snapshot)
        let workspaceTool = toolObject?.tool
        if let toolObject, let workspaceTool {
            workspaceTools[toolObject.workspaceID, default: [:]][providerID, default: [:]][workspaceTool.id] = workspaceTool
            workspaceToolOwners[objectID] = (toolObject.workspaceID, providerID, workspaceTool.id)
        }
        let workspace = workspaceDescriptor(from: snapshot, id: objectID, providerID: providerID)
        let effectiveStatus = !isProtocolCompatible && snapshot.objectType == GnosticObjectType.workspace
            ? .unsupported
            : workspace?.effectiveStatus
            ?? (snapshot.objectType == GnosticObjectType.workspace ? .unsupported : nil)
        let entry = NetworkCatalogEntry(
            objectID: objectID,
            objectType: snapshot.objectType,
            protocolMajor: protocolMajor,
            isProtocolCompatible: isProtocolCompatible,
            providerID: providerID,
            name: snapshot.name,
            knownProperties: knownProperties,
            dynamicProperties: dynamicProperties,
            workspace: workspace,
            effectiveStatus: effectiveStatus,
            workspaceTool: workspaceTool,
            runtimeInstance: runtimeInstanceObject(from: snapshot)?.snapshot,
            timeline: timelineObject(from: snapshot)?.snapshot,
            workspaceToolSnapshot: toolObject?.snapshot
        )
        retain(entry, observedAs: observation)
        emitChange(.advertised(entry))
    }

    private func retain(_ entry: NetworkCatalogEntry, observedAs observation: PresenceObservation) {
        let next: Presence
        switch observation {
        case .untracked:
            next = .brokerTracked(entry)
        case let .provisional(receivedAt):
            next = .provisional(entry, until: receivedAt + Self.lease)
            recordEvidence(from: entry.providerID, at: receivedAt)
        case let .leased(receivedAt):
            next = .leased(entry)
            recordEvidence(from: entry.providerID, at: receivedAt)
        }
        providersLostByExpiry[entry.providerID] = nil
        let previous = records[entry.objectID]?[entry.providerID]
        records[entry.objectID, default: [:]][entry.providerID] = previous?.observing(next) ?? next
    }

    private func recordEvidence(from provider: String, at instant: SuspendingClock.Instant) {
        let deadline = instant + Self.lease
        var evidence = providerEvidence[provider] ?? ProviderEvidence(deadline: deadline, armed: false)
        evidence.deadline = max(evidence.deadline, deadline)
        evidence.armed = evidence.armed || zenohTablePressure.affects(instant)
        providerEvidence[provider] = evidence
    }

    /// Ingests a resolved object returned by an active discover request.
    ///
    /// Resolve responses carry the same immutable object snapshot as an
    /// advertisement, so they share the catalog's provider-scoped projection
    /// and replacement semantics.
    public func ingest(_ event: ResponseEventSnapshot) {
        let snapshots = event.objects ?? event.object.map { [$0] } ?? []
        for snapshot in snapshots {
            let object = Self.hydrateResponseObject(snapshot, from: event.payload)
            ingestAdvertisement(AdvertiseEventSnapshot(sourceId: event.sourceId, object: object), isLiveAdvertisement: false)
        }
    }

    /// Captures live Workspace-advertisement generations before a correlated
    /// Resolve sweep. Axoloty Resolve payloads have no revision field, so a
    /// later-observed live advertisement takes precedence over an older
    /// in-flight snapshot from that sweep.
    struct DiscoverySnapshot: Sendable {
        fileprivate let transportLoss: SuspendingClock.Instant?
        fileprivate let generation: UInt64
    }

    var retainedWorkspaceGenerationCount: Int {
        workspaceToolCatalogEpochs.values.reduce(0) { $0 + $1.count }
            + workspaceAdvertisementGenerations.count + withdrawnWorkspaces.count + workspaceProviderLosses.count
    }

    func workspaceAdvertisementSnapshot() -> DiscoverySnapshot {
        DiscoverySnapshot(transportLoss: lastTransportLoss, generation: workspaceGeneration)
    }

    /// A live advertisement, withdrawal or provider loss takes precedence
    /// over a Workspace reply from an earlier sweep.
    func ingestResolutionResponse(
        _ event: ResponseEventSnapshot,
        startedAt snapshot: DiscoverySnapshot,
        trackZenohPresence: Bool = false
    ) {
        // An explicit Discover can outlive the subscription's refresh task.
        guard snapshot.transportLoss == lastTransportLoss else { return }
        let providerID = event.sourceId ?? Self.anonymousProviderID
        let providerKey = providerID.lowercased()
        let snapshots = event.objects ?? event.object.map { [$0] } ?? []
        for rawSnapshot in snapshots {
            let object = Self.hydrateResponseObject(rawSnapshot, from: event.payload)
            if object.objectType == GnosticObjectType.workspace,
               let workspaceID = UUID(uuidString: object.objectId) {
                let key = WorkspaceKey(id: workspaceID, provider: providerKey)
                guard workspaceCutoff(for: key) <= snapshot.generation else { continue }
            }
            let observation: PresenceObservation = trackZenohPresence ? .provisional(receivedAt: .now) : .untracked
            ingestAdvertisement(
                AdvertiseEventSnapshot(sourceId: providerID, object: object),
                isLiveAdvertisement: false,
                observation: observation
            )
        }
    }

    func workspaceToolCatalogGenerations(id: UUID) -> [String: UInt64] {
        guard let providers = records[id] else { return [:] }
        var generations: [String: UInt64] = [:]
        for record in providers.values where record.entry.objectType == GnosticObjectType.workspace {
            let key = record.entry.providerID.lowercased()
            generations[key] = workspaceToolCatalogEpochs[id]?[key] ?? 0
        }
        return generations
    }

    func ingestWorkspaceToolQueryResponse(
        _ event: ResponseEventSnapshot,
        workspaceID: UUID,
        providerID: String,
        generation: UInt64
    ) -> Bool {
        let providerKey = providerID.lowercased()
        guard (workspaceToolCatalogEpochs[workspaceID]?[providerKey] ?? 0) == generation,
              records[workspaceID]?[providerID]?.entry.objectType == GnosticObjectType.workspace,
              event.sourceId?.caseInsensitiveCompare(providerID) == .orderedSame else { return false }
        let snapshots = event.objects ?? event.object.map { [$0] } ?? []
        let hydrated = snapshots.map { Self.hydrateResponseObject($0, from: event.payload) }
        guard hydrated.allSatisfy({ snapshot in
            guard snapshot.objectType == GnosticObjectType.workspaceTool,
                  let payload = snapshot.payload,
                  let object = try? JSONDecoder().decode(GnosticWorkspaceToolObject.self, from: Data(payload.utf8))
            else { return false }
            return object.workspaceID == workspaceID
        }) else { return false }
        for snapshot in hydrated {
            ingest(AdvertiseEventSnapshot(sourceId: providerID, object: snapshot))
        }
        return true
    }

    /// Ingests a deadvertisement and removes only entries owned by its provider.
    ///
    /// A lifecycle identity deadvertisement names the provider's own identity in
    /// its `objectIds`. That event is not scoped to a discoverable Gnostic
    /// object, so it evicts every catalog entry, workspace tool, and ownership
    /// record for that provider instead of the listed object IDs. A per-object
    /// deadvertisement leaves the rest of the provider's state untouched.
    ///
    /// - Parameter event: The immutable Axoloty deadvertisement snapshot.
    public func ingest(_ event: DeadvertiseEventSnapshot) {
        apply(event) { .objectsWithdrawn(providerID: $0, objectIDs: $1) }
    }

    /// Removes objects whose provider stopped renewing their leases.
    ///
    /// A provider that withdraws its last object can still be online. A
    /// provider whose last lease ran out is lost.
    func ingestLeaseExpiry(_ event: DeadvertiseEventSnapshot, preserving renewed: Set<UUID> = []) {
        if let source = event.sourceId, !renewed.isEmpty,
           event.objectIds.contains(where: { $0.caseInsensitiveCompare(source) == .orderedSame }),
           renewed.contains(where: { id in
               guard let entry = records[id]?[source]?.entry else { return false }
               return entry.objectType != GnosticObjectType.workspaceTool
           }) {
            let stale = records.compactMap { id, providers -> UUID? in
                guard let entry = providers[source]?.entry, !renewed.contains(id),
                      entry.objectType != GnosticObjectType.workspaceTool else { return nil }
                return id
            }
            // Renewed rows keep their live generations. Fence older replies for unseen rows.
            recordWorkspaceLoss(nil, providerID: source)
            withdrawObjects(stale, from: source)
            return
        }
        apply(event) { .leasesExpired(providerID: $0, objectIDs: $1) }
    }

    private func apply(_ event: DeadvertiseEventSnapshot, objectLoss: (String, [UUID]) -> PresenceLoss) {
        let providerID = event.sourceId ?? Self.anonymousProviderID
        if event.objectIds.contains(where: { $0.caseInsensitiveCompare(providerID) == .orderedSame }) {
            apply(.providerIdentityLost(providerID))
        } else {
            apply(objectLoss(providerID, event.objectIds.compactMap(UUID.init(uuidString:))))
        }
    }

    private func withdrawObjects(_ objectIDs: [UUID], from providerID: String) {
        for objectID in objectIDs {
            let wasOwned = records[objectID]?[providerID] != nil
            if !wasOwned {
                // A withdrawal can overtake the first Resolve. It carries no object type.
                recordWorkspaceLoss(objectID, providerID: providerID)
            } else if records[objectID]?[providerID]?.entry.objectType == GnosticObjectType.workspace {
                forgetWorkspace(objectID, providerID: providerID)
                removeWorkspaceToolPages(workspaceID: objectID, providerID: providerID)
                completeWorkspaceToolCatalogs[objectID]?.remove(providerID)
                if completeWorkspaceToolCatalogs[objectID]?.isEmpty == true {
                    completeWorkspaceToolCatalogs[objectID] = nil
                }
                for toolObjectID in Array(workspaceToolOwners.keys)
                    where workspaceToolOwners[toolObjectID]?.workspaceID == objectID
                        && workspaceToolOwners[toolObjectID]?.providerID == providerID {
                    workspaceToolOwners[toolObjectID] = nil
                }
            }
            if workspaceToolOwners[objectID]?.providerID == providerID,
               let owner = workspaceToolOwners.removeValue(forKey: objectID) {
                workspaceTools[owner.workspaceID]?[owner.providerID]?[owner.toolID] = nil
                if workspaceTools[owner.workspaceID]?[owner.providerID]?.isEmpty == true {
                    workspaceTools[owner.workspaceID]?[owner.providerID] = nil
                }
                if workspaceTools[owner.workspaceID]?.isEmpty == true {
                    workspaceTools[owner.workspaceID] = nil
                }
            }
            records[objectID]?[providerID] = nil
            if records[objectID]?.isEmpty == true {
                records[objectID] = nil
            }
            if wasOwned { emitChange(.deadvertised(objectID: objectID, providerID: providerID)) }
        }
    }

    /// Removes provisional Resolve records that never received a leased Advertise.
    func expireZenohResolutions(now: SuspendingClock.Instant = .now, tableFull: Bool = false) {
        if tableFull {
            zenohTablePressure = .full
        } else if case .full = zenohTablePressure {
            zenohTablePressure = .ended(at: now)
        }
        apply(.provisionalDeadline(now))
        guard tableFull || !providerEvidence.isEmpty else { return }
        // The last refresh of an untracked object can take a newly free
        // slot. Tracked refreshes are silent, so use any live advertisement
        // or correlated Resolve from the provider as evidence of life.
        var leased: Set<String> = []
        var provisional: Set<String> = []
        for providers in records.values {
            for (provider, presence) in providers {
                switch presence {
                case .leased: leased.insert(provider)
                case .provisional: provisional.insert(provider)
                case .brokerTracked: break
                }
            }
        }
        // Keep at most one observation per live Zenoh provider. Provisional
        // records alone still expire on their own deadlines.
        providerEvidence = providerEvidence.filter { provider, evidence in
            (evidence.armed || evidence.deadline > now) && (leased.contains(provider) || provisional.contains(provider))
        }
        for provider in leased {
            if let evidence = providerEvidence[provider], evidence.armed {
                if evidence.deadline <= now { expireProvider(provider) }
            } else if tableFull {
                providerEvidence[provider] = ProviderEvidence(deadline: now + Self.lease, armed: true)
            }
        }
    }

    // Transport loss invalidates all peer presence, including tool pages.
    func invalidateRemotePresence() {
        apply(.transportLost)
    }

    private func apply(_ loss: PresenceLoss) {
        switch loss {
        case let .objectsWithdrawn(providerID, objectIDs):
            withdrawObjects(objectIDs, from: providerID)
        case let .leasesExpired(providerID, objectIDs):
            expireObjects(objectIDs, of: providerID)
        case let .providerIdentityLost(providerID):
            recordWorkspaceLoss(nil, providerID: providerID)
            if providersLostByExpiry.removeValue(forKey: providerID) == nil { evictProvider(providerID) }
        case let .provisionalDeadline(now):
            expireProvisionalRecords(at: now)
        case .transportLost:
            zenohTablePressure = .none
            lastTransportLoss = .now
            providerEvidence.removeAll()
            let providers = Set(records.values.flatMap { $0.keys })
                .union(workspaceToolOwners.values.map(\.providerID))
            for provider in providers { evictProvider(provider) }
            workspaceToolCatalogEpochs.removeAll()
            workspaceAdvertisementGenerations.removeAll()
            withdrawnWorkspaces.removeAll()
            workspaceProviderLosses.removeAll()
        }
    }

    private func expireProvisionalRecords(at now: SuspendingClock.Instant) {
        var expiredByProvider: [String: [UUID]] = [:]
        for (objectID, providers) in records {
            for (providerID, record) in providers where record.provisionalExpired(at: now) {
                expiredByProvider[providerID, default: []].append(objectID)
            }
        }
        for (providerID, objectIDs) in expiredByProvider { expireObjects(objectIDs, of: providerID) }
    }

    /// Removes records whose provider gave no sign of life in time. When they
    /// are its last records, the provider itself is lost: a client that has
    /// no identity record for it gets no other signal.
    private func expireObjects(_ objectIDs: [UUID], of providerID: String) {
        let expiredIDs = Set(objectIDs.filter { records[$0]?[providerID] != nil })
        guard !expiredIDs.isEmpty else {
            // Expiry can precede the first Resolve without proving provider loss.
            withdrawObjects(objectIDs, from: providerID)
            return
        }
        // A queried tool has no lease, so it is no sign of life.
        let hasOtherEntries = records.contains { objectID, providers in
            guard let entry = providers[providerID]?.entry else { return false }
            return entry.objectType != GnosticObjectType.workspaceTool && !expiredIDs.contains(objectID)
        }
        if hasOtherEntries {
            withdrawObjects(objectIDs, from: providerID)
        } else {
            expireProvider(providerID)
        }
    }

    private func expireProvider(_ providerID: String) {
        recordWorkspaceLoss(nil, providerID: providerID)
        evictProvider(providerID)
        let now = SuspendingClock.now
        providersLostByExpiry = providersLostByExpiry.filter { now - $0.value <= Self.lease }
        providersLostByExpiry[providerID] = now
    }

    /// Removes every record owned by one provider and notifies observers.
    private func evictProvider(_ providerID: String) {
        providerEvidence[providerID] = nil
        for (workspaceID, providers) in Array(records) where providers[providerID]?.entry.objectType == GnosticObjectType.workspace {
            forgetWorkspace(workspaceID, providerID: providerID)
            removeWorkspaceToolPages(workspaceID: workspaceID, providerID: providerID)
        }
        for objectID in Array(records.keys) where records[objectID]?[providerID] != nil {
            records[objectID]?[providerID] = nil
            if records[objectID]?.isEmpty == true {
                records[objectID] = nil
            }
        }
        for workspaceID in Array(workspaceTools.keys) where workspaceTools[workspaceID]?[providerID] != nil {
            workspaceTools[workspaceID]?[providerID] = nil
            if workspaceTools[workspaceID]?.isEmpty == true {
                workspaceTools[workspaceID] = nil
            }
        }
        for workspaceID in Array(completeWorkspaceToolCatalogs.keys) {
            completeWorkspaceToolCatalogs[workspaceID]?.remove(providerID)
            if completeWorkspaceToolCatalogs[workspaceID]?.isEmpty == true {
                completeWorkspaceToolCatalogs[workspaceID] = nil
            }
        }
        for objectID in Array(workspaceToolOwners.keys) where workspaceToolOwners[objectID]?.providerID == providerID {
            workspaceToolOwners[objectID] = nil
        }
        let normalized = providerID.lowercased()
        for observer in providerEvictionContinuations.values
        where observer.providerID == nil || observer.providerID == normalized {
            observer.continuation.yield(providerID)
        }
        emitChange(.providerEvicted(providerID))
    }

    /// Returns a single provider-scoped object record.
    ///
    /// - Parameters:
    ///   - id: The object identifier.
    ///   - providerID: The provider identity.
    /// - Returns: The retained object record, if present.
    public func object(id: UUID, providerID: String) -> NetworkCatalogEntry? {
        guard let entry = records[id]?[providerID]?.entry else { return nil }
        return mergedWorkspaceEntry(entry)
    }

    /// Returns every currently advertised object, preserving provider scope for inspection.
    public func networkObjects(includeIncompatible: Bool = false) -> [NetworkCatalogEntry] {
        records.values
            .flatMap { $0.values }
            .map { mergedWorkspaceEntry($0.entry) }
            .filter { includeIncompatible || $0.isProtocolCompatible }
            .sorted {
                ($0.objectID.uuidString, $0.providerID) < ($1.objectID.uuidString, $1.providerID)
            }
    }

    /// Returns a workspace descriptor with query-only tools merged into its
    /// compact advertised summary.
    public func workspaceDescriptor(id: UUID, providerID: String) -> NetworkWorkspaceDescriptor? {
        records[id]?[providerID]?.entry.workspace.map { descriptor in
            mergedWorkspaceDescriptor(descriptor, id: id, providerID: providerID)
        }
    }

    /// Records the provider's explicit terminal empty page for its tool query.
    func markWorkspaceToolCatalogComplete(id: UUID, providerID: String, generation: UInt64) -> Bool {
        let providerKey = providerID.lowercased()
        guard records[id]?[providerID]?.entry.workspace != nil,
              (workspaceToolCatalogEpochs[id]?[providerKey] ?? 0) == generation else { return false }
        completeWorkspaceToolCatalogs[id, default: []].insert(providerID)
        return true
    }

    private func advanceWorkspaceToolCatalogGeneration(workspaceID: UUID, providerID: String) {
        let key = providerID.lowercased()
        workspaceGeneration += 1
        workspaceToolCatalogEpochs[workspaceID, default: [:]][key] = workspaceGeneration
    }

    private func workspaceCutoff(for key: WorkspaceKey) -> UInt64 {
        workspaceAdvertisementGenerations[key]
            ?? max(withdrawnWorkspaces[key] ?? oldestSafeSweep, workspaceProviderLosses[key.provider] ?? 0)
    }

    private func forgetWorkspace(_ id: UUID, providerID: String) {
        let key = WorkspaceKey(id: id, provider: providerID.lowercased())
        workspaceToolCatalogEpochs[id]?[key.provider] = nil
        if workspaceToolCatalogEpochs[id]?.isEmpty == true { workspaceToolCatalogEpochs[id] = nil }
        workspaceAdvertisementGenerations[key] = nil
        recordWorkspaceLoss(id, providerID: providerID)
    }

    private func recordWorkspaceLoss(_ id: UUID?, providerID: String) {
        let provider = providerID.lowercased()
        workspaceGeneration += 1
        if let id {
            withdrawnWorkspaces[WorkspaceKey(id: id, provider: provider)] = workspaceGeneration
        } else {
            workspaceProviderLosses[provider] = workspaceGeneration
        }
        // Compact by provider first so one provider's churn cannot invalidate
        // discovery for other providers. Only distinct providers can exhaust that bound.
        let limit = 256
        guard withdrawnWorkspaces.count + workspaceProviderLosses.count > limit else { return }
        for (key, generation) in withdrawnWorkspaces {
            workspaceProviderLosses[key.provider] = max(workspaceProviderLosses[key.provider] ?? 0, generation)
        }
        withdrawnWorkspaces.removeAll(keepingCapacity: true)
        if workspaceProviderLosses.count > limit {
            oldestSafeSweep = workspaceGeneration
            workspaceProviderLosses.removeAll(keepingCapacity: true)
        }
    }

    private func removeWorkspaceToolPages(workspaceID: UUID, providerID: String) {
        workspaceTools[workspaceID]?[providerID] = nil
        if workspaceTools[workspaceID]?.isEmpty == true { workspaceTools[workspaceID] = nil }
        for objectID in Array(workspaceToolOwners.keys)
            where workspaceToolOwners[objectID]?.workspaceID == workspaceID
                && workspaceToolOwners[objectID]?.providerID == providerID {
            workspaceToolOwners[objectID] = nil
            records[objectID]?[providerID] = nil
            if records[objectID]?.isEmpty == true { records[objectID] = nil }
        }
    }

    /// Returns whether a workspace can be attached without ambiguity.
    ///
    /// - Parameter id: The workspace identifier.
    /// - Returns: The workspace attachment status.
    public func workspaceAttachmentStatus(id: UUID) -> WorkspaceAttachmentStatus {
        let workspaceEntries = records[id]?.values.map(\.entry).filter { $0.objectType == GnosticObjectType.workspace } ?? []
        guard !workspaceEntries.isEmpty else { return .unavailable }
        let compatibleEntries = workspaceEntries.filter(\.isProtocolCompatible)
        guard !compatibleEntries.isEmpty else {
            return workspaceEntries.count == 1 ? .unsupported : .ambiguous
        }
        guard compatibleEntries.count == 1, let entry = compatibleEntries.first else { return .ambiguous }
        guard let workspace = entry.workspace else { return .malformed }
        switch workspace.effectiveStatus {
        case .available:
            return .available(providerID: entry.providerID, uri: workspace.uri)
        case .unavailable:
            return .unavailable
        case .unsupported:
            return .unsupported
        }
    }

    /// Whether one currently catalogued Timeline advertisement includes a Workspace attachment.
    /// Ambiguous, incompatible, missing, and archived Timelines fail closed.
    public func isWorkspaceAttached(_ workspaceID: UUID, to timelineID: UUID) -> Bool {
        guard let owner = currentTimelineOwner(id: timelineID) else { return false }
        return Self.attaches(workspaceID, to: owner)
    }

    /// Authorizes one remote Workspace invocation against a single current
    /// catalog state. Caller identity, unique Timeline ownership, and the
    /// Timeline's Workspace attachment are checked synchronously in this actor
    /// turn so lifecycle ingestion cannot replace the owner between checks.
    func authorizesWorkspaceCall(
        sourceID: String,
        workspaceID: UUID,
        to timelineID: UUID
    ) -> Bool {
        guard let callerID = UUID(uuidString: sourceID),
              let owner = currentTimelineOwner(id: timelineID),
              let ownerID = UUID(uuidString: owner.providerID),
              callerID == ownerID,
              Self.attaches(workspaceID, to: owner) else {
            return false
        }
        return true
    }

    private static func attaches(_ workspaceID: UUID, to owner: NetworkCatalogEntry) -> Bool {
        guard case let .array(attached)? = owner.knownProperties["attachedWorkspaceIDs"] else { return false }
        return attached.contains { value in
            guard case let .string(rawID) = value else { return false }
            return UUID(uuidString: rawID) == workspaceID
        }
    }

    /// The provider that currently owns a Timeline, or `nil` when the catalog
    /// has no single compatible, non-archived owner.
    public func timelineOwnerID(id: UUID) -> String? {
        currentTimelineOwner(id: id)?.providerID
    }

    /// The sole compatible, non-archived current advertisement for a Timeline.
    private func currentTimelineOwner(id: UUID) -> NetworkCatalogEntry? {
        guard let candidates = records[id] else { return nil }
        let owners = candidates.values.map(\.entry).filter { $0.objectType == GnosticObjectType.timeline }
        guard owners.count == 1, let owner = owners.first, owner.isProtocolCompatible else { return nil }
        if case .bool(true)? = owner.knownProperties["isArchived"] { return nil }
        return owner
    }

    private func dynamicProperties(from snapshot: CoatyObjectSnapshot) -> [String: NetworkDynamicValue] {
        guard let payload = snapshot.payload,
              let fields = try? JSONDecoder().decode([String: NetworkDynamicValue].self, from: Data(payload.utf8)) else {
            return [:]
        }
        let known = Self.corePropertyNames.union(Self.knownPropertyNames[snapshot.objectType] ?? [])
        return fields.filter { !known.contains($0.key) }
    }

    private static func protocolMajor(from snapshot: CoatyObjectSnapshot) -> Int? {
        guard let payload = snapshot.payload,
              let fields = try? JSONDecoder().decode([String: NetworkDynamicValue].self, from: Data(payload.utf8)) else {
            return nil
        }
        switch fields["protocolMajor"] {
        case let .integer(value): return Int(exactly: value)
        case let .unsignedInteger(value): return value <= UInt64(Int.max) ? Int(value) : nil
        default: return nil
        }
    }

    private static func isMetadataOnly(_ snapshot: CoatyObjectSnapshot) -> Bool {
        guard let payload = snapshot.payload,
              let fields = try? JSONDecoder().decode([String: NetworkDynamicValue].self, from: Data(payload.utf8)) else {
            return true
        }
        return fields.keys.allSatisfy { corePropertyNames.contains($0) }
    }

    private static func hydrateResponseObject(_ snapshot: CoatyObjectSnapshot, from payload: String) -> CoatyObjectSnapshot {
        guard isMetadataOnly(snapshot),
              let envelope = try? JSONDecoder().decode([String: NetworkDynamicValue].self, from: Data(payload.utf8)),
              case let .object(fields) = envelope["object"],
              let objectData = try? JSONEncoder().encode(NetworkDynamicValue.object(fields)),
              let objectPayload = String(data: objectData, encoding: .utf8) else {
            return snapshot
        }
        return snapshot.withPayload(objectPayload)
    }

    private func knownProperties(from snapshot: CoatyObjectSnapshot) -> [String: NetworkDynamicValue] {
        guard let payload = snapshot.payload,
              let fields = try? JSONDecoder().decode([String: NetworkDynamicValue].self, from: Data(payload.utf8)) else {
            return [:]
        }
        let known = Self.knownPropertyNames[snapshot.objectType] ?? []
        return fields.filter { known.contains($0.key) }
    }

    private func workspaceDescriptor(from snapshot: CoatyObjectSnapshot, id: UUID, providerID: String) -> NetworkWorkspaceDescriptor? {
        guard snapshot.objectType == GnosticObjectType.workspace,
              let payload = snapshot.payload,
              let object = try? JSONDecoder().decode(GnosticWorkspaceObject.self, from: Data(payload.utf8)),
              object.objectId.string == id.uuidString.lowercased() else {
            return nil
        }
        return mergedWorkspaceDescriptor(NetworkWorkspaceDescriptor(
            id: id,
            uri: object.uri,
            isAvailable: object.isAvailable,
            trustLevel: object.trustLevel,
            status: object.status,
            effectiveStatus: object.effectiveStatus,
            tools: object.tools,
            toolsComplete: object.toolsComplete,
            createdAt: object.createdAt
        ), id: id, providerID: providerID)
    }

    private func workspaceToolObject(from snapshot: CoatyObjectSnapshot) -> GnosticWorkspaceToolObject? {
        guard snapshot.objectType == GnosticObjectType.workspaceTool,
              let payload = snapshot.payload else { return nil }
        return try? JSONDecoder().decode(GnosticWorkspaceToolObject.self, from: Data(payload.utf8))
    }

    private func runtimeInstanceObject(from snapshot: CoatyObjectSnapshot) -> GnosticRuntimeInstanceObject? {
        guard snapshot.objectType == GnosticObjectType.runtimeInstance,
              let payload = snapshot.payload else { return nil }
        return try? JSONDecoder().decode(GnosticRuntimeInstanceObject.self, from: Data(payload.utf8))
    }

    private func timelineObject(from snapshot: CoatyObjectSnapshot) -> GnosticTimelineObject? {
        guard snapshot.objectType == GnosticObjectType.timeline,
              let payload = snapshot.payload else { return nil }
        return try? JSONDecoder().decode(GnosticTimelineObject.self, from: Data(payload.utf8))
    }

    private func mergedWorkspaceEntry(_ entry: NetworkCatalogEntry) -> NetworkCatalogEntry {
        guard entry.objectType == GnosticObjectType.workspace,
              let workspace = entry.workspace else { return entry }
        return NetworkCatalogEntry(
            objectID: entry.objectID,
            objectType: entry.objectType,
            protocolMajor: entry.protocolMajor,
            isProtocolCompatible: entry.isProtocolCompatible,
            providerID: entry.providerID,
            name: entry.name,
            knownProperties: entry.knownProperties,
            dynamicProperties: entry.dynamicProperties,
            workspace: mergedWorkspaceDescriptor(workspace, id: entry.objectID, providerID: entry.providerID),
            effectiveStatus: entry.effectiveStatus,
            workspaceTool: entry.workspaceTool,
            runtimeInstance: entry.runtimeInstance,
            timeline: entry.timeline,
            workspaceToolSnapshot: entry.workspaceToolSnapshot
        )
    }

    private func mergedWorkspaceDescriptor(_ descriptor: NetworkWorkspaceDescriptor, id: UUID, providerID: String) -> NetworkWorkspaceDescriptor {
        let queried = workspaceTools[id]?[providerID]?.values.sorted { $0.id < $1.id } ?? []
        let known = Set(descriptor.tools.map(\.id))
        return NetworkWorkspaceDescriptor(
            id: descriptor.id,
            uri: descriptor.uri,
            isAvailable: descriptor.isAvailable,
            trustLevel: descriptor.trustLevel,
            status: descriptor.status,
            effectiveStatus: descriptor.effectiveStatus,
            tools: descriptor.tools + queried.filter { !known.contains($0.id) },
            toolsComplete: descriptor.toolsComplete || completeWorkspaceToolCatalogs[id]?.contains(providerID) == true,
            createdAt: descriptor.createdAt
        )
    }
}
