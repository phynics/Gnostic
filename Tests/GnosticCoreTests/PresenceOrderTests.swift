// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import AxolotyWire
import Foundation
import GnosticProtocol
import Testing

@testable import GnosticCore

@Suite("Order of advertisements and withdrawals")
struct PresenceOrderTests {
    private enum Change {
        /// Axoloty delivers an event at once, unless `deliveredAt` says otherwise.
        case advertise(String, from: String = "node", at: UInt32, deliveredAt: UInt32? = nil)
        case withdraw(String, from: String = "node", at: UInt32, deliveredAt: UInt32? = nil)
        case expire(String, at: UInt32)
    }

    /// Whether each change was admitted, in order of arrival.
    private func admitted(_ changes: [Change]) -> [Bool] {
        var order = PresenceOrder()
        return changes.map { change in
            switch change {
            case let .advertise(id, source, time, deliveredAt):
                order.admitAdvertisement(of: id, from: source, receivedAtMS: time, deliveredAtMS: deliveredAt ?? time)
            case let .withdraw(id, source, time, deliveredAt):
                order.admitWithdrawal(of: id, from: source, receivedAtMS: time, deliveredAtMS: deliveredAt ?? time)
            case let .expire(id, time): order.admitExpiry(of: id, from: "node", expiredAtMS: time)
            }
        }
    }

    @Test("Shutdown spends one presence wait across all advertised objects")
    @MainActor
    func sharedWithdrawalBudget() async throws {
        let container = try GnosticCore.Container.resolve(
            components: .init(), configuration: .init(communication: .init(
                namespace: "withdraw", mqttClientOptions: .init(host: "127.0.0.1", port: 1883)
            ))
        )
        let manager = try #require(container.communicationManager)
        let lifecycle = try #require(container.controller(named: "ObjectLifecycleController"))
        let objects = (0..<8).map { _ in
            GnosticTimelineObject(id: UUID(), title: "Timeline", createdAt: .now, updatedAt: .now)
        }
        for object in objects { lifecycle.advertiseDiscoverableObject(object: object) }
        // Simulate a deadline expired before the publisher finishes.
        var waits = 0
        manager.waitForPresence = { _ in waits += 1 }
        await lifecycle.withdrawForShutdown(objects)
        #expect(waits == 1)
        await lifecycle.withdrawForShutdown([])
        #expect(waits == 1)
    }

    @Test("a withdrawal that arrives after the newer advertisement is ignored", arguments: [UInt32(1_000), 1_001])
    func lateWithdrawal(advertisedAt: UInt32) {
        let result = admitted([
            .advertise("A", at: 500), .advertise("A", at: advertisedAt), .withdraw("a", from: "NODE", at: 1_000),
        ])
        #expect(result == [true, true, false])
    }

    @Test("an advertisement that arrives after the newer withdrawal is ignored")
    func lateAdvertisement() {
        let result = admitted([
            .withdraw("a", at: 1_000), .advertise("a", at: 999), .advertise("a", from: "other", at: 999),
            .advertise("b", at: 999), .advertise("a", at: 1_000),
        ])
        #expect(result == [true, false, true, true, true])
    }

    @Test("a peer that left does not come back with an older advertisement")
    func departedPeer() {
        let result = admitted([.withdraw("node", at: 1_000), .advertise("a", at: 999), .advertise("a", at: 1_001)])
        #expect(result == [true, false, true])
    }

    @Test("the receipt clock can wrap")
    func wrappingClock() {
        let result = admitted([.advertise("a", at: .max), .withdraw("a", at: 5), .advertise("a", at: .max)])
        #expect(result == [true, true, false])
    }

    /// Axoloty does not deliver an unchanged refresh, so the last change of an
    /// object can be weeks old. Half the range of the clock is 24.9 days.
    @Test("a change after weeks is not taken for an older one", arguments: [UInt32(0x8000_0001), 2_592_000_000, 0xFFF0_0000])
    func rareChange(later: UInt32) {
        #expect(admitted([.advertise("a", at: 0), .withdraw("a", at: later)]) == [true, true])
        #expect(admitted([.withdraw("node", at: 0), .advertise("a", at: later)]) == [true, true])
    }

    /// Axoloty can process an advertisement after the expiry of the old lease,
    /// although it received the advertisement before.
    @Test("an advertisement that waited while the old lease ran out is newer than the expiry")
    func advertisementAcrossExpiry() {
        for deliveredAt in [UInt32(100_000), 100_001, 130_000] {
            let late = Change.advertise("a", at: 99_000, deliveredAt: deliveredAt)
            #expect(admitted([late, .expire("a", at: 100_000)]) == [true, false])
            #expect(admitted([.expire("a", at: 100_000), late]) == [true, true])
            #expect(admitted([.expire("node", at: 100_000), late]) == [true, true])
        }
    }

    /// On Zenoh, Axoloty reports a killed peer 2.5 seconds after its last sign of
    /// life, and only once (#928).
    @Test("a peer that is killed right after an advertisement is gone")
    func expiryRightAfterAdvertisement() {
        let last = Change.advertise("a", at: 97_500, deliveredAt: 97_501)
        #expect(admitted([last, .expire("a", at: 100_000)]) == [true, true])
        #expect(admitted([.expire("a", at: 100_000), last]) == [true, false])
        #expect(admitted([.expire("node", at: 100_000), last]) == [true, false])
        #expect(admitted([last, .expire("a", at: 100_000), .advertise("a", at: 100_500)]) == [true, true, true])
    }

    /// The queue can hold an advertisement for longer than any fixed margin.
    @Test("an advertisement that waited for a long time is newer than the expiry")
    func longWait() {
        let late = Change.advertise("a", at: 60_000, deliveredAt: 100_001)
        #expect(admitted([late, .expire("a", at: 100_000)]) == [true, false])
        #expect(admitted([.expire("a", at: 100_000), late]) == [true, true])
    }

    /// Axoloty handles the late advertisement and then the late withdrawal, so no
    /// second expiry follows. The two reach Gnostic through separate streams.
    @Test("an object that its peer withdrew around an expiry stays gone", arguments: ["a", "node"])
    func withdrawalAcrossExpiry(withdrawn: String) {
        let expiry = Change.expire(withdrawn, at: 100_000)
        let advertisement = Change.advertise("a", at: 99_000, deliveredAt: 100_001)
        let withdrawal = Change.withdraw(withdrawn, at: 99_500, deliveredAt: 100_002)
        #expect(admitted([expiry, withdrawal, advertisement]) == [true, true, false])
        #expect(admitted([withdrawal, expiry, advertisement]) == [true, false, false])
        #expect(admitted([expiry, advertisement, withdrawal]) == [true, true, true])
        // The expiry of the peer itself says nothing about the order of the object.
        #expect(admitted([advertisement, expiry, withdrawal]) == [true, withdrawn == "node", true])
        #expect(admitted([advertisement, withdrawal, expiry]) == [true, true, false])
        #expect(admitted([withdrawal, advertisement, expiry]) == [true, false, false])
        let earlier = Change.withdraw(withdrawn, at: 99_500)
        #expect(admitted([expiry, earlier, .advertise("a", at: 100_500)]) == [true, false, true])
    }

    @Test("the delivery time does not include the time that an event waits in Gnostic")
    func relayedDeliveryTime() async throws {
        let (events, input) = AsyncStream<RuntimeEventValue>.makeStream()
        let context = RuntimeEventContext(sourceID: UUID16(bytes: UUID().uuid), namespace: "relay", receiptTimeMS: 0)
        let start = CommunicationManager.uptimeMS()
        input.yield(RuntimeEventValue(family: .advertise, context: context, value: []))
        input.finish()
        let relay = CommunicationManager.relay(events)
        await relay.task.value
        let relayed = CommunicationManager.uptimeMS()
        try await Task.sleep(for: .milliseconds(50))
        var iterator = relay.events.makeAsyncIterator()
        let event = try #require(await iterator.next())
        #expect(Int32(bitPattern: event.deliveredAtMS &- start) >= 0)
        #expect(Int32(bitPattern: relayed &- event.deliveredAtMS) >= 0)
    }

    @Test("Catalog evidence uses the start of the receipt tick, including across wrap")
    func wrappingReceiptTime() {
        let now = SuspendingClock.now
        let afterWrap = (UInt64(UInt32.max) + 1) * 1_000_000 + 750_000
        for receipt in [UInt32.max, 0] {
            let context = RuntimeEventContext(sourceID: UUID16(bytes: UUID().uuid), namespace: "relay", receiptTimeMS: receipt)
            let event = CommunicationManager.RelayedEvent(
                value: RuntimeEventValue(family: .advertise, context: context, value: []),
                now: now, uptimeNanoseconds: afterWrap
            )
            #expect(event.deliveredAtMS == 0)
            #expect(event.receivedAt == now - .microseconds(receipt == 0 ? 750 : 1_750))
        }
    }

    @Test("a Node whose advertisement was late is lost only after its second expiry")
    func secondExpiry() {
        let late = Change.advertise("a", at: 99_000, deliveredAt: 100_200)
        #expect(admitted([late, .expire("a", at: 100_000), .expire("a", at: 145_300)]) == [true, false, true])
    }

    @Test("the delivery time can wrap")
    func wrappingDelivery() {
        #expect(admitted([.advertise("a", at: .max - 9, deliveredAt: 4), .expire("a", at: 2)]) == [true, false])
        #expect(admitted([.advertise("a", at: .max - 9, deliveredAt: .max - 8), .expire("a", at: 2)]) == [true, true])
    }

    @Test("an expiry is newer than the advertisement of the lease that ran out")
    func expiryOfOldLease() {
        #expect(admitted([.advertise("a", at: 55_000), .expire("a", at: 100_000)]) == [true, true])
        #expect(admitted([.expire("a", at: 100_000), .advertise("a", at: 55_000)]) == [true, false])
    }

    @Test("old changes are forgotten")
    func pruning() {
        var order = PresenceOrder(pruningThreshold: 2)
        for (id, time) in [("a", UInt32(0)), ("b", 1), ("c", 120_000)] {
            _ = order.admitAdvertisement(of: id, from: "node", receivedAtMS: time, deliveredAtMS: time)
        }
        #expect(order.trackedObjectCount == 1)
    }

    @MainActor
    private func manager() throws -> CommunicationManager {
        try CommunicationManager(
            identity: Identity(name: "client"),
            communicationOptions: CommunicationOptions(namespace: "late-expiry", mqttClientOptions: MQTTClientOptions()),
            commonOptions: nil
        )
    }

    @Test("A delayed identity expiry removes only older objects, then a real loss removes the rest")
    @MainActor
    func returningTimelineSurvivesIdentityExpiry() async throws {
        let manager = try manager()
        let catalog = NetworkCatalog()
        let subscription = GnosticSubscription(catalog: catalog, communicationManager: manager)
        try await subscription.start()
        let source = UUID16(bytes: UUID().uuid)
        let stale = UUID(), fresh = UUID(), marker = UUID()
        func advertise(_ object: UUID, at time: UInt32) {
            let id = object.uuidString.lowercased()
            let json = #"{"object":{"objectId":"\#(id)","coreType":"CoatyObject","objectType":"\#(GnosticObjectType.timeline)","name":"live","protocolMajor":3}}"#
            manager.emit(RuntimeEventValue(
                family: .advertise,
                context: RuntimeEventContext(sourceID: source, namespace: "late-expiry", receiptTimeMS: time),
                value: Array(json.utf8)
            ), family: .advertise, deliveredAtMS: time)
        }
        advertise(stale, at: 100)
        advertise(fresh, at: 201)
        manager.emit(RuntimePresenceExpiry(sourceID: source, objectID: source, atMS: 200))
        advertise(marker, at: 202)
        let limit = ContinuousClock.now + .seconds(3)
        while await catalog.networkObjects().allSatisfy({ $0.objectID != marker }), ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(Set(await catalog.networkObjects().map(\.objectID)) == [fresh, marker])
        manager.emit(RuntimePresenceExpiry(sourceID: source, objectID: source, atMS: 300))
        while await !catalog.networkObjects().isEmpty, ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await catalog.networkObjects().isEmpty)
        await subscription.stopAndWait()
    }

    @Test("a live Node stays when its advertisement waited while the old lease ran out", arguments: [true, false])
    @MainActor
    func advertisementProcessedAfterExpiry(expiryArrivesFirst: Bool) async throws {
        let manager = try manager()
        let changes = manager.observePresenceStream()
        let source = UUID16(bytes: UUID().uuid), object = UUID(), last = UUID()
        // A little later than now, so a slow machine does not use up the hold.
        let expiredAt = CommunicationManager.uptimeMS() &+ 500
        func advertise() {
            let id = object.uuidString.lowercased()
            let json = #"{"object":{"objectId":"\#(id)","coreType":"CoatyObject","objectType":"gnostic.test","name":"live"}}"#
            manager.emit(RuntimeEventValue(
                family: .advertise,
                context: RuntimeEventContext(sourceID: source, namespace: "late-expiry", receiptTimeMS: expiredAt &- 1),
                value: Array(json.utf8)
            ), family: .advertise, deliveredAtMS: expiredAt &+ 1)
        }
        let (expiries, input) = AsyncStream<RuntimePresenceExpiry>.makeStream()
        for id in [object, last] {
            input.yield(RuntimePresenceExpiry(sourceID: source, objectID: UUID16(bytes: id.uuid), atMS: expiredAt))
        }
        input.finish()
        if !expiryArrivesFirst { advertise() }
        let reporting = Task { await CommunicationManager.report(expiries, to: { manager }) }
        if expiryArrivesFirst {
            try await Task.sleep(for: .milliseconds(20))
            advertise()
        }
        await reporting.value

        var advertised = 0
        for await change in changes {
            switch change {
            case .advertised: advertised += 1
            case let .expired(event, _) where event.objectIds == [last.uuidString.lowercased()]:
                #expect(advertised == 1)
                return
            default: Issue.record("The live Node was reported as lost.")
            }
        }
    }

    /// The two expiries share a stream here. In the network, an advertisement
    /// takes the place of the first one and arrives before an older expiry.
    @Test("an expired lease that is older than the last change of the object is ignored")
    @MainActor
    func lateExpiry() async throws {
        let manager = try manager()
        let changes = manager.observePresenceStream()
        let source = UUID16(bytes: UUID().uuid), object = UUID16(bytes: UUID().uuid)
        let last = UUID()
        manager.emit(RuntimePresenceExpiry(sourceID: source, objectID: object, atMS: 1_000))
        manager.emit(RuntimePresenceExpiry(sourceID: source, objectID: object, atMS: 999))
        manager.emit(RuntimePresenceExpiry(sourceID: source, objectID: UUID16(bytes: last.uuid), atMS: 1_000))

        var expired: [String] = []
        for await change in changes {
            guard case let .expired(event, _) = change else { continue }
            expired += event.objectIds
            if event.objectIds == [last.uuidString.lowercased()] { break }
        }
        #expect(expired == [UUID(uuid: object.bytes).uuidString.lowercased(), last.uuidString.lowercased()])
    }
}
