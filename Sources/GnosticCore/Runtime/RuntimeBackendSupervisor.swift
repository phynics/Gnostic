// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticProtocol

/// A domain service uses this handle to call a Runtime instance. The lease
/// identifies the exact backend that accepted the work, so a replacement
/// cannot inherit an earlier backend's calls.
@MainActor
struct RuntimeBackendSession {
    let runtimeInstanceID: UUID
    let backend: any RuntimeBackend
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
    func session(for runtimeInstanceID: UUID) -> RuntimeBackendSession?
    func sessionForTurn(_ runtimeInstanceID: UUID) async throws -> RuntimeBackendSession
    /// Whether the backend kind of a Runtime instance stores a dispatch record
    /// before each prompt. It does not start the Runtime.
    func recordsDispatch(_ runtimeInstanceID: UUID) -> Bool
    func isCurrentBackend(_ runtimeInstanceID: UUID, backend: any RuntimeBackend, generation: UInt64) -> Bool
    func isCurrentSession(_ session: RuntimeBackendSession) -> Bool
    func lease(for runtimeInstanceID: UUID, backend: any RuntimeBackend) -> UUID?
    func markLifecycleFailure(_ session: RuntimeBackendSession, failure: RuntimeBackendLifecycleFailure) async
    func markLifecycleFailure(_ runtimeInstanceID: UUID, backend: any RuntimeBackend, failure: RuntimeBackendLifecycleFailure) async
}

extension BackendSessionProviding {
    /// No promise, so a Turn that stopped stays `insertionUnknown`.
    func recordsDispatch(_: UUID) -> Bool { false }

    /// Fails with ``NodeRuntimeError/notRunning`` unless the session still
    /// matches the Runtime instance's live lease and backend identity. Services use
    /// this at every suspension point instead of repeating the guard.
    func requireCurrentSession(_ session: RuntimeBackendSession) throws {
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
        for runtimeInstanceID: UUID, within limit: Duration = RuntimeBackendSupervisor.operationStartLimit
    ) async throws -> RuntimeBackendSession {
        if let session = session(for: runtimeInstanceID) { return session }
        let outcome: Result<Void, any Error>? = await BoundedWait.run(timeout: limit) { [self] in
            do {
                _ = try await sessionForTurn(runtimeInstanceID)
                return .success(())
            } catch { return .failure(error) }
        }
        switch outcome {
        case .success?:
            guard let session = session(for: runtimeInstanceID) else { throw NodeRuntimeError.notRunning }
            return session
        case let .failure(error as NodeRuntimeError)?:
            throw error
        case let .failure(error)?:
            throw NodeRuntimeError.runtimeInstanceUnavailable(runtimeInstanceID, detail: error.localizedDescription)
        case nil:
            throw NodeRuntimeError.runtimeInstanceUnavailable(runtimeInstanceID, detail: "its Runtime is still starting")
        }
    }
}

/// Owns backend instances, health, leases, reconstruction single-flight, and
/// bounded retirement. NodeRuntime only composes this module and delegates to
/// it; Timeline, Workspace, and Turn operations never inspect backend slots.
@MainActor
final class RuntimeBackendSupervisor: BackendSessionProviding {
    /// How long a Timeline or Workspace operation waits for a Runtime to start.
    /// A client waits 65 seconds for such an operation by default.
    nonisolated static let operationStartLimit: Duration = .seconds(45)

    struct BackendSpec {
        let runtimeInstance: NodeManifest.RuntimeInstance
        let configuration: RuntimeBackendConfiguration
    }

    private struct ReconstructionFailure: Error, LocalizedError, Sendable {
        let detail: String

        var errorDescription: String? { "Backend reconstruction failed: \(detail)" }
    }

    private let plan: NodeLaunchPlan
    private let adapters: NodeRuntimeAdapters
    private let registry: NodeRegistry
    private let lifetime: NodeRuntimeLifetime
    private let backendWorkspaceService: any RuntimeBackendWorkspaceService
    private let backendRetirementSupervisor: BackendRetirementSupervisor
    private let permissionCoordinator: PermissionCoordinator
    private let projectionRelay: NodeProjectionRelay
    private let backendWorkspaceCapability: BackendWorkspaceDiscoveryCapability?
    private let timelineJournalRecorder: TimelineJournalRecorder?
    private let backendTimelineCapabilities: [UUID: any RuntimeBackendOptionalCapability]
    private var backendWorkspaceAttachment: ((UUID, UUID, UUID, UUID) async throws -> Void)?

    private var runtimeAdapters: [UUID: any RuntimeBackend]
    private let backendIdentities: [RuntimeInstanceIdentity]
    private var runtimeInstanceSnapshots: [UUID: GnosticRuntimeInstanceObject] = [:]
    private let backendSpecs: [UUID: BackendSpec]
    private var backendHealthByID: [UUID: GnosticRuntimeInstanceHealth]
    private var quarantinedRuntimeInstanceIDs: Set<UUID> = []
    private var backendLeases: [UUID: UUID]
    /// Fence reuse while a factory or a late call still holds the instance.
    /// A deallocated instance cannot be reissued, even if its address is reused.
    private struct RetiredBackend {
        weak var backend: (any RuntimeBackend)?
    }
    private var retiredBackends: [RetiredBackend] = []
    private var reconstructionTasks: [UUID: Task<any RuntimeBackend, Error>] = [:]

    init(
        plan: NodeLaunchPlan,
        adapters: NodeRuntimeAdapters,
        registry: NodeRegistry,
        lifetime: NodeRuntimeLifetime,
        backendWorkspaceService: any RuntimeBackendWorkspaceService,
        backendRetirementSupervisor: BackendRetirementSupervisor,
        permissionCoordinator: PermissionCoordinator,
        projectionRelay: NodeProjectionRelay,
        backendWorkspaceCapability: BackendWorkspaceDiscoveryCapability?,
        backendTimelineCapabilities: [UUID: any RuntimeBackendOptionalCapability] = [:],
        timelineJournalRecorder: TimelineJournalRecorder? = nil,
        runtimeAdapters: [UUID: any RuntimeBackend],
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
        self.runtimeAdapters = runtimeAdapters
        self.backendIdentities = backendIdentities
        self.backendSpecs = backendSpecs
        backendHealthByID = backendHealth
        self.backendLeases = backendLeases
        for (id, backend) in runtimeAdapters {
            relaySessionConfig(of: backend, for: id)
            guard let provider = backend as? any RuntimeInstanceSnapshotProviding,
                  let snapshot = provider.runtimeInstanceObject else { continue }
            snapshot.nodeID = plan.nodeID
            snapshot.health = backendHealth[id] ?? .unknown
            runtimeInstanceSnapshots[id] = snapshot
        }
    }

    private func relaySessionConfig(of backend: any RuntimeBackend, for runtimeInstanceID: UUID) {
        let adapter = backend.optionalCapability(.sessionConfiguration, as: (any RuntimeSessionConfiguring).self)
        adapter?.sessionConfigUpdated = { [projectionRelay] timelineID, snapshot in
            projectionRelay.announceSessionConfig(snapshot, for: .init(timelineID: timelineID, runtimeID: runtimeInstanceID))
        }
    }

    var identities: [RuntimeInstanceIdentity] { backendIdentities }

    /// The Runtime instance objects this Node advertises: one for each
    /// configured instance, sorted by identifier.
    ///
    /// A Node can advertise a configured instance before it connects. Once the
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

    func health(for runtimeInstanceID: UUID) -> GnosticRuntimeInstanceHealth {
        backendHealthByID[runtimeInstanceID] ?? .unknown
    }

    /// The Runtime instances whose bound backend is quarantined after a lifecycle failure.
    var quarantinedRuntimeInstances: Set<UUID> { quarantinedRuntimeInstanceIDs }

    /// Returns whether the Runtime instance's backend is quarantined after a lifecycle failure.
    func isQuarantined(_ runtimeInstanceID: UUID) -> Bool {
        quarantinedRuntimeInstanceIDs.contains(runtimeInstanceID)
    }

    func enabledToolIDs(for timelineID: UUID) async throws -> [String] {
        guard let runtimeInstanceID = await registry.operatorID(forTimeline: timelineID),
              backendHealthByID[runtimeInstanceID] == .healthy,
              let backend = runtimeAdapters[runtimeInstanceID] else {
            throw NodeRuntimeError.noOperatingRuntimeInstance(timelineID)
        }
        // Discovery is deliberately empty for a backend without Workspace operations.
        guard let adapter = backend.optionalCapability(.workspace, as: (any RuntimeBackendWorkspaceCapability).self) else { return [] }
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

    func session(for runtimeInstanceID: UUID, generation: UInt64? = nil) -> RuntimeBackendSession? {
        guard lifetime.state != .closed,
              backendHealthByID[runtimeInstanceID] == .healthy,
              let backend = runtimeAdapters[runtimeInstanceID],
              let lease = backendLeases[runtimeInstanceID] else { return nil }
        let currentGeneration = lifetime.generation
        guard generation == nil || generation == currentGeneration else { return nil }
        return RuntimeBackendSession(
            runtimeInstanceID: runtimeInstanceID,
            backend: backend,
            lease: lease,
            generation: currentGeneration
        )
    }

    func session(for runtimeInstanceID: UUID) -> RuntimeBackendSession? {
        session(for: runtimeInstanceID, generation: nil)
    }

    func recordsDispatch(_ runtimeInstanceID: UUID) -> Bool {
        guard let spec = backendSpecs[runtimeInstanceID] else { return false }
        return adapters.runtimeInstances.recordsDispatch(for: spec.configuration.kind)
    }

    func sessionForTurn(_ runtimeInstanceID: UUID) async throws -> RuntimeBackendSession {
        guard lifetime.state == .running else { throw NodeRuntimeError.notRunning }
        guard backendSpecs[runtimeInstanceID] != nil else {
            throw NodeRuntimeError.unknownRuntimeInstance(runtimeInstanceID)
        }
        if let session = session(for: runtimeInstanceID) {
            return session
        }
        _ = try await reconstructBackend(for: runtimeInstanceID)
        guard let session = session(for: runtimeInstanceID) else { throw NodeRuntimeError.notRunning }
        return session
    }

    func isCurrentBackend(
        _ runtimeInstanceID: UUID,
        backend: any RuntimeBackend,
        generation: UInt64
    ) -> Bool {
        guard let session = session(for: runtimeInstanceID, generation: generation) else { return false }
        return (session.backend as AnyObject) === (backend as AnyObject)
    }

    func isCurrentSession(_ session: RuntimeBackendSession) -> Bool {
        guard let current = self.session(for: session.runtimeInstanceID, generation: session.generation) else { return false }
        return current.lease == session.lease
            && (current.backend as AnyObject) === (session.backend as AnyObject)
    }

    func lease(for runtimeInstanceID: UUID, backend: any RuntimeBackend) -> UUID? {
        guard let session = session(for: runtimeInstanceID),
              (session.backend as AnyObject) === (backend as AnyObject) else { return nil }
        return session.lease
    }

    func markLifecycleFailure(
        _ session: RuntimeBackendSession,
        failure: RuntimeBackendLifecycleFailure
    ) async {
        guard let current = self.session(for: session.runtimeInstanceID, generation: session.generation),
              current.lease == session.lease,
              (current.backend as AnyObject) === (session.backend as AnyObject) else { return }
        await quarantineBackend(session.runtimeInstanceID, failure: failure)
    }

    func markLifecycleFailure(
        _ runtimeInstanceID: UUID,
        backend failedBackend: any RuntimeBackend,
        failure: RuntimeBackendLifecycleFailure
    ) async {
        guard backendSpecs[runtimeInstanceID] != nil,
              let currentBackend = runtimeAdapters[runtimeInstanceID],
              (currentBackend as AnyObject) === (failedBackend as AnyObject) else { return }
        await quarantineBackend(runtimeInstanceID, failure: failure)
    }

    private func quarantineBackend(_ runtimeInstanceID: UUID, failure _: RuntimeBackendLifecycleFailure) async {
        guard backendSpecs[runtimeInstanceID] != nil,
              let backend = runtimeAdapters.removeValue(forKey: runtimeInstanceID) else { return }
        backendHealthByID[runtimeInstanceID] = .failed
        quarantinedRuntimeInstanceIDs.insert(runtimeInstanceID)
        readvertiseRuntimeInstance(runtimeInstanceID, health: .failed)
        backendLeases.removeValue(forKey: runtimeInstanceID)
        rememberRetirement(backend)
        await registry.invalidateBackendLease(for: runtimeInstanceID)
        await backendRetirementSupervisor.retire(
            [(id: runtimeInstanceID, backend: backend)],
            stage: .quarantine
        )
    }

    func cancelReconstructions() {
        reconstructionTasks.values.forEach { $0.cancel() }
        reconstructionTasks.removeAll()
    }

    func retireAll(stage: BackendRetirementSupervisor.Stage) async {
        let backends = runtimeAdapters.map { (id: $0.key, backend: $0.value) }
        runtimeAdapters.removeAll()
        backendLeases.removeAll()
        for backend in backends { backendHealthByID[backend.id] = .unknown }
        quarantinedRuntimeInstanceIDs.removeAll()
        retiredBackends.removeAll { $0.backend == nil }
        retiredBackends.append(contentsOf: backends.map { RetiredBackend(backend: $0.backend) })
        await backendRetirementSupervisor.retire(backends, stage: stage)
    }

    private func reconstructBackend(for runtimeInstanceID: UUID) async throws -> any RuntimeBackend {
        if let task = reconstructionTasks[runtimeInstanceID] {
            return try await task.value
        }
        guard let spec = backendSpecs[runtimeInstanceID] else {
            throw NodeRuntimeError.unknownRuntimeInstance(runtimeInstanceID)
        }

        let generation = lifetime.generation
        backendHealthByID[runtimeInstanceID] = .unknown
        readvertiseRuntimeInstance(runtimeInstanceID, health: .unknown)
        let task = Task { @MainActor [weak self] () throws -> any RuntimeBackend in
            guard let self else { throw NodeRuntimeError.notRunning }
            var candidate: any RuntimeBackend?
            do {
                guard self.isCurrentReconstructionGeneration(generation) else {
                    throw NodeRuntimeError.notRunning
                }
                let state = await self.registry.backendReconstructionState(for: runtimeInstanceID)
                let lease = UUID.makeVersion4()
                let attachmentCapability = BackendWorkspaceAttachmentCapability { [weak self] workspaceID, timelineID in
                    guard let self, let attachment = self.backendWorkspaceAttachment else { throw NodeRuntimeError.notRunning }
                    try await attachment(workspaceID, timelineID, runtimeInstanceID, lease)
                }
                var optionalCapabilities: [any RuntimeBackendOptionalCapability] = [attachmentCapability]
                if let workspaceCapability = self.backendWorkspaceCapability {
                    optionalCapabilities.insert(workspaceCapability, at: 0)
                }
                if let timelineCapability = self.backendTimelineCapabilities[runtimeInstanceID] {
                    optionalCapabilities.append(timelineCapability)
                }
                if let recorder = self.timelineJournalRecorder { optionalCapabilities.append(recorder) }
                let services = RuntimeBackendServices(
                    workspace: self.backendWorkspaceService,
                    permission: self.permissionCoordinator,
                    optionalCapabilities: optionalCapabilities
                )
                let created = try await self.adapters.runtimeInstances.makeBackend(
                    for: spec.runtimeInstance,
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
                    await self.retireCandidate(runtimeInstanceID, backend: created)
                    throw NodeRuntimeError.notRunning
                }
                try created.validateConfiguration()
                let projected = try await created.operatedTimelines()
                try Self.validateReplacement(candidate: created, projected: projected, spec: spec, state: state)
                guard self.isCurrentReconstructionGeneration(generation) else {
                    candidate = nil
                    await self.retireCandidate(runtimeInstanceID, backend: created)
                    throw NodeRuntimeError.notRunning
                }
                let currentRevision = await self.registry.backendRevision(for: runtimeInstanceID)
                guard currentRevision == state.revision else {
                    candidate = nil
                    await self.retireCandidate(runtimeInstanceID, backend: created)
                    throw ReconstructionFailure(detail: "registry changed during reconstruction")
                }
                guard await self.registry.activateBackendLease(lease, for: runtimeInstanceID, generation: generation) else {
                    candidate = nil
                    await self.retireCandidate(runtimeInstanceID, backend: created)
                    throw NodeRuntimeError.notRunning
                }
                guard self.isCurrentReconstructionGeneration(generation) else {
                    await self.registry.invalidateBackendLease(for: runtimeInstanceID)
                    candidate = nil
                    await self.retireCandidate(runtimeInstanceID, backend: created)
                    throw NodeRuntimeError.notRunning
                }
                self.backendLeases[runtimeInstanceID] = lease
                self.runtimeAdapters[runtimeInstanceID] = created
                self.relaySessionConfig(of: created, for: runtimeInstanceID)
                self.backendHealthByID[runtimeInstanceID] = .healthy
                self.quarantinedRuntimeInstanceIDs.remove(runtimeInstanceID)
                self.readvertiseRuntimeInstance(runtimeInstanceID, health: .healthy)
                candidate = nil
                return created
            } catch {
                if let candidate {
                    await self.retireCandidate(runtimeInstanceID, backend: candidate)
                }
                guard generation == self.lifetime.generation, self.lifetime.state == .running else {
                    throw error
                }
                self.backendHealthByID[runtimeInstanceID] = .failed
                self.readvertiseRuntimeInstance(runtimeInstanceID, health: .failed)
                if let failure = error as? ReconstructionFailure { throw failure }
                throw ReconstructionFailure(detail: error.localizedDescription)
            }
        }
        reconstructionTasks[runtimeInstanceID] = task
        do {
            let backend = try await task.value
            reconstructionTasks.removeValue(forKey: runtimeInstanceID)
            return backend
        } catch {
            reconstructionTasks.removeValue(forKey: runtimeInstanceID)
            throw error
        }
    }

    private func retireCandidate(_ runtimeInstanceID: UUID, backend: any RuntimeBackend) async {
        rememberRetirement(backend)
        await backendRetirementSupervisor.retire(
            [(id: runtimeInstanceID, backend: backend)],
            stage: .reconstructionCandidate
        )
    }

    private func rememberRetirement(_ backend: any RuntimeBackend) {
        retiredBackends.removeAll { $0.backend == nil }
        retiredBackends.append(RetiredBackend(backend: backend))
    }

    private func isRetiredBackend(_ candidate: any RuntimeBackend) -> Bool {
        retiredBackends.contains { $0.backend === candidate }
    }

    private func readvertiseRuntimeInstance(_ runtimeInstanceID: UUID, health: GnosticRuntimeInstanceHealth) {
        guard let identity = backendIdentities.first(where: { $0.id == runtimeInstanceID }) else { return }
        if let backend = runtimeAdapters[runtimeInstanceID],
           let provider = backend as? any RuntimeInstanceSnapshotProviding,
           let runtimeInstance = provider.runtimeInstanceObject {
            runtimeInstanceSnapshots[runtimeInstanceID] = runtimeInstance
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
        candidate: any RuntimeBackend,
        projected: [RuntimeInstanceTimeline],
        spec: BackendSpec,
        state: NodeRegistry.BackendReconstructionState
        ) throws {
        guard candidate.identity.id == spec.runtimeInstance.id,
              candidate.identity.privateTimelineID == spec.runtimeInstance.defaultTimelineID else {
            throw NodeRuntimeError.unknownRuntimeInstance(candidate.identity.id)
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
            guard timeline.runtimeInstanceID == spec.runtimeInstance.id else {
                throw NodeRuntimeError.unknownRuntimeInstance(timeline.runtimeInstanceID ?? spec.runtimeInstance.id)
            }
        }
    }
}
