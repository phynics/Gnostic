// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import Foundation
import GnosticProtocol

@MainActor
public final class TimelineService {
    private let runtimeInstanceIDs: Set<UUID>
    private let registry: NodeRegistry
    private let backendProvider: any BackendSessionProviding
    private let advertise: @MainActor (RuntimeInstanceTimeline, Bool) -> Void

    init(
        runtimeInstanceIDs: Set<UUID>,
        registry: NodeRegistry,
        backendProvider: any BackendSessionProviding,
        advertise: @escaping @MainActor (RuntimeInstanceTimeline, Bool) -> Void
    ) {
        self.runtimeInstanceIDs = runtimeInstanceIDs
        self.registry = registry
        self.backendProvider = backendProvider
        self.advertise = advertise
    }

    func selectRuntimeInstance(requested runtimeInstanceID: UUID?) throws -> UUID {
        if let runtimeInstanceID {
            guard runtimeInstanceIDs.contains(runtimeInstanceID) else { throw NodeRuntimeError.unknownRuntimeInstance(runtimeInstanceID) }
            return runtimeInstanceID
        }
        guard !runtimeInstanceIDs.isEmpty else { throw NodeRuntimeError.noConfiguredRuntimeInstance }
        guard runtimeInstanceIDs.count == 1 else { throw NodeRuntimeError.ambiguousRuntimeInstance }
        return runtimeInstanceIDs.first!
    }

    func status(for id: UUID) async throws -> TimelineStatus {
        guard let source = await registry.timelineForStatus(id: id) else { throw NodeRuntimeError.missingTimeline(id) }
        return Self.status(source.timeline, project: nil, attachedWorkspaceIDs: source.attachedWorkspaceIDs)
    }

    func sessionConfig(_ target: SessionConfigTarget, change: SessionConfigChange?) async throws -> SessionConfigSnapshot {
        guard !backendProvider.isClosed,
              try await registry.requireOperatingRuntimeInstance(for: target.timelineID) == target.runtimeID else {
            throw SessionConfigError.unavailable
        }
        let session = try await backendProvider.usableSession(for: target.runtimeID)
        try backendProvider.requireCurrentSession(session)
        guard let adapter = session.backend.optionalCapability(
            .sessionConfiguration, as: (any RuntimeSessionConfiguring).self
        ) else {
            if change != nil { throw SessionConfigError.invalidOption }
            return SessionConfigSnapshot(revision: 0, options: nil, clientOptions: [])
        }
        do {
            let snapshot = try await adapter.sessionConfig(timelineID: target.timelineID, change: change)
            try backendProvider.requireCurrentSession(session)
            return snapshot
        } catch let RuntimeBackendError.lifecycleUnusable(failure) {
            if backendProvider.isCurrentSession(session) {
                await backendProvider.markLifecycleFailure(session, failure: failure)
            }
            throw SessionConfigError.outcomeUnknown
        }
    }

    func projectRoots(for runtimeInstanceID: UUID) async throws -> [String] {
        guard !backendProvider.isClosed else { throw NodeRuntimeError.notRunning }
        let session = try await backendProvider.usableSession(for: runtimeInstanceID)
        try backendProvider.requireCurrentSession(session)
        return try Self.projectSelection(of: session.backend).projectRoots
    }

    private static func projectSelection(of backend: any RuntimeBackend) throws -> any RuntimeBackendProjectSelection {
        try backend.requireCapability(.projectSelection, as: (any RuntimeBackendProjectSelection).self)
    }

    func create(title: String, runtimeInstanceID: UUID, project: Project? = nil) async throws -> TimelineStatus {
        guard !backendProvider.isClosed else { throw NodeRuntimeError.notRunning }
        let session = try await backendProvider.usableSession(for: runtimeInstanceID)
        let adapter = session.backend
        let generation = session.generation
        let lease = backendProvider.lease(for: runtimeInstanceID, backend: adapter)
        try backendProvider.requireCurrentSession(session)
        let requestedID = UUID.makeVersion4()
        var projectedID = requestedID
        do {
            let timeline: RuntimeInstanceTimeline
            var applied: Project?
            if let project {
                let created = try await Self.projectSelection(of: adapter)
                    .createTimeline(id: requestedID, title: title, project: project)
                timeline = created.timeline
                applied = created.project
            } else {
                timeline = try await adapter.createTimeline(id: requestedID, title: title)
            }
            try backendProvider.requireCurrentSession(session)
            projectedID = timeline.id
            guard timeline.id == requestedID else { throw NodeRuntimeError.missingTimeline(timeline.id) }
            try backendProvider.requireCurrentSession(session)
            _ = try await registry.registerRuntimeTimeline(
                timeline,
                runtimeInstanceID: runtimeInstanceID,
                backendLease: lease,
                generation: generation,
                project: applied
            )
            try backendProvider.requireCurrentSession(session)
            advertise(timeline, false)
            return Self.status(timeline, project: applied)
        } catch {
            if let backendError = error as? RuntimeBackendError,
               case let .lifecycleUnusable(failure) = backendError {
                guard backendProvider.isCurrentSession(session) else { throw error }
                await backendProvider.markLifecycleFailure(session, failure: failure)
            } else {
                guard backendProvider.isCurrentSession(session) else { throw error }
                if projectedID != requestedID {
                    await adapter.removeTimeline(id: projectedID)
                    guard backendProvider.isCurrentSession(session) else { throw error }
                }
                await adapter.removeTimeline(id: requestedID)
                guard backendProvider.isCurrentSession(session) else { throw error }
            }
            throw error
        }
    }
    func list() async throws -> [TimelineStatus] {
        guard !backendProvider.isClosed else { throw NodeRuntimeError.notRunning }
        return await registry.listTimelines().map(Self.status)
    }
    func rename(_ request: TimelineUpdateRequest) async throws -> TimelineStatus {
        let runtimeInstanceID = try await registry.requireOperatingRuntimeInstance(for: request.timelineID)
        let session = try await backendProvider.usableSession(for: runtimeInstanceID)
        let adapter = session.backend
        let generation = session.generation
        let lease = backendProvider.lease(for: runtimeInstanceID, backend: adapter)
        try backendProvider.requireCurrentSession(session)
        let previous = await registry.timeline(id: request.timelineID)?.timeline
        try backendProvider.requireCurrentSession(session)
        let timeline: RuntimeInstanceTimeline
        do {
            timeline = try await adapter.renameTimeline(id: request.timelineID, title: request.title)
            try backendProvider.requireCurrentSession(session)
        } catch let error as RuntimeBackendError {
            if case let .lifecycleUnusable(failure) = error {
                guard backendProvider.isCurrentSession(session) else { throw error }
                await backendProvider.markLifecycleFailure(session, failure: failure)
            }
            throw error
        }
        do {
            try backendProvider.requireCurrentSession(session)
            _ = try await registry.commitBackendTimeline(
                timeline,
                runtimeInstanceID: runtimeInstanceID,
                backendLease: lease,
                generation: generation
            )
            try backendProvider.requireCurrentSession(session)
            advertise(timeline, true)
            return Self.status(timeline)
        }
        catch {
            if let previous {
                do {
                    guard backendProvider.isCurrentSession(session) else { throw error }
                    _ = try await adapter.renameTimeline(id: previous.id, title: previous.title)
                    guard backendProvider.isCurrentSession(session) else { throw error }
                } catch let rollbackError as RuntimeBackendError {
                    if case let .lifecycleUnusable(failure) = rollbackError {
                        guard backendProvider.isCurrentSession(session) else { throw error }
                        await backendProvider.markLifecycleFailure(session, failure: failure)
                    }
                } catch {}
            }
            throw error
        }
    }
    static func status(_ timeline: RuntimeInstanceTimeline) -> TimelineStatus { status(timeline, project: nil) }
    private static func status(_ timeline: RuntimeInstanceTimeline, project: Project?, attachedWorkspaceIDs: [UUID]? = nil) -> TimelineStatus { .init(timelineID: timeline.id, title: timeline.title, attachedWorkspaceIDs: attachedWorkspaceIDs ?? timeline.attachedWorkspaceIDs, isArchived: timeline.isArchived, isPrivate: timeline.isPrivate, runtimeInstanceID: timeline.runtimeInstanceID, project: project) }

}
