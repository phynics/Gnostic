// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import AxolotyMQTT
import AxolotyWire
#if Zenoh && (os(Linux) || os(macOS))
import AxolotyZenoh
#endif
import Foundation
import Synchronization
import Testing

@testable import GnosticCore

/// Axoloty holds a limited number of received events at one time.
@Suite("Received events while the main actor is busy", .serialized, .timeLimit(.minutes(1)))
@MainActor
struct EventBurstTests {
    @Test("a connection survives a burst of events that nobody can read yet", .enabled(if: brokerIsConfigured))
    func burstDoesNotEndTheConnection() async throws {
        let namespace = "gnostic-burst-\(UUID().uuidString.lowercased())"
        let receiver = try Self.manager("receiver", namespace: namespace)
        let caller = try Self.manager("caller", namespace: namespace)
        try await Self.withReadyPeers(receiver, caller) {
            let registration = try await receiver.registerCallHandler(operation: DiagnosticsProvider.nodeOperation) { _ in
                .success(result: #"{"answer":"alive"}"#)
            }
            defer { registration.cancel() }
            _ = try await caller.call(operation: DiagnosticsProvider.nodeOperation, timeout: .seconds(5))

            // The receiver reads its events on the main actor, which this holds
            // until every event has gone out.
            let sent = DispatchSemaphore(value: 0)
            let burst = Task.detached {
                defer { sent.signal() }
                return try await Self.sendEvents(200, namespace: namespace)
            }
            Self.blockMainActor(until: sent)
            #expect(try await burst.value == 200)

            let response = try await caller.call(operation: DiagnosticsProvider.nodeOperation, timeout: .seconds(5))
            #expect(response.result == #"{"answer":"alive"}"#)
        }
    }

    enum RuntimeFault: CaseIterable {
        /// The runtime fails, because more messages arrive at once than its queue holds.
        case fullRuntimeQueue
        /// The Zenoh session was full. The runtime waits, but the session stays lost.
        case fullSessionQueue
        /// The same, but the report names another failure. Only the counter shows the full queue.
        case unreportedFullSessionQueue
    }

    @Test(
        "a connection that cannot go on starts a new runtime", .enabled(if: brokerIsConfigured),
        arguments: zenohPort == nil ? [.fullRuntimeQueue] : RuntimeFault.allCases
    )
    func endedRuntimeIsReplaced(fault: RuntimeFault) async throws {
        let namespace = "gnostic-ended-\(UUID().uuidString.lowercased())"
        let transports = FloodableTransports()
        let owner = try Self.manager("owner", namespace: namespace, transports: transports)
        let client = try Self.manager("client", namespace: namespace)
        let object = CoatyObject(coreType: .coatyObject, objectType: "gnostic.test", objectId: .init(), name: "kept")
        let objectID = object.objectId.string
        try await owner.startAndWaitUntilReady()
        try await client.startAndWaitUntilReady()
        await owner.readvertiseDiscoverableObjectAndWait(object)
        let registration = try await owner.registerCallHandler(operation: DiagnosticsProvider.nodeOperation) { _ in
            .success(result: #"{"answer":"alive"}"#)
        }
        // A Turn runs all the time and does not stop for a lost connection.
        let started = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let gate = Task { for await _ in release.stream {} }
        let turns = try await owner.registerCallHandler(operation: AscendantTurnProvider.turnOperation) { _ in
            started.continuation.yield()
            await gate.value
            return .success(result: "{}")
        }
        defer { registration.cancel(); turns.cancel(); release.continuation.finish() }
        let turn = Task { try await client.call(operation: AscendantTurnProvider.turnOperation, timeout: .seconds(30)) }
        defer { turn.cancel() }
        for await _ in started.stream { break }
        let channel = AscendantTurnProvider.updateChannel
        let events = try await owner.observeChannelStream(channelId: channel)
        let advertisements = try await client.observeAdvertiseStream(withObjectType: object.objectType)
        let states = await owner.observeCommunicationStateStream()

        switch fault {
        case .fullRuntimeQueue: transports.current?.flood()
        // The Zenoh binding counts the lost message, and then it reports the failure.
        case .fullSessionQueue:
            transports.current?.recordDrop()
            transports.current?.fail(.capacityExceeded)
        case .unreportedFullSessionQueue:
            transports.current?.recordDrop()
            transports.current?.fail(.brokerUnavailable)
        }

        var seen: [CommunicationState] = []
        var lostAt = ContinuousClock.now
        for await state in states {
            seen.append(state)
            if state == .offline { lostAt = .now }
            if state == .online { break }
        }
        #expect(seen == [.offline, .online])
        // A lost router gets 10 seconds to come back. This loss needs no wait.
        #expect(ContinuousClock.now - lostAt < .seconds(5))
        #expect(transports.count == 2)
        // The handler, the advertised object and the observer all carry over.
        let response = try await client.call(operation: DiagnosticsProvider.nodeOperation, timeout: .seconds(10))
        #expect(response.result == #"{"answer":"alive"}"#)
        var advertised = advertisements.makeAsyncIterator()
        while let next = await advertised.next(), next.object.objectId != objectID {}
        client.publishChannel(try .with(object: object, channelId: channel))
        var received = events.makeAsyncIterator()
        while let next = await received.next(), next.object?.objectId != objectID {}
        await client.stopAndWait()
        await owner.stopAndWait()
    }

    @Test("a damaged message does not shorten a later recovery", .enabled(if: zenohPort != nil), arguments: [false, true])
    func earlierDropKeepsTheRecoveryTime(duringALoss: Bool) async throws {
        let transports = FloodableTransports()
        let owner = try Self.manager("owner", namespace: "gnostic-drop-\(UUID().uuidString.lowercased())", transports: transports)
        try await owner.startAndWaitUntilReady()
        let states = await owner.observeCommunicationStateStream()
        transports.current?.recordDrop()
        #expect(await owner.runtimeDiagnosticsForTesting().receiveDrops == 1)
        if duringALoss {
            // The second loss follows before the timer reads the count.
            transports.current?.fail(.brokerUnavailable)
            for await state in states where state == .offline { break }
            transports.current?.recover()
            for await state in states where state == .online { break }
        } else {
            try await Task.sleep(for: CommunicationManager.lossCheckInterval + .seconds(1))
        }
        transports.current?.fail(.brokerUnavailable)
        for await state in states where state == .offline { break }
        // A router that is away for 3 seconds comes back in time.
        try await Task.sleep(for: .seconds(3))
        transports.current?.recover()
        for await state in states where state == .online { break }
        #expect(transports.count == 1)
        await owner.stopAndWait()
    }

    @Test("only a new drop shortens the recovery from a loss right after another one", .enabled(if: zenohPort != nil), arguments: [false, true])
    func lossRightAfterARecovery(dropsAgain: Bool) async throws {
        let transports = FloodableTransports()
        let owner = try Self.manager("owner", namespace: "gnostic-again-\(UUID().uuidString.lowercased())", transports: transports)
        try await owner.startAndWaitUntilReady()
        let transport = try #require(transports.current)
        let states = await owner.observeCommunicationStateStream()
        let wait = owner.waitForPresence
        // This runs after the first recovery and before Gnostic reports it.
        owner.waitForPresence = { task in
            owner.waitForPresence = wait
            await task.value
            if dropsAgain { transport.recordDrop() }
            transport.fail(.brokerUnavailable)
            while await owner.runtimeDiagnosticsForTesting().lifecycle.current != .reconnecting {
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        transport.recordDrop()
        transport.fail(.brokerUnavailable)
        for await state in states where state == .offline { break }
        transport.recover()
        for await state in states where state == .online { break }
        for await state in states where state == .offline { break }
        // A router that is away for 3 seconds comes back in time. A full queue does not.
        try await Task.sleep(for: .seconds(3))
        #expect(transports.count == (dropsAgain ? 2 : 1))
        transport.recover()
        await owner.stopAndWait()
    }

    @Test("every object becomes visible after the main actor was busy", .enabled(if: zenohPort != nil))
    func objectsAnnouncedWhileBusy() async throws {
        let namespace = "gnostic-busy-\(UUID().uuidString.lowercased())"
        let peer = try Self.manager("peer", namespace: namespace)
        try await peer.startAndWaitUntilReady()
        let catalog = NetworkCatalog()
        let subscription = GnosticSubscription(catalog: catalog, communicationManager: peer)
        try await subscription.start()
        let sent = DispatchSemaphore(value: 0)
        let nodes = Task.detached {
            defer { sent.signal() }
            return try await Self.announceNodes(3, objects: 84, namespace: namespace)
        }
        Self.blockMainActor(until: sent)
        let freed = ContinuousClock.now
        let runtimes = try await nodes.value
        var visible = 0
        while visible < 252, ContinuousClock.now - freed < .seconds(10) {
            try await Task.sleep(for: .milliseconds(100))
            visible = await catalog.networkObjects(includeIncompatible: true).count
        }
        #expect(visible == 252)
        await subscription.stopAndWait()
        for runtime in runtimes { await runtime.stop() }
        await peer.stopAndWait()
    }

    @Test("a peer gets each change of an object that it knows", .enabled(if: brokerIsConfigured))
    func changedObjectReachesPeers() async throws {
        let namespace = "gnostic-changed-\(UUID().uuidString.lowercased())"
        let owner = try Self.manager("owner", namespace: namespace)
        let peer = try Self.manager("peer", namespace: namespace)
        try await Self.withReadyPeers(owner, peer) {
            let events = try await peer.observeAdvertiseStream(withObjectType: "gnostic.test")
            var names: [String] = []
            let reading = Task { @MainActor in for await event in events { names.append(event.object.name) } }
            defer { reading.cancel() }
            let id = CoatyObject(coreType: .coatyObject, objectType: "gnostic.test", objectId: .init(), name: "").objectId
            for name in ["first", "second", "second", "third"] {
                await owner.readvertiseDiscoverableObjectAndWait(
                    CoatyObject(coreType: .coatyObject, objectType: "gnostic.test", objectId: id, name: name)
                )
            }
            let deadline = ContinuousClock.now + .seconds(5)
            while names.last != "third", ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            // The peer gets nothing for an advertisement that changes nothing.
            #expect(names == ["first", "second", "third"], "Received advertisements in order: \(names)")
        }
    }

    @Test("the last change of every object reaches a peer when many objects change at once", .enabled(if: brokerIsConfigured))
    func manyChangedObjectsReachPeers() async throws {
        let namespace = "gnostic-many-\(UUID().uuidString.lowercased())"
        let owner = try Self.manager("owner", namespace: namespace)
        let peer = try Self.manager("peer", namespace: namespace)
        try await owner.startAndWaitUntilReady()
        try await peer.startAndWaitUntilReady()
        let catalog = NetworkCatalog()
        let subscription = GnosticSubscription(catalog: catalog, communicationManager: peer)
        try await subscription.start()
        let ids = (0..<24).map { _ in UUID.makeVersion4() }
        func announce(_ title: String) {
            for id in ids { owner.publishAdvertise(GnosticTimelineObject(id: id, title: title, createdAt: .now, updatedAt: .now)) }
        }
        // Together, these changes need more places than the send queue has.
        for round in 0..<20 {
            announce("\(round)")
            try await Task.sleep(for: .milliseconds(round.isMultiple(of: 2) ? 0 : 5))
        }
        announce("last")
        func titles() async -> [String?] {
            let entries = await catalog.networkObjects(includeIncompatible: true)
            return ids.map { id in entries.first { $0.objectID == id }?.name }
        }
        let deadline = ContinuousClock.now + .seconds(10)
        while await titles() != ids.map({ _ in "last" }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(await titles() == ids.map { _ in "last" })
        await subscription.stopAndWait()
        await peer.stopAndWait()
        await owner.stopAndWait()
    }

    @Test("A peer sees every shutdown withdrawal after one stalled publish", .enabled(if: brokerIsConfigured))
    func shutdownWithdrawalsReachPeer() async throws {
        let namespace = "gnostic-withdraw-\(UUID().uuidString.lowercased())"
        let transports = FloodableTransports()
        let owner = try Self.manager("owner", namespace: namespace, transports: transports)
        let peer = try Self.manager("peer", namespace: namespace)
        try await Self.withReadyPeers(owner, peer) {
            let objects = (0..<8).map {
                GnosticTimelineObject(id: .makeVersion4(), title: "\($0)", createdAt: .now, updatedAt: .now)
            }
            let ids = Set(objects.map { $0.objectId.string })
            let advertisements = await peer.observeAdvertiseStream()
            let withdrawals = await peer.observeDeadvertiseStream()
            for object in objects { await owner.readvertiseDiscoverableObjectAndWait(object) }
            var observed = Set<String>()
            for await event in advertisements {
                observed.insert(event.object.objectId)
                if ids.isSubset(of: observed) { break }
            }
            try #require(ids.isSubset(of: observed))

            let transport = try #require(transports.current)
            let release = AsyncStream<Void>.makeStream()
            defer { release.continuation.finish() }
            transport.pauseSends(until: release.stream)
            var waits = 0
            owner.waitForPresence = { _ in
                waits += 1
                // Return before the blocked send completes, as at the deadline.
                let deadline = ContinuousClock.now + .seconds(5)
                while !transport.sendBlocked, ContinuousClock.now < deadline {
                    try? await Task.sleep(for: .milliseconds(10))
                }
            }
            await owner.withdrawForShutdown(objects)
            #expect(waits == 1)
            try #require(transport.sendBlocked)
            release.continuation.finish()

            // Keep the owner connected. A provider disconnect cannot satisfy this check.
            var missing = ids
            for await event in withdrawals {
                missing.subtract(event.objectIds)
                if missing.isEmpty { break }
            }
            #expect(missing.isEmpty)
        }
    }

    @Test("an object that goes right after it was advertised does not stay visible", .enabled(if: brokerIsConfigured))
    func objectRemovedAtOnceIsGone() async throws {
        let namespace = "gnostic-brief-\(UUID().uuidString.lowercased())"
        let owner = try Self.manager("owner", namespace: namespace)
        let peer = try Self.manager("peer", namespace: namespace)
        try await owner.startAndWaitUntilReady()
        try await peer.startAndWaitUntilReady()
        let catalog = NetworkCatalog()
        let subscription = GnosticSubscription(catalog: catalog, communicationManager: peer)
        try await subscription.start()
        for index in 0..<40 {
            let brief = GnosticTimelineObject(id: .makeVersion4(), title: "\(index)", createdAt: .now, updatedAt: .now)
            await owner.readvertiseDiscoverableObjectAndWait(brief)
            await owner.publishDeadvertiseAndWait(brief)
        }
        let last = GnosticTimelineObject(id: .makeVersion4(), title: "last", createdAt: .now, updatedAt: .now)
        await owner.readvertiseDiscoverableObjectAndWait(last)
        func names() async -> [String?] { await catalog.networkObjects(includeIncompatible: true).map(\.name) }
        let deadline = ContinuousClock.now + .seconds(10)
        while await names() != ["last"], ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        #expect(await names() == ["last"])
        await subscription.stopAndWait()
        await peer.stopAndWait()
        await owner.stopAndWait()
    }

    /// Zenoh has its own limit, which `ZenohCompatibilityTests` covers.
    @Test("of more Timelines than Axoloty can hold, peers see the ones that changed last", .enabled(if: brokerIsConfigured && zenohPort == nil))
    func newestTimelinesAreVisible() async throws {
        let namespace = "gnostic-crowd-\(UUID().uuidString.lowercased())"
        let owner = try Self.manager("owner", namespace: namespace)
        let peer = try Self.manager("peer", namespace: namespace)
        try await owner.startAndWaitUntilReady()
        try await peer.startAndWaitUntilReady()
        let catalog = NetworkCatalog()
        let subscription = GnosticSubscription(catalog: catalog, communicationManager: peer)
        try await subscription.start()
        let ids = (0..<70).map { _ in UUID.makeVersion4() }
        func announce(_ index: Int, _ title: String) async {
            await owner.readvertiseDiscoverableObjectAndWait(
                GnosticTimelineObject(id: ids[index], title: title, createdAt: .now, updatedAt: .now)
            )
        }
        func visible() async -> [UUID: String] {
            await catalog.networkObjects(includeIncompatible: true).reduce(into: [:]) { $0[$1.objectID] = $1.name }
        }
        let started = ContinuousClock.now
        for index in ids.indices { await announce(index, "first") }
        for index in 0..<10 { await announce(index, "changed") }
        // A Timeline that waits does not hold up the others.
        #expect(ContinuousClock.now - started < .seconds(5))
        // The identity of the Node takes one of the 64 places.
        let expected = Dictionary(uniqueKeysWithValues: (Array(0..<10) + Array(17..<70)).map { (ids[$0], $0 < 10 ? "changed" : "first") })
        var deadline = ContinuousClock.now + .seconds(10)
        while await visible() != expected, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        #expect(await visible() == expected)

        // Each removal makes room for an object that waits.
        for index in 0..<7 {
            await owner.publishDeadvertiseAndWait(GnosticTimelineObject(id: ids[index], title: "", createdAt: .now, updatedAt: .now))
        }
        deadline = .now + .seconds(10)
        while await Set(visible().keys) != Set(ids[7...]), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        #expect(await Set(visible().keys) == Set(ids[7...]))
        await subscription.stopAndWait()
        await peer.stopAndWait()
        await owner.stopAndWait()
    }

    @Test("a new runtime takes as many objects as the one before it", .enabled(if: brokerIsConfigured && zenohPort == nil))
    func replacedRuntimeTakesAllObjects() async throws {
        let namespace = "gnostic-full-\(UUID().uuidString.lowercased())"
        let transports = FloodableTransports()
        let owner = try Self.manager("owner", namespace: namespace, transports: transports)
        let peer = try Self.manager("peer", namespace: namespace)
        try await owner.startAndWaitUntilReady()
        try await peer.startAndWaitUntilReady()
        // The new runtime can announce its objects before this test continues, so
        // the peer listens from the start.
        let advertised = try await peer.observeAdvertiseStream(withObjectType: GnosticObjectType.timeline)
        var returned: Set<String> = []
        let reading = Task { @MainActor in for await event in advertised { returned.insert(event.object.name) } }
        for index in 0..<70 {
            await owner.readvertiseDiscoverableObjectAndWait(
                GnosticTimelineObject(id: .makeVersion4(), title: "\(index)", createdAt: .now, updatedAt: .now)
            )
        }
        // The objects after a quiet second come from the new runtime.
        var known = -1
        while returned.count != known {
            known = returned.count
            try await Task.sleep(for: .seconds(1))
        }
        #expect(!returned.isEmpty)
        returned.removeAll()
        let states = await owner.observeCommunicationStateStream()
        transports.current?.flood()
        for await state in states where state == .offline { break }
        let deadline = ContinuousClock.now + .seconds(15)
        while returned.count < 63, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        #expect(returned.count == 63)
        reading.cancel()
        let stopping = ContinuousClock.now
        await owner.stopAndWait()
        #expect(ContinuousClock.now - stopping < .seconds(3))
        await peer.stopAndWait()
    }

    @Test("channel events arrive in the order they were published", .enabled(if: brokerIsConfigured))
    func channelEventsKeepTheirOrder() async throws {
        let namespace = "gnostic-order-\(UUID().uuidString.lowercased())"
        let sender = try Self.manager("sender", namespace: namespace)
        let receiver = try Self.manager("receiver", namespace: namespace)
        try await sender.startAndWaitUntilReady()
        try await receiver.startAndWaitUntilReady()
        let channel = AscendantTurnProvider.updateChannel
        let events = try await receiver.observeChannelStream(channelId: channel)
        let count = 60
        for index in 0..<count {
            let object = CoatyObject(coreType: .coatyObject, objectType: "gnostic.test", objectId: .init(), name: "\(index)")
            sender.publishChannel(try .with(object: object, channelId: channel))
        }
        var names: [String] = []
        for await event in events {
            names.append(event.object?.name ?? "")
            if names.count == count { break }
        }
        #expect(names == (0..<count).map(String.init))
        await sender.stopAndWait()
        await receiver.stopAndWait()
    }

    @Test("no event is lost when three participants send at the same time", .enabled(if: brokerIsConfigured))
    func simultaneousSendersLoseNothing() async throws {
        let namespace = "gnostic-senders-\(UUID().uuidString.lowercased())"
        let receiver = try Self.manager("receiver", namespace: namespace)
        try await receiver.startAndWaitUntilReady()
        var senders: [CommunicationManager] = []
        for index in 0..<3 {
            let sender = try Self.manager("sender-\(index)", namespace: namespace)
            try await sender.startAndWaitUntilReady()
            senders.append(sender)
        }
        let channel = AscendantTurnProvider.updateChannel
        let events = try await receiver.observeChannelStream(channelId: channel)
        let rounds = 10, perRound = 6
        var received = Set<String>()
        let reading = Task { @MainActor in for await event in events { received.insert(event.object?.name ?? "") } }
        for round in 0..<rounds {
            for (index, sender) in senders.enumerated() {
                for number in 0..<perRound {
                    let object = CoatyObject(
                        coreType: .coatyObject, objectType: "gnostic.test", objectId: .init(), name: "\(round)-\(index)-\(number)"
                    )
                    sender.publishChannel(try .with(object: object, channelId: channel))
                }
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        let expected = rounds * senders.count * perRound
        let deadline = ContinuousClock.now + .seconds(3)
        while received.count < expected, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(received.count == expected)
        reading.cancel()
        for sender in senders { await sender.stopAndWait() }
        await receiver.stopAndWait()
    }

    @Test("waiting Turns leave room for other requests, and one too many is refused", .enabled(if: brokerIsConfigured))
    func waitingTurnsDoNotBlockOtherRequests() async throws {
        let namespace = "gnostic-slots-\(UUID().uuidString.lowercased())"
        let owner = try Self.manager("owner", namespace: namespace)
        let client = try Self.manager("client", namespace: namespace)
        try await owner.startAndWaitUntilReady()
        try await client.startAndWaitUntilReady()
        let started = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let gate = Task { for await _ in release.stream {} }
        let turns = try await owner.registerCallHandler(operation: AscendantTurnProvider.turnOperation) { _ in
            started.continuation.yield()
            await gate.value
            return .success(result: "{}")
        }
        let cancels = try await owner.registerCallHandler(operation: AscendantTurnProvider.cancelOperation) { _ in
            .success(result: "{}")
        }
        defer { turns.cancel(); cancels.cancel() }

        let waiting = (0..<CommunicationManager.turnRequestCapacity).map { _ in
            Task { try await client.call(operation: AscendantTurnProvider.turnOperation, timeout: .seconds(40)) }
        }
        var running = 0
        for await _ in started.stream {
            running += 1
            if running == waiting.count { break }
        }

        _ = try await client.call(operation: AscendantTurnProvider.cancelOperation, timeout: .seconds(5))
        do {
            _ = try await client.call(operation: AscendantTurnProvider.turnOperation, timeout: .seconds(5))
            Issue.record("A Turn beyond the limit was accepted.")
        } catch let failure as RemoteCallFailure {
            #expect(failure.code == 429)
            #expect(failure.message.contains("turnCapacityExceeded"))
        }
        release.continuation.finish()
        for call in waiting { _ = try await call.value }
        await client.stopAndWait()
        await owner.stopAndWait()
    }

    @Test("a full Node does not answer a Turn addressed to an idle Node", .enabled(if: brokerIsConfigured))
    func fullNodeLeavesOtherTurnsAlone() async throws {
        let namespace = "gnostic-full-\(UUID().uuidString.lowercased())"
        let full = try Self.manager("full", namespace: namespace)
        let idle = try Self.manager("idle", namespace: namespace)
        let client = try Self.manager("client", namespace: namespace)
        for node in [full, idle, client] { try await node.startAndWaitUntilReady() }
        let started = AsyncStream<Void>.makeStream(), release = AsyncStream<Void>.makeStream()
        let gate = Task { for await _ in release.stream {} }
        let operation = AscendantTurnProvider.turnOperation
        let first = try await full.registerCallHandler(operation: operation, context: full.identity) { _ in
            started.continuation.yield()
            await gate.value
            return .success(result: "{}")
        }
        let second = try await idle.registerCallHandler(operation: operation, context: idle.identity) { _ in
            try await Task.sleep(for: .milliseconds(500))
            return .success(result: #"{"from":"idle"}"#)
        }
        defer { first.cancel(); second.cancel() }
        let fullID = full.identity.objectId.string, idleID = idle.identity.objectId.string
        // With room on the other Node, the idle Node's answer arrives.
        let control = try await client.call(operation: operation, context: .provider(idleID), timeout: .seconds(10))
        #expect(control.result == #"{"from":"idle"}"#)
        let waiting = (0..<CommunicationManager.turnRequestCapacity).map { _ in
            Task { try await client.call(operation: operation, context: .provider(fullID), timeout: .seconds(40)) }
        }
        var running = 0
        for await _ in started.stream {
            running += 1
            if running == waiting.count { break }
        }
        do {
            let response = try await client.call(operation: operation, context: .provider(idleID), timeout: .seconds(10))
            #expect(response.result == #"{"from":"idle"}"#)
        } catch let failure as RemoteCallFailure {
            Issue.record("The full Node answered for the idle Node: \(failure.code) \(failure.message)")
        }
        // The full Node still refuses a Turn that is addressed to it.
        await #expect { try await client.call(operation: operation, context: .provider(fullID), timeout: .seconds(10)) }
            throws: { ($0 as? RemoteCallFailure)?.code == 429 }
        release.continuation.finish()
        for call in waiting { _ = try await call.value }
        for node in [client, idle, full] { await node.stopAndWait() }
    }

    @Test("a Call to one Node ignores the answer of another Node", .enabled(if: brokerIsConfigured), arguments: [true, false])
    func foreignAnswerIsIgnored(fails: Bool) async throws {
        let namespace = "gnostic-foreign-\(UUID().uuidString.lowercased())"
        let addressed = try Self.manager("addressed", namespace: namespace)
        let other = try Self.manager("other", namespace: namespace)
        let client = try Self.manager("client", namespace: namespace)
        for node in [addressed, other, client] { try await node.startAndWaitUntilReady() }
        let operation = AscendantTurnProvider.cancelOperation
        // A handler without an identity takes every Call.
        let foreign = try await other.registerCallHandler(operation: operation) { _ in
            fails ? .failure(code: 429, message: "full") : .success(result: #"{"from":"other"}"#)
        }
        let right = try await addressed.registerCallHandler(operation: operation, context: addressed.identity) { _ in
            try await Task.sleep(for: .milliseconds(500))
            return .success(result: #"{"from":"addressed"}"#)
        }
        defer { foreign.cancel(); right.cancel() }
        let id = addressed.identity.objectId.string
        do {
            let answer = try await client.call(operation: operation, context: .provider(id), answeredBy: id, timeout: .seconds(10))
            #expect(answer.result == #"{"from":"addressed"}"#)
        } catch let failure as RemoteCallFailure {
            Issue.record("The other Node answered: \(failure.code) \(failure.message)")
        }
        for node in [client, other, addressed] { await node.stopAndWait() }
    }

    @Test("A routed Turn replies once when replay fills the router’s outbound queue", .enabled(if: brokerIsConfigured))
    func routedReplyWithFullQueue() async throws {
        let namespace = "gnostic-full-reply-\(UUID().uuidString.lowercased())"
        let timelineID = UUID.makeVersion4(), turnID = "saturated"
        let transports = FloodableTransports()
        let owner = try Self.manager("owner", namespace: namespace)
        let node = try Self.manager("router", namespace: namespace, transports: transports)
        let client = try Self.manager("client", namespace: namespace)
        for manager in [owner, node, client] { try await manager.startAndWaitUntilReady() }
        let transport = try #require(transports.current)
        let release = AsyncStream<Void>.makeStream()
        defer { release.continuation.finish() }
        let executions = Mutex(0)
        let turns = try await owner.registerCallHandler(
            operation: AscendantTurnProvider.turnOperation, context: owner.identity
        ) { _ in
            executions.withLock { $0 += 1 }
            return try .encoded(TurnResult(clientTurnID: turnID, text: "done", replayed: false), context: "result")
        }
        // No live updates. Once the replay request has reached the owner, stall
        // the router's transport so that the recovered updates cannot drain.
        let replays = try await owner.registerCallHandler(
            operation: AscendantTurnProvider.replayOperation, context: owner.identity
        ) { _ in
            transport.pauseSends(until: release.stream)
            let updates = (1...80).map { TurnUpdate(sequence: $0, kind: "status", terminal: $0 == 80) }
            return try .encoded(TurnReplay(updates: updates, compacted: false, terminal: true), context: "replay")
        }
        defer { turns.cancel(); replays.cancel() }

        let catalog = NetworkCatalog()
        let subscription = GnosticSubscription(catalog: catalog, communicationManager: node)
        try await subscription.start()
        await owner.readvertiseDiscoverableObjectAndWait(
            GnosticTimelineObject(id: timelineID, title: "Saturated", createdAt: .now, updatedAt: .now)
        )
        let deadline = ContinuousClock.now + .seconds(10)
        while await catalog.timelineOwnerID(id: timelineID) == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(await catalog.timelineOwnerID(id: timelineID) != nil)
        let router = RemoteTurnRouter(communication: node, catalog: catalog, subscription: subscription, isRunning: { true })
        let before = await node.runtimeDiagnosticsForTesting().dispatchSaturation
        let provider = AscendantTurnProvider { request in
            let result = try await router.turn(request)
            // Require a refused publication before returning the handler's result.
            let limit = ContinuousClock.now + .seconds(5)
            while await node.runtimeDiagnosticsForTesting().dispatchSaturation == before, ContinuousClock.now < limit {
                try await Task.sleep(for: .milliseconds(5))
            }
            let full = await node.runtimeDiagnosticsForTesting().dispatchSaturation
            #expect(full > before)
            // Keep the pump stalled across the reply while the channel sender
            // retries its refused update. A dropped reply times out at the client.
            Task { @MainActor in
                defer { release.continuation.finish() }
                while await node.runtimeDiagnosticsForTesting().dispatchSaturation < full + 3, ContinuousClock.now < limit {
                    try? await Task.sleep(for: .milliseconds(5))
                }
            }
            return result
        }
        let registrations = try await provider.register(on: node, context: node.identity)
        defer { registrations.forEach { $0.cancel() } }
        let id = node.identity.objectId.string
        let request = TurnRequest(message: "hi", timelineID: timelineID, clientTurnID: turnID)
        let payload = String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
        let response = try await client.call(
            operation: AscendantTurnProvider.turnOperation, parameters: payload,
            context: .provider(id), answeredBy: id, timeout: .seconds(15)
        )
        let result = try JSONDecoder().decode(TurnResult.self, from: Data(response.result.utf8))
        #expect(result.text == "done")
        #expect(result.clientTurnID == turnID)
        #expect(executions.withLock { $0 } == 1)
        await router.shutdown()
        await subscription.stopAndWait()
        for manager in [client, node, owner] { await manager.stopAndWait() }
    }

    /// Retain real permission pages so the relay has to follow a cursor
    /// before and after the action that is too large for an ordinary page.
    private func permissionPages(
        _ store: AscendantTurnUpdateStore, timeline: UUID, turn: String, directory: URL
    ) async throws -> [TurnUpdate] {
        let log = directory.appendingPathComponent("turn.jsonl")
        try await store.enableDurability(at: log)
        try await store.start(timelineID: timeline, clientTurnID: turn, message: "hi")
        for index in 1...2 {
            try await store.append(timelineID: timeline, clientTurnID: turn, kind: "status", text: String(index))
        }
        let request = BackendPermissionRequest(
            timelineID: timeline, clientTurnID: turn, toolCallID: String(repeating: "\u{1}", count: 128),
            title: String(repeating: "\u{1}", count: 256),
            detail: .init(kind: .command, text: "private-action" + String(repeating: "x", count: 65_522), cwd: "/private-cwd")
        )
        let coordinator = AscendantPermissionCoordinator(updates: store, unansweredBound: .seconds(5))
        let events = await store.events()
        let approval = Task { await coordinator.requestApproval(for: request) }
        defer { approval.cancel() }
        for await event in events where event.update.permissionState?.permissionStatus == .pending {
            try #require(await coordinator.respond(
                correlationID: request.correlationID, timelineID: timeline, clientTurnID: turn, approved: true
            ))
            break
        }
        try #require(await approval.value.isApproved)
        for index in 5...6 {
            try await store.append(
                timelineID: timeline, clientTurnID: turn, kind: "status", text: String(index), terminal: index == 6
            )
        }
        let before = try await store.replay(timelineID: timeline, clientTurnID: turn)
        try #require(before.nextSequence == 2)
        let page = try await store.replay(timelineID: timeline, clientTurnID: turn, afterSequence: 2)
        try #require(page.nextSequence == 3 && page.updates.count == 1)
        let size = try JSONEncoder().encode(page).count
        #expect(size > 65_536 && size <= 524_288)
        #expect(page.updates.first?.permissionState?.detail == request.detail)
        #expect(page.updates.first?.permissionState?.titleTruncated == true)
        let after = try await store.replay(timelineID: timeline, clientTurnID: turn, afterSequence: 3)
        try #require(after.nextSequence == nil && after.updates.count == 3)
        let persisted = try String(contentsOf: log, encoding: .utf8)
        #expect(!persisted.contains("private-action"))
        #expect(!persisted.contains("private-cwd"))
        return before.updates + page.updates + after.updates
    }

    @Test("Raw channel diagnostics reject oversized events outside the pending permission allowance")
    func rawPermissionChannelValidation() async throws {
        let client = try Self.manager("client", namespace: "gnostic-raw-\(UUID())")
        let source = UUID16(bytes: UUID().uuid)
        let channel = AscendantTurnProvider.updateChannel
        func emit(_ bytes: [UInt8], on identifier: String) {
            let context = RuntimeEventContext(
                sourceID: source, namespace: client.namespace, channelIdentifier: identifier, receiptTimeMS: 1
            )
            client.emit(.init(family: .channel, context: context, value: bytes), family: .channel, deliveredAtMS: 1)
        }
        let events = await client.observeRawEventStream()
        let state = TurnPermissionState(
            correlationID: "c", toolCallID: "tool", title: "Run", status: "pending",
            detail: .init(kind: .command, text: String(repeating: "x", count: 4_096))
        )
        let update = TurnUpdate(sequence: 1, kind: .permissionState, permissionState: state)
        let event = AscendantTurnUpdateStore.Event(timelineID: UUID(), clientTurnID: "turn", update: update)
        var envelope = ["privateData": try JSONSerialization.jsonObject(with: JSONEncoder().encode(event))]
        emit(try client.codec.encodeChannel(envelope, channelID: channel), on: "other")
        envelope["unrelated"] = String(repeating: "x", count: 2_048)
        emit(try client.codec.encode(envelope, family: .channel, maximumBytes: GnosticWirePayload.maximumBytes), on: channel)

        // Synchronous delivery makes the first accepted event a deterministic check of both rejections.
        let marker = Data(#"{ "privateData": {"end":true} }"#.utf8)
        let bytes = try client.codec.encode(marker, family: .channel)
        emit(bytes, on: channel)
        var iterator = events.makeAsyncIterator()
        let first = try #require(await iterator.next())
        let expected = try client.codec.json(bytes, family: .channel)
        #expect(first.payload == String(decoding: expected, as: UTF8.self))
    }

    @Test("a discovery keeps the answers of more than 64 objects that arrive at once")
    func largeDiscoveryKeepsItsAnswers() async throws {
        let client = try Self.manager("client", namespace: "gnostic-answers-\(UUID())")
        let request = UUID()
        let answers = client.subscribeResponse(correlationID: request)
        let context = RuntimeEventContext(
            sourceID: UUID16(bytes: UUID().uuid), correlationID: UUID16(bytes: request.uuid),
            namespace: client.namespace, receiptTimeMS: 1
        )
        for index in 0..<200 {
            let object = ["objectId": UUID().uuidString, "objectType": "gnostic.test", "name": "\(index)"]
            let bytes = try client.codec.encode(["object": object], family: .resolve)
            client.emit(.init(family: .resolve, context: context, value: bytes), family: .resolve, deliveredAtMS: 1)
        }
        let reading = Task { @MainActor in
            var names: [String] = []
            for await answer in answers {
                names.append(answer.object?.name ?? "")
                if answer.object?.name == "199" { break }
            }
            return names
        }
        #expect(await reading.value == (0..<200).map(String.init))
    }

    enum RoutedTurn { case gap, permissionGap, gapWithSlowReplay, gapWithFailedReplay, gapWithoutReplay, refused }

    @Test("a routed Turn relays the updates that its live events skipped", .enabled(if: brokerIsConfigured), arguments: [RoutedTurn.gap, .permissionGap, .gapWithSlowReplay, .gapWithFailedReplay, .gapWithoutReplay, .refused])
    func relayFillsAGap(turn: RoutedTurn) async throws {
        let namespace = "gnostic-relay-\(UUID().uuidString.lowercased())"
        let timelineID = UUID.makeVersion4()
        let clientTurnID = turn == .permissionGap ? String(repeating: "\u{1}", count: 128) : "gap"
        let owner = try Self.manager("owner", namespace: namespace)
        let node = try Self.manager("router", namespace: namespace)
        let client = try Self.manager("client", namespace: namespace)
        for manager in [owner, node, client] { try await manager.startAndWaitUntilReady() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(namespace)
        defer { try? FileManager.default.removeItem(at: directory) }
        let journals = TimelineJournalStore(directoryURL: directory.appendingPathComponent("journals"))
        let store = AscendantTurnUpdateStore(timelineJournals: journals)
        let updates: [TurnUpdate]
        if turn == .permissionGap {
            updates = try await permissionPages(store, timeline: timelineID, turn: clientTurnID, directory: directory)
            let journal = try await journals.journal(for: timelineID)
            let persisted = try String(contentsOf: await journal.fileURL, encoding: .utf8)
            #expect(!persisted.contains("private-action"))
            #expect(!persisted.contains("private-cwd"))
        } else {
            updates = (1...6).map { TurnUpdate(sequence: $0, kind: "status", text: "\($0)", terminal: $0 == 6) }
        }
        let turns = try await owner.registerCallHandler(operation: AscendantTurnProvider.turnOperation) { _ in
            if turn == .refused {
                return .failure(code: 429, message: GnosticProtocol.failureMessage(
                    reasonCode: "turnCapacityExceeded", message: "full", statusCode: 429, retryable: true
                ))
            }
            // The live events of 3 and 4 are lost, and the end arrives.
            for update in updates where ![3, 4].contains(update.sequence) {
                let event = AscendantTurnUpdateStore.Event(timelineID: timelineID, clientTurnID: clientTurnID, update: update)
                await owner.publishChannel(try AscendantTurnProvider.updateEvent(event))
            }
            return try .encoded(TurnResult(clientTurnID: clientTurnID, text: "done", replayed: false), context: "result")
        }
        let replayCalls = Mutex(0)
        let replays = try await owner.registerCallHandler(operation: AscendantTurnProvider.replayOperation) { call in
            let count = replayCalls.withLock { $0 += 1; return $0 }
            if turn == .gapWithoutReplay || (turn == .gapWithFailedReplay && count == 1) {
                return .failure(code: 503, message: "not now")
            }
            let request = try JSONDecoder().decode(TurnReplayRequest.self, from: Data((call.parameters ?? "").utf8))
            if turn == .permissionGap {
                let page = try await store.replay(
                    timelineID: timelineID, clientTurnID: clientTurnID, afterSequence: request.afterSequence
                )
                return try .encoded(page, context: "replay")
            }
            var rest = updates.filter { $0.sequence > request.afterSequence }
            if turn == .gapWithSlowReplay {
                // The first reader gets its small page after the end of the Turn
                // has started a second reader, which waits for its second page.
                if count == 1 || count == 3 { try await Task.sleep(for: .seconds(2)) }
                if count < 3 { rest = [rest[0]] }
                return try .encoded(TurnReplay(
                    updates: rest, compacted: false, terminal: true, nextSequence: count < 3 ? rest[0].sequence : nil
                ), context: "replay")
            }
            return try .encoded(TurnReplay(updates: rest, compacted: false, terminal: true), context: "replay")
        }
        defer { turns.cancel(); replays.cancel() }

        let catalog = NetworkCatalog()
        let subscription = GnosticSubscription(catalog: catalog, communicationManager: node)
        try await subscription.start()
        await owner.readvertiseDiscoverableObjectAndWait(
            GnosticTimelineObject(id: timelineID, title: "Relay", createdAt: .now, updatedAt: .now)
        )
        while await catalog.timelineOwnerID(id: timelineID) == nil { try await Task.sleep(for: .milliseconds(20)) }
        var relayed: [Int] = []
        var relayedPermission: TurnPermissionState?
        let events = try await client.observeChannelStream(channelId: AscendantTurnProvider.updateChannel)
        let routerID = node.identity.objectId.string
        let rawEvents = turn == .permissionGap ? await client.observeRawEventStream() : nil
        var rawPermission: GnosticRawWireEvent?
        let diagnostics = Task { @MainActor in
            guard let rawEvents else { return }
            for await event in rawEvents where event.kind == .channel
                && event.channelId == AscendantTurnProvider.updateChannel
                && event.sourceId?.lowercased() == routerID.lowercased()
                && event.payload.contains("private-action") {
                rawPermission = event
                break
            }
        }
        defer { diagnostics.cancel() }
        let reading = Task { @MainActor in
            for await event in events where event.sourceId?.lowercased() == routerID.lowercased() {
                let data = Data((event.privateData ?? "").utf8)
                let update = try JSONDecoder().decode(AscendantTurnUpdateStore.Event.self, from: data).update
                if update.permissionState?.permissionStatus == .pending { relayedPermission = update.permissionState }
                relayed.append(update.sequence)
            }
        }
        let router = RemoteTurnRouter(communication: node, catalog: catalog, subscription: subscription, isRunning: { true })
        let request = TurnRequest(message: "hi", timelineID: timelineID, clientTurnID: clientTurnID)
        if turn == .refused {
            // No Turn ran, so nobody may see an end of it.
            await #expect(throws: TurnError.self) { _ = try await router.turn(request) }
        } else {
            #expect(try await router.turn(request).text == "done")
        }
        let expected: [Int] = switch turn {
        case .gap, .permissionGap, .gapWithSlowReplay, .gapWithFailedReplay: [1, 2, 3, 4, 5, 6]
        // The client learns that updates are missing.
        case .gapWithoutReplay: [1, 2, TurnUpdate.observationLostSequence]
        case .refused: []
        }
        if turn == .permissionGap {
            // Named and family-wide channels arrive on independent streams.
            let deadline = ContinuousClock.now + .seconds(5)
            while (relayed.count < expected.count || rawPermission == nil), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(relayedPermission == updates[2].permissionState)
            #expect(rawPermission?.payload.utf8.count == GnosticRawWireEvent.maximumPayloadBytes)
            #expect(rawPermission?.targetObjectId != nil)
        } else {
            try await Task.sleep(for: .milliseconds(500))
        }
        #expect(relayed == expected)
        reading.cancel()
        await router.shutdown()
        await subscription.stopAndWait()
        for manager in [client, node, owner] { await manager.stopAndWait() }
    }

    enum HiddenTimeline { case open, archived, unknown, silentNode, silentNodeLeaves, ownerLeaves, twoOwners }

    @Test("a routed Turn finds a Timeline that its owner does not advertise", .enabled(if: brokerIsConfigured), arguments: [HiddenTimeline.open, .archived, .unknown, .silentNode, .silentNodeLeaves, .ownerLeaves, .twoOwners])
    func routeToHiddenTimeline(state: HiddenTimeline) async throws {
        let namespace = "gnostic-hidden-\(UUID().uuidString.lowercased())"
        let timelineID = UUID.makeVersion4()
        let owner = try Self.manager("owner", namespace: namespace)
        let node = try Self.manager("router", namespace: namespace)
        for manager in [owner, node] { try await manager.startAndWaitUntilReady() }
        let started = AsyncStream<Void>.makeStream()
        let status: @Sendable (CallEventSnapshot) async throws -> CallHandlerResult = { _ in
            if state == .silentNodeLeaves { started.continuation.finish() }
            if state == .silentNode || state == .silentNodeLeaves { try await Task.sleep(for: .seconds(20)) }
            guard state != .unknown else { return .failure(code: 404, message: "missing") }
            return try .encoded(TimelineStatus(
                timelineID: timelineID, title: "Old", attachedWorkspaceIDs: [], isArchived: state == .archived
            ), context: "status")
        }
        let owners = state == .twoOwners ? [owner, try Self.manager("copy", namespace: namespace)] : [owner]
        if state == .twoOwners { try await owners[1].startAndWaitUntilReady() }
        var statuses: [CallHandlerRegistration] = []
        for owner in owners {
            statuses.append(try await owner.registerCallHandler(
                operation: TimelineStatusProvider.statusOperation, context: owner.identity, handler: status
            ))
        }
        let turns = try await owner.registerCallHandler(operation: AscendantTurnProvider.turnOperation) { _ in
            started.continuation.finish()
            if state == .ownerLeaves { try await Task.sleep(for: .seconds(20)) }
            return try .encoded(TurnResult(clientTurnID: "hidden", text: "done", replayed: false), context: "result")
        }
        let replays = try await owner.registerCallHandler(operation: AscendantTurnProvider.replayOperation) { _ in
            let end = TurnUpdate(sequence: 1, kind: "status", text: "end", terminal: true)
            return try .encoded(TurnReplay(updates: [end], compacted: false, terminal: true), context: "replay")
        }
        defer { statuses.forEach { $0.cancel() }; turns.cancel(); replays.cancel() }

        let catalog = NetworkCatalog()
        let subscription = GnosticSubscription(catalog: catalog, communicationManager: node)
        try await subscription.start()
        for owner in owners {
            let runtimeID = UUID.makeVersion4()
            await owner.readvertiseDiscoverableObjectAndWait(
                GnosticRuntimeInstanceObject(id: runtimeID, name: "Owner", kind: "fixture")
            )
            while await !catalog.networkObjects().contains(where: { $0.objectID == runtimeID }) {
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        let router = RemoteTurnRouter(communication: node, catalog: catalog, subscription: subscription, isRunning: { true })
        let request = TurnRequest(message: "hi", timelineID: timelineID, clientTurnID: "hidden")
        switch state {
        case .open:
            #expect(try await router.turn(request).text == "done")
        case .twoOwners:
            let error = await #expect(throws: TurnError.self) { _ = try await router.turn(request) }
            #expect(error?.reasonCode == "timelineAmbiguous")
        case .silentNode, .silentNodeLeaves, .ownerLeaves:
            let turn = Task { try await router.turn(request) }
            if state != .silentNode {
                for await _ in started.stream {}
                await owner.stopAndWait()
            }
            let error = await #expect(throws: TurnError.self) { _ = try await turn.value }
            #expect(error?.reasonCode == "providerOffline")
        case .archived, .unknown:
            await #expect {
                _ = try await router.turn(request)
            } throws: { error in
                guard case NodeRuntimeError.missingTimeline(timelineID) = error else { return false }
                return true
            }
        }
        await router.shutdown()
        await subscription.stopAndWait()
        for manager in [node] + owners { await manager.stopAndWait() }
    }

    private static func withReadyPeers(
        _ first: CommunicationManager, _ second: CommunicationManager,
        run: () async throws -> Void
    ) async throws {
        do {
            try await first.startAndWaitUntilReady()
            try await second.startAndWaitUntilReady()
            if first.usesZenoh {
                try await waitForRoute(from: first, to: second)
                try await waitForRoute(from: second, to: first)
            }
            try await run()
        } catch {
            await second.stopAndWait()
            await first.stopAndWait()
            throw error
        }
        await second.stopAndWait()
        await first.stopAndWait()
    }

    // Local startup can finish before zenohd has propagated the peer's
    // subscription. Repeat only this probe, never the operation under test.
    private static func waitForRoute(from sender: CommunicationManager, to peer: CommunicationManager) async throws {
        let channel = AscendantTurnProvider.updateChannel
        let events = try await peer.observeChannelStream(channelId: channel)
        let probe = CoatyObject(coreType: .coatyObject, objectType: "gnostic.probe", objectId: .init(), name: "ready")
        var arrived = false
        let reader = Task { @MainActor in
            for await event in events where event.object?.objectId == probe.objectId.string {
                arrived = true
                break
            }
        }
        defer { reader.cancel() }
        let deadline = ContinuousClock.now + .seconds(5)
        while !arrived, ContinuousClock.now < deadline {
            sender.publishChannel(try .with(object: probe, channelId: channel))
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(arrived, "Zenoh peer did not receive the readiness probe")
    }

    private static func blockMainActor(until semaphore: DispatchSemaphore) {
        _ = semaphore.wait(timeout: .now() + 20)
        // The last events are still on their way to the receiver.
        Thread.sleep(forTimeInterval: 0.5)
    }

    /// Publishes from a connection of its own and returns how many were accepted.
    private nonisolated static func sendEvents(_ count: Int, namespace: String) async throws -> Int {
        let transport = try transport()
        let builder = try RuntimeBuilder(
            identity: RuntimeIdentity(id: UUID16(bytes: UUID().uuid), name: "sender"), namespace: namespace,
            capacities: RuntimeCapacities()
        )
        let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
        try await runtime.start()
        let object: [String: Any] = [
            "objectId": UUID().uuidString.lowercased(), "coreType": "CoatyObject",
            "objectType": "gnostic.test", "name": "burst",
        ]
        let payload = try AxolotyPayloadCodec(profile: transport.wireProfile).encode(["object": object], family: .channel)
        var accepted = 0
        for _ in 0..<count {
            let receipt = await runtime.publish(.channel(identifier: AscendantTurnProvider.updateChannel, payload: payload))
            if receipt == .accepted { accepted += 1 }
            try await Task.sleep(for: .milliseconds(2))
        }
        await runtime.stop()
        return accepted
    }

    /// Starts participants that announce Timelines. They answer no Discover, so
    /// only their advertisements can show the Timelines to a peer.
    private nonisolated static func announceNodes(
        _ count: Int, objects: Int, namespace: String
    ) async throws -> [AxolotyRuntime] {
        var runtimes: [AxolotyRuntime] = []
        for node in 0..<count {
            let transport = try transport()
            let codec = AxolotyPayloadCodec(profile: transport.wireProfile)
            var timelines: [(UUID, [UInt8])] = []
            for index in 0..<objects {
                let id = UUID.makeVersion4()
                let timeline = GnosticTimelineObject(id: id, title: "\(node)-\(index)", createdAt: .now, updatedAt: .now)
                let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(timeline))
                timelines.append((id, try codec.encode(["object": json], family: .advertise)))
            }
            let builder = try RuntimeBuilder(
                identity: RuntimeIdentity(id: UUID16(bytes: UUID().uuid), name: "node"), namespace: namespace,
                capacities: RuntimeCapacities(),
                presence: RuntimePresenceConfiguration(leaseMS: CommunicationManager.zenohLeaseMS)
            )
            let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
            try await runtime.start()
            runtimes.append(runtime)
            for (id, payload) in timelines {
                let object = try #require(codec.advertisedObject(in: payload))
                while await runtime.advertise(
                    objectID: UUID16(bytes: id.uuid), object: object, leaseMS: CommunicationManager.zenohLeaseMS
                ) == .rejected(.capacityExceeded) {
                    try await Task.sleep(for: .milliseconds(5))
                }
            }
        }
        return runtimes
    }

    private nonisolated static var zenohPort: Int? {
        ProcessInfo.processInfo.environment["GNOSTIC_TEST_ZENOH_PORT"].flatMap(Int.init)
    }

    /// The integration test setup names the ACP fixture and starts Mosquitto.
    private nonisolated static var brokerIsConfigured: Bool {
        zenohPort != nil || ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"] != nil
    }

    private nonisolated static func transport() throws -> any AxolotyRuntimeTransport {
        #if Zenoh && (os(Linux) || os(macOS))
        if let zenohPort {
            return ZenohBinding(configuration: try ZenohBindingConfiguration(
                connectEndpoints: ["tcp/127.0.0.1:\(zenohPort)"]
            ))
        }
        #endif
        return try MQTTBinding(configuration: .init(host: "127.0.0.1", port: 1883))
    }

    /// A participant whose transport can flood it.
    private static func manager(
        _ name: String, namespace: String, transports: FloodableTransports
    ) throws -> CommunicationManager {
        try CommunicationManager(identity: .init(name: name), namespace: namespace) {
            #if Zenoh && (os(Linux) || os(macOS))
            if let zenohPort {
                return transports.wrap(try ZenohBinding(configuration: .init(
                    connectEndpoints: ["tcp/127.0.0.1:\(zenohPort)"], maximumPayloadBytes: GnosticWirePayload.maximumBytes
                )))
            }
            #endif
            return transports.wrap(try MQTTBinding(configuration: .init(
                maximumPayloadBytes: GnosticWirePayload.maximumBytes, base: .init(host: "127.0.0.1", port: 1883)
            )))
        }
    }

    private static func manager(_ name: String, namespace: String) throws -> CommunicationManager {
        if let zenohPort {
            return try CommunicationManager(
                identity: .init(name: name), namespace: namespace, zenohEndpoint: "tcp/127.0.0.1:\(zenohPort)"
            )
        }
        return try CommunicationManager(
            identity: .init(name: name),
            communicationOptions: .init(namespace: namespace, mqttClientOptions: .init(host: "127.0.0.1", port: 1883)),
            commonOptions: nil
        )
    }
}

/// Holds the transport of a participant, also after the participant replaced it.
@MainActor
private final class FloodableTransports {
    private(set) var current: FloodableTransport?
    private(set) var count = 0

    func wrap(_ base: any AxolotyRuntimeTransport) -> any AxolotyRuntimeTransport {
        let transport = FloodableTransport(base)
        current = transport
        count += 1
        return transport
    }
}

/// Passes everything on to a real transport and adds faults on demand.
private final class FloodableTransport: AxolotyRuntimeTransport {
    private let base: any AxolotyRuntimeTransport
    private let receive = Mutex<(@Sendable (RuntimeInboundFrame) -> Void)?>(nil)
    private let failure = Mutex<(@Sendable (RuntimeTransportFailure) -> Void)?>(nil)
    private let recovery = Mutex<(@Sendable () -> Void)?>(nil)
    private let diagnostics = Mutex<RuntimeTransportDiagnostics?>(nil)

    init(_ base: any AxolotyRuntimeTransport) { self.base = base }

    var capabilities: RuntimeTransportCapabilities { base.capabilities }
    var wireProfile: WireProfile { base.wireProfile }
    var maximumPayloadBytes: Int { base.maximumPayloadBytes }

    func flood() {
        let receive = receive.withLock { $0 }
        for _ in 0..<5_000 { receive?(.profile(route: "flood", payload: [], nowMS: 0)) }
    }

    func fail(_ code: AxolotyError.RuntimeErrorCode) {
        failure.withLock { $0 }?(.init(code: code, detail: "test"))
    }

    func recover() { recovery.withLock { $0 }?() }
    func recordDrop() { diagnostics.withLock { $0 }?.recordReceiveDrop() }

    func start(
        receive: @escaping @Sendable (RuntimeInboundFrame) -> Void, lastWill: RuntimeTransportLastWill?
    ) async throws(AxolotyError) {
        self.receive.withLock { $0 = receive }
        try await base.start(receive: receive, lastWill: lastWill)
    }

    func setFailureHandler(_ handler: @escaping @Sendable (RuntimeTransportFailure) -> Void) async {
        failure.withLock { $0 = handler }
        await base.setFailureHandler(handler)
    }

    func setRecoveryHandler(_ handler: @escaping @Sendable () -> Void) async {
        recovery.withLock { $0 = handler }
        await base.setRecoveryHandler(handler)
    }

    func setDiagnostics(_ diagnostics: RuntimeTransportDiagnostics) async {
        self.diagnostics.withLock { $0 = diagnostics }
        await base.setDiagnostics(diagnostics)
    }

    private let paused = Mutex<AsyncStream<Void>?>(nil)
    private let blocked = Atomic(false)
    var sendBlocked: Bool { blocked.load(ordering: .acquiring) }

    func pauseSends(until release: AsyncStream<Void>) {
        paused.withLock { $0 = release }
    }

    func perform(_ effect: RuntimeTransportEffect) async throws(AxolotyError) {
        if let gate = paused.withLock({ $0 }) {
            blocked.store(true, ordering: .releasing)
            for await _ in gate {}
            blocked.store(false, ordering: .releasing)
            paused.withLock { $0 = nil }
        }
        try await base.perform(effect)
    }

    func stop() async { await base.stop() }

    func activateProfileInterest(namespace: String) async throws(AxolotyError) {
        try await base.activateProfileInterest(namespace: namespace)
    }

    func deactivateProfileInterest(namespace: String) async throws(AxolotyError) {
        try await base.deactivateProfileInterest(namespace: namespace)
    }
}
