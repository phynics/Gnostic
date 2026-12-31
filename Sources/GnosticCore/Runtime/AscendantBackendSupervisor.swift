// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticProtocol

/// The immutable capability used by domain services when they need to call an
/// Ascendant. A session identifies both the backend instance and the lease
/// under which it was admitted; a replacement can never inherit an old
/// session accidentally.
@MainActor
struct AscendantBackendSession {
    let ascendantID: UUID
    let backend: any AscendantBackend
    let lease: UUID
    let generation: UInt64
}

/// Typed admission boundary shared by domain services. The supervisor owns
/// the lifecycle and lease policy; services never receive callback bundles.
@MainActor
protocol BackendSessionProviding: AnyObject, Sendable {
    var isRunning: Bool { get }
    var isClosed: Bool { get }
    var lifecycleGeneration: UInt64 { get }
    func session(for ascendantID: UUID) -> AscendantBackendSession?
    func sessionForTurn(_ ascendantID: UUID) async throws -> AscendantBackendSession
    func isCurrentBackend(_ ascendantID: UUID, backend: any AscendantBackend, generation: UInt64) -> Bool
    func isCurrentSession(_ session: AscendantBackendSession) -> Bool
    func lease(for ascendantID: UUID, backend: any AscendantBackend) -> UUID?
    func markLifecycleFailure(_ session: AscendantBackendSession, failure: AscendantBackendLifecycleFailure) async
    func markLifecycleFailure(_ ascendantID: UUID, backend: any AscendantBackend, failure: AscendantBackendLifecycleFailure) async
}

extension BackendSessionProviding {
    /// Fails with ``NodeRuntimeError/notRunning`` unless the session still
    /// matches the Ascendant's live lease and backend identity. Services use
    /// this at every suspension point instead of repeating the guard.
    func requireCurrentSession(_ session: AscendantBackendSession) throws {
        guard isCurrentSession(session) else { throw NodeRuntimeError.notRunning }
    }

    /// Returns the current session, and starts a failed Runtime again when there
    /// is none, as a Turn does.
    ///
    /// Do not call this from an operation that a backend started: it would wait
    /// for the reconstruction it is part of.
    ///
    /// The wait ends before the client gives up. Otherwise the Node could create a
    /// Timeline after its client reported a failure. The start goes on, so a later
    /// operation can succeed.
    ///
    /// - Throws: ``NodeRuntimeError/runtimeInstanceUnavailable(_:detail:)`` when
    ///   the Runtime does not start within `limit`.
    func usableSession(
        for ascendantID: UUID, within limit: Duration = AscendantBackendSupervisor.operationStartLimit
    ) async throws -> AscendantBackendSession {
        if let session = session(for: ascendantID) { return session }
        let outcome: Result<Void, any Error>? = await BoundedWait.run(timeout: limit) { [self] in
            do {
                _ = try await sessionForTurn(ascendantID)
                return .success(())
            } catch { return .failure(error) }
        }
        switch outcome {
        case .success?:
            guard let session = session(for: ascendantID) else { throw NodeRuntimeError.notRunning }
            return session
        case let .failure(error as NodeRuntimeError)?:
            throw error
        case let .failure(error)?:
            throw NodeRuntimeError.runtimeInstanceUnavailable(ascendantID, detail: error.localizedDescription)
        case nil:
            throw NodeRuntimeError.runtimeInstanceUnavailable(ascendantID, detail: "its Runtime is still starting")
        }
    }
}

/// Owns backend instances, health, leases, reconstruction single-flight, and
/// bounded retirement. NodeRuntime only composes this module and delegates to
/// it; Timeline, Workspace, and Turn operations never inspect backend slots.
@MainActor
final class AscendantBackendSupervisor: BackendSessionProviding {
    /// How long a Timeline or Workspace operation waits for a Runtime to start.
    /// A client waits 65 seconds for such an operation by default.
    nonisolated static let operationStartLimit: Duration = .seconds(45)

    struct BackendSpec {
        let ascendant: NodeManifest.Ascendant
        let configuration: AscendantBackendConfiguration
    }

    private struct ReconstructionFailure: Error, LocalizedError, Sendable {
        let detail: String

        var errorDescription: String? { "Backend reconstruction failed: \(detail)" }
    }

    private let plan: NodeLaunchPlan
    private let adapters: NodeRuntimeAdapters
    private let registry: NodeRegistry
    private let lifetime: NodeRuntimeLifetime
    private let backendWorkspaceService: any AscendantBackendWorkspaceService
    private let backendRetirementSupervisor: BackendRetirementSupervisor
    private let permissionCoordinator: AscendantPermissionCoordinator
    private let projectionRelay: NodeProjectionRelay
    private let backendWorkspaceCapability: BackendWorkspaceDiscoveryCapability?
    private let timelineJournalRecorder: TimelineJournalRecorder?
    private let backendTimelineCapabilities: [UUID: any AscendantBackendOptionalCapability]
    private var backendWorkspaceAttachment: ((UUID, UUID, UUID, UUID) async throws -> Void)?

    private var ascendantAdapters: [UUID: any AscendantBackend]
    private let backendIdentities: [RuntimeInstanceIdentity]
    private var runtimeInstanceSnapshots: [UUID: GnosticRuntimeInstanceObject] = [:]
    private let backendSpecs: [UUID: BackendSpec]
    private var backendHealthByID: [UUID: GnosticRuntimeInstanceHealth]
    private var quarantinedAscendantIDs: Set<UUID> = []
    private var backendLeases: [UUID: UUID]
    /// Fence reuse while a factory or a late call still holds the instance.
    /// A deallocated instance cannot be reissued, even if its address is reused.
    private struct RetiredBackend {
        weak var backend: (any AscendantBackend)?
    }
    private var retiredBackends: [RetiredBackend] = []
    private var reconstructionTasks: [UUID: Task<any AscendantBackend, Error>] = [:]

    init(
        plan: NodeLaunchPlan,
        adapters: NodeRuntimeAdapters,
        registry: NodeRegistry,
        lifetime: NodeRuntimeLifetime,
        backendWorkspaceService: any AscendantBackendWorkspaceService,
        backendRetirementSupervisor: BackendRetirementSupervisor,
        permissionCoordinator: AscendantPermissionCoordinator,
        projectionRelay: NodeProjectionRelay,
        backendWorkspaceCapability: BackendWorkspaceDiscoveryCapability?,
        backendTimelineCapabilities: [UUID: any AscendantBackendOptionalCapability] = [:],
        timelineJournalRecorder: TimelineJournalRecorder? = nil,
        ascendantAdapters: [UUID: any AscendantBackend],
        backendIdentities: [RuntimeInstanceIdentity],
        backendSpecs: [UUID: BackendSpec],
        backendHealth: [UUID: GnosticRuntimeInstanceHealth],
        backendLeases: [UUID: UUID]
    ) {
        self.plan = plan
        self.adapters = adapters
        self.registry = registry
        self.lifetime = lifetime
        self.backendWorkspaceService = backendWorkspaceService
        self.backendRetirementSupervisor = backendRetirementSupervisor
        self.permissionCoordinator = permissionCoordinator
        self.projectionRelay = projectionRelay
        self.backendWorkspaceCapability = backendWorkspaceCapability
        self.backendTimelineCapabilities = backendTimelineCapabilities
        self.timelineJournalRecorder = timelineJournalRecorder
        self.ascendantAdapters = ascendantAdapters
        self.backendIdentities = backendIdentities
        self.backendSpecs = backendSpecs
        backendHealthByID = backendHealth
        self.backendLeases = backendLeases
        for (id, backend) in ascendantAdapters {
            relaySessionConfig(of: backend, for: id)
            guard let provider = backend as? any RuntimeInstanceSnapshotProviding,
                  let snapshot = provider.runtimeInstanceObject else { continue }
            snapshot.nodeID = plan.nodeID
            snapshot.health = backendHealth[id] ?? .unknown
            runtimeInstanceSnapshots[id] = snapshot
        }
    }

    private func relaySessionConfig(of backend: any AscendantBackend, for ascendantID: UUID) {
        let adapter = backend.optionalCapability(.sessionConfiguration, as: (any RuntimeSessionConfiguring).self)
        adapter?.sessionConfigUpdated = { [projectionRelay] timelineID, snapshot in
            projectionRelay.announceSessionConfig(snapshot, for: .init(timelineID: timelineID, runtimeID: ascendantID))
        }
    }

    var identities: [RuntimeInstanceIdentity] { backendIdentities }

    /// The Runtime instance objects this Node advertises: one for each
    /// configured instance, sorted by identifier.
    ///
    /// The Runtime instance is the only identity a Node advertises, so it is
    /// advertised from configuration before its Runtime connects. Once the
    /// Runtime has answered ACP `initialize`, the advertisement carries that
    /// answer's version, launch fingerprint, and capabilities.
    var runtimeInstanceObjects: [GnosticRuntimeInstanceObject] {
        backendIdentities
            .map(advertisedRuntimeInstance(for:))
            .sorted { $0.runtimeInstanceID.uuidString < $1.runtimeInstanceID.uuidString }
    }

    /// The initialized snapshot when the Runtime has connected, otherwise an
    /// identity-only advertisement built from the configured instance.
    private func advertisedRuntimeInstance(for identity: RuntimeInstanceIdentity) -> GnosticRuntimeInstanceObject {
        if let snapshot = runtimeInstanceSnapshots[identity.id] { return snapshot }
        return GnosticRuntimeInstanceObject(
            id: identity.id,
            name: identity.name,
            kind: "local-command",
            nodeID: plan.nodeID,
            health: health(for: identity.id)
        )
    }

    func runtimeInstanceObject(for id: UUID) -> GnosticRuntimeInstanceObject? {
        guard lifetime.state != .closed else { return nil }
        return runtimeInstanceSnapshots[id]
    }

    var isRunning: Bool { lifetime.isRunning }
    var isClosed: Bool { lifetime.state == .closed }
    var lifecycleGeneration: UInt64 { lifetime.generation }

    func bind(attachWorkspace: @escaping (UUID, UUID, UUID, UUID) async throws -> Void) {
        backendWorkspaceAttachment = attachWorkspace
    }

    func health(for ascendantID: UUID) -> GnosticRuntimeInstanceHealth {
        backendHealthByID[ascendantID] ?? .unknown
    }

    /// The Ascendants whose bound backend is quarantined after a lifecycle failure.
    var quarantinedAscendants: Set<UUID> { quarantinedAscendantIDs }

    /// Returns whether the Ascendant's backend is quarantined after a lifecycle failure.
    func isQuarantined(_ ascendantID: UUID) -> Bool {
        quarantinedAscendantIDs.contains(ascendantID)
    }

    func enabledToolIDs(for timelineID: UUID) async throws -> [String] {
        guard let ascendantID = await registry.operatorID(forTimeline: timelineID),
              backendHealthByID[ascendantID] == .healthy,
              let backend = ascendantAdapters[ascendantID] else {
            throw NodeRuntimeError.noOperatingAscendant(timelineID)
        }
        // Discovery is deliberately empty for a backend without Workspace operations.
        guard let adapter = backend.optionalCapability(.workspace, as: (any AscendantBackendWorkspaceCapability).self) else { return [] }
        let enabled = await adapter.enabledToolIDs(for: timelineID)
        let intents = await registry.attachmentIntent(for: timelineID)
        guard !intents.isEmpty else { return enabled }
        var unavailableToolIDs: Set<String> = []
        for intent in intents where intent.scope == .network {
            guard let reference = await backendWorkspaceService.reference(id: intent.workspaceID) else {
                unavailableToolIDs.formUnion((await registry.workspace(id: intent.workspaceID)?.toolIDs) ?? [])
                _ = await registry.setWorkspaceStatus(id: intent.workspaceID, status: .unavailable)
                continue
            }
            if reference.status != .available {
                unavailableToolIDs.formUnion(reference.tools.map(\.id))
                _ = await registry.setWorkspaceStatus(
                    id: intent.workspaceID,
                    status: reference.status == .unsupported ? .unsupported : .unavailable
                )
            }
        }
        return enabled.filter { !unavailableToolIDs.contains($0) }
    }

    func session(for ascendantID: UUID, generation: UInt64? = nil) -> AscendantBackendSession? {
        guard lifetime.state != .closed,
              backendHealthByID[ascendantID] == .healthy,
              let backend = ascendantAdapters[ascendantID],
              let lease = backendLeases[ascendantID] else { return nil }
        let currentGeneration = lifetime.generation
        guard generation == nil || generation == currentGeneration else { return nil }
        return AscendantBackendSession(
            ascendantID: ascendantID,
            backend: backend,
            lease: lease,
            generation: currentGeneration
        )
    }

    func session(for ascendantID: UUID) -> AscendantBackendSession? {
        session(for: ascendantID, generation: nil)
    }

    func sessionForTurn(_ ascendantID: UUID) async throws -> AscendantBackendSession {
        guard lifetime.state == .running else { throw NodeRuntimeError.notRunning }
        guard backendSpecs[ascendantID] != nil else {
            throw NodeRuntimeError.unknownAscendant(ascendantID)
        }
        if let session = session(for: ascendantID) {
            return session
        }
        _ = try await reconstructBackend(for: ascendantID)
        guard let session = session(for: ascendantID) else { throw NodeRuntimeError.notRunning }
        return session
    }

    func isCurrentBackend(
        _ ascendantID: UUID,
        backend: any AscendantBackend,
        generation: UInt64
    ) -> Bool {
        guard let session = session(for: ascendantID, generation: generation) else { return false }
        return (session.backend as AnyObject) === (backend as AnyObject)
    }

    func isCurrentSession(_ session: AscendantBackendSession) -> Bool {
        guard let current = self.session(for: session.ascendantID, generation: session.generation) else { return false }
        return current.lease == session.lease
            && (current.backend as AnyObject) === (session.backend as AnyObject)
    }

    func lease(for ascendantID: UUID, backend: any AscendantBackend) -> UUID? {
        guard let session = session(for: ascendantID),
              (session.backend as AnyObject) === (backend as AnyObject) else { return nil }
        return session.lease
    }

    func markLifecycleFailure(
        _ session: AscendantBackendSession,
        failure: AscendantBackendLifecycleFailure
    ) async {
        guard let current = self.session(for: session.ascendantID, generation: session.generation),
              current.lease == session.lease,
              (current.backend as AnyObject) === (session.backend as AnyObject) else { return }
        await quarantineBackend(session.ascendantID, failure: failure)
    }

    func markLifecycleFailure(
        _ ascendantID: UUID,
        backend failedBackend: any AscendantBackend,
        failure: AscendantBackendLifecycleFailure
    ) async {
        guard backendSpecs[ascendantID] != nil,
              let currentBackend = ascendantAdapters[ascendantID],
              (currentBackend as AnyObject) === (failedBackend as AnyObject) else { return }
        await quarantineBackend(ascendantID, failure: failure)
    }

    private func quarantineBackend(_ ascendantID: UUID, failure _: AscendantBackendLifecycleFailure) async {
        guard backendSpecs[ascendantID] != nil,
              let backend = ascendantAdapters.removeValue(forKey: ascendantID) else { return }
        backendHealthByID[ascendantID] = .failed
        quarantinedAscendantIDs.insert(ascendantID)
        readvertiseAscendant(ascendantID, health: .failed)
        backendLeases.removeValue(forKey: ascendantID)
        rememberRetirement(backend)
        await registry.invalidateBackendLease(for: ascendantID)
        await backendRetirementSupervisor.retire(
            [(id: ascendantID, backend: backend)],
            stage: .quarantine
        )
    }

    func cancelReconstructions() {
        reconstructionTasks.values.forEach { $0.cancel() }
        reconstructionTasks.removeAll()
    }

    func retireAll(stage: BackendRetirementSupervisor.Stage) async {
        let backends = ascendantAdapters.map { (id: $0.key, backend: $0.value) }
        ascendantAdapters.removeAll()
        backendLeases.removeAll()
        for backend in backends { backendHealthByID[backend.id] = .unknown }
        quarantinedAscendantIDs.removeAll()
        retiredBackends.removeAll { $0.backend == nil }
        retiredBackends.append(contentsOf: backends.map { RetiredBackend(backend: $0.backend) })
        await backendRetirementSupervisor.retire(backends, stage: stage)
    }

    private func reconstructBackend(for ascendantID: UUID) async throws -> any AscendantBackend {
        if let task = reconstructionTasks[ascendantID] {
            return try await task.value
        }
        guard let spec = backendSpecs[ascendantID] else {
            throw NodeRuntimeError.unknownAscendant(ascendantID)
        }

        let generation = lifetime.generation
        backendHealthByID[ascendantID] = .unknown
        readvertiseAscendant(ascendantID, health: .unknown)
        let task = Task { @MainActor [weak self] () throws -> any AscendantBackend in
            guard let self else { throw NodeRuntimeError.notRunning }
            var candidate: any AscendantBackend?
            do {
                guard self.isCurrentReconstructionGeneration(generation) else {
                    throw NodeRuntimeError.notRunning
                }
                let state = await self.registry.backendReconstructionState(for: ascendantID)
                let lease = UUID.makeVersion4()
                let attachmentCapability = BackendWorkspaceAttachmentCapability { [weak self] workspaceID, timelineID in
                    guard let self, let attachment = self.backendWorkspaceAttachment else { throw NodeRuntimeError.notRunning }
                    try await attachment(workspaceID, timelineID, ascendantID, lease)
                }
                var optionalCapabilities: [any AscendantBackendOptionalCapability] = [attachmentCapability]
                if let workspaceCapability = self.backendWorkspaceCapability {
                    optionalCapabilities.insert(workspaceCapability, at: 0)
                }
                if let timelineCapability = self.backendTimelineCapabilities[ascendantID] {
                    optionalCapabilities.append(timelineCapability)
                }
                if let recorder = self.timelineJournalRecorder { optionalCapabilities.append(recorder) }
                let services = AscendantBackendServices(
                    workspace: self.backendWorkspaceService,
                    permission: self.permissionCoordinator,
                    optionalCapabilities: optionalCapabilities
                )
                let created = try await self.adapters.ascendants.makeBackend(
                    for: spec.ascendant,
                    backend: spec.configuration,
                    services: services,
                    timelines: state.timelines
                )
                candidate = created
                guard !self.isRetiredBackend(created) else {
                    candidate = nil
                    throw ReconstructionFailure(detail: "backend factory returned a retired instance")
                }
                guard self.isCurrentReconstructionGeneration(generation) else {
                    candidate = nil
                    await self.retireCandidate(ascendantID, backend: created)
                    throw NodeRuntimeError.notRunning
                }
                try created.validateConfiguration()
                let projected = try await created.operatedTimelines()
                try Self.validateReplacement(candidate: created, projected: projected, spec: spec, state: state)
                guard self.isCurrentReconstructionGeneration(generation) else {
                    candidate = nil
                    await self.retireCandidate(ascendantID, backend: created)
                    throw NodeRuntimeError.notRunning
                }
                let currentRevision = await self.registry.backendRevision(for: ascendantID)
                guard currentRevision == state.revision else {
                    candidate = nil
                    await self.retireCandidate(ascendantID, backend: created)
                    throw ReconstructionFailure(detail: "registry changed during reconstruction")
                }
                guard await self.registry.activateBackendLease(lease, for: ascendantID, generation: generation) else {
                    candidate = nil
                    await self.retireCandidate(ascendantID, backend: created)
                    throw NodeRuntimeError.notRunning
                }
                guard self.isCurrentReconstructionGeneration(generation) else {
                    await self.registry.invalidateBackendLease(for: ascendantID)
                    candidate = nil
                    await self.retireCandidate(ascendantID, backend: created)
                    throw NodeRuntimeError.notRunning
                }
                self.backendLeases[ascendantID] = lease
                self.ascendantAdapters[ascendantID] = created
                self.relaySessionConfig(of: created, for: ascendantID)
                self.backendHealthByID[ascendantID] = .healthy
                self.quarantinedAscendantIDs.remove(ascendantID)
                self.readvertiseAscendant(ascendantID, health: .healthy)
                candidate = nil
                return created
            } catch {
                if let candidate {
                    await self.retireCandidate(ascendantID, backend: candidate)
                }
                guard generation == self.lifetime.generation, self.lifetime.state == .running else {
                    throw error
                }
                self.backendHealthByID[ascendantID] = .failed
                self.readvertiseAscendant(ascendantID, health: .failed)
                if let failure = error as? ReconstructionFailure { throw failure }
                throw ReconstructionFailure(detail: error.localizedDescription)
            }
        }
        reconstructionTasks[ascendantID] = task
        do {
            let backend = try await task.value
            reconstructionTasks.removeValue(forKey: ascendantID)
            return backend
        } catch {
            reconstructionTasks.removeValue(forKey: ascendantID)
            throw error
        }
    }

    private func retireCandidate(_ ascendantID: UUID, backend: any AscendantBackend) async {
        rememberRetirement(backend)
        await backendRetirementSupervisor.retire(
            [(id: ascendantID, backend: backend)],
            stage: .reconstructionCandidate
        )
    }

    private func rememberRetirement(_ backend: any AscendantBackend) {
        retiredBackends.removeAll { $0.backend == nil }
        retiredBackends.append(RetiredBackend(backend: backend))
    }

    private func isRetiredBackend(_ candidate: any AscendantBackend) -> Bool {
        retiredBackends.contains { $0.backend === candidate }
    }

    private func readvertiseAscendant(_ ascendantID: UUID, health: GnosticRuntimeInstanceHealth) {
        guard let identity = backendIdentities.first(where: { $0.id == ascendantID }) else { return }
        if let backend = ascendantAdapters[ascendantID],
           let provider = backend as? any RuntimeInstanceSnapshotProviding,
           let runtimeInstance = provider.runtimeInstanceObject {
            runtimeInstanceSnapshots[ascendantID] = runtimeInstance
        }
        let runtimeInstance = advertisedRuntimeInstance(for: identity)
        runtimeInstance.nodeID = plan.nodeID
        runtimeInstance.health = health
        projectionRelay.projectRuntimeInstance(runtimeInstance, replacing: true)
    }

    private func isCurrentReconstructionGeneration(_ generation: UInt64) -> Bool {
        generation == lifetime.generation && lifetime.state == .running && !Task.isCancelled
    }

    private static func validateReplacement(
        candidate: any AscendantBackend,
        projected: [RuntimeInstanceTimeline],
        spec: BackendSpec,
        state: NodeRegistry.BackendReconstructionState
        ) throws {
        guard candidate.identity.id == spec.ascendant.id,
              candidate.identity.privateTimelineID == spec.ascendant.defaultTimelineID else {
            throw NodeRuntimeError.unknownAscendant(candidate.identity.id)
        }
        let expectedIDs = Set(state.timelines.map(\.id))
        let projectedIDs = Set(projected.map(\.id))
        guard expectedIDs.isSubset(of: projectedIDs) else {
            if let missing = expectedIDs.subtracting(projectedIDs).first {
                throw NodeRuntimeError.missingTimeline(missing)
            }
            throw ReconstructionFailure(detail: "replacement omitted an operated Timeline")
        }
        for timeline in projected where expectedIDs.contains(timeline.id) {
            guard timeline.runtimeInstanceID == spec.ascendant.id else {
                throw NodeRuntimeError.unknownAscendant(timeline.runtimeInstanceID ?? spec.ascendant.id)
            }
        }
    }
}
