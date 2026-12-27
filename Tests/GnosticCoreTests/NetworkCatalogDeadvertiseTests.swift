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
            startedAt: [:],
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
        func advertise(_ id: UUID, at deliveredAt: SuspendingClock.Instant) throws {
            let payload = try #require(advertised(id).object.payload)
            let time = CommunicationManager.uptimeMS()
            manager.emit(RuntimeEventValue(
                family: .advertise,
                context: RuntimeEventContext(sourceID: UUID16(bytes: UUID().uuid), namespace: "buffered", receiptTimeMS: time),
                value: Array(#"{"object":\#(payload)}"#.utf8)
            ), family: .advertise, deliveredAtMS: time, deliveredAt: deliveredAt)
        }

        let now = SuspendingClock.now
        await catalog.expireZenohResolutions(now: now - .seconds(5), tableFull: true)
        try advertise(untracked, at: now - .seconds(4))
        await catalog.expireZenohResolutions(now: now - .seconds(3), tableFull: false)
        try advertise(tracked, at: now - .seconds(2))
        await catalog.expireZenohResolutions(now: now - .seconds(1), tableFull: false)

        // Neither event reaches the catalog until the table has room again.
        for _ in 0..<2 {
            guard case let .advertised(event, deliveredAt) = try #require(await changes.next()) else {
                Issue.record("Expected an advertisement")
                return
            }
            await catalog.ingestLeasedAdvertisement(event, deliveredAt: deliveredAt)
        }
        #expect(Set(await catalog.networkObjects().map(\.objectID)) == [untracked, tracked])
        // The lease starts at delivery, four seconds before the reader caught up.
        await catalog.expireZenohResolutions(now: now + .seconds(42))
        #expect(await catalog.networkObjects().map(\.objectID) == [tracked])
    }

    @Test("A new connection starts without the old table's capacity pressure")
    func saturationEndsWithTransport() async {
        let catalog = NetworkCatalog()
        let beforeLoss = SuspendingClock.now - .seconds(1)
        await catalog.expireZenohResolutions(tableFull: true)
        await catalog.invalidateRemotePresence()
        await catalog.ingestLeasedAdvertisement(advertised(UUID()), deliveredAt: beforeLoss)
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
        await catalog.ingestLeasedAdvertisement(silent, deliveredAt: now - .seconds(41))
        await catalog.ingestLeasedAdvertisement(responding, deliveredAt: now - .seconds(41))
        await catalog.expireZenohResolutions(now: now - .seconds(40), tableFull: true)
        await resolve(responding, in: catalog)
        // The buffered refresh must not shorten the newer Resolve's deadline.
        await catalog.ingestLeasedAdvertisement(silent, deliveredAt: now - .seconds(39))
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

        await catalog.ingestLeasedAdvertisement(silent, deliveredAt: now + .seconds(61))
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
