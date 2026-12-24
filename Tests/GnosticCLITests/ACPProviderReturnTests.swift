// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
@testable import GnosticACPFrontend
import GnosticClient
import GnosticProtocol
import Testing

@Suite("gnostic acp after a short outage")
struct ACPProviderReturnTests {
    @Test("a provider that advertises again is online again")
    @MainActor
    func returnedProviderIsOnline() throws {
        let client = try RemoteTurnClient(host: "127.0.0.1", port: 1883, namespace: "provider-return", transport: .mqtt)
        client.apply(.providerEvicted("NODE-A"))
        client.apply(.providerEvicted("node-b"))
        #expect(client.evictedProviderIDs == ["node-a", "node-b"])
        client.apply(.advertised(NetworkCatalogEntry(
            objectID: UUID(), objectType: GnosticObjectType.runtimeInstance, protocolMajor: GnosticProtocol.currentMajor,
            providerID: "node-a", name: "Runtime", knownProperties: [:], dynamicProperties: [:], workspace: nil
        )))
        #expect(client.evictedProviderIDs == ["node-b"])
    }

    @Test("a call that an outage ended reports the outage, although the provider is back")
    @MainActor
    func endedCallReportsTheOutage() async throws {
        let client = try RemoteTurnClient(host: "127.0.0.1", port: 1883, namespace: "provider-return", transport: .mqtt)
        let (started, start) = AsyncStream<Void>.makeStream()
        let call = Task { @MainActor in
            try await client.tracked("node-a") {
                start.finish()
                try await Task.sleep(for: .seconds(60))
            }
        }
        for await _ in started {}
        client.apply(.providerEvicted("node-a"))
        client.apply(.advertised(NetworkCatalogEntry(
            objectID: UUID(), objectType: GnosticObjectType.runtimeInstance, protocolMajor: GnosticProtocol.currentMajor,
            providerID: "node-a", name: "Runtime", knownProperties: [:], dynamicProperties: [:], workspace: nil
        )))
        await #expect { try await call.value } throws: { error in
            guard case RemoteTurnClientError.providerOffline("node-a") = error else { return false }
            return true
        }
    }

    @Test("a loss that the Turn client sees first is reported as providerOffline", arguments: [nil, "The owner left."])
    @MainActor
    func turnClientSeesTheLossFirst(nodeMessage: String?) async throws {
        let client = try RemoteTurnClient(host: "127.0.0.1", port: 1883, namespace: "provider-return", transport: .mqtt)
        await #expect {
            try await client.tracked("node-a") {
                throw GnosticTurnClientError.callFailed(
                    reasonCode: "providerOffline", statusCode: 503, retryable: true, message: nodeMessage
                )
            }
        } throws: { error in
            guard case RemoteTurnClientError.providerOffline("node-a") = error else { return nodeMessage != nil }
            return nodeMessage == nil
        }
    }

    @Test("a Timeline is absent only when the Node that owns it is visible")
    func absenceNeedsTheOwningNode() {
        let timeline = UUID(), owner = UUID(), other = UUID()
        let otherOnly = TimelinePresenceSnapshot(providersByTimeline: [:], nodeIDs: [other])
        #expect(otherOnly.presence(of: timeline, ownedBy: owner) == .indeterminate)
        #expect(otherOnly.presence(of: timeline, ownedBy: nil) == .indeterminate)
        let both = TimelinePresenceSnapshot(providersByTimeline: [:], nodeIDs: [other, owner])
        #expect(both.presence(of: timeline, ownedBy: owner) == .absent)
        let listed = TimelinePresenceSnapshot(providersByTimeline: [timeline: ["a"]], nodeIDs: [])
        #expect(listed.presence(of: timeline, ownedBy: owner) == .present(providerID: "a"))
    }
}
