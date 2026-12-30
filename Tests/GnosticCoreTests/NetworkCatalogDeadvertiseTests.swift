// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import AxolotyWire
import Foundation
@testable import GnosticCore
import GnosticProtocol
import Testing

/// Axoloty 1.0.1 delivers every well-formed deadvertisement: unknown IDs, IDs that
/// aren't UUIDs, an empty list, and repeats. The catalog must stay correct for each.
@Suite("Network catalog deadvertisement")
struct NetworkCatalogDeadvertiseTests {
    private let owner = UUID().uuidString.lowercased()

    private func advertised(_ timelineID: UUID, workspaceID: UUID = UUID()) -> AdvertiseEventSnapshot {
        let payload = """
        {"protocolMajor":3,"objectId":"\(timelineID.uuidString.lowercased())","coreType":"CoatyObject","objectType":"\(GnosticObjectType.timeline)","name":"Remote timeline","title":"Remote timeline","isArchived":false,"attachedWorkspaceIDs":["\(workspaceID.uuidString.lowercased())"]}
        """
        return AdvertiseEventSnapshot(sourceId: owner, object: CoatyObjectSnapshot(
            objectId: timelineID.uuidString.lowercased(),
            coreType: .coatyObject,
            objectType: GnosticObjectType.timeline,
            name: "Remote timeline",
            payload: payload
        ))
    }

    /// The changes reported by `body`, ended by a provider eviction used as a marker.
    private func changes(
        in catalog: NetworkCatalog,
        during body: () async -> Void
    ) async -> [NetworkCatalogChange] {
        let stream = await catalog.changes()
        await body()
        let marker = UUID().uuidString.lowercased()
        await catalog.ingest(DeadvertiseEventSnapshot(sourceId: marker, objectIds: [marker]))
        var seen: [NetworkCatalogChange] = []
        for await change in stream {
            if case let .providerEvicted(id) = change, id == marker { break }
            seen.append(change)
        }
        return seen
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

    @Test("A repeated Zenoh advertisement or Resolve renews evidence without reporting another change")
    func quietZenohRefresh() async throws {
        let catalog = NetworkCatalog()
        let timeline = advertised(UUID())
        await catalog.ingestLeasedAdvertisement(timeline)
        let seen = await changes(in: catalog) {
            await catalog.ingestLeasedAdvertisement(timeline)
            await resolve(timeline, in: catalog)
        }
        #expect(seen.isEmpty)
        let changed = advertised(try #require(UUID(uuidString: timeline.object.objectId)))
        let updates = await changes(in: catalog) { await catalog.ingestLeasedAdvertisement(changed) }
        #expect(updates.count == 1)
    }

    @Test("A batch of expirations cannot displace the provider a Turn is watching")
    func simultaneousProviderExpiry() async throws {
        let catalog = NetworkCatalog()
        var watchers: [(String, AsyncStream<String>)] = []
        for _ in 0..<18 {
            let provider = UUID().uuidString.lowercased()
            await catalog.ingestLeasedAdvertisement(.init(sourceId: provider, object: advertised(UUID()).object))
            watchers.append((provider, await catalog.providerEvictionStream(for: provider.uppercased())))
        }
        let now = SuspendingClock.now
        await catalog.expireZenohResolutions(now: now, tableFull: true)
        await catalog.expireZenohResolutions(now: now + .seconds(46))
        #expect(await catalog.networkObjects().isEmpty)

        // Delay every reader until the entire batch has been emitted.
        for (provider, stream) in watchers {
            let reader = Task {
                for await id in stream where id == provider { return true }
                return false
            }
            defer { reader.cancel() }
            let delivered = await BoundedWait.run(timeout: .seconds(1)) { await reader.value }
            #expect(delivered == true, "Missed eviction of \(provider)")
        }
    }

    @Test("A provider arriving after a full sample still expires when the next sample has room")
    func providerBetweenCapacitySamples() async throws {
        let catalog = NetworkCatalog()
        await catalog.expireZenohResolutions(tableFull: true)
        await catalog.ingestLeasedAdvertisement(advertised(UUID()))
        await catalog.expireZenohResolutions(tableFull: false)
        #expect(await catalog.networkObjects().count == 1)
        await catalog.expireZenohResolutions(now: .now + .seconds(46))
        #expect(await catalog.networkObjects().isEmpty)

        // Once the table has room again, new tracked objects can be quiet.
        await catalog.ingestLeasedAdvertisement(advertised(UUID()))
        await catalog.expireZenohResolutions(now: .now + .seconds(100))
        #expect(await catalog.networkObjects().count == 1)
    }

    @Test("An advertisement buffered through the first free sample still expires")
    @MainActor
    func bufferedProviderAcrossCapacitySamples() async throws {
        let manager = try CommunicationManager(
            identity: Identity(name: "client"),
            communicationOptions: CommunicationOptions(namespace: "buffered", mqttClientOptions: MQTTClientOptions()),
            commonOptions: nil
        )
        let catalog = NetworkCatalog()
        var changes = manager.observePresenceStream().makeAsyncIterator()
        let untracked = UUID(), tracked = UUID()
        let (events, input) = AsyncStream<RuntimeEventValue>.makeStream(bufferingPolicy: .bufferingNewest(64))
        func enqueue(_ id: UUID, at time: UInt32) throws {
            let payload = try #require(advertised(id).object.payload)
            input.yield(RuntimeEventValue(
                family: .advertise,
                context: RuntimeEventContext(sourceID: UUID16(bytes: UUID().uuid), namespace: "buffered", receiptTimeMS: time),
                value: Array(#"{"object":\#(payload)}"#.utf8)
            ))
        }

        let now = SuspendingClock.now
        let tick = CommunicationManager.uptimeMS()
        await catalog.expireZenohResolutions(now: now - .seconds(5), tableFull: true)
        try enqueue(untracked, at: tick &- 4_000)
        await catalog.expireZenohResolutions(now: now - .seconds(3))
        try enqueue(tracked, at: tick &- 2_000)
        await catalog.expireZenohResolutions(now: now - .seconds(1))
        input.finish()

        // Both events are still waiting in the runtime stream at transport loss
        // on a second catalog. Neither belongs to its next connection.
        let disconnected = NetworkCatalog()
        await disconnected.invalidateRemotePresence()
        let relay = CommunicationManager.relay(events)
        await relay.task.value
        for await event in relay.events {
            manager.emit(event.value, family: .advertise, deliveredAtMS: event.deliveredAtMS, receivedAt: event.receivedAt)
        }
        for _ in 0..<2 {
            guard case let .advertised(event, receivedAt) = try #require(await changes.next()) else {
                Issue.record("Expected an advertisement")
                return
            }
            await catalog.ingestLeasedAdvertisement(event, receivedAt: receivedAt)
            await disconnected.ingestLeasedAdvertisement(event, receivedAt: receivedAt)
        }
        #expect(await disconnected.networkObjects().isEmpty)
        #expect(Set(await catalog.networkObjects().map(\.objectID)) == [untracked, tracked])
        // The lease starts at receipt, four seconds before the relay caught up.
        await catalog.expireZenohResolutions(now: now + .seconds(42))
        #expect(await catalog.networkObjects().map(\.objectID) == [tracked])
    }

    @Test("A fresh Resolve precedes the first buffered advertisement from a provider", arguments: [true, false], [true, false])
    func resolutionBeforeBufferedAdvertisement(sameObject: Bool, fullBeforeResolve: Bool) async {
        let catalog = NetworkCatalog()
        let now = SuspendingClock.now
        let timeline = advertised(UUID())
        if fullBeforeResolve {
            await catalog.expireZenohResolutions(now: now - .seconds(41), tableFull: true)
            await catalog.expireZenohResolutions(now: now - .seconds(39))
        }
        await resolve(sameObject ? timeline : advertised(UUID()), in: catalog)
        if !fullBeforeResolve { await catalog.expireZenohResolutions(tableFull: true) }
        await catalog.expireZenohResolutions(now: now + .seconds(1))
        await catalog.ingestLeasedAdvertisement(timeline, receivedAt: now - .seconds(40))
        await catalog.expireZenohResolutions(now: now + .seconds(6))
        #expect(await catalog.networkObjects().count == (sameObject ? 1 : 2))
        await catalog.expireZenohResolutions(now: now + .seconds(46))
        #expect(await catalog.networkObjects().isEmpty)
    }

    @Test("A Resolve from discovery started before transport loss cannot restore a provider")
    func discoveryAcrossTransportLoss() async {
        let catalog = NetworkCatalog()
        let start = await catalog.workspaceAdvertisementSnapshot()
        let timeline = advertised(UUID())
        let response = ResponseEventSnapshot(
            eventType: "RSV", sourceId: owner, correlationId: nil, payload: "{}",
            object: timeline.object, objects: nil
        )
        await catalog.invalidateRemotePresence()
        await catalog.ingestResolutionResponse(response, startedAt: start, trackZenohPresence: true)
        #expect(await catalog.networkObjects().isEmpty)
        await resolve(timeline, in: catalog)
        #expect(await catalog.networkObjects().count == 1)
    }

    @Test("A new connection starts without the old table's capacity pressure")
    func saturationEndsWithTransport() async {
        let catalog = NetworkCatalog()
        let beforeLoss = SuspendingClock.now - .seconds(1)
        await catalog.expireZenohResolutions(tableFull: true)
        await catalog.invalidateRemotePresence()
        await catalog.ingestLeasedAdvertisement(advertised(UUID()), receivedAt: beforeLoss)
        #expect(await catalog.networkObjects().isEmpty)
        let returned = UUID()
        await catalog.ingestLeasedAdvertisement(advertised(returned))
        await catalog.expireZenohResolutions(now: .now + .seconds(46))
        #expect(await catalog.networkObjects().map(\.objectID) == [returned])
    }

    @Test("One correlated response keeps silent siblings until the provider stops answering")
    func silentTrackedSibling() async throws {
        let catalog = NetworkCatalog()
        let silent = advertised(UUID()), responding = advertised(UUID())
        let now = SuspendingClock.now
        await catalog.ingestLeasedAdvertisement(silent, receivedAt: now - .seconds(41))
        await catalog.ingestLeasedAdvertisement(responding, receivedAt: now - .seconds(41))
        await catalog.expireZenohResolutions(now: now - .seconds(40), tableFull: true)
        await resolve(responding, in: catalog)
        // The buffered refresh must not shorten the newer Resolve's deadline.
        await catalog.ingestLeasedAdvertisement(silent, receivedAt: now - .seconds(39))
        await catalog.expireZenohResolutions(now: now + .seconds(10))
        #expect(await catalog.networkObjects().count == 2)
        let seen = await changes(in: catalog) {
            await catalog.expireZenohResolutions(now: now + .seconds(60))
            await catalog.ingestLeaseExpiry(.init(sourceId: owner, objectIds: [owner]))
        }
        #expect(await catalog.networkObjects().isEmpty)
        #expect(seen.count == 1)
        guard case let .providerEvicted(id) = seen.first else {
            Issue.record("Expected one provider eviction after silence")
            return
        }
        #expect(id == owner)

        await catalog.ingestLeasedAdvertisement(silent, receivedAt: now + .seconds(61))
        await catalog.expireZenohResolutions(now: now + .seconds(120))
        #expect(await catalog.networkObjects().count == 1)
    }

    @Test(arguments: [false, true])
    func zenohLeaseExpiryRespectsScope(identityExpired: Bool) async throws {
        let catalog = NetworkCatalog()
        let timelineID = UUID()
        let advertisement = advertised(timelineID)
        await catalog.ingestLeasedAdvertisement(advertisement)
        let replacement = UUID().uuidString.lowercased()
        await catalog.ingestLeasedAdvertisement(.init(sourceId: replacement, object: advertisement.object))
        let ids = identityExpired ? [owner] : [timelineID.uuidString]

        let seen = await changes(in: catalog) {
            await catalog.ingest(DeadvertiseEventSnapshot(sourceId: owner, objectIds: ids))
        }

        if identityExpired {
            guard case let .providerEvicted(provider) = try #require(seen.first) else {
                Issue.record("identity expiry should report provider eviction")
                return
            }
            #expect(provider == owner)
        } else {
            guard case let .deadvertised(id, provider) = try #require(seen.first) else {
                Issue.record("Timeline expiry should report removal of that Timeline")
                return
            }
            #expect(id == timelineID)
            #expect(provider == owner)
        }
        #expect(seen.count == 1)
        #expect(await catalog.networkObjects().map(\.providerID) == [replacement])

        await resolve(advertisement, in: catalog)
        #expect(await catalog.object(id: timelineID, providerID: owner) != nil)
    }

    @Test(arguments: [false, true])
    func provisionalExpiryDependsOnRemainingEvidence(hasLease: Bool) async throws {
        let catalog = NetworkCatalog()
        let provisionalID = UUID()
        let leasedID = UUID()
        if hasLease {
            let lease = advertised(leasedID)
            await resolve(lease, in: catalog)
            await catalog.ingestLeasedAdvertisement(lease)
            await resolve(lease, in: catalog)
        }
        await resolve(advertised(provisionalID), in: catalog)
        let expiredAt = SuspendingClock.now + .seconds(60)

        let seen = await changes(in: catalog) {
            await catalog.expireZenohResolutions(now: expiredAt)
            await catalog.expireZenohResolutions(now: expiredAt)
        }

        if hasLease {
            guard case let .deadvertised(id, provider) = try #require(seen.first) else {
                Issue.record("provisional object expiry should leave the leased object alone")
                return
            }
            #expect(id == provisionalID)
            #expect(provider == owner)
        } else {
            guard case let .providerEvicted(provider) = try #require(seen.first) else {
                Issue.record("expiry of the last provisional record should report provider eviction")
                return
            }
            #expect(provider == owner)
        }
        #expect(seen.count == 1)
        #expect(await catalog.networkObjects().map(\.objectID) == (hasLease ? [leasedID] : []))
    }

    /// A client that connects late has no identity record of the provider yet.
    @Test("a provider is lost when its last record expires", arguments: [false, true])
    func lastExpiryEvictsProvider(leaseExpiresLast: Bool) async throws {
        let catalog = NetworkCatalog()
        let provisionalID = UUID()
        let leasedID = UUID()
        await resolve(advertised(provisionalID), in: catalog)
        await catalog.ingestLeasedAdvertisement(advertised(leasedID))
        let lease = DeadvertiseEventSnapshot(sourceId: owner, objectIds: [leasedID.uuidString])
        let later = SuspendingClock.now + .seconds(60)

        let seen = await changes(in: catalog) {
            if !leaseExpiresLast { await catalog.ingestLeaseExpiry(lease) }
            await catalog.expireZenohResolutions(now: later)
            if leaseExpiresLast { await catalog.ingestLeaseExpiry(lease) }
            // The loss is reported once, also when the identity expires later.
            await catalog.ingestLeaseExpiry(lease)
            await catalog.ingestLeaseExpiry(DeadvertiseEventSnapshot(sourceId: owner, objectIds: [owner]))
        }

        try #require(seen.count == 2)
        guard case let .deadvertised(id, _) = seen[0], case let .providerEvicted(provider) = seen[1] else {
            Issue.record("Expected one removed object and then the eviction, got \(seen)")
            return
        }
        #expect(id == (leaseExpiresLast ? provisionalID : leasedID))
        #expect(provider == owner)
        #expect(await catalog.networkObjects().isEmpty)
    }

    @Test("a provider that returned is reported again when it is lost again")
    func returnedProviderCanBeLostAgain() async throws {
        let catalog = NetworkCatalog()
        let timelineID = UUID()
        let lease = DeadvertiseEventSnapshot(sourceId: owner, objectIds: [timelineID.uuidString])
        await catalog.ingestLeasedAdvertisement(advertised(timelineID))
        await catalog.ingestLeaseExpiry(lease)
        await catalog.ingestLeasedAdvertisement(advertised(timelineID))

        let seen = await changes(in: catalog) {
            await catalog.ingest(DeadvertiseEventSnapshot(sourceId: owner, objectIds: [owner]))
        }

        #expect(seen.count == 1)
        guard case .providerEvicted(owner) = try #require(seen.first) else {
            Issue.record("Expected the eviction, got \(seen)")
            return
        }
    }

    @Test("queried Workspace tools do not keep a lost provider")
    func toolsAreNoSignOfLife() async throws {
        let catalog = NetworkCatalog()
        let workspaceID = UUID()
        let tool = GnosticWorkspaceToolObject(workspaceID: workspaceID, definition: GnosticWorkspaceToolDefinition(
            id: "read", name: "Read", description: "Reads a file", parametersSchema: ["type": .string("object")],
            requiresPermission: false
        ))
        await catalog.ingestLeasedAdvertisement(.init(sourceId: owner, object: CoatyObjectSnapshot(
            objectId: workspaceID.uuidString, coreType: .coatyObject,
            objectType: GnosticObjectType.workspace, name: "Workspace",
            payload: #"{"protocolMajor":3,"uri":"workspace://fixture"}"#
        )))
        await catalog.ingest(AdvertiseEventSnapshot(sourceId: owner, object: CoatyObjectSnapshot(
            objectId: tool.objectId.string, coreType: .coatyObject,
            objectType: GnosticObjectType.workspaceTool, name: "Read",
            payload: String(decoding: try JSONEncoder().encode(tool), as: UTF8.self)
        )))
        #expect(await catalog.networkObjects(includeIncompatible: true).count == 2)

        let seen = await changes(in: catalog) {
            await catalog.ingestLeaseExpiry(
                DeadvertiseEventSnapshot(sourceId: owner, objectIds: [workspaceID.uuidString])
            )
        }

        #expect(seen.count == 1)
        guard case .providerEvicted(owner) = try #require(seen.first) else {
            Issue.record("Expected the eviction, got \(seen)")
            return
        }
        #expect(await catalog.networkObjects(includeIncompatible: true).isEmpty)
    }

    @Test("a provider that withdraws its last object is not lost")
    func lastWithdrawalDoesNotEvictProvider() async throws {
        let catalog = NetworkCatalog()
        let timelineID = UUID()
        await catalog.ingestLeasedAdvertisement(advertised(timelineID))

        let seen = await changes(in: catalog) {
            await catalog.ingest(DeadvertiseEventSnapshot(sourceId: owner, objectIds: [timelineID.uuidString]))
        }

        #expect(seen.count == 1)
        guard case .deadvertised = try #require(seen.first) else {
            Issue.record("A withdrawal must not report the provider as lost")
            return
        }
    }

    @Test(
        "a deadvertisement that names nothing this source owns changes nothing",
        arguments: [[], ["not-a-uuid"], [UUID().uuidString]] as [[String]]
    )
    func unmatchedDeadvertisementIsIgnored(objectIDs: [String]) async {
        let catalog = NetworkCatalog()
        let timelineID = UUID()
        await catalog.ingest(advertised(timelineID))

        let seen = await changes(in: catalog) {
            await catalog.ingest(DeadvertiseEventSnapshot(sourceId: owner, objectIds: objectIDs))
        }

        #expect(seen.isEmpty)
        #expect(await catalog.networkObjects().map(\.objectID) == [timelineID])
    }

    private func workspace(_ id: UUID) -> AdvertiseEventSnapshot {
        .init(sourceId: owner, object: .init(
            objectId: id.uuidString, coreType: .coatyObject, objectType: GnosticObjectType.workspace,
            name: "Workspace", payload: #"{"protocolMajor":3,"uri":"workspace://fixture"}"#
        ))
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

    @Test("An unseen Zenoh lease expiry blocks only that Workspace without evicting its provider")
    func expiryBeforeFirstWorkspaceAdvertisement() async {
        let catalog = NetworkCatalog()
        let id = UUID(), sibling = UUID()
        let start = await catalog.workspaceAdvertisementSnapshot()
        let delayed = ResponseEventSnapshot(
            eventType: "RSV", sourceId: owner, correlationId: nil, payload: "{}",
            object: nil, objects: [workspace(id).object, workspace(sibling).object]
        )
        let seen = await changes(in: catalog) {
            await catalog.ingestLeaseExpiry(.init(sourceId: owner, objectIds: [id.uuidString]))
        }
        #expect(seen.isEmpty)
        await catalog.ingestResolutionResponse(delayed, startedAt: start, trackZenohPresence: true)
        #expect(await catalog.object(id: id, providerID: owner) == nil)
        #expect(await catalog.object(id: sibling, providerID: owner) != nil)

        await catalog.ingestLeaseExpiry(.init(
            sourceId: owner, objectIds: (0..<513).map { _ in UUID().uuidString }
        ))
        // One live Workspace retains its advertisement generation and tool epoch.
        #expect(await catalog.retainedWorkspaceGenerationCount <= 256 + 2)
        await catalog.ingestResolutionResponse(delayed, startedAt: start, trackZenohPresence: true)
        #expect(await catalog.object(id: id, providerID: owner) == nil)
        await resolve(workspace(id), in: catalog)
        #expect(await catalog.object(id: id, providerID: owner) != nil)
    }

    @Test("Zenoh identity expiry preserves a renewed Workspace and fences unseen rows of that provider")
    func identityExpiryWithRenewedWorkspace() async throws {
        let catalog = NetworkCatalog()
        let id = UUID(), renewed = UUID()
        let other = UUID().uuidString.lowercased()
        let start = await catalog.workspaceAdvertisementSnapshot()
        await catalog.ingestLeasedAdvertisement(workspace(renewed))
        let epoch = try #require(await catalog.workspaceToolCatalogGenerations(id: renewed)[owner])
        let seen = await changes(in: catalog) {
            await catalog.ingestLeaseExpiry(.init(sourceId: owner, objectIds: [owner]), preserving: [renewed])
        }
        #expect(seen.isEmpty)
        #expect(await catalog.workspaceToolCatalogGenerations(id: renewed)[owner] == epoch)

        for provider in [owner, other] {
            await catalog.ingestResolutionResponse(.init(
                eventType: "RSV", sourceId: provider, correlationId: nil, payload: "{}",
                object: workspace(id).object, objects: nil
            ), startedAt: start, trackZenohPresence: true)
        }
        #expect(await catalog.object(id: id, providerID: owner) == nil)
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
        #expect(await catalog.retainedWorkspaceGenerationCount <= 256)
        await catalog.ingestResolutionResponse(reply, startedAt: start)
        #expect(await catalog.object(id: id, providerID: owner) == nil)
        await resolve(workspace(id), in: catalog)
        #expect(await catalog.object(id: id, providerID: owner) != nil)
        await catalog.invalidateRemotePresence()
        #expect(await catalog.retainedWorkspaceGenerationCount == 0)
    }

    @Test("Workspace churn releases generations without letting a late response restore a withdrawn provider")
    func generationChurn() async throws {
        let catalog = NetworkCatalog()
        let first = UUID()
        let before = await catalog.workspaceAdvertisementSnapshot()
        await catalog.ingestLeasedAdvertisement(workspace(first))
        let old = try #require(await catalog.workspaceToolCatalogGenerations(id: first)[owner])
        await catalog.ingest(DeadvertiseEventSnapshot(sourceId: owner, objectIds: [first.uuidString]))
        let reply = ResponseEventSnapshot(
            eventType: "RSV", sourceId: owner, correlationId: nil, payload: "{}",
            object: workspace(first).object, objects: nil
        )
        await catalog.ingestResolutionResponse(reply, startedAt: before)
        #expect(await catalog.networkObjects().isEmpty)
        for _ in 0..<512 {
            let id = UUID()
            await catalog.ingestLeasedAdvertisement(workspace(id))
            await catalog.ingest(DeadvertiseEventSnapshot(sourceId: owner, objectIds: [id.uuidString]))
        }
        await catalog.ingestResolutionResponse(reply, startedAt: before)
        #expect(await catalog.networkObjects().isEmpty)
        #expect(await catalog.retainedWorkspaceGenerationCount <= 256)
        await resolve(workspace(first), in: catalog)
        #expect(await catalog.networkObjects().count == 1)
        #expect(!(await catalog.markWorkspaceToolCatalogComplete(id: first, providerID: owner, generation: old)))
        await catalog.ingest(DeadvertiseEventSnapshot(sourceId: owner, objectIds: [owner]))
        await catalog.invalidateRemotePresence()
        #expect(await catalog.retainedWorkspaceGenerationCount == 0)
    }

    @Test func anUnchangedZenohResolvePreservesTheWorkspaceToolGeneration() async throws {
        let catalog = NetworkCatalog()
        let workspaceID = UUID()
        let name = "Remote workspace"
        let snapshot = CoatyObjectSnapshot(
            objectId: workspaceID.uuidString, coreType: .coatyObject,
            objectType: GnosticObjectType.workspace, name: name,
            payload: #"{"protocolMajor":3,"uri":"workspace://fixture"}"#
        )
        await catalog.ingestLeasedAdvertisement(.init(sourceId: owner, object: snapshot))
        let generations = await catalog.workspaceToolCatalogGenerations(id: workspaceID)
        let generation = try #require(generations[owner])
        let startingAds = await catalog.workspaceAdvertisementSnapshot()
        await catalog.ingestResolutionResponse(
            .init(eventType: "RSV", sourceId: owner, correlationId: nil, payload: "{}", object: snapshot, objects: nil),
            startedAt: startingAds,
            trackZenohPresence: true
        )
        let page = ResponseEventSnapshot(
            eventType: "RTV", sourceId: owner, correlationId: nil, payload: "{}", object: nil, objects: []
        )
        #expect(await catalog.ingestWorkspaceToolQueryResponse(
            page, workspaceID: workspaceID, providerID: owner, generation: generation
        ))
    }

    @Test("a source can't remove another source's object")
    func anotherSourceCannotRemoveAnObject() async {
        let catalog = NetworkCatalog()
        let timelineID = UUID()
        await catalog.ingest(advertised(timelineID))

        let seen = await changes(in: catalog) {
            await catalog.ingest(DeadvertiseEventSnapshot(
                sourceId: UUID().uuidString.lowercased(),
                objectIds: [timelineID.uuidString]
            ))
        }

        #expect(seen.isEmpty)
        #expect(await catalog.networkObjects().map(\.objectID) == [timelineID])
    }

    @Test("a repeated object deadvertisement reports the removal once")
    func repeatedObjectDeadvertisement() async {
        let catalog = NetworkCatalog()
        let timelineID = UUID()
        await catalog.ingest(advertised(timelineID))

        let seen = await changes(in: catalog) {
            let event = DeadvertiseEventSnapshot(sourceId: owner, objectIds: [timelineID.uuidString])
            await catalog.ingest(event)
            await catalog.ingest(event)
        }

        #expect(seen.count == 1)
        #expect(await catalog.networkObjects().isEmpty)
    }

    @Test("a repeated identity deadvertisement, such as a clean stop then a broker will, leaves the catalog empty")
    func repeatedIdentityDeadvertisement() async {
        let catalog = NetworkCatalog()
        await catalog.ingest(advertised(UUID()))

        let event = DeadvertiseEventSnapshot(sourceId: owner, objectIds: [owner])
        await catalog.ingest(event)
        await catalog.ingest(event)

        #expect(await catalog.networkObjects().isEmpty)
    }

    @Test("an identity deadvertisement from a source never seen removes nothing it doesn't own")
    func unknownIdentityDeadvertisement() async {
        let catalog = NetworkCatalog()
        let timelineID = UUID()
        await catalog.ingest(advertised(timelineID))

        let stranger = UUID().uuidString.lowercased()
        await catalog.ingest(DeadvertiseEventSnapshot(sourceId: stranger, objectIds: [stranger]))

        #expect(await catalog.networkObjects().map(\.objectID) == [timelineID])
    }
}
