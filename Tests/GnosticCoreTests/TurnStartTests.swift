// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticProtocol
import Testing

@testable import GnosticCore

/// A Turn on a hidden Timeline first waits until its Node advertises the
/// Timeline. These tests need no broker: the wait is a closure.
@Suite("Start of a Turn")
@MainActor
struct TurnStartTests {
    private let runtimeInstanceID = UUID.makeVersion4()
    private let timelineID = UUID.makeVersion4()

    private func service(
        provider: StubBackendSessionProvider,
        turnStarts: @escaping @MainActor (UUID) async -> Void,
        turnEnds: @escaping @MainActor (UUID) -> Void = { _ in }
    ) throws -> TurnService {
        let manifest = NodeManifest(
            broker: .init(host: "127.0.0.1", port: 1883, namespace: "turn-start"),
            node: .init(id: .makeVersion4()),
            runtimeInstances: [.init(id: runtimeInstanceID, name: "Echo", defaultTimelineID: timelineID, kind: "example-echo")],
            timelines: [.init(id: timelineID, title: "Hidden", runtimeInstanceID: runtimeInstanceID)]
        )
        let node = try CommunicationManager(
            identity: .init(name: "node"),
            communicationOptions: .init(namespace: "turn-start", mqttClientOptions: MQTTClientOptions()),
            commonOptions: nil
        )
        let catalog = NetworkCatalog()
        return TurnService(
            registry: try NodeRegistry(
                plan: manifest.compileLaunchPlan(),
                operatedTimelines: [RuntimeInstanceTimeline(
                    id: timelineID, title: "Hidden", attachedWorkspaceIDs: [], runtimeInstanceID: runtimeInstanceID,
                    isArchived: false, isPrivate: false, createdAt: .now, updatedAt: .now
                )]
            ),
            coordinator: TurnCoordinator(),
            updates: TurnUpdateStore(),
            backendProvider: provider,
            remoteRouter: RemoteTurnRouter(
                communication: node, catalog: catalog,
                subscription: GnosticSubscription(catalog: catalog, communicationManager: node), isRunning: { true }
            ),
            turnStarts: turnStarts,
            turnEnds: turnEnds
        )
    }

    @Test("the Runtime gets the prompt only after the Timeline is advertised")
    func order() async throws {
        var steps: [String] = []
        let backend = EchoRuntimeBackend(
            runtimeInstance: .init(id: runtimeInstanceID, name: "Echo", defaultTimelineID: timelineID, kind: "example-echo"),
            timelines: [.init(id: timelineID, title: "Hidden", runtimeInstanceID: runtimeInstanceID)]
        )
        backend.onTurn = { _ in steps.append("prompt") }
        let provider = StubBackendSessionProvider()
        provider.install(backend, for: runtimeInstanceID)
        let service = try service(provider: provider, turnStarts: { _ in
            steps.append("wait")
            try? await Task.sleep(for: .milliseconds(100))
            steps.append("advertised")
        }, turnEnds: { _ in steps.append("end") })
        let result = try await service.turn(.init(message: "hi", timelineID: timelineID, clientTurnID: "ordered"))
        #expect(result.text == "echo: hi")
        #expect(steps == ["wait", "advertised", "prompt", "end"])
    }

    @Test("a Turn that is cancelled while it waits does not ask for its Runtime")
    func cancelledWhileItWaits() async throws {
        var waiting: TurnService?
        var ended = false
        // The Runtime is stopped: a request for it fails with another error.
        let service = try service(provider: StubBackendSessionProvider(), turnStarts: { timelineID in
            let cancelled = await waiting?.cancelTurn(timelineID: timelineID, clientTurnID: "cancelled")
            #expect(cancelled == true)
        }, turnEnds: { _ in ended = true })
        waiting = service
        let error = await #expect(throws: TurnError.self) {
            _ = try await service.turn(.init(message: "hi", timelineID: timelineID, clientTurnID: "cancelled"))
        }
        #expect(error == .cancelled(timelineID: timelineID, clientTurnID: "cancelled"))
        #expect(ended)
    }
}
