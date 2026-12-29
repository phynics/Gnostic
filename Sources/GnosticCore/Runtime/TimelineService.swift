// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import Foundation
import GnosticProtocol

@MainActor
public final class TimelineService {
    private let ascendantIDs: Set<UUID>
    private let registry: NodeRegistry
    private let backendProvider: any BackendSessionProviding
    private let advertise: @MainActor (AscendantRuntimeTimeline, Bool) -> Void

    init(
        ascendantIDs: Set<UUID>,
        registry: NodeRegistry,
        backendProvider: any BackendSessionProviding,
        advertise: @escaping @MainActor (AscendantRuntimeTimeline, Bool) -> Void
    ) {
        self.ascendantIDs = ascendantIDs
        self.registry = registry
        self.backendProvider = backendProvider
        self.advertise = advertise
    }

    func selectAscendant(requested ascendantID: UUID?) throws -> UUID {
        if let ascendantID {
            guard ascendantIDs.contains(ascendantID) else { throw NodeRuntimeError.unknownAscendant(ascendantID) }
            return ascendantID
        }
        guard !ascendantIDs.isEmpty else { throw NodeRuntimeError.noConfiguredAscendant }
        guard ascendantIDs.count == 1 else { throw NodeRuntimeError.ambiguousAscendant }
        return ascendantIDs.first!
    }

    func status(for id: UUID) async throws -> TimelineStatus {
        guard let record = await registry.timeline(id: id) else { throw NodeRuntimeError.missingTimeline(id) }
        return Self.status(record.timeline)
    }

    func sessionConfig(
        _ target: SessionConfigTarget, change: SessionConfigChange?, existingOnly: Bool,
        updated: @escaping @MainActor @Sendable (SessionConfigTarget, SessionConfigObservation) -> Void
    ) async throws -> SessionConfigObservation {
        guard !backendProvider.isClosed,
              try await registry.requireOperatingAscendant(for: target.timelineID) == target.runtimeID else {
            throw SessionConfigError.unavailable
        }
        let session = try await backendProvider.usableSession(for: target.runtimeID)
        try backendProvider.requireCurrentSession(session)
        guard let adapter = session.backend.optionalCapability(
            .sessionConfiguration, as: (any RuntimeSessionConfiguring).self
        ) else {
            if change != nil { throw SessionConfigError.unsupported }
            return SessionConfigObservation(generation: session.lease, revision: 0, options: nil)
        }
        let lease = session.lease
        let runtimeID = target.runtimeID
        adapter.sessionConfigUpdated = { [weak self] timelineID, options in
            guard self?.backendProvider.session(for: runtimeID)?.lease == lease else { return }
            updated(SessionConfigTarget(timelineID: timelineID, runtimeID: runtimeID), options)
        }
        do {
            let options = try await adapter.sessionConfig(timelineID: target.timelineID, change: change, existingOnly: existingOnly)
            try backendProvider.requireCurrentSession(session)
            return options
        } catch let AscendantBackendError.lifecycleUnusable(failure) {
            if backendProvider.isCurrentSession(session) {
                await backendProvider.markLifecycleFailure(session, failure: failure)
            }
            throw SessionConfigError.outcomeUnknown
        }
    }

    func projectRoots(for ascendantID: UUID) async throws -> [String] {
        guard !backendProvider.isClosed else { throw NodeRuntimeError.notRunning }
        let session = try await backendProvider.usableSession(for: ascendantID)
        try backendProvider.requireCurrentSession(session)
        return try Self.projectSelection(of: session.backend).projectRoots
    }

    private static func projectSelection(of backend: any AscendantBackend) throws -> any AscendantBackendProjectSelection {
        try backend.requireCapability(.projectSelection, as: (any AscendantBackendProjectSelection).self)
    }

    func create(title: String, ascendantID: UUID, project: Project? = nil) async throws -> TimelineStatus {
        guard !backendProvider.isClosed else { throw NodeRuntimeError.notRunning }
        let session = try await backendProvider.usableSession(for: ascendantID)
        let adapter = session.backend
        let generation = session.generation
        let lease = backendProvider.lease(for: ascendantID, backend: adapter)
        try backendProvider.requireCurrentSession(session)
        let requestedID = UUID.makeVersion4()
        var projectedID = requestedID
        do {
            let timeline: AscendantRuntimeTimeline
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
                ascendantID: ascendantID,
                backendLease: lease,
                generation: generation,
                project: applied
            )
            try backendProvider.requireCurrentSession(session)
            advertise(timeline, false)
            return Self.status(timeline, project: applied)
        } catch {
            if let backendError = error as? AscendantBackendError,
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
        let ascendantID = try await registry.requireOperatingAscendant(for: request.timelineID)
        let session = try await backendProvider.usableSession(for: ascendantID)
        let adapter = session.backend
        let generation = session.generation
        let lease = backendProvider.lease(for: ascendantID, backend: adapter)
        try backendProvider.requireCurrentSession(session)
        let previous = await registry.timeline(id: request.timelineID)?.timeline
        try backendProvider.requireCurrentSession(session)
        let timeline: AscendantRuntimeTimeline
        do {
            timeline = try await adapter.renameTimeline(id: request.timelineID, title: request.title)
            try backendProvider.requireCurrentSession(session)
        } catch let error as AscendantBackendError {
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
                ascendantID: ascendantID,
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
                } catch let rollbackError as AscendantBackendError {
                    if case let .lifecycleUnusable(failure) = rollbackError {
                        guard backendProvider.isCurrentSession(session) else { throw error }
                        await backendProvider.markLifecycleFailure(session, failure: failure)
                    }
                } catch {}
            }
            throw error
        }
    }
    static func status(_ timeline: AscendantRuntimeTimeline) -> TimelineStatus { status(timeline, project: nil) }
    private static func status(_ timeline: AscendantRuntimeTimeline, project: Project?) -> TimelineStatus { .init(timelineID: timeline.id, title: timeline.title, attachedWorkspaceIDs: timeline.attachedWorkspaceIDs, isArchived: timeline.isArchived, isPrivate: timeline.isPrivate, runtimeInstanceID: timeline.runtimeInstanceID, project: project) }

}
