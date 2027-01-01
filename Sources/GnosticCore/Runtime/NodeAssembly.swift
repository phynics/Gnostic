// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import Foundation
import GnosticProtocol
import Logging

/// Builds the immutable host resources needed by a NodeRuntime. The runtime
/// facade consumes these products and owns only public delegation and service
/// composition; adapter materialization and container resolution stay here.
@MainActor
struct NodeAssembly {
    struct WorkspaceProducts {
        let references: [UUID: BackendWorkspaceReference]
        let workspaces: [UUID: any LocalWorkspace]
    }

    struct Infrastructure {
        let container: Container
        let communication: CommunicationManager
        let lifecycle: ObjectLifecycleController
        let catalog: NetworkCatalog
        let subscription: GnosticSubscription
        let backendWorkspaceService: GnosticWorkspaceBackendService
    }

    struct BackendProducts {
        let registry: NodeRegistry
        let supervisor: AscendantBackendSupervisor
        let attachmentCapabilities: [(ascendantID: UUID, lease: UUID, capability: BackendWorkspaceAttachmentCapability)]
    }

    static func validate(_ plan: NodeLaunchPlan, adapters: NodeRuntimeAdapters) throws {
        let manifest = NodeManifest(
            schemaVersion: NodeManifest.currentSchemaVersion,
            broker: plan.broker,
            node: plan.node,
            ascendants: plan.ascendants,
            timelines: plan.timelines,
            workspaces: plan.workspaces
        )
        try manifest.validate()
        try adapters.ascendants.validate(kinds: plan.ascendants.map { plan.backend(for: $0.id)?.kind ?? $0.kind })
        try adapters.workspaces.validate(kinds: plan.workspaces.map(\.kind))
    }

    static func materializeWorkspaces(
        _ plan: NodeLaunchPlan,
        adapters: NodeRuntimeAdapters
    ) async throws -> WorkspaceProducts {
        var references: [UUID: BackendWorkspaceReference] = [:]
        var workspaces: [UUID: any LocalWorkspace] = [:]
        let cordon = WorkspaceCordon(plan.node)
        for configuration in plan.workspaces {
            try cordon.check(configuration)
            let workspace = try adapters.workspaces.makeWorkspace(for: configuration)
            let reference = workspace.reference
            guard reference.id == configuration.id,
                  reference.uri == configuration.uri else {
                throw NodeRuntimeError.invalidWorkspaceURI(configuration.id)
            }
            references[configuration.id] = reference
            workspaces[configuration.id] = workspace
        }
        for timeline in plan.timelines {
            for attachment in timeline.attachments where attachment.scope == .network {
                guard let uriString = attachment.uri, !uriString.isEmpty else {
                    throw NodeRuntimeError.invalidWorkspaceURI(attachment.workspaceID)
                }
                references[attachment.workspaceID] = BackendWorkspaceReference(
                    id: attachment.workspaceID,
                    uri: uriString,
                    status: .unavailable,
                    location: .attached
                )
            }
        }
        return WorkspaceProducts(references: references, workspaces: workspaces)
    }

    static func resolveInfrastructure(
        for plan: NodeLaunchPlan,
        products: WorkspaceProducts,
        adapters: NodeRuntimeAdapters
    ) throws -> Infrastructure {
        let communicationOptions = CommunicationOptions(namespace: plan.broker.namespace)
        if plan.broker.transport == .zenoh {
            communicationOptions.zenohEndpoint = try GnosticTransport.zenohEndpoint(
                host: plan.broker.host, port: plan.broker.port
            )
        } else {
            communicationOptions.mqttClientOptions = mqttOptions(for: plan.broker)
        }
        let resolvedContainer = try Container.resolve(
            components: Components(
                controllers: ["ObjectLifecycleController": ObjectLifecycleController.self],
                objectTypes: [GnosticRuntimeInstanceObject.self, GnosticTimelineObject.self, GnosticWorkspaceObject.self, GnosticWorkspaceToolObject.self]
            ),
            configuration: Configuration(
                common: CommonOptions(agentIdentity: ["name": "gnostic-node-\(plan.nodeID.uuidString.lowercased())"]),
                communication: communicationOptions
            )
        )
        guard let communication = resolvedContainer.communicationManager,
              let lifecycle = resolvedContainer.controller(named: "ObjectLifecycleController") else {
            resolvedContainer.shutdown()
            throw NodeRuntimeError.notRunning
        }
        let catalog = NetworkCatalog()
        let subscription = GnosticSubscription(catalog: catalog, communicationManager: communication)
        let networkWorkspaceInvoker = adapters.networkWorkspaceInvoker.map { makeInvoker in
            makeInvoker(catalog, communication)
        } ?? AxolotyNetworkWorkspaceInvoker(catalog: catalog, communication: communication)
        return Infrastructure(
            container: resolvedContainer,
            communication: communication,
            lifecycle: lifecycle,
            catalog: catalog,
            subscription: subscription,
            backendWorkspaceService: GnosticWorkspaceBackendService(
                localWorkspaces: products.workspaces,
                references: products.references,
                catalog: catalog,
                networkWorkspaceInvoker: networkWorkspaceInvoker
            )
        )
    }

    static func buildBackends(
        for plan: NodeLaunchPlan,
        adapters: NodeRuntimeAdapters,
        infrastructure: Infrastructure,
        permissionCoordinator: AscendantPermissionCoordinator,
        lifetime: NodeRuntimeLifetime,
        projectionRelay: NodeProjectionRelay,
        retirementSupervisor: BackendRetirementSupervisor,
        runtimeTimelineDirectory: URL? = nil,
        timelineJournals: TimelineJournalStore? = nil,
        logger: Logger = ServeLogging.makeLogger(label: "\(ServeLogging.subsystem).workspace")
    ) async throws -> BackendProducts {
        var operatedTimelines: [AscendantRuntimeTimeline] = []
        var identities: [RuntimeInstanceIdentity] = []
        let backendDiscovery = AxolotyWorkspaceDiscovery(
            catalog: infrastructure.catalog,
            subscription: infrastructure.subscription,
            communication: infrastructure.communication
        )
        let workspaceCapability = BackendWorkspaceDiscoveryCapability(discovery: backendDiscovery)
        var specs: [UUID: AscendantBackendSupervisor.BackendSpec] = [:]
        var leases: [UUID: UUID] = [:]
        var instances: [UUID: any AscendantBackend] = [:]
        var health: [UUID: GnosticRuntimeInstanceHealth] = [:]
        var collisions: [UUID: AscendantBackendLifecycleFailure] = [:]
        var attachmentCapabilities: [(ascendantID: UUID, lease: UUID, capability: BackendWorkspaceAttachmentCapability)] = []
        var timelineStoreCapabilities: [UUID: any AscendantBackendOptionalCapability] = [:]

        do {
            var journalProjections: [UUID: TimelineJournalTimelineProjection] = [:]
            if let timelineJournals {
                for timeline in plan.timelines {
                    try await timelineJournals.ensureTimelineCreated(
                        timelineID: timeline.id,
                        title: timeline.title,
                        runtimeInstanceID: timeline.operatingAscendantID,
                        attachments: timeline.attachments
                    )
                    let ignored = try await timelineJournals.ignoredManifestChanges(of: timeline)
                    if !ignored.isEmpty {
                        logger.warning("""
                        Timeline \(timeline.id.uuidString.lowercased()) already exists, so the Node ignores these \
                        changes in the manifest: \(ignored.joined(separator: ", ")).
                        """)
                    }
                }
                journalProjections = try await timelineJournals.timelineProjections()
            }
            for ascendant in plan.ascendants {
                guard let backend = plan.backend(for: ascendant.id) else {
                    throw NodeRuntimeError.unsupportedAscendantKind(ascendant.kind)
                }
                var timelineConfigurations = plan.timelines.filter { $0.operatingAscendantID == ascendant.id }
                for index in timelineConfigurations.indices {
                    let configuration = timelineConfigurations[index]
                    guard let projection = journalProjections[configuration.id] else { continue }
                    if let runtimeInstanceID = projection.runtimeInstanceID,
                       runtimeInstanceID != ascendant.id {
                        throw NodeRuntimeError.unknownAscendant(runtimeInstanceID)
                    }
                    timelineConfigurations[index] = try Self.replaying(
                        configuration,
                        from: projection
                    )
                }
                let configuredIDs = Set(timelineConfigurations.map(\.id))
                for (timelineID, projection) in journalProjections
                    where !configuredIDs.contains(timelineID) && projection.runtimeInstanceID == ascendant.id {
                    timelineConfigurations.append(NodeManifest.Timeline(
                        id: timelineID,
                        title: projection.title,
                        kind: "timeline",
                        operatingAscendantID: ascendant.id,
                        flags: [NodeManifest.Timeline.createdByClientFlag],
                        attachments: try Self.manifestAttachments(from: projection.attachments),
                        project: projection.project ?? .scratch
                    ))
                }
                let lease = UUID.makeVersion4()
                let attachmentCapability = BackendWorkspaceAttachmentCapability()
                specs[ascendant.id] = .init(ascendant: ascendant, configuration: backend)
                leases[ascendant.id] = lease
                attachmentCapabilities.append((ascendant.id, lease, attachmentCapability))
                var optionalCapabilities: [any AscendantBackendOptionalCapability] = [workspaceCapability, attachmentCapability]
                if let timelineJournals {
                    optionalCapabilities.append(TimelineJournalRecorder(journals: timelineJournals))
                }
                if let runtimeTimelineDirectory, let makeTimelineStore = adapters.timelineStore {
                    let capability = try await makeTimelineStore(ascendant.id, runtimeTimelineDirectory)
                    timelineStoreCapabilities[ascendant.id] = capability
                    optionalCapabilities.append(capability)
                }
                let services = AscendantBackendServices(
                    workspace: infrastructure.backendWorkspaceService,
                    permission: permissionCoordinator,
                    optionalCapabilities: optionalCapabilities
                )
                let instance = try await adapters.ascendants.makeBackend(
                    for: ascendant,
                    backend: backend,
                    services: services,
                    timelines: timelineConfigurations
                )
                instances[ascendant.id] = instance
                try instance.validateConfiguration()
                health[ascendant.id] = .healthy
                identities.append(instance.identity)
                do {
                    operatedTimelines += try await instance.operatedTimelines()
                } catch let AscendantBackendError.lifecycleUnusable(failure)
                    where failure.code == AscendantBackendLifecycleFailure.sessionCollisionCode {
                    // Keep the Node-owned projections for diagnostics and reconstruction.
                    // Never trust a partial list from a Runtime with ambiguous routing.
                    logger.error("\(failure.message)")
                    collisions[ascendant.id] = failure
                    let projections = AscendantTimelineRegistry.configuredProjections(
                        ascendantID: ascendant.id, privateTimelineID: ascendant.defaultTimelineID,
                        configured: timelineConfigurations
                    )
                    operatedTimelines += timelineConfigurations.compactMap { projections[$0.id] }
                }
            }
            if let timelineJournals {
                for timeline in operatedTimelines {
                    let configured = plan.timelines.first(where: { $0.id == timeline.id })
                    try await timelineJournals.ensureTimelineCreated(
                        timelineID: timeline.id,
                        title: timeline.title,
                        runtimeInstanceID: timeline.runtimeInstanceID,
                        attachments: configured?.attachments ?? []
                    )
                }
                journalProjections = try await timelineJournals.timelineProjections()
            }
            let registry = try NodeRegistry(
                plan: plan,
                operatedTimelines: operatedTimelines,
                backendLeases: leases,
                timelineJournals: timelineJournals,
                timelineJournalProjections: journalProjections
            )
            for conflict in await registry.recoveredAttachmentConflicts() {
                logger.warning("\(conflict.warning)")
            }
            infrastructure.backendWorkspaceService.attachmentConflict = { [registry] timelineID, workspaceID in
                await registry.attachmentConflict(timelineID: timelineID, workspaceID: workspaceID)
            }
            let supervisor = AscendantBackendSupervisor(
                plan: plan,
                adapters: adapters,
                registry: registry,
                lifetime: lifetime,
                backendWorkspaceService: infrastructure.backendWorkspaceService,
                backendRetirementSupervisor: retirementSupervisor,
                permissionCoordinator: permissionCoordinator,
                projectionRelay: projectionRelay,
                backendWorkspaceCapability: workspaceCapability,
                backendTimelineCapabilities: timelineStoreCapabilities,
                timelineJournalRecorder: timelineJournals.map(TimelineJournalRecorder.init(journals:)),
                ascendantAdapters: instances,
                backendIdentities: identities,
                backendSpecs: specs,
                backendHealth: health,
                backendLeases: leases
            )
            for (id, failure) in collisions {
                if let instance = instances[id] {
                    await supervisor.markLifecycleFailure(id, backend: instance, failure: failure)
                }
            }
            return BackendProducts(
                registry: registry,
                supervisor: supervisor,
                attachmentCapabilities: attachmentCapabilities
            )
        } catch {
            let backends = instances.map { (id: $0.key, backend: $0.value) }
            await retirementSupervisor.retire(backends, stage: .initializationRollback)
            throw error
        }
    }

    private static func mqttOptions(for broker: NodeManifest.Broker) -> MQTTClientOptions {
        let normalized = broker.normalized()
        let options = MQTTClientOptions(
            host: normalized.host,
            port: UInt16(clamping: normalized.port),
            shouldTryMDNSDiscovery: false,
            autoReconnect: false
        )
        options.username = normalized.username
        options.password = normalized.password
        return options
    }

    private static func replaying(
        _ configuration: NodeManifest.Timeline,
        from projection: TimelineJournalTimelineProjection
    ) throws -> NodeManifest.Timeline {
        NodeManifest.Timeline(
            id: configuration.id,
            title: projection.title,
            kind: configuration.kind,
            operatingAscendantID: configuration.operatingAscendantID,
            flags: configuration.flags,
            attachments: try manifestAttachments(from: projection.attachments),
            project: configuration.project ?? projection.project
        )
    }

    private static func manifestAttachments(
        from attachments: [TimelineJournalWorkspaceAttachment]
    ) throws -> [NodeManifest.WorkspaceAttachment] {
        try attachments.map { attachment in
            if attachment.scope == .network {
                guard let uri = attachment.uri, !uri.isEmpty else {
                    throw NodeRuntimeError.invalidWorkspaceURI(attachment.workspaceID)
                }
                return .network(attachment.workspaceID, uri: uri)
            }
            return .local(attachment.workspaceID)
        }
    }
}
