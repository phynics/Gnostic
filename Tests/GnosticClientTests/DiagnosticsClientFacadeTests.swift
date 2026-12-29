// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticClient
import GnosticCore
import GnosticProtocol
import Testing

// Consumer-facing tests for the public live-diagnostics client. This file
// compiles against the public GnosticCore API alone and avoids testable
// imports where possible, so passing here proves that an external consumer can
// read payload-free Node, Ascendant, and Timeline diagnostics over a consumer
// session, and that a Node without a Runtime instance degrades clearly
// before any wire call.

@Suite("Public diagnostics client", .timeLimit(.minutes(1)))
@MainActor
struct DiagnosticsClientFacadeTests {
    private let host = "127.0.0.1"
    private let port = 1883

    @Test("reads node, ascendant, and timeline diagnostics without a payload")
    func readsDiagnosticsWithoutPayload() async throws {
        let namespace = namespaced("read")
        let ascendantID = UUID()
        let timelineID = UUID()
        let workspaceID = UUID()
        let provider = try await startProvider(
            namespace: namespace,
            ascendantID: ascendantID,
            timelineID: timelineID
        )
        defer { provider.manager.stop() }
        let node = nodeSnapshot(ascendantID: ascendantID, timelineID: timelineID, workspaceID: workspaceID)
        let ascendant = ascendantSnapshot(ascendantID: ascendantID, timelineID: timelineID)
        let timeline = TimelineDiagnostics(
            timeline: DiagnosticsTimelineSummary(id: timelineID, title: "Diagnostics Timeline", runtimeInstanceID: ascendantID),
            workspaces: [DiagnosticsWorkspaceSummary(id: workspaceID, uri: "workspace://alpha", status: .available)]
        )
        let registrations = try await registerDiagnostics(
            on: provider.manager,
            node: node,
            ascendant: ascendant,
            timeline: timeline
        )
        defer { registrations.forEach { $0.cancel() } }

        try await withSession(broker: .init(host: host, port: port, namespace: namespace, transport: .mqtt)) { session in
            try await session.discover()
            let client = try session.diagnosticsClient(timeout: .seconds(2))

            let readNode = try await client.node()
            #expect(readNode == node)
            #expect(readNode.label == nil)
            #expect(readNode.nodeID != nil)

            let readAscendant = try await client.runtimeInstance(ascendantID)
            #expect(readAscendant == ascendant)

            let readTimeline = try await client.timeline(timelineID)
            #expect(readTimeline == timeline)
        }
    }

    @Test("degrades clearly when no provider advertises a Runtime instance")
    func degradesWhenNoRuntimeInstanceIsAdvertised() async throws {
        let namespace = namespaced("no-runtime-instance")
        let provider = try await startProvider(namespace: namespace, advertisesRuntimeInstance: false)
        defer { provider.manager.stop() }

        try await withSession(broker: .init(host: host, port: port, namespace: namespace, transport: .mqtt)) { session in
            try await session.discover()
            let client = try session.diagnosticsClient(timeout: .seconds(1))
            do {
                _ = try await client.node(providerID: provider.providerID)
                Issue.record("a Node without a Runtime instance was accepted")
            } catch let error as GnosticDiagnosticsClientError {
                #expect(error == .nodeUnavailable)
                #expect(error.reasonCode == "nodeUnavailable")
            }
            do {
                _ = try await client.node(providerID: provider.providerID)
                Issue.record("a pinned Node without a Runtime instance was accepted")
            } catch let error as GnosticDiagnosticsClientError {
                #expect(error == .nodeUnavailable)
            }
        }
    }

    @Test("rejects a Timeline whose operating Runtime instance is not advertised")
    func rejectsTimelineWithUnadvertisedRuntimeInstance() async throws {
        let namespace = namespaced("timeline-no-runtime-instance")
        let provider = try await startProvider(namespace: namespace, advertisesRuntimeInstance: false)
        defer { provider.manager.stop() }

        try await withSession(broker: .init(host: host, port: port, namespace: namespace, transport: .mqtt)) { session in
            try await session.discover()
            let client = try session.diagnosticsClient(timeout: .seconds(1))
            do {
                _ = try await client.timeline(provider.timelineID)
                Issue.record("a Timeline with an unadvertised Runtime instance was accepted")
            } catch let error as GnosticDiagnosticsClientError {
                #expect(error == .runtimeInstanceUnavailable(provider.ascendantID))
                #expect(error.reasonCode == "runtimeInstanceUnavailable")
            }
        }
    }

    @Test("duplicate labels leave provider selection and Node identity intact")
    func reportsNodeAmbiguity() async throws {
        let namespace = namespaced("ambiguous")
        let first = try await startProvider(
            namespace: namespace,
            name: "gnostic-diagnostics-provider-a"
        )
        defer { first.manager.stop() }
        let second = try await startProvider(
            namespace: namespace,
            name: "gnostic-diagnostics-provider-b"
        )
        defer { second.manager.stop() }
        var handlers: [CallHandlerRegistration] = []
        defer { handlers.forEach { $0.cancel() } }
        for provider in [first, second] {
            let node = nodeSnapshot(
                ascendantID: provider.ascendantID, timelineID: provider.timelineID, workspaceID: UUID(),
                nodeID: provider.nodeID, label: "studio"
            )
            let registrations = try await DiagnosticsProvider(
                node: { node }, runtimeInstance: { _ in fatalError("unused") }, timeline: { _ in fatalError("unused") }
            ).register(on: provider.manager)
            handlers.append(contentsOf: registrations)
        }

        try await withSession(broker: .init(host: host, port: port, namespace: namespace, transport: .mqtt)) { session in
            try await session.discover()
            let client = try session.diagnosticsClient(timeout: .seconds(1))
            for provider in [first, second] {
                let read = try await client.node(providerID: provider.providerID)
                #expect(read.label == "studio")
                #expect(read.nodeID == provider.nodeID)
            }
            do {
                _ = try await client.node()
                Issue.record("an ambiguous Node diagnostics target was accepted")
            } catch let error as GnosticDiagnosticsClientError {
                #expect(error == .nodeAmbiguous)
            }
        }
    }

    @Test("rejects an unadvertised Ascendant")
    func rejectsUnadvertisedAscendant() async throws {
        let namespace = namespaced("unadvertised")
        try await withSession(broker: .init(host: host, port: port, namespace: namespace, transport: .mqtt)) { session in
            let client = try session.diagnosticsClient(timeout: .milliseconds(300))
            let ascendantID = UUID()
            do {
                _ = try await client.runtimeInstance(ascendantID)
                Issue.record("an unadvertised Ascendant was accepted")
            } catch let error as GnosticDiagnosticsClientError {
                #expect(error == .runtimeInstanceUnavailable(ascendantID))
            }
        }
    }

    @Test("rejects an explicit provider that does not own the Ascendant")
    func rejectsProviderMismatch() async throws {
        let namespace = namespaced("mismatch")
        let provider = try await startProvider(namespace: namespace)
        defer { provider.manager.stop() }

        try await withSession(broker: .init(host: host, port: port, namespace: namespace, transport: .mqtt)) { session in
            try await session.discover()
            let client = try session.diagnosticsClient(timeout: .seconds(1))
            do {
                _ = try await client.runtimeInstance(provider.ascendantID, providerID: UUID().uuidString)
                Issue.record("a provider that does not own the Ascendant was accepted")
            } catch let error as GnosticDiagnosticsClientError {
                #expect(error == .providerMismatch)
            }
        }
    }

    @Test("a legacy diagnostics snapshot cannot masquerade as a complete paged result")
    func rejectsLegacySnapshot() async throws {
        let namespace = namespaced("legacy-diagnostics")
        let provider = try await startProvider(namespace: namespace)
        defer { provider.manager.stop() }
        let snapshot = nodeSnapshot(
            ascendantID: provider.ascendantID, timelineID: provider.timelineID, workspaceID: UUID()
        )
        let registration = try await provider.manager.registerCallHandler(
            operation: DiagnosticsProvider.nodeOperation
        ) { _ in
            let data = try GnosticWirePayload.encode(snapshot, context: "legacy diagnostics")
            return .success(result: String(decoding: data, as: UTF8.self))
        }
        defer { registration.cancel() }
        try await withSession(broker: .init(host: host, port: port, namespace: namespace, transport: .mqtt)) { session in
            try await session.discover()
            let client = try session.diagnosticsClient(timeout: .seconds(2))
            do {
                _ = try await client.node(providerID: provider.providerID)
                Issue.record("accepted a legacy snapshot with unknown completeness")
            } catch let error as GnosticDiagnosticsClientError {
                #expect(error.reasonCode == "diagnosticsPagingUnavailable")
            }
        }
    }

    enum InvalidContinuation: CaseIterable { case empty, duplicate, changedLabel }

    @Test("a malformed diagnostics continuation fails the whole read", arguments: InvalidContinuation.allCases)
    func rejectsIncompleteOrDuplicatePages(_ invalid: InvalidContinuation) async throws {
        let namespace = namespaced("bad-page")
        let provider = try await startProvider(namespace: namespace)
        defer { provider.manager.stop() }
        let snapshot = nodeSnapshot(
            ascendantID: provider.ascendantID, timelineID: provider.timelineID, workspaceID: UUID()
        )
        // Construct the malformed continuation directly. Production page
        // slicing would omit the label after the first page.
        let renamed = NodeDiagnostics(
            nodeID: snapshot.nodeID, label: "changed", runtimeInstances: [],
            timelines: snapshot.timelines, workspaces: [], turns: snapshot.turns, observer: snapshot.observer
        )
        let registration = try await provider.manager.registerCallHandler(
            operation: DiagnosticsProvider.nodeOperation
        ) { call in
            let request = try JSONDecoder().decode(
                DiagnosticsPageRequest.self, from: Data((call.parameters ?? "").utf8)
            )
            let first = request.page?.cursor == nil
            let item = snapshot.page(offset: 0, count: 1)
            let continuation = switch invalid {
            case .empty: snapshot.page(offset: 1, count: 0)
            case .duplicate: item
            case .changedLabel: renamed
            }
            let page = DiagnosticsPage(
                snapshot: first ? item : continuation,
                totalItems: 2, nextCursor: first ? "next" : nil
            )
            let data = try GnosticWirePayload.encode(page, context: "test diagnostics")
            return .success(result: String(decoding: data, as: UTF8.self))
        }
        defer { registration.cancel() }
        try await withSession(broker: .init(host: host, port: port, namespace: namespace, transport: .mqtt)) { session in
            try await session.discover()
            let client = try session.diagnosticsClient(timeout: .seconds(2))
            do {
                _ = try await client.node(providerID: provider.providerID)
                Issue.record("accepted a malformed diagnostics traversal")
            } catch let error as GnosticDiagnosticsClientError {
                #expect(error.reasonCode == "invalidDiagnosticsPage")
            }
        }
    }

    @Test("maps a serve protocol failure to a structured error")
    func mapsServeFailureToStructuredError() async throws {
        let namespace = namespaced("serve-failure")
        let provider = try await startProvider(namespace: namespace)
        defer { provider.manager.stop() }
        let registration = try await provider.manager.registerCallHandler(
            operation: DiagnosticsProvider.nodeOperation
        ) { _ in
            .failure(
                code: 409,
                message: GnosticProtocol.failureMessage(
                    reasonCode: "diagnosticsConflict",
                    message: "The diagnostics read conflicted with a lifecycle change.",
                    statusCode: 409
                )
            )
        }
        defer { registration.cancel() }

        try await withSession(broker: .init(host: host, port: port, namespace: namespace, transport: .mqtt)) { session in
            try await session.discover()
            let client = try session.diagnosticsClient(timeout: .seconds(1))
            do {
                _ = try await client.node(providerID: provider.providerID)
                Issue.record("a failed diagnostics read did not throw")
            } catch let error as GnosticDiagnosticsClientError {
                #expect(error == .callFailed(
                    reasonCode: "diagnosticsConflict", statusCode: 409, retryable: false,
                    message: "The diagnostics read conflicted with a lifecycle change."
                ))
                #expect(error.reasonCode == "diagnosticsConflict")
            }
        }
    }

    @Test("diagnostics client requires a running session")
    func requiresRunningSession() async throws {
        let session = try GnosticConsumerSession(
            broker: .init(host: host, port: port, namespace: namespaced("not-started"), transport: .mqtt),
            connectTimeout: .milliseconds(500)
        )
        defer { Task { @MainActor in await session.stop() } }

        do {
            _ = try session.diagnosticsClient()
            Issue.record("a diagnostics client was created without a running session")
        } catch let error as GnosticConsumerSessionError {
            #expect(error == .notStarted)
        }
    }

    @Test("reason codes are stable")
    func reasonCodesAreStable() {
        let id = UUID()
        #expect(GnosticDiagnosticsClientError.nodeUnavailable.reasonCode == "nodeUnavailable")
        #expect(GnosticDiagnosticsClientError.nodeAmbiguous.reasonCode == "nodeAmbiguous")
        #expect(GnosticDiagnosticsClientError.runtimeInstanceUnavailable(id).reasonCode == "runtimeInstanceUnavailable")
        #expect(GnosticDiagnosticsClientError.runtimeInstanceAmbiguous(id).reasonCode == "runtimeInstanceAmbiguous")
        #expect(GnosticDiagnosticsClientError.timelineUnavailable(id).reasonCode == "timelineUnavailable")
        #expect(GnosticDiagnosticsClientError.timelineAmbiguous(id).reasonCode == "timelineAmbiguous")
        #expect(GnosticDiagnosticsClientError.providerMismatch.reasonCode == "providerMismatch")
        #expect(GnosticDiagnosticsClientError
            .callFailed(reasonCode: "diagnosticsConflict", statusCode: 409, retryable: true)
            .reasonCode == "diagnosticsConflict")
    }

    private struct AdvertisedProvider {
        let manager: CommunicationManager
        let providerID: String
        let nodeID: UUID
        let ascendantID: UUID
        let timelineID: UUID
    }

    private func nodeSnapshot(
        ascendantID: UUID, timelineID: UUID, workspaceID: UUID, nodeID: UUID = UUID(), label: String? = nil
    ) -> NodeDiagnostics {
        NodeDiagnostics(
            nodeID: nodeID, label: label,
            runtimeInstances: [
                DiagnosticsRuntimeInstanceSummary(id: ascendantID, name: "Diagnostics Ascendant", health: .healthy, quarantined: false),
            ],
            timelines: [
                DiagnosticsTimelineSummary(id: timelineID, title: "Diagnostics Timeline", runtimeInstanceID: ascendantID),
            ],
            workspaces: [
                DiagnosticsWorkspaceSummary(id: workspaceID, uri: "workspace://alpha", status: .available),
            ],
            turns: DiagnosticsTurnCounters(inFlight: 1, completed: 2, observationPending: 0, observationClosed: true),
            observer: DiagnosticsObserverDrain(
                liveObservations: 0,
                cleanupFailures: 0,
                retainedInFlight: 1,
                retainedCompleted: 2,
                retainedTombstones: 0
            )
        )
    }

    private func ascendantSnapshot(ascendantID: UUID, timelineID: UUID) -> RuntimeInstanceDiagnostics {
        RuntimeInstanceDiagnostics(
            runtimeInstance: DiagnosticsRuntimeInstanceSummary(id: ascendantID, name: "Diagnostics Ascendant", health: .healthy, quarantined: false),
            description: "Offline diagnostics provider.",
            timelines: []
        )
    }

    private func registerDiagnostics(
        on manager: CommunicationManager,
        node: NodeDiagnostics,
        ascendant: RuntimeInstanceDiagnostics,
        timeline: TimelineDiagnostics
    ) async throws -> [CallHandlerRegistration] {
        try await DiagnosticsProvider(
            node: { node }, runtimeInstance: { _ in ascendant }, timeline: { _ in timeline }
        ).register(on: manager)
    }

    private func namespaced(_ label: String) -> String {
        "gnostic-diagnostics-client-\(label)-\(UUID().uuidString.prefix(8))"
    }

    private func makeProvider(namespace: String, name: String) throws -> CommunicationManager {
        try CommunicationManager(
            identity: Identity(name: name),
            communicationOptions: CommunicationOptions(
                namespace: namespace,
                shouldEnableCrossNamespacing: false,
                mqttClientOptions: MQTTClientOptions(
                    host: host,
                    port: UInt16(port),
                    shouldTryMDNSDiscovery: false,
                    autoReconnect: false
                ),
                shouldAutoStart: false
            ),
            commonOptions: nil
        )
    }

    private func startProvider(
        namespace: String,
        name: String = "gnostic-diagnostics-provider",
        ascendantID: UUID = UUID(),
        timelineID: UUID = UUID(),
        advertisesRuntimeInstance: Bool = true
    ) async throws -> AdvertisedProvider {
        let manager = try makeProvider(namespace: namespace, name: name)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let nodeID = UUID()
        if advertisesRuntimeInstance {
            manager.publishAdvertise(GnosticRuntimeInstanceObject(
                id: ascendantID,
                name: "Diagnostics Runtime",
                kind: "acp",
                nodeID: nodeID,
                rawCapabilities: ["session": .dictionary([:])]
            ))
        }
        manager.publishAdvertise(GnosticTimelineObject(timeline: RuntimeInstanceTimeline(
            id: timelineID,
            title: "Diagnostics Timeline",
            attachedWorkspaceIDs: [],
            runtimeInstanceID: ascendantID,
            isArchived: false,
            isPrivate: false,
            createdAt: now,
            updatedAt: now
        )))
        try await manager.startAndWaitUntilReady()
        return AdvertisedProvider(
            manager: manager,
            providerID: manager.identity.objectId.string,
            nodeID: nodeID,
            ascendantID: ascendantID,
            timelineID: timelineID
        )
    }

    private func withSession(
        broker: GnosticBrokerSettings,
        connectTimeout: Duration = .seconds(3),
        discoverTimeout: Duration = .seconds(1),
        _ body: (GnosticConsumerSession) async throws -> Void
    ) async throws {
        let session = try GnosticConsumerSession(
            broker: broker,
            connectTimeout: connectTimeout,
            discoverTimeout: discoverTimeout
        )
        do {
            try await session.start()
            try await body(session)
        } catch {
            await session.stop()
            throw error
        }
        await session.stop()
    }
}
