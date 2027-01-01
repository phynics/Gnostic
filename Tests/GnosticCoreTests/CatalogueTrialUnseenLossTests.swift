// Disposable experiment for phynics/axoloty#1384. Not for merge.
// Copied from Gnostic fbca94d. The checks of a counter that main lacks are left out.

import Foundation
@testable import GnosticCore
import GnosticProtocol
import Testing

@Suite("unseenLoss1000")
struct UnseenLossTests {
    private let owner = UUID().uuidString.lowercased()

    private func workspace(_ id: UUID) -> AdvertiseEventSnapshot {
        .init(sourceId: owner, object: .init(
            objectId: id.uuidString, coreType: .coatyObject, objectType: GnosticObjectType.workspace,
            name: "Workspace", payload: #"{"protocolMajor":3,"uri":"workspace://fixture"}"#
        ))
    }

    private func resolve(_ advertisement: AdvertiseEventSnapshot, in catalog: NetworkCatalog) async {
        await catalog.ingestResolutionResponse(
            .init(
                eventType: "RSV", sourceId: advertisement.sourceId, correlationId: nil, payload: "{}",
                object: advertisement.object, objects: nil
            ),
            startedAt: await catalog.workspaceAdvertisementSnapshot(),
            trackZenohPresence: true
        )
    }

    @Test("Loss before the first Workspace advertisement blocks only the affected Resolve", arguments: [false, true])
    func lossBeforeFirstWorkspaceAdvertisement(identityLost: Bool) async {
        let catalog = NetworkCatalog()
        let id = UUID(), sibling = UUID()
        let other = UUID().uuidString.lowercased()
        let start = await catalog.workspaceAdvertisementSnapshot()
        let delayed = ResponseEventSnapshot(
            eventType: "RSV", sourceId: owner, correlationId: nil, payload: "{}",
            object: nil, objects: [workspace(id).object, workspace(sibling).object]
        )
        await catalog.ingest(DeadvertiseEventSnapshot(
            sourceId: owner, objectIds: [identityLost ? owner : id.uuidString]
        ))
        await catalog.ingestResolutionResponse(delayed, startedAt: start)
        #expect(await catalog.object(id: id, providerID: owner) == nil)
        let siblingEntry = await catalog.object(id: sibling, providerID: owner)
        #expect((siblingEntry == nil) == identityLost)

        await catalog.ingestResolutionResponse(.init(
            eventType: "RSV", sourceId: other, correlationId: nil, payload: "{}",
            object: workspace(id).object, objects: nil
        ), startedAt: start)
        #expect(await catalog.object(id: id, providerID: other) != nil)
        await resolve(workspace(id), in: catalog)
        #expect(await catalog.object(id: id, providerID: owner) != nil)
    }

    @Test("Unseen Workspace and provider losses share bounded history")
    func unseenWorkspaceLossChurn() async {
        let catalog = NetworkCatalog()
        let id = UUID()
        let start = await catalog.workspaceAdvertisementSnapshot()
        let reply = ResponseEventSnapshot(
            eventType: "RSV", sourceId: owner, correlationId: nil, payload: "{}",
            object: workspace(id).object, objects: nil
        )
        let other = UUID().uuidString.lowercased()
        await catalog.ingest(DeadvertiseEventSnapshot(
            sourceId: other, objectIds: (0..<513).map { _ in UUID().uuidString }
        ))
        let sibling = UUID()
        await catalog.ingestResolutionResponse(.init(
            eventType: "RSV", sourceId: owner, correlationId: nil, payload: "{}",
            object: workspace(sibling).object, objects: nil
        ), startedAt: start)
        #expect(await catalog.object(id: sibling, providerID: owner) != nil)

        await catalog.ingest(DeadvertiseEventSnapshot(sourceId: owner, objectIds: [owner]))
        for _ in 0..<512 {
            let provider = UUID().uuidString.lowercased()
            await catalog.ingest(DeadvertiseEventSnapshot(sourceId: provider, objectIds: [UUID().uuidString]))
            await catalog.ingest(DeadvertiseEventSnapshot(sourceId: provider, objectIds: [provider]))
        }
        await catalog.ingestResolutionResponse(reply, startedAt: start)
        #expect(await catalog.object(id: id, providerID: owner) == nil)
        await resolve(workspace(id), in: catalog)
        #expect(await catalog.object(id: id, providerID: owner) != nil)
        await catalog.invalidateRemotePresence()
    }
}
