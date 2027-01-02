// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import Foundation
@testable import GnosticClient
@testable import GnosticCore
import GnosticProtocol
import Testing

/// Broker-free checks of the one catalog target policy every consumer client
/// shares. The facade suites keep the end-to-end behavior; these tests pin the
/// Runtime instance, mismatch, and ambiguity cases once, and the per-client mapping
/// of each failure to its public error.
@Suite("Catalog target resolver")
@MainActor
struct CatalogTargetResolverTests {
    @Test("an absent target fails as unavailable before the operating Runtime instance is read")
    func absentTargetIsUnavailable() {
        let entries = [entry(GnosticObjectType.runtimeInstance, id: UUID(), provider: "node-a")]

        #expect(CatalogTargetResolver.target(.timeline, id: UUID(), expectedProviderID: nil, requiringRuntimeInstance: false, in: entries)
            == .failure(.unavailable))
        #expect(CatalogTargetResolver.target(.runtimeInstance, id: UUID(), expectedProviderID: nil, requiringRuntimeInstance: true, in: entries)
            == .failure(.unavailable))
    }

    @Test("a target advertised by two providers is ambiguous for every kind")
    func ambiguousTargetIsAmbiguous() {
        let timelineID = UUID()
        let runtimeID = UUID()
        let entries = [
            entry(GnosticObjectType.timeline, id: timelineID, provider: "node-a"),
            entry(GnosticObjectType.timeline, id: timelineID, provider: "node-b"),
            entry(GnosticObjectType.runtimeInstance, id: runtimeID, provider: "node-a"),
            entry(GnosticObjectType.runtimeInstance, id: runtimeID, provider: "node-b"),
        ]

        #expect(CatalogTargetResolver.target(.timeline, id: timelineID, expectedProviderID: nil, requiringRuntimeInstance: false, in: entries)
            == .failure(.ambiguous))
        #expect(CatalogTargetResolver.target(.runtimeInstance, id: runtimeID, expectedProviderID: nil, requiringRuntimeInstance: false, in: entries)
            == .failure(.ambiguous))
    }

    @Test("an expected provider that does not own the target is a provider mismatch for every kind")
    func expectedProviderMismatch() {
        let timelineID = UUID()
        let runtimeID = UUID()
        let entries = [
            entry(GnosticObjectType.timeline, id: timelineID, provider: "node-a"),
            entry(GnosticObjectType.runtimeInstance, id: runtimeID, provider: "node-a"),
        ]

        #expect(CatalogTargetResolver.target(.timeline, id: timelineID, expectedProviderID: "node-b", requiringRuntimeInstance: false, in: entries)
            == .failure(.providerMismatch))
        #expect(CatalogTargetResolver.target(.runtimeInstance, id: runtimeID, expectedProviderID: "node-b", requiringRuntimeInstance: true, in: entries)
            == .failure(.providerMismatch))
    }

    @Test("a successful resolution keeps the catalog's provider spelling and names the operating Runtime instance")
    func successCarriesProviderAndOperatingRuntimeInstance() {
        let timelineID = UUID()
        let runtimeID = UUID()
        let entries = [
            entry(GnosticObjectType.timeline, id: timelineID, provider: "Node-A", properties: [
                "runtimeInstanceID": .string(runtimeID.uuidString),
            ]),
            entry(GnosticObjectType.runtimeInstance, id: runtimeID, provider: "Node-A"),
        ]

        #expect(CatalogTargetResolver.target(.timeline, id: timelineID, expectedProviderID: "node-a", requiringRuntimeInstance: true, in: entries)
            == .success(CatalogTarget(providerID: "Node-A", runtimeInstanceID: runtimeID)))
    }

    @Test("without requiring the Runtime instance a Timeline resolves even when it names no operating Runtime instance")
    func timelineWithoutRequirementNeedsNoOperatingRuntimeInstance() {
        let timelineID = UUID()
        let entries = [entry(GnosticObjectType.timeline, id: timelineID, provider: "node-a")]

        #expect(CatalogTargetResolver.target(.timeline, id: timelineID, expectedProviderID: nil, requiringRuntimeInstance: false, in: entries)
            == .success(CatalogTarget(providerID: "node-a", runtimeInstanceID: nil)))
        #expect(CatalogTargetResolver.target(.timeline, id: timelineID, expectedProviderID: nil, requiringRuntimeInstance: true, in: entries)
            == .failure(.unavailable))
    }

    @Test("the operating Runtime instance must be advertised, not just another instance of the provider")
    func requirementIsScopedToOperatingRuntimeInstance() {
        let timelineID = UUID()
        let operatingID = UUID()
        let otherID = UUID()
        let entries = [
            entry(GnosticObjectType.timeline, id: timelineID, provider: "node-a", properties: [
                "runtimeInstanceID": .string(operatingID.uuidString),
            ]),
            entry(GnosticObjectType.runtimeInstance, id: otherID, provider: "node-a"),
        ]

        // The provider advertises a Runtime instance, but not the one that operates the Timeline.
        #expect(CatalogTargetResolver.target(.timeline, id: timelineID, expectedProviderID: nil, requiringRuntimeInstance: true, in: entries)
            == .failure(.runtimeInstanceUnavailable(operatingID)))

        let withOperating = entries + [entry(GnosticObjectType.runtimeInstance, id: operatingID, provider: "node-a")]
        #expect(CatalogTargetResolver.target(.timeline, id: timelineID, expectedProviderID: nil, requiringRuntimeInstance: true, in: withOperating)
            == .success(CatalogTarget(providerID: "node-a", runtimeInstanceID: operatingID)))
    }

    @Test("an advertised operating Runtime instance satisfies the requirement for a Timeline and for itself")
    func advertisedRuntimeInstanceSatisfiesTheRequirement() {
        let timelineID = UUID()
        let runtimeID = UUID()
        let entries = [
            entry(GnosticObjectType.timeline, id: timelineID, provider: "node-a", properties: [
                "runtimeInstanceID": .string(runtimeID.uuidString),
            ]),
            entry(GnosticObjectType.runtimeInstance, id: runtimeID, provider: "node-a"),
        ]

        #expect(CatalogTargetResolver.target(.timeline, id: timelineID, expectedProviderID: nil, requiringRuntimeInstance: true, in: entries)
            == .success(CatalogTarget(providerID: "node-a", runtimeInstanceID: runtimeID)))
        #expect(CatalogTargetResolver.target(.runtimeInstance, id: runtimeID, expectedProviderID: nil, requiringRuntimeInstance: true, in: entries)
            == .success(CatalogTarget(providerID: "node-a", runtimeInstanceID: runtimeID)))
    }

    @Test("a Timeline that is not advertised resolves to the Node that has it")
    func unadvertisedOwner() {
        let timelineID = UUID(), runtimeID = UUID()
        let entries = [entry(GnosticObjectType.runtimeInstance, id: runtimeID, provider: "node-a")]
        func target(_ owner: TimelineOwner?, in entries: [NetworkCatalogEntry]) -> Result<CatalogTarget, CatalogTargetFailure> {
            CatalogTargetResolver.target(
                .timeline, id: timelineID, expectedProviderID: nil, requiringRuntimeInstance: true,
                in: entries, unadvertisedOwner: owner
            )
        }
        let owner = TimelineOwner(providerID: "node-a", runtimeInstanceID: runtimeID)
        #expect(target(owner, in: entries) == .success(CatalogTarget(providerID: "node-a", runtimeInstanceID: runtimeID)))
        #expect(target(owner, in: []) == .failure(.runtimeInstanceUnavailable(runtimeID)))
        #expect(target(TimelineOwner(providerID: "node-a", runtimeInstanceID: nil), in: entries) == .failure(.unavailable))
        #expect(target(nil, in: entries) == .failure(.unavailable))

        // An advertisement is newer than the answer of the Node.
        let advertised = entries + [
            entry(GnosticObjectType.runtimeInstance, id: runtimeID, provider: "node-b"),
            entry(GnosticObjectType.timeline, id: timelineID, provider: "node-b", properties: [
                "runtimeInstanceID": .string(runtimeID.uuidString),
            ]),
        ]
        #expect(target(owner, in: advertised) == .success(CatalogTarget(providerID: "node-b", runtimeInstanceID: runtimeID)))
    }

    @Test("a call waits for a Runtime instance that its Node withdraws and publishes again", arguments: [true, false])
    func waitsForAChangedRuntimeInstance(comesBack: Bool) async throws {
        let timelineID = UUID()
        let runtimeID = UUID()
        let catalog = NetworkCatalog()
        let manager = try CommunicationManager(
            identity: .init(name: "resolver"),
            communicationOptions: .init(
                namespace: "resolver", mqttClientOptions: .init(host: "127.0.0.1", port: 1883)
            ),
            commonOptions: nil
        )
        let resolver = CatalogTargetResolver(lookup: GnosticCatalogLookup(
            manager: manager, catalog: catalog,
            subscription: GnosticSubscription(catalog: catalog, communicationManager: manager),
            timeout: .seconds(1)
        ))
        await catalog.ingest(advertisement(
            GnosticObjectType.timeline, id: timelineID,
            payload: ["runtimeInstanceID": runtimeID.uuidString, "protocolMajor": GnosticProtocol.currentMajor]
        ))
        let publication = Task {
            try await Task.sleep(for: .milliseconds(200))
            if comesBack {
                await catalog.ingest(advertisement(
                    GnosticObjectType.runtimeInstance, id: runtimeID,
                    payload: ["runtimeID": runtimeID.uuidString, "protocolMajor": GnosticProtocol.currentMajor]
                ))
            }
        }

        let result = await resolver.resolve(.timeline, id: timelineID, requiringRuntimeInstance: true)
        try await publication.value
        #expect(result == (comesBack
            ? .success(CatalogTarget(providerID: "node-a", runtimeInstanceID: runtimeID))
            : .failure(.runtimeInstanceUnavailable(runtimeID))))
    }

    @Test("a Node ID finds the new provider after a restart", .timeLimit(.minutes(1)))
    func nodeIDFindsTheNewProviderAfterARestart() async throws {
        let namespace = "resolver-restart-\(UUID().uuidString.prefix(8))"
        let nodeID = UUID(), timelineID = UUID(), runtimeID = UUID()
        let node = try manager(namespace: namespace, name: "resolver-restarted-node")
        defer { node.stop() }
        let status = try await TimelineStatusProvider { _ in
            TimelineStatus(timelineID: timelineID, title: "Restarted", attachedWorkspaceIDs: [], runtimeInstanceID: runtimeID)
        }.register(on: node, context: node.identity)
        defer { status.cancel() }
        let page = try diagnosticsPage(nodeID: nodeID)
        let diagnostics = try await node.registerCallHandler(
            operation: DiagnosticsProvider.nodeOperation, context: node.identity
        ) { _ in .success(result: page) }
        defer { diagnostics.cancel() }
        let consumer = try manager(namespace: namespace, name: "resolver-consumer")
        defer { consumer.stop() }
        try await node.startAndWaitUntilReady()
        try await consumer.startAndWaitUntilReady()

        // The old process of the Node is still listed, and answers nothing.
        let restarted = node.identity.objectId.string
        let catalog = NetworkCatalog()
        for provider in [UUID().uuidString.lowercased(), restarted] {
            await catalog.ingest(advertisement(
                GnosticObjectType.runtimeInstance, id: runtimeID, provider: provider,
                payload: ["runtimeID": runtimeID.uuidString, "nodeID": nodeID.uuidString,
                          "protocolMajor": GnosticProtocol.currentMajor]
            ))
            await catalog.ingest(advertisement(
                GnosticObjectType.timeline, id: timelineID, provider: provider,
                payload: ["runtimeInstanceID": runtimeID.uuidString, "nodeID": nodeID.uuidString,
                          "protocolMajor": GnosticProtocol.currentMajor]
            ))
        }
        let resolver = resolver(consumer, catalog)
        let expected = CatalogTarget(providerID: restarted, runtimeInstanceID: runtimeID)

        for address: NodeAddress in [.node(nodeID), .unnamed] {
            #expect(await resolver.resolve(.timeline, id: timelineID, at: address, requiringRuntimeInstance: true)
                == .success(expected))
            #expect(await resolver.resolve(.runtimeInstance, id: runtimeID, at: address, requiringRuntimeInstance: true)
                == .success(expected))
            #expect(await resolver.resolveProviderAdvertisingRuntimeInstance(at: address)
                == .success(CatalogTarget(providerID: restarted, runtimeInstanceID: nil)))
        }
    }

    @Test(
        "an unnamed call with an empty catalog chooses the provider that answers",
        .timeLimit(.minutes(1)), arguments: [CatalogTargetKind.timeline, .runtimeInstance]
    )
    func choosesAfterARefresh(kind: CatalogTargetKind) async throws {
        let namespace = "resolver-refresh-\(UUID().uuidString.prefix(8))"
        let nodeID = UUID(), timelineID = UUID(), runtimeID = UUID()
        let old = try manager(namespace: namespace, name: "resolver-old-process")
        defer { old.stop() }
        let new = try manager(namespace: namespace, name: "resolver-new-process")
        defer { new.stop() }
        for process in [old, new] {
            process.publishAdvertise(GnosticRuntimeInstanceObject(
                id: runtimeID, name: "Refresh Runtime", kind: "acp", nodeID: nodeID,
                rawCapabilities: ["session": .dictionary([:])]
            ))
            process.publishAdvertise(GnosticTimelineObject(timeline: RuntimeInstanceTimeline(
                id: timelineID, title: "Refresh", attachedWorkspaceIDs: [], runtimeInstanceID: runtimeID,
                isArchived: false, isPrivate: false, createdAt: .distantPast, updatedAt: .distantPast
            ), nodeID: nodeID))
        }
        let status = try await TimelineStatusProvider { _ in
            TimelineStatus(timelineID: timelineID, title: "Refresh", attachedWorkspaceIDs: [], runtimeInstanceID: runtimeID)
        }.register(on: new, context: new.identity)
        defer { status.cancel() }
        let page = try diagnosticsPage(nodeID: nodeID)
        let diagnostics = try await new.registerCallHandler(
            operation: DiagnosticsProvider.nodeOperation, context: new.identity
        ) { _ in .success(result: page) }
        defer { diagnostics.cancel() }
        // The old process answers the diagnostics call for another Node.
        let otherPage = try diagnosticsPage(nodeID: UUID())
        let other = try await old.registerCallHandler(
            operation: DiagnosticsProvider.nodeOperation, context: old.identity
        ) { _ in .success(result: otherPage) }
        defer { other.cancel() }
        let consumer = try manager(namespace: namespace, name: "resolver-consumer")
        defer { consumer.stop() }
        try await old.startAndWaitUntilReady()
        try await new.startAndWaitUntilReady()
        try await consumer.startAndWaitUntilReady()

        let id = kind == .timeline ? timelineID : runtimeID
        #expect(await resolver(consumer, NetworkCatalog()).resolve(kind, id: id, requiringRuntimeInstance: true)
            == .success(CatalogTarget(providerID: new.identity.objectId.string, runtimeInstanceID: runtimeID)))
    }

    @Test("two Nodes with the same Timeline stay ambiguous, and neither is asked", .timeLimit(.minutes(1)))
    func twoNodesAreNeverChosenBetween() async throws {
        let namespace = "resolver-two-nodes-\(UUID().uuidString.prefix(8))"
        let timelineID = UUID(), runtimeID = UUID(), answeringNodeID = UUID()
        // Only one of the two Nodes answers, so a question would choose it.
        let node = try manager(namespace: namespace, name: "resolver-answering-node")
        defer { node.stop() }
        let probes = Probes()
        let status = try await TimelineStatusProvider { _ in
            await probes.count()
            return TimelineStatus(timelineID: timelineID, title: "Two", attachedWorkspaceIDs: [], runtimeInstanceID: runtimeID)
        }.register(on: node, context: node.identity)
        defer { status.cancel() }
        let page = try diagnosticsPage(nodeID: answeringNodeID)
        let diagnostics = try await node.registerCallHandler(
            operation: DiagnosticsProvider.nodeOperation, context: node.identity
        ) { _ in
            await probes.count()
            return .success(result: page)
        }
        defer { diagnostics.cancel() }
        let consumer = try manager(namespace: namespace, name: "resolver-consumer")
        defer { consumer.stop() }
        try await node.startAndWaitUntilReady()
        try await consumer.startAndWaitUntilReady()

        let catalog = NetworkCatalog()
        for (provider, nodeID) in [(node.identity.objectId.string, answeringNodeID), ("node-b", UUID())] {
            await catalog.ingest(advertisement(
                GnosticObjectType.runtimeInstance, id: runtimeID, provider: provider,
                payload: ["runtimeID": runtimeID.uuidString, "nodeID": nodeID.uuidString,
                          "protocolMajor": GnosticProtocol.currentMajor]
            ))
            await catalog.ingest(advertisement(
                GnosticObjectType.timeline, id: timelineID, provider: provider,
                payload: ["runtimeInstanceID": runtimeID.uuidString, "nodeID": nodeID.uuidString,
                          "protocolMajor": GnosticProtocol.currentMajor]
            ))
        }
        let resolver = resolver(consumer, catalog)

        #expect(await resolver.resolve(.timeline, id: timelineID) == .failure(.ambiguous))
        #expect(await resolver.resolveProviderAdvertisingRuntimeInstance() == .failure(.ambiguous))
        #expect(await probes.value == 0)
    }

    private actor Probes {
        private(set) var value = 0

        func count() { value += 1 }
    }

    @Test("a 0.6.0 Node is found by the Node ID that it advertises")
    func findsA060NodeByItsNodeID() async throws {
        // The advertisements of a 0.6.0 Node, as `ProjectionWireGoldenTests` records them.
        let runtimeInstance = #"""
            {"coreType":"CoatyObject","health":"healthy","launchFingerprint":"fp-1","name":"Reference Runtime","nodeID":"A21D0000-0000-4000-8000-000000000002","objectId":"a21d0000-0000-4000-8000-000000000001","objectType":"me.atkn.gnostic.RuntimeInstance","protocolMajor":3,"rawCapabilities":{"loadSession":true,"promptCapabilities":{"image":false}},"runtimeID":"A21D0000-0000-4000-8000-000000000001","runtimeKind":"acp","runtimeVersion":"1.2.3"}
            """#
        let timeline = #"""
            {"attachedWorkspaceIDs":["A21D0000-0000-4000-8000-000000000004"],"coreType":"CoatyObject","createdAt":1000,"isArchived":false,"isPrivate":true,"name":"Daily","nodeID":"A21D0000-0000-4000-8000-000000000002","objectId":"a21d0000-0000-4000-8000-000000000003","objectType":"me.atkn.gnostic.Timeline","protocolMajor":3,"runtimeInstanceID":"A21D0000-0000-4000-8000-000000000001","title":"Daily","updatedAt":2000}
            """#
        let runtimeID = try #require(UUID(uuidString: "A21D0000-0000-4000-8000-000000000001"))
        let nodeID = try #require(UUID(uuidString: "A21D0000-0000-4000-8000-000000000002"))
        let timelineID = try #require(UUID(uuidString: "A21D0000-0000-4000-8000-000000000003"))
        let catalog = NetworkCatalog()
        for (type, id, payload) in [
            (GnosticObjectType.runtimeInstance, runtimeID, runtimeInstance),
            (GnosticObjectType.timeline, timelineID, timeline),
        ] {
            await catalog.ingest(AdvertiseEventSnapshot(sourceId: "node-a", object: CoatyObjectSnapshot(
                objectId: id.uuidString.lowercased(), coreType: .coatyObject, objectType: type, name: "entry",
                payload: payload
            )))
        }
        let resolver = try resolver(manager(namespace: "resolver", name: "resolver"), catalog)

        #expect(await resolver.resolve(.timeline, id: timelineID, at: .node(nodeID), requiringRuntimeInstance: true)
            == .success(CatalogTarget(providerID: "node-a", runtimeInstanceID: runtimeID)))
        #expect(await resolver.resolveProviderAdvertisingRuntimeInstance(at: .node(nodeID))
            == .success(CatalogTarget(providerID: "node-a", runtimeInstanceID: nil)))
    }

    /// The first diagnostics page of a Node with nothing in it.
    private func diagnosticsPage(nodeID: UUID) throws -> String {
        let snapshot = NodeDiagnostics(
            nodeID: nodeID, runtimeInstances: [], timelines: [], workspaces: [],
            turns: DiagnosticsTurnCounters(inFlight: 0, completed: 0, observationPending: 0, observationClosed: true),
            observer: DiagnosticsObserverDrain(
                liveObservations: 0, cleanupFailures: 0, retainedInFlight: 0, retainedCompleted: 0,
                retainedTombstones: 0
            )
        )
        let page = DiagnosticsPage(snapshot: snapshot, totalItems: 0, nextCursor: nil)
        return String(decoding: try GnosticWirePayload.encode(page, context: "test page"), as: UTF8.self)
    }

    private func manager(namespace: String, name: String) throws -> CommunicationManager {
        try CommunicationManager(
            identity: .init(name: name),
            communicationOptions: .init(
                namespace: namespace, mqttClientOptions: .init(host: "127.0.0.1", port: 1883), shouldAutoStart: false
            ),
            commonOptions: nil
        )
    }

    private func resolver(_ manager: CommunicationManager, _ catalog: NetworkCatalog) -> CatalogTargetResolver {
        CatalogTargetResolver(lookup: GnosticCatalogLookup(
            manager: manager, catalog: catalog,
            subscription: GnosticSubscription(catalog: catalog, communicationManager: manager),
            timeout: .seconds(1)
        ))
    }

    private nonisolated func advertisement(
        _ objectType: String, id: UUID, provider: String = "node-a", payload: [String: Any]
    ) -> AdvertiseEventSnapshot {
        let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
        return AdvertiseEventSnapshot(sourceId: provider, object: CoatyObjectSnapshot(
            objectId: id.uuidString, coreType: .coatyObject, objectType: objectType, name: "entry",
            payload: String(decoding: data, as: UTF8.self)
        ))
    }

    @Test("the public mismatch error has one meaning in every client")
    func mismatchMapsToProviderMismatchEverywhere() {
        let id = UUID()

        #expect(GnosticTurnClient.error(for: .providerMismatch, timeline: id) == .providerMismatch)
        #expect(GnosticWorkspaceClient.error(for: .providerMismatch, timeline: id) == .providerMismatch)
        #expect(GnosticTimelineClient.error(for: .providerMismatch, timeline: id) == .providerMismatch)
        #expect(GnosticTimelineClient.error(for: .providerMismatch, runtimeInstance: id) == .providerMismatch)
        #expect(GnosticDiagnosticsClient.error(for: .providerMismatch, timeline: id) == .providerMismatch)
        #expect(GnosticDiagnosticsClient.error(for: .providerMismatch, runtimeInstance: id) == .providerMismatch)
    }

    @Test("each client maps the shared failure set to its own public errors")
    func failureMappingPerClient() {
        let id = UUID()
        let runtimeID = UUID()

        #expect(GnosticTurnClient.error(for: .unavailable, timeline: id) == .timelineUnavailable(id))
        #expect(GnosticTurnClient.error(for: .ambiguous, timeline: id) == .timelineAmbiguous(id))
        #expect(GnosticTurnClient.error(for: .runtimeInstanceUnavailable(runtimeID), timeline: id) == .runtimeInstanceUnavailable(runtimeID))

        #expect(GnosticWorkspaceClient.error(for: .unavailable, timeline: id) == .timelineUnavailable(id))
        #expect(GnosticWorkspaceClient.error(for: .ambiguous, timeline: id) == .timelineAmbiguous(id))

        #expect(GnosticTimelineClient.error(for: .unavailable, runtimeInstance: id) == .runtimeInstanceUnavailable(id))
        #expect(GnosticTimelineClient.error(for: .ambiguous, runtimeInstance: id) == .runtimeInstanceAmbiguous(id))
        #expect(GnosticTimelineClient.error(for: .unavailable, timeline: id) == .timelineUnavailable(id))
        #expect(GnosticTimelineClient.error(for: .ambiguous, timeline: id) == .timelineAmbiguous(id))
        #expect(GnosticTimelineClient.error(for: .runtimeInstanceUnavailable(runtimeID), timeline: id) == .runtimeInstanceUnavailable(runtimeID))

        #expect(GnosticDiagnosticsClient.error(for: .unavailable, runtimeInstance: id) == .runtimeInstanceUnavailable(id))
        #expect(GnosticDiagnosticsClient.error(for: .ambiguous, runtimeInstance: id) == .runtimeInstanceAmbiguous(id))
        #expect(GnosticDiagnosticsClient.error(for: .unavailable, timeline: id) == .timelineUnavailable(id))
        #expect(GnosticDiagnosticsClient.error(for: .ambiguous, timeline: id) == .timelineAmbiguous(id))
        #expect(GnosticDiagnosticsClient.error(for: .runtimeInstanceUnavailable(runtimeID), timeline: id) == .runtimeInstanceUnavailable(runtimeID))
        #expect(GnosticDiagnosticsClient.nodeError(for: .unavailable) == .nodeUnavailable)
        #expect(GnosticDiagnosticsClient.nodeError(for: .ambiguous) == .nodeAmbiguous)
    }

    private func entry(
        _ objectType: String,
        id: UUID,
        provider: String,
        properties: [String: NetworkDynamicValue] = [:]
    ) -> NetworkCatalogEntry {
        NetworkCatalogEntry(
            objectID: id,
            objectType: objectType,
            providerID: provider,
            name: "entry",
            knownProperties: properties,
            dynamicProperties: [:],
            workspace: nil
        )
    }
}
