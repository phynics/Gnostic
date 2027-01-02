// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import Testing

@_spi(RuntimeHost) @testable import GnosticCore

@Suite("Runtime terminal observation integration")
struct RuntimeObservationIntegrationTests {
    @Test("the default runtime path has no live observation effect")
    @MainActor
    func absentObserverPreservesRuntimeBehavior() async throws {
        let timelineID = UUID()
        let runtimeInstanceID = UUID()
        let manifest = makeManifest(namespace: "runtime-observation-empty", runtimeInstanceID: runtimeInstanceID, timelineID: timelineID)
        var adapters = NodeRuntimeAdapters.default
        adapters.runtimeInstances.registerBackend(kind: "example-echo") { runtimeInstance, _, _, timelines in
            EchoRuntimeBackend(runtimeInstance: runtimeInstance, timelines: timelines)
        }

        let runtime = try await NodeRuntime(plan: manifest.compileLaunchPlan(), adapters: adapters)
        try await runtime.start()
        let result = try await runtime.turn(.init(message: "hello", timelineID: timelineID, clientTurnID: "empty-observer"))

        #expect(result.text == "echo: hello")
        let active = await runtime.observationSnapshot()
        #expect(active.state == .active)
        #expect(active.liveEffects.isEmpty)

        await runtime.shutdown()
        let disposed = await runtime.observationSnapshot()
        #expect(disposed.state == .disposed)
        #expect(disposed.liveEffects.isEmpty)
    }

    @Test("NodeRuntime adapters install one generic terminal observer")
    @MainActor
    func installedObserverReceivesOriginalTurnOnly() async throws {
        let timelineID = UUID()
        let runtimeInstanceID = UUID()
        let observer = RecordingTerminalObserver()
        let manifest = makeManifest(namespace: "runtime-observation-installed", runtimeInstanceID: runtimeInstanceID, timelineID: timelineID)
        var adapters = NodeRuntimeAdapters.default
        adapters.runtimeInstances.registerBackend(kind: "example-echo") { runtimeInstance, _, _, timelines in
            EchoRuntimeBackend(runtimeInstance: runtimeInstance, timelines: timelines)
        }
        adapters.terminalTurnObservers = [observer]

        let runtime = try await NodeRuntime(plan: manifest.compileLaunchPlan(), adapters: adapters)
        try await runtime.start()
        let request = TurnRequest(message: "hello", timelineID: timelineID, clientTurnID: "installed-observer")
        let first = try await runtime.turn(request)
        let replay = try await runtime.turn(request)

        let records = await observer.records
        #expect(first.text == "echo: hello")
        #expect(replay.replayed)
        #expect(records.count == 1)
        let record = try #require(records.first)
        #expect(record.runtimeInstanceID == runtimeInstanceID)
        #expect(record.timelineID == timelineID)
        #expect(record.clientTurnID == request.clientTurnID)
        #expect(record.outcome == .succeeded)
        #expect(!record.operationID.isEmpty)

        let snapshots = await runtime.allEffectSnapshots()
        let allowedScopes: Set<String> = [
            "gnostic-subscription", "turn-observation", "node-runtime-host",
            "turn-update-publisher", "network-resolution", "node-transport",
            "transport-registrations", "transport-responders", "transport-permission",
            "transport-advertisements",
        ]
        let allowedLabels: Set<String> = [
            "observe-presence", "observe-transport-state",
            "turn-observation", "workspace-handler", "workspace-query-responder", "turn",
            "turn-replay", "turn-cancel", "permission-handler", "permission-observation", "session-config", "session-options", "timeline-status",
            "timeline-history",
            "timeline-management", "workspace-operations", "diagnostics", "advertisement-teardown",
            "advertisements", "permission", "registrations", "responders", "turn-update-publisher",
            "network-resolution", "subscription", "transport",
        ]
        #expect(Set(snapshots.map(\.name)) == allowedScopes)
        #expect(Set(snapshots.flatMap(\.liveEffects).map(\.originScope)).isSubset(of: allowedScopes))
        #expect(Set(snapshots.flatMap(\.liveEffects).map(\.label)).isSubset(of: allowedLabels))
        #expect(snapshots.flatMap(\.liveEffects).allSatisfy { $0.label.utf8.count <= 64 })
        let subscription = try #require(snapshots.first { $0.name == "gnostic-subscription" })
        #expect(subscription.liveEffects.contains { $0.label == "observe-transport-state" && $0.originScope == "gnostic-subscription" })
        let host = try #require(snapshots.first { $0.name == "node-runtime-host" })
        #expect(Set(host.liveEffects.map(\.label)).isSuperset(of: ["subscription", "transport"]))

        await runtime.shutdown()
        #expect((await runtime.observationSnapshot()).state == .disposed)
        let stopped = await runtime.allEffectSnapshots()
        #expect(stopped.flatMap(\.liveEffects).allSatisfy { $0.label != "observe-transport-state" })
    }

    private func makeManifest(namespace: String, runtimeInstanceID: UUID, timelineID: UUID) -> NodeManifest {
        NodeManifest(
            broker: .init(host: "127.0.0.1", port: 1883, namespace: namespace),
            node: .init(id: UUID()),
            runtimeInstances: [.init(id: runtimeInstanceID, name: "Example", defaultTimelineID: timelineID, kind: "example-echo")],
            timelines: [.init(id: timelineID, title: "Default", runtimeInstanceID: runtimeInstanceID)]
        )
    }
}

private actor RecordingTerminalObserver: TerminalTurnObserving {
    private(set) var records: [TerminalTurnRecord] = []

    func observe(_ record: TerminalTurnRecord) async throws {
        records.append(record)
    }
}
