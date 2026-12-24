// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import Foundation
import Testing

@testable import GnosticCore

/// A Node plans its advertisements before it connects, so these tests need no
/// broker. `ZenohCompatibilityTests` and `EventBurstTests` cover the wire.
@Suite("Which Timelines a Node advertises")
@MainActor
struct AdvertisedTimelinesTests {
    enum Transport: CaseIterable { case mqtt, zenoh }

    /// How many objects a Node advertises on MQTT: its identity takes one of 64 places.
    private func limit(_ transport: Transport) -> Int {
        transport == .mqtt ? 63 : CommunicationManager.zenohProjectionCapacity
    }

    private func manager(_ transport: Transport) throws -> CommunicationManager? {
        guard transport == .zenoh else {
            return try CommunicationManager(
                identity: .init(name: "node"),
                communicationOptions: .init(namespace: "advertised", mqttClientOptions: MQTTClientOptions()),
                commonOptions: nil
            )
        }
        #if Zenoh && (os(Linux) || os(macOS))
        return try CommunicationManager(
            identity: .init(name: "node"), namespace: "advertised", zenohEndpoint: "tcp/127.0.0.1:7447"
        )
        #else
        return nil
        #endif
    }

    private func timeline(changedAt second: Int, id: UUID = .makeVersion4()) -> GnosticTimelineObject {
        let date = Date(timeIntervalSince1970: Double(second))
        return GnosticTimelineObject(id: id, title: "\(second)", createdAt: date, updatedAt: date)
    }

    private func ids(_ objects: some Sequence<some CoatyObject>) -> Set<String> { Set(objects.map(\.objectId.string)) }

    @Test("the newest Timelines are advertised, in any order of arrival", arguments: Transport.allCases)
    func newestTimelines(transport: Transport) throws {
        guard let node = try manager(transport) else { return }
        let limit = limit(transport)
        let timelines = (0..<limit + 10).map { timeline(changedAt: $0) }
        for timeline in timelines.shuffled() { node.publishAdvertise(timeline) }
        #expect(node.advertisedObjectIDs == ids(timelines.suffix(limit)))

        // A changed Timeline comes back in place of the oldest one.
        let changed = timeline(changedAt: 1_000, id: try #require(UUID(uuidString: timelines[0].objectId.string)))
        node.publishAdvertise(changed)
        #expect(node.advertisedObjectIDs == ids(timelines.suffix(limit - 1) + [changed]))

        // A free place goes to the newest Timeline that waits.
        node.publishDeadvertise(changed)
        #expect(node.advertisedObjectIDs == ids(timelines.suffix(limit)))
    }

    @Test("a Timeline becomes visible again when a Turn starts on it", arguments: Transport.allCases)
    func usedTimeline(transport: Transport) async throws {
        guard let node = try manager(transport) else { return }
        let limit = limit(transport)
        let timelines = (0...limit + 1).map { timeline(changedAt: $0) }
        for timeline in timelines { node.publishAdvertise(timeline) }
        await node.turnStarts(on: try #require(UUID(uuidString: timelines[0].objectId.string)))
        #expect(node.advertisedObjectIDs == ids(timelines.suffix(limit - 1) + [timelines[0]]))
        // The next new Timeline does not hide the one in use.
        let next = timeline(changedAt: limit + 2)
        node.publishAdvertise(next)
        #expect(node.advertisedObjectIDs == ids(timelines.suffix(limit - 2) + [timelines[0], next]))
        await node.turnStarts(on: .makeVersion4())
        #expect(node.advertisedObjectIDs.count == limit)
    }

    @Test("a Timeline keeps its place while a Turn runs on it", arguments: Transport.allCases)
    func runningTimeline(transport: Transport) async throws {
        guard let node = try manager(transport) else { return }
        let limit = limit(transport), later = Int(Date.now.timeIntervalSince1970) + 3_600
        let running = timeline(changedAt: 0)
        let id = try #require(UUID(uuidString: running.objectId.string))
        node.publishAdvertise(running)
        await node.turnStarts(on: id)
        for number in 0..<limit * 2 { node.publishAdvertise(timeline(changedAt: later + number)) }
        #expect(node.advertisedObjectIDs.contains(running.objectId.string))
        #expect(node.advertisedObjectIDs.count == limit)

        // After the Turn, a newer Timeline takes the place.
        node.turnEnds(on: id)
        node.publishAdvertise(timeline(changedAt: later + limit * 2))
        #expect(!node.advertisedObjectIDs.contains(running.objectId.string))
    }

    @Test("a Turn that found no place gets the place of a Turn that ends", arguments: Transport.allCases)
    func moreTurnsThanPlaces(transport: Transport) async throws {
        guard let node = try manager(transport) else { return }
        let timelines = (0...limit(transport)).map { timeline(changedAt: $0) }
        for timeline in timelines { node.publishAdvertise(timeline) }
        let ids = try timelines.map { try #require(UUID(uuidString: $0.objectId.string)) }
        for id in ids { await node.turnStarts(on: id) }
        let last = try #require(timelines.last).objectId.string
        #expect(!node.advertisedObjectIDs.contains(last))

        node.turnEnds(on: ids[3])
        #expect(node.advertisedObjectIDs.contains(last))
        #expect(!node.advertisedObjectIDs.contains(timelines[3].objectId.string))
    }

    @Test("a Node that stops advertises no Timeline that waited or that no peer knows yet", arguments: Transport.allCases)
    func stop(transport: Transport) throws {
        guard let node = try manager(transport) else { return }
        // Without a connection, no peer knows any of them.
        let timelines = (0..<limit(transport) + 5).map { timeline(changedAt: $0) }
        for timeline in timelines { node.publishAdvertise(timeline) }
        node.dropWaitingObjects()
        #expect(node.advertisedObjectIDs.isEmpty)
        for timeline in timelines.suffix(5) { node.publishDeadvertise(timeline) }
        #expect(node.advertisedObjectIDs.isEmpty)
    }

    @Test("a Runtime instance or Workspace takes the place of the oldest Timeline", arguments: Transport.allCases)
    func otherObjectsComeFirst(transport: Transport) throws {
        guard let node = try manager(transport) else { return }
        let limit = limit(transport)
        let timelines = (0..<limit).map { timeline(changedAt: $0) }
        for timeline in timelines { node.publishAdvertise(timeline) }
        let other = CoatyObject(coreType: .coatyObject, objectType: "gnostic.test", objectId: .init(), name: "other")
        node.publishAdvertise(other)
        #expect(node.advertisedObjectIDs == ids(timelines.dropFirst()).union(ids([other])))
        node.publishDeadvertise(other)
        #expect(node.advertisedObjectIDs == ids(timelines))
    }
}
