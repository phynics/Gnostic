// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import Foundation
import GnosticProtocol

/// Broker-facing forwarding boundary. It is intentionally unable to access a
/// registry, adapter, or provider-native object directly.
@MainActor
public final class NodeTransport {
    /// Internal fault-injection points keep rollback tests at the transport
    /// seam without changing the CommunicationManager contract.
    struct TestHooks {
        let beforeRegistration: @MainActor @Sendable (String) throws -> Void

        init(
            beforeRegistration: @escaping @MainActor @Sendable (String) throws -> Void = { _ in }
        ) {
            self.beforeRegistration = beforeRegistration
        }

        static let none = Self()
    }

    private let isAvailable: @MainActor () -> Bool
    private weak var operations: (any NodeOperations)?
    private let communication: CommunicationManager?
    private let lifecycle: ObjectLifecycleController?
    private let registry: NodeRegistry?
    private let nodeID: UUID?
    private let runtimeInstanceObjects: @MainActor () -> [GnosticRuntimeInstanceObject]
    private let workspaceReferences: @MainActor () async -> [GnosticWorkspaceReference]
    private let workspaceAuthorization: @MainActor @Sendable (String?, UUID?, UUID) async -> Bool
    private let workspaceProvider: MultiplexedWorkspaceProvider?
    private let scope: RuntimeEffectScope
    private let registrationScope: RuntimeEffectScope
    private let responderScope: RuntimeEffectScope
    private let permissionScope: RuntimeEffectScope
    private let advertisementScope: RuntimeEffectScope
    private let hooks: TestHooks
    private(set) var sessionConfig: SessionConfigProvider?
    private var scopesAdopted = false
    private var advertisementTeardownInstalled = false
    private var advertisedObjects: [String: CoatyObject] = [:]

    init(
        communication: CommunicationManager? = nil,
        lifecycle: ObjectLifecycleController? = nil,
        registry: NodeRegistry? = nil,
        nodeID: UUID? = nil,
        runtimeInstanceObjects: @escaping @MainActor () -> [GnosticRuntimeInstanceObject] = { [] },
        workspaceReferences: @escaping @MainActor () async -> [GnosticWorkspaceReference] = { [] },
        workspaceAuthorization: @escaping @MainActor @Sendable (String?, UUID?, UUID) async -> Bool = { _, _, _ in false },
        workspaceAdmission: @escaping @MainActor @Sendable (String?, UUID?, UUID) async -> WorkspaceCallAdmission = { _, _, _ in .notAttached },
        localWorkspaces: [UUID: any LocalWorkspace] = [:],
        isAvailable: @escaping @MainActor () -> Bool,
        operations: any NodeOperations,
        hooks: TestHooks = .none
    ) {
        self.communication = communication
        self.lifecycle = lifecycle
        self.registry = registry
        self.nodeID = nodeID
        self.runtimeInstanceObjects = runtimeInstanceObjects
        self.workspaceReferences = workspaceReferences
        self.workspaceAuthorization = workspaceAuthorization
        workspaceProvider = localWorkspaces.isEmpty ? nil : MultiplexedWorkspaceProvider(
            workspaces: localWorkspaces,
            workspaceStatus: { id in await registry?.effectiveWorkspaceStatus(id: id) },
            setWorkspaceStatus: { id, status in
                guard await registry?.setWorkspaceStatus(id: id, status: status) == true else { return false }
                guard let reference = await workspaceReferences().first(where: { $0.id == id }) else { return false }
                await lifecycle?.readvertiseDiscoverableObjectAndWait(object: GnosticWorkspaceObject(workspace: reference))
                return true
            },
            callerBoundAuthorization: { sourceID, timelineID, workspaceID in
                await workspaceAuthorization(sourceID, timelineID, workspaceID)
            },
            admitInvocation: { sourceID, timelineID, workspaceID in
                await workspaceAdmission(sourceID, timelineID, workspaceID)
            },
            isAvailable: { await isAvailable() }
        )
        self.isAvailable = isAvailable
        self.operations = operations
        scope = try! RuntimeEffectScope(name: "node-transport")
        registrationScope = try! RuntimeEffectScope(name: "transport-registrations")
        responderScope = try! RuntimeEffectScope(name: "transport-responders")
        permissionScope = try! RuntimeEffectScope(name: "transport-permission")
        advertisementScope = try! RuntimeEffectScope(name: "transport-advertisements")
        self.hooks = hooks
    }

    package func turn(_ request: TurnRequest) async throws -> TurnResult {
        guard let operations else { throw NodeRuntimeError.notRunning }
        return try await operations.turn(request)
    }

    func registerOperations(
        turnUpdates: TurnUpdateStore,
        permissionCoordinator: PermissionCoordinator
    ) async throws {
        guard let communication else { throw NodeRuntimeError.notRunning }
        try await adoptComponentScopes()
        do {
            try await ensureAdvertisementTeardown()
            let context = communication.identity
            if let workspaceProvider {
                try hooks.beforeRegistration("workspace-handler")
                _ = try await registrationScope.acquire(
                    label: "workspace-handler",
                    acquire: { try await workspaceProvider.register(on: communication) },
                    cleanup: { registration in registration.cancel() }
                )
                try hooks.beforeRegistration("workspace-query-responder")
                _ = try await responderScope.acquire(
                    label: "workspace-query-responder",
                    acquire: { await workspaceProvider.registerQuery(on: communication) },
                    cleanup: { registration in registration.cancel() }
                )
            }

            let turnProvider = TurnProvider(
                execute: { [weak self] request in
                    guard let self, await self.isAvailable(), let operations = await self.operations else { throw NodeRuntimeError.notRunning }
                    return try await operations.turn(request)
                },
                cancel: { [weak self] request in
                    guard let self, await self.isAvailable(), let operations = await self.operations else { return false }
                    return await operations.cancelTurn(request)
                },
                replayStore: turnUpdates,
                isAvailable: { [weak self] in await self?.isAvailable() == true }
            )
            try hooks.beforeRegistration("turn")
            _ = try await registrationScope.acquire(
                label: "turn",
                acquire: { try await turnProvider.register(on: communication, context: context) },
                cleanup: { registrations in registrations.forEach { $0.cancel() } }
            )

            let permission = PermissionProvider(coordinator: permissionCoordinator)
            try hooks.beforeRegistration("permission-handler")
            _ = try await registrationScope.acquire(
                label: "permission-handler",
                acquire: { try await permission.register(on: communication, context: context) },
                cleanup: { registration in registration.cancel() }
            )
            try hooks.beforeRegistration("permission-observation")
            _ = try await permissionScope.acquire(
                label: "permission-observation",
                acquire: { try await permission.observeResponses(on: communication, providerID: context.objectId.string) },
                cleanup: { task in
                    task.cancel()
                    _ = await task.result
                }
            )

            let config = SessionConfigProvider(operations: operations, manager: communication)
            sessionConfig = config
            try hooks.beforeRegistration("session-config")
            _ = try await registrationScope.acquire(
                label: "session-config",
                acquire: { [self] in
                    try await communication.registerCallHandler(operation: SessionConfigProvider.operation, context: context) { [weak self] request in
                        guard let self, await self.isAvailable() else { throw NodeRuntimeError.notRunning }
                        return try await config.handle(request.parameters)
                    }
                },
                cleanup: { registration in registration.cancel() }
            )

            _ = try await registrationScope.acquire(
                label: "session-options",
                acquire: { [self] in
                    try await communication.registerCallHandler(operation: SessionConfigProvider.optionsOperation, context: context) { [weak self] request in
                        guard let self, await self.isAvailable() else { throw NodeRuntimeError.notRunning }
                        return try await config.handleOptions(request.parameters)
                    }
                },
                cleanup: { registration in registration.cancel() }
            )

            let status = TimelineStatusProvider { [weak self] request in
                guard let self, await self.isAvailable(), let operations = await self.operations else { throw NodeRuntimeError.notRunning }
                return try await operations.timelineStatus(for: request.timelineID)
            }
            try hooks.beforeRegistration("timeline-status")
            _ = try await registrationScope.acquire(
                label: "timeline-status",
                acquire: { try await status.register(on: communication, context: context) },
                cleanup: { registration in registration.cancel() }
            )

            let history = TimelineHistoryProvider { [weak self] request in
                guard let self, await self.isAvailable(), let operations = await self.operations else { throw NodeRuntimeError.notRunning }
                return try await operations.timelineHistory(request)
            }
            try hooks.beforeRegistration("timeline-history")
            _ = try await registrationScope.acquire(
                label: "timeline-history",
                acquire: { try await history.register(on: communication, context: context) },
                cleanup: { registration in registration.cancel() }
            )

            let management = TimelineManagementProvider(
                create: { [weak self] request in
                    guard let self, await self.isAvailable(), let operations = await self.operations else { throw NodeRuntimeError.notRunning }
                    let selectedID = try await operations.selectRuntimeInstance(requested: request.runtimeInstanceID)
                    return try await operations.createTimeline(
                        title: request.title, runtimeInstanceID: selectedID, project: request.project
                    )
                },
                listCandidates: { [weak self] request in
                    guard let self, await self.isAvailable(), let operations = await self.operations else { throw NodeRuntimeError.notRunning }
                    return try await operations.listTimelines(activityFor: request)
                },
                update: { [weak self] request in
                    guard let self, await self.isAvailable(), let operations = await self.operations else { throw NodeRuntimeError.notRunning }
                    return try await operations.renameTimeline(request)
                },
                projectRoots: { [weak self] runtimeInstanceID in
                    guard let self, await self.isAvailable(), let operations = await self.operations else { throw NodeRuntimeError.notRunning }
                    return try await operations.projectRoots(for: try await operations.selectRuntimeInstance(requested: runtimeInstanceID))
                }
            )
            try hooks.beforeRegistration("timeline-management")
            _ = try await registrationScope.acquire(
                label: "timeline-management",
                acquire: { try await management.register(on: communication, context: context) },
                cleanup: { registrations in registrations.forEach { $0.cancel() } }
            )

            let workspace = WorkspaceOpsProvider(
                list: { [weak self] in
                    guard let self, await self.isAvailable(), let operations = await self.operations else { throw NodeRuntimeError.notRunning }
                    return await operations.listWorkspaces()
                },
                attach: { [weak self] request in
                    guard let self, await self.isAvailable(), let operations = await self.operations else { throw NodeRuntimeError.notRunning }
                    return try await operations.attachWorkspace(request)
                },
                detach: { [weak self] request in
                    guard let self, await self.isAvailable(), let operations = await self.operations else { throw NodeRuntimeError.notRunning }
                    return try await operations.detachWorkspace(request)
                }
            )
            try hooks.beforeRegistration("workspace-operations")
            _ = try await registrationScope.acquire(
                label: "workspace-operations",
                acquire: { try await workspace.register(on: communication, context: context) },
                cleanup: { registrations in registrations.forEach { $0.cancel() } }
            )

            let diagnostics = DiagnosticsProvider(
                node: { [weak self] in
                    guard let self, await self.isAvailable(), let operations = await self.operations else { throw NodeRuntimeError.notRunning }
                    return try await operations.diagnosticsNode()
                },
                runtimeInstance: { [weak self] runtimeInstanceID in
                    guard let self, await self.isAvailable(), let operations = await self.operations else { throw NodeRuntimeError.notRunning }
                    return try await operations.diagnosticsRuntimeInstance(runtimeInstanceID)
                },
                timeline: { [weak self] timelineID in
                    guard let self, await self.isAvailable(), let operations = await self.operations else { throw NodeRuntimeError.notRunning }
                    return try await operations.diagnosticsTimeline(timelineID)
                }
            )
            try hooks.beforeRegistration("diagnostics")
            _ = try await registrationScope.acquire(
                label: "diagnostics",
                acquire: { try await diagnostics.register(on: communication, context: context) },
                cleanup: { registrations in registrations.forEach { $0.cancel() } }
            )
            // Only now is an operation without a handler one that this Node does not serve.
            await communication.setAnswersUnsupportedOperations(true)
        } catch {
            await cancel()
            throw error
        }
    }

    func advertiseAll() async throws {
        guard let lifecycle else { return }
        try await ensureAdvertisementTeardown()
        for object in await discoverableObjects() {
            advertisedObjects[object.objectId.string] = object
            lifecycle.advertiseDiscoverableObject(object: object)
        }
    }

    func projectTimeline(_ timeline: RuntimeInstanceTimeline, replacing: Bool) {
        guard isAvailable(), let lifecycle, advertisementTeardownInstalled else { return }
        let object = GnosticTimelineObject(timeline: timeline, nodeID: nodeID)
        advertisedObjects[object.objectId.string] = object
        if replacing { lifecycle.readvertiseDiscoverableObject(object: object) }
        else { lifecycle.advertiseDiscoverableObject(object: object) }
    }

    /// Keeps a Timeline visible while a Turn runs on it.
    func turnStarts(on timelineID: UUID) async { await communication?.turnStarts(on: timelineID) }

    func turnEnds(on timelineID: UUID) { communication?.turnEnds(on: timelineID) }

    func projectRuntimeInstance(_ instance: GnosticRuntimeInstanceObject, replacing: Bool) {
        guard isAvailable(), let lifecycle, advertisementTeardownInstalled else { return }
        let object = networkRuntimeInstance(from: instance)
        advertisedObjects[object.objectId.string] = object
        if replacing { lifecycle.readvertiseDiscoverableObject(object: object) }
        else { lifecycle.advertiseDiscoverableObject(object: object) }
    }

    private func adoptComponentScopes() async throws {
        guard !scopesAdopted else { return }
        let advertisementScope = self.advertisementScope
        let permissionScope = self.permissionScope
        let registrationScope = self.registrationScope
        let responderScope = self.responderScope
        try await scope.withAcquisition { owner in
            _ = try await owner.adopt(advertisementScope, label: "advertisements")
            _ = try await owner.adopt(permissionScope, label: "permission")
            _ = try await owner.adopt(registrationScope, label: "registrations")
            _ = try await owner.adopt(responderScope, label: "responders")
        }
        scopesAdopted = true
    }

    private func ensureAdvertisementTeardown() async throws {
        guard lifecycle != nil, !advertisementTeardownInstalled else { return }
        _ = try await advertisementScope.add(label: "advertisement-teardown") { [weak self] in
            await self?.deadvertiseAll()
        }
        advertisementTeardownInstalled = true
    }

    private func deadvertiseAll() async {
        let objects = Array(advertisedObjects.values)
        advertisedObjects.removeAll()
        await lifecycle?.withdrawForShutdown(objects)
    }

    func effectSnapshots() async -> [RuntimeEffectSnapshot] {
        await [
            scope.snapshot(),
            advertisementScope.snapshot(),
            permissionScope.snapshot(),
            registrationScope.snapshot(),
            responderScope.snapshot(),
        ]
    }

    /// Gives the host scope one structural owner for transport resources.
    func adopt(into parent: RuntimeEffectScope) async throws {
        _ = try await parent.adopt(scope, label: "transport")
    }

    private func discoverableObjects() async -> [CoatyObject] {
        // Timelines come last: Zenoh limits the number of advertised objects,
        // and no Turn runs without its Runtime instance.
        var objects: [CoatyObject] = runtimeInstanceObjects().map(networkRuntimeInstance(from:))
        objects += await workspaceReferences().map { GnosticWorkspaceObject(workspace: $0) }
        if let registry {
            objects += await registry.listTimelines().map { GnosticTimelineObject(timeline: $0, nodeID: nodeID) }
        }
        return objects
    }

    private func networkRuntimeInstance(from instance: GnosticRuntimeInstanceObject) -> GnosticRuntimeInstanceObject {
        GnosticRuntimeInstanceObject(
            id: instance.runtimeInstanceID,
            name: instance.name,
            kind: instance.runtimeKind,
            nodeID: nodeID,
            version: instance.runtimeVersion,
            launchFingerprint: instance.launchFingerprint,
            health: instance.health,
            rawCapabilities: instance.rawCapabilities,
            protocolMajor: instance.protocolMajor,
            contractRevision: GnosticProtocol.contractRevision
        )
    }

    func cancel() async {
        // First, so that a removed handler is not reported as an unsupported operation.
        await communication?.setAnswersUnsupportedOperations(false)
        advertisementTeardownInstalled = false
        _ = await scope.dispose()
    }
}
