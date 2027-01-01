// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import Foundation
import GnosticCore
import Testing

@testable import GnosticCLI

@Suite("Inspect diagnostics commands", .timeLimit(.minutes(1)))
@MainActor
struct InspectDiagnosticsCommandsTests {
    @Test("reads live node diagnostics through the CLI session without a payload")
    func readsNodeDiagnosticsThroughSession() async throws {
        let namespace = uniqueNamespace()
        let provider = try await startProvider(namespace: namespace)
        defer { provider.manager.stop() }
        let secret = "sk-live-SUPERSECRET"
        let snapshot = NodeDiagnostics(
            nodeID: UUID(),
            runtimeInstances: [
                DiagnosticsRuntimeInstanceSummary(id: provider.runtimeInstanceID, name: "CLI Runtime instance", health: .healthy, quarantined: false),
            ],
            timelines: [
                DiagnosticsTimelineSummary(
                    id: provider.timelineID,
                    title: "CLI Timeline",
                    runtimeInstanceID: provider.runtimeInstanceID
                ),
            ],
            workspaces: [],
            turns: DiagnosticsTurnCounters(inFlight: 0, completed: 1, observationPending: 0, observationClosed: true),
            observer: DiagnosticsObserverDrain(
                liveObservations: 0,
                cleanupFailures: 0,
                retainedInFlight: 0,
                retainedCompleted: 1,
                retainedTombstones: 0
            )
        )
        let registrations = try await DiagnosticsProvider(
            node: { snapshot },
            runtimeInstance: { _ in throw NodeRuntimeError.notRunning },
            timeline: { _ in throw NodeRuntimeError.notRunning }
        ).register(on: provider.manager)
        defer { registrations.forEach { $0.cancel() } }

        let read = try await InspectDiagnosticsSession(values: connectionValues(namespace: namespace))
            .node(providerID: provider.providerID)
        #expect(read == snapshot)

        let text = InspectRenderer.nodeText(read)
        #expect(text.contains("CLI Runtime instance"))
        #expect(!text.contains(secret))

        let json = try InspectRenderer.diagnosticsJSON(read)
        #expect(!json.contains(secret))
        #expect(!json.contains("\"payload\""))
    }

    @Test("degrades clearly when the Node advertises no Runtime instance")
    func degradesWhenNoRuntimeInstanceIsAdvertised() async throws {
        let namespace = uniqueNamespace()
        let provider = try await startProvider(namespace: namespace, advertisesRuntimeInstance: false)
        defer { provider.manager.stop() }

        do {
            _ = try await InspectDiagnosticsSession(values: connectionValues(namespace: namespace))
                .node(providerID: provider.providerID)
            Issue.record("a Node without a Runtime instance was accepted")
        } catch let error as InspectError {
            #expect(error.reasonCode == "diagnosticsUnavailable")
            #expect(error.errorDescription?.contains("advertises a Runtime instance") == true)
        }
    }

    private func uniqueNamespace() -> String {
        "gnostic-inspect-diagnostics-\(UUID().uuidString.lowercased())"
    }

    private func connectionValues(namespace: String) -> InspectConnectionValues {
        InspectConnectionValues(transport: .mqtt, host: "127.0.0.1", port: 1883, namespace: namespace, observeSeconds: 1.5)
    }

    private struct AdvertisedProvider {
        let manager: CommunicationManager
        let providerID: String
        let runtimeInstanceID: UUID
        let timelineID: UUID
    }

    private func startProvider(namespace: String, advertisesRuntimeInstance: Bool = true) async throws -> AdvertisedProvider {
        let manager = try CommunicationManager(
            identity: Identity(name: "gnostic-inspect-diagnostics-provider"),
            communicationOptions: CommunicationOptions(
                namespace: namespace,
                shouldEnableCrossNamespacing: false,
                mqttClientOptions: MQTTClientOptions(
                    host: "127.0.0.1",
                    port: 1883,
                    shouldTryMDNSDiscovery: false,
                    autoReconnect: false
                ),
                shouldAutoStart: false
            ),
            commonOptions: nil
        )
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let runtimeInstanceID = UUID()
        let timelineID = UUID()
        if advertisesRuntimeInstance {
            manager.publishAdvertise(GnosticRuntimeInstanceObject(
                id: runtimeInstanceID,
                name: "CLI Runtime",
                kind: "acp",
                nodeID: UUID(),
                rawCapabilities: ["session": .dictionary([:])]
            ))
        }
        manager.publishAdvertise(GnosticTimelineObject(timeline: RuntimeInstanceTimeline(
            id: timelineID,
            title: "CLI Timeline",
            attachedWorkspaceIDs: [],
            runtimeInstanceID: runtimeInstanceID,
            isArchived: false,
            isPrivate: false,
            createdAt: now,
            updatedAt: now
        )))
        try await manager.startAndWaitUntilReady()
        return AdvertisedProvider(
            manager: manager,
            providerID: manager.identity.objectId.string,
            runtimeInstanceID: runtimeInstanceID,
            timelineID: timelineID
        )
    }
}
