// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import Foundation
import GnosticProtocol
import Logging

/// Materializes a validated node manifest into one transport connection,
/// adapters for each Runtime instance, and complete canonical advertisements.
@MainActor
public final class NodeRuntime {
    public let plan: NodeLaunchPlan
    public var launchPlan: NodeLaunchPlan { plan }
    public let host: String
    public let port: Int
    public let namespace: String
    private let runtimeHost: NodeRuntimeHost
    public var isRunning: Bool { runtimeHost.isRunning }
    /// Canonical domain state. Adapter persistence and network objects are
    /// projections of the records accepted by this actor.
    private let registry: NodeRegistry

    private let adapters: NodeRuntimeAdapters
    private let initialWorkspaceReferences: [UUID: BackendWorkspaceReference]
    private let localWorkspaces: [UUID: any LocalWorkspace]
    private let backendSupervisor: RuntimeBackendSupervisor
    private let turnCoordinator: TurnCoordinator
    private let turnUpdates: TurnUpdateStore
    private let permissionCoordinator: PermissionCoordinator
    private let timelineJournals: TimelineJournalStore?
    private let projectionRelay = NodeProjectionRelay()
    private lazy var workspaceDiscovery = AxolotyWorkspaceDiscovery(
        catalog: runtimeHost.resources.catalog,
        subscription: runtimeHost.resources.subscription,
        communication: runtimeHost.resources.communication
    )
    private lazy var workspaceService = WorkspaceService(
        plan: plan,
        registry: registry,
        discovery: workspaceDiscovery,
        localWorkspaces: localWorkspaces,
        references: initialWorkspaceReferences,
        backendWorkspaceService: runtimeHost.resources.backendWorkspaceService,
        backendProvider: backendSupervisor,
        readvertiseTimeline: { [projectionRelay] timeline in
            projectionRelay.projectTimeline(timeline, replacing: true)
        }
    )
    private lazy var turnService = TurnService(
        registry: registry,
        coordinator: turnCoordinator,
        updates: turnUpdates,
        backendProvider: backendSupervisor,
        remoteRouter: runtimeHost.remoteTurnRouter,
        turnStarts: { [projectionRelay] in await projectionRelay.turnStarts(on: $0) },
        turnEnds: { [projectionRelay] in projectionRelay.turnEnds(on: $0) }
    )
    private lazy var timelineService = TimelineService(
        runtimeInstanceIDs: Set(plan.runtimeInstances.map(\.id)),
        registry: registry,
        backendProvider: backendSupervisor,
        advertise: { [projectionRelay] timeline, replacing in
            projectionRelay.projectTimeline(timeline, replacing: replacing)
        }
    )
    public convenience init(
        plan: NodeLaunchPlan,
        adapters: NodeRuntimeAdapters = .default,
        turnLogURL: URL? = nil,
        turnLogMaxBytes: Int = TurnUpdateStore.defaultMaxJournalBytes,
        timelineStoreDirectory: URL? = nil,
        timelineJournalDirectory: URL? = nil
    ) async throws {
        try await self.init(
            plan: plan,
            adapters: adapters,
            retirementPolicy: .live,
            turnLogURL: turnLogURL,
            turnLogMaxBytes: turnLogMaxBytes,
            timelineStoreDirectory: timelineStoreDirectory,
            timelineJournalDirectory: timelineJournalDirectory
        )
    }

    init(
        plan: NodeLaunchPlan,
        adapters: NodeRuntimeAdapters = .default,
        retirementPolicy: BackendRetirementPolicy,
        turnLogURL: URL? = nil,
        turnLogMaxBytes: Int = TurnUpdateStore.defaultMaxJournalBytes,
        timelineStoreDirectory: URL? = nil,
        timelineJournalDirectory: URL? = nil,
        workspaceLogger: Logger = ServeLogging.makeLogger(label: "\(ServeLogging.subsystem).workspace")
    ) async throws {
        try NodeAssembly.validate(plan, adapters: adapters)
        self.plan = plan
        host = plan.broker.host
        port = plan.broker.port
        namespace = plan.broker.namespace
        self.adapters = adapters
        let nodeJournalDirectory = timelineJournalDirectory.map {
            TimelineJournalStore.nodeDirectory(for: plan.nodeID, in: $0)
        }
        let timelineJournals = nodeJournalDirectory.map(TimelineJournalStore.init(directoryURL:))
        self.timelineJournals = timelineJournals
        let coordinator = RuntimeLifecycleCoordinator()
        let retirementSupervisor = BackendRetirementSupervisor(policy: retirementPolicy)
        let updates = TurnUpdateStore(
            maxJournalBytes: turnLogMaxBytes,
            timelineJournals: timelineJournals
        )
        if let turnLogURL {
            try await updates.enableDurability(at: turnLogURL)
        }
        turnUpdates = updates
        permissionCoordinator = PermissionCoordinator(
            updates: updates,
            unansweredBound: plan.node.permissionTimeoutSeconds.map { .seconds($0) }
                ?? PermissionCoordinator.defaultUnansweredBound
        )
        turnCoordinator = TurnCoordinator(observers: adapters.terminalTurnObservers, ledger: updates)

        let products = try await NodeAssembly.materializeWorkspaces(plan, adapters: adapters)
        initialWorkspaceReferences = products.references
        localWorkspaces = products.workspaces
        let infrastructure = try NodeAssembly.resolveInfrastructure(for: plan, products: products, adapters: adapters)
        let runtimeHost = NodeRuntimeHost(
            lifecycleCoordinator: coordinator,
            resources: infrastructure,
            adapters: adapters,
            turnUpdates: updates,
            permissionCoordinator: permissionCoordinator,
            turnCoordinator: turnCoordinator,
            projectionRelay: projectionRelay
        )
        self.runtimeHost = runtimeHost

        do {
            let products = try await NodeAssembly.buildBackends(
                for: plan,
                adapters: adapters,
                infrastructure: infrastructure,
                permissionCoordinator: permissionCoordinator,
                lifetime: runtimeHost.lifetime,
                projectionRelay: projectionRelay,
                retirementSupervisor: retirementSupervisor,
                runtimeTimelineDirectory: timelineStoreDirectory,
                timelineJournals: timelineJournals,
                logger: workspaceLogger
            )
            registry = products.registry
            backendSupervisor = products.supervisor
            for attachment in products.attachmentCapabilities {
                attachment.capability.bind { [weak self] workspaceID, timelineID in
                    guard let self else { throw NodeRuntimeError.notRunning }
                    try await self.workspaceService.attachFromBackend(
                        workspaceID: workspaceID,
                        timelineID: timelineID,
                        runtimeInstanceID: attachment.runtimeInstanceID,
                        backendLease: attachment.lease
                    )
                }
            }
            backendSupervisor.bind(
                attachWorkspace: { [weak self] workspaceID, timelineID, runtimeInstanceID, backendLease in
                    guard let self else { throw NodeRuntimeError.notRunning }
                    try await self.workspaceService.attachFromBackend(
                        workspaceID: workspaceID,
                        timelineID: timelineID,
                        runtimeInstanceID: runtimeInstanceID,
                        backendLease: backendLease
                    )
                }
            )
        } catch {
            infrastructure.container.shutdown()
            throw error
        }

        let wiring = NodeRuntimeHost.TransportWiring(
            nodeID: plan.nodeID,
            runtimeInstanceObjects: { [weak self] in self?.backendSupervisor.runtimeInstanceObjects ?? [] },
            workspaceReferences: { [weak self] in await self?.workspaceService.publicReferences() ?? [] },
            workspaceAuthorization: { [weak self] sourceID, timelineID, workspaceID in
                guard let self else { return false }
                return await self.authorizesWorkspace(workspaceID, forTimeline: timelineID, sourceID: sourceID)
            },
            workspaceAdmission: { [weak self] sourceID, timelineID, workspaceID in
                guard let self else { return false }
                return await self.admitsWorkspace(workspaceID, forTimeline: timelineID, sourceID: sourceID)
            },
            localWorkspaces: localWorkspaces,
            isAvailable: { [weak self] in self?.isRunning == true },
            operations: self
        )
        runtimeHost.configure(
            registry: registry,
            backendSupervisor: backendSupervisor,
            wiring: wiring,
            refreshUnresolved: { [weak self] in await self?.workspaceService.refreshUnresolved() }
        )
    }

    public convenience init(launchPlan: NodeLaunchPlan, adapters: NodeRuntimeAdapters = .default) async throws {
        try await self.init(plan: launchPlan, adapters: adapters)
    }

    public func start() async throws {
        try await runtimeHost.start()
    }

    public func shutdown() async {
        // A cancelled caller must still drive the host to its disposed
        // boundary; the host owns the actual cleanup and reports completion.
        await withCancellationShield {
            await runtimeHost.shutdown()
        }
    }

    /// Returns the current health slot for a Runtime instance's backend. Health is
    /// intentionally independent from the Gnostic-owned Timeline route.
    public func backendHealth(for runtimeInstanceID: UUID) async -> GnosticRuntimeInstanceHealth {
        backendSupervisor.health(for: runtimeInstanceID)
    }

    /// Returns initialized ACP Runtime metadata from a local process backend.
    /// The snapshot carries raw capabilities, version, and a secret-free launch
    /// fingerprint for local routing decisions or diagnostics.
    public func runtimeInstanceObject(for runtimeInstanceID: UUID) -> GnosticRuntimeInstanceObject? {
        guard let instance = backendSupervisor.runtimeInstanceObject(for: runtimeInstanceID) else { return nil }
        return GnosticRuntimeInstanceObject(
            id: instance.runtimeInstanceID,
            name: instance.name,
            kind: instance.runtimeKind,
            nodeID: plan.nodeID,
            version: instance.runtimeVersion,
            launchFingerprint: instance.launchFingerprint,
            health: instance.health,
            rawCapabilities: instance.rawCapabilities,
            protocolMajor: instance.protocolMajor
        )
    }

    /// The runtime's bounded in-memory accounting, for soak resource tracking.
    ///
    /// - Returns: The retained Turn-ledger counts and their capacities. See
    ///   ``NodeRuntimeMetrics`` for why the ledger is the growth proxy.
    public func metrics() async -> NodeRuntimeMetrics {
        let ledger = await turnCoordinator.retainedStateCounts
        let capacity = await turnCoordinator.retainedCapacity
        let timelines = await turnCoordinator.retainedTimelineCount
        let inFlight = await turnCoordinator.inFlightCount
        return NodeRuntimeMetrics(
            inFlightTurns: inFlight,
            retainedTimelineCount: timelines,
            retainedIdentityCount: ledger.identities,
            retainedCompletedCount: ledger.completed,
            retainedTombstoneCount: ledger.tombstones,
            retainedCompletedBytes: ledger.completedBytes,
            identityCapacity: capacity.identities,
            completedCapacity: capacity.completed
        )
    }

    public func snapshot() async -> NodeRuntimeSnapshot {
        await registry.snapshot()
    }

    /// Returns an internal ownership view with static labels and no payloads.
    func effectSnapshots() async -> [RuntimeEffectSnapshot] {
        await runtimeHost.effectSnapshots()
    }

    /// Returns all host, transport, subscription, and Turn-observation
    /// ownership diagnostics for lifecycle verification.
    func allEffectSnapshots() async -> [RuntimeEffectSnapshot] {
        var snapshots = await runtimeHost.allEffectSnapshots()
        snapshots.append(await turnCoordinator.observationSnapshot())
        return snapshots
    }

    /// Returns the internal terminal-observation ownership view for lifecycle
    /// verification without exposing effect diagnostics as domain state.
    func observationSnapshot() async -> RuntimeEffectSnapshot {
        await turnCoordinator.observationSnapshot()
    }

    /// Returns a payload-free live snapshot for the whole Node.
    ///
    /// This is a read-only projection of canonical runtime state. It never
    /// carries Turn bodies, secrets, or effect details, and it never mutates
    /// the registry, the backend supervisor, or the Turn coordinator.
    func diagnosticsNodeSnapshot() async -> NodeDiagnostics {
        let ascendents = backendSupervisor.identities
            .sorted { $0.id.uuidString < $1.id.uuidString }
            .map { identity in
                DiagnosticsRuntimeInstanceSummary(
                    id: identity.id,
                    name: identity.name,
                    health: backendSupervisor.health(for: identity.id),
                    quarantined: backendSupervisor.isQuarantined(identity.id)
                )
            }
        let timelines = await registry.diagnosticsTimelines()

        let workspaceIDs = await registry.snapshot().workspaceIDs
        let workspaces = await diagnosticsWorkspaceSummaries(ids: workspaceIDs)
        let retained = await turnCoordinator.retainedStateCounts
        let observation = await turnCoordinator.observationSnapshot()
        let turns = DiagnosticsTurnCounters(
            inFlight: await turnCoordinator.inFlightCount,
            completed: retained.completed,
            observationPending: await turnCoordinator.observationPendingCount,
            observationClosed: await turnCoordinator.observationIsClosed
        )
        let observer = DiagnosticsObserverDrain(
            liveObservations: observation.liveEffects.count,
            cleanupFailures: observation.cleanupFailures.count,
            retainedInFlight: retained.identities,
            retainedCompleted: retained.completed,
            retainedTombstones: retained.tombstones
        )
        return NodeDiagnostics(
            nodeID: plan.nodeID,
            label: plan.node.label,
            runtimeInstances: ascendents,
            timelines: timelines,
            workspaces: workspaces,
            turns: turns,
            observer: observer
        )
    }

    /// Returns a payload-free live snapshot for one Runtime instance.
    func diagnosticsRuntimeInstanceSnapshot(_ runtimeInstanceID: UUID) async throws -> RuntimeInstanceDiagnostics {
        guard let identity = backendSupervisor.identities.first(where: { $0.id == runtimeInstanceID }) else {
            throw NodeRuntimeError.unknownRuntimeInstance(runtimeInstanceID)
        }
        let timelines = await registry.diagnosticsTimelines(
            runtimeID: runtimeInstanceID, privateTimelineID: identity.privateTimelineID
        )
        return RuntimeInstanceDiagnostics(
            runtimeInstance: DiagnosticsRuntimeInstanceSummary(
                id: identity.id,
                name: identity.name,
                health: backendSupervisor.health(for: identity.id),
                quarantined: backendSupervisor.isQuarantined(identity.id)
            ),
            description: identity.description,
            timelines: timelines
        )
    }

    /// Returns a payload-free live snapshot for one Timeline.
    func diagnosticsTimelineSnapshot(_ timelineID: UUID) async throws -> TimelineDiagnostics {
        guard let record = await registry.timeline(id: timelineID) else {
            throw NodeRuntimeError.missingTimeline(timelineID)
        }
        let workspaces = await diagnosticsWorkspaceSummaries(ids: record.timeline.attachedWorkspaceIDs)
        let projection = try await timelineJournals?.timelineProjection(for: timelineID)
        let sessionState: DiagnosticsTimelineSessionState?
        switch projection?.latestSession?.state {
        case .live: sessionState = .live
        case .resumable: sessionState = .resumable
        case .lost: sessionState = .lost
        case .ambiguous: sessionState = .ambiguous
        case nil: sessionState = nil
        }
        let sessionRecovery: DiagnosticsTimelineSessionRecovery? = {
            guard let projection else { return nil }
            let contextWasLost = projection.hasLostSession || projection.hasAbandonedSession
            guard sessionState != nil || contextWasLost || projection.hasReplacedUnusedSession else { return nil }
            let message: String?
            if sessionState == .ambiguous {
                message = "The Runtime Session outcome is ambiguous. Gnostic blocks prompts and Session creation for this Timeline."
            } else if sessionState == .live {
                message = "The journal records the Session as last confirmed live. Its current Runtime connection has not been verified."
            } else {
                message = nil
            }
            let disclosure: String?
            if projection.hasAbandonedSession {
                disclosure = projection.hasLostSession
                    ? "An operator abandoned a Session with unknown outcome. Another was lost."
                    : "An operator abandoned a Session. Its execution outcome remains unknown."
            } else if projection.hasLostSession {
                disclosure = message == nil
                    ? "A prior Runtime Session was definitively lost. Gnostic did not reconstruct its context in a replacement Session."
                    : "A prior Runtime Session was lost; its context was not reconstructed."
            } else {
                disclosure = nil
            }
            let replacement = projection.hasReplacedUnusedSession
                ? "A Session that accepted no prompt was replaced; it had no context."
                : nil
            let sentences = [message, disclosure, replacement].compactMap { $0 }
            return DiagnosticsTimelineSessionRecovery(
                state: sessionState,
                contextWasLost: contextWasLost,
                message: sentences.isEmpty ? nil : sentences.joined(separator: " ")
            )
        }()
        let journal: DiagnosticsTimelineJournal?
        switch try await timelineJournals?.journal(for: timelineID).status() {
        case .writable?: journal = DiagnosticsTimelineJournal(state: .writable)
        case .quarantined?:
            journal = DiagnosticsTimelineJournal(
                state: .quarantined, message: TimelineJournalError.quarantinedPublicMessage
            )
        case nil: journal = nil
        }
        return TimelineDiagnostics(
            timeline: DiagnosticsTimelineSummary(
                id: record.id,
                title: record.timeline.title,
                runtimeInstanceID: record.operatorID
            ),
            workspaces: Array(workspaces.prefix(GnosticWirePayload.maximumListItems)),
            sessionRecovery: sessionRecovery,
            journal: journal
        )
    }

    private func diagnosticsWorkspaceSummaries(ids: [UUID]) async -> [DiagnosticsWorkspaceSummary] {
        var summaries: [DiagnosticsWorkspaceSummary] = []
        for id in ids.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard let record = await registry.workspace(id: id) else { continue }
            summaries.append(DiagnosticsWorkspaceSummary(
                id: record.id,
                uri: WorkspaceURILogForm.redacted(record.uri),
                status: GnosticWorkspaceEffectiveStatus(rawValue: record.status.rawValue) ?? .unsupported
            ))
        }
        return summaries
    }

    public func advertisedWorkspaceIDs() -> [UUID] {
        plan.workspaces
            .map(\.id)
            .sorted { $0.uuidString < $1.uuidString }
    }

    public func timeline(id: UUID) async -> RuntimeInstanceTimeline? {
        await registry.timeline(id: id)?.timeline
    }

    /// Returns the current operator of a configured or client-created Timeline.
    public func runtimeInstanceID(forTimeline timelineID: UUID) async -> UUID? {
        await registry.operatorID(forTimeline: timelineID)
    }

    public func selectRuntimeInstance(requested runtimeInstanceID: UUID?) async throws -> UUID {
        try timelineService.selectRuntimeInstance(requested: runtimeInstanceID)
    }

    public func workspaceReference(id: UUID) async -> GnosticWorkspaceReference? {
        guard let reference = await workspaceService.reference(id: id) else { return nil }
        let status = await registry.effectiveWorkspaceStatus(id: id)
            .map { GnosticWorkspaceEffectiveStatus(rawValue: $0.rawValue) ?? .unsupported }
        return WorkspaceReferenceProjection.networkReference(from: reference, effectiveStatus: status)
    }

    func authorizesWorkspace(_ workspaceID: UUID, forTimeline timelineID: UUID?, sourceID: String?) async -> Bool {
        guard let timelineID, let sourceID, let callerID = UUID(uuidString: sourceID) else { return false }
        if await registry.timeline(id: timelineID) != nil {
            guard let ownID = UUID(uuidString: runtimeHost.resources.communication.identity.objectId.string) else { return false }
            return await registry.authorizesLocalWorkspaceCall(
                sourceID: callerID.uuidString,
                expectedSourceID: ownID,
                workspaceID: workspaceID,
                timelineID: timelineID
            )
        }
        // Axoloty sourceID is routing identity, not a cryptographic credential.
        // Bind it to Gnostic's unique Timeline-owner advertisement and
        // attachment in one catalog actor turn, so ownership cannot change
        // between those authorization checks. A peer's cached advertisement
        // can lag its attachment update, so refresh the catalog with one
        // bounded discovery request before deciding.
        await workspaceDiscovery.discover(timeout: .milliseconds(250))
        return await runtimeHost.resources.catalog.authorizesWorkspaceCall(
            sourceID: sourceID,
            workspaceID: workspaceID,
            to: timelineID
        )
    }

    func admitsWorkspace(_ workspaceID: UUID, forTimeline timelineID: UUID?, sourceID: String?) async -> Bool {
        let admitted = await registry.admitsWorkspaceInvocation(id: workspaceID) { [weak self] in
            guard let self, self.runtimeHost.isRunning,
                  await self.authorizesWorkspace(workspaceID, forTimeline: timelineID, sourceID: sourceID),
                  self.runtimeHost.isRunning else { return false }
            return true
        }
        guard admitted else { return false }
        // The owner/attachment check is the admission linearization point.
        // The unchanged registry revision proves status and lifecycle remained
        // valid across that catalog turn; later revocation is not retroactive.
        return true
    }

    public func executeWorkspaceTool(workspaceID: UUID, toolID: String, arguments: [String: GnosticJSONValue]) async throws -> BackendWorkspaceResult {
        try await workspaceService.executeLocalTool(workspaceID: workspaceID, toolID: toolID, arguments: arguments)
    }

    /// Returns the tool identifiers currently available to an operated Timeline.
    public func enabledToolIDs(for timelineID: UUID) async throws -> [String] {
        try await backendSupervisor.enabledToolIDs(for: timelineID)
    }

    /// Runs one Turn against the adapter selected by the
    /// addressed timeline. Unoperated timelines remain observable but cannot
    /// accidentally fall through to an arbitrary Runtime instance.
    package func turn(_ request: TurnRequest) async throws -> TurnResult {
        try await turnService.turn(request)
    }

    /// Creates a Timeline on this Node with the selected Runtime instance.
    /// Client-created Timelines stay out of the manifest.
    @discardableResult
    public func createTimeline(title: String, runtimeInstanceID: UUID, project: Project? = nil) async throws -> TimelineStatus {
        try await timelineService.create(title: title, runtimeInstanceID: runtimeInstanceID, project: project)
    }

    func projectRoots(for runtimeInstanceID: UUID) async throws -> [String] {
        try await timelineService.projectRoots(for: runtimeInstanceID)
    }

    public func listTimelines() async throws -> [TimelineStatus] {
        try await listTimelines(activityFor: nil)
    }

    func listTimelines(activityFor request: TimelineListRequest?) async throws -> [TimelineStatus] {
        var statuses = try await timelineService.list()
        // The provider needs the full count for nextOffset. Only these rows
        // can appear on the page once it applies the encoded byte limit.
        let limit = request.map { min($0.limit, GnosticWirePayload.maximumListItems) } ?? statuses.count
        for index in statuses.indices.dropFirst(request?.offset ?? 0).prefix(limit) {
            try Task.checkCancellation()
            let observed = await turnCoordinator.activity(
                for: statuses[index].timelineID, permissions: permissionCoordinator, journals: timelineJournals
            )
            statuses[index].activity = observed?.activity
            statuses[index].activeClientTurnID = observed?.activeClientTurnID
        }
        return statuses
    }

    func sessionConfig(_ target: SessionConfigTarget, change: SessionConfigChange?) async throws -> SessionConfigSnapshot {
        try await timelineService.sessionConfig(target, change: change)
    }

    public func timelineStatus(for timelineID: UUID) async throws -> TimelineStatus {
        try await timelineService.status(for: timelineID)
    }

    /// Reads one page of a Timeline's history. It applies the same check as
    /// ``timelineStatus(for:)``: this Node must own the Timeline.
    func timelineHistory(_ request: TimelineHistoryRequest) async throws -> TimelineHistoryPage {
        // Checked first, because opening a journal creates its file.
        _ = try await timelineService.status(for: request.timelineID)
        guard let timelineJournals else { throw TimelineHistoryError.unavailable }
        return try await timelineJournals.history(request)
    }

    public func renameTimeline(_ request: TimelineUpdateRequest) async throws -> TimelineStatus {
        try await timelineService.rename(request)
    }

    public func attachWorkspace(_ request: WorkspaceOpsRequest) async throws -> Bool {
        try await workspaceService.attach(request)
    }

    public func detachWorkspace(_ request: WorkspaceOpsRequest) async throws -> Bool {
        try await workspaceService.detach(request)
    }

    func cancelTurn(_ request: TurnCancellationRequest) async -> Bool {
        await turnService.cancelTurn(timelineID: request.timelineID, clientTurnID: request.clientTurnID)
    }

    func listWorkspaces() async -> [WorkspaceListing] {
        await workspaceService.listAttachable()
    }

    func diagnosticsNode() async throws -> NodeDiagnostics {
        await diagnosticsNodeSnapshot()
    }

    func diagnosticsRuntimeInstance(_ runtimeInstanceID: UUID) async throws -> RuntimeInstanceDiagnostics {
        try await diagnosticsRuntimeInstanceSnapshot(runtimeInstanceID)
    }

    func diagnosticsTimeline(_ timelineID: UUID) async throws -> TimelineDiagnostics {
        try await diagnosticsTimelineSnapshot(timelineID)
    }

    /// Discovers and imports a network Workspace only when a caller needs it.
    /// Construction and startup never resolve network attachments.
    @discardableResult
    public func resolveNetworkWorkspace(workspaceID: UUID, timeout: Duration = .seconds(5)) async throws -> GnosticWorkspaceReference {
        let reference = try await workspaceService.resolveNetworkWorkspace(workspaceID: workspaceID, timeout: timeout)
        return WorkspaceReferenceProjection.networkReference(from: reference)
    }

    public func networkAttachmentStatus(workspaceID: UUID) async -> WorkspaceAttachmentStatus {
        await workspaceService.networkAttachmentStatus(workspaceID: workspaceID)
    }

}

/// `NodeRuntime` is the production adapter for the inward Node operation seam.
extension NodeRuntime: NodeOperations {}
