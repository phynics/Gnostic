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
    func usedTimeline(transport: Transport) throws {
        guard let node = try manager(transport) else { return }
        let limit = limit(transport)
        let timelines = (0...limit + 1).map { timeline(changedAt: $0) }
        for timeline in timelines { node.publishAdvertise(timeline) }
        node.timelineIsInUse(try #require(UUID(uuidString: timelines[0].objectId.string)))
        #expect(node.advertisedObjectIDs == ids(timelines.suffix(limit - 1) + [timelines[0]]))
        // The next new Timeline does not hide the one in use.
        let next = timeline(changedAt: limit + 2)
        node.publishAdvertise(next)
        #expect(node.advertisedObjectIDs == ids(timelines.suffix(limit - 2) + [timelines[0], next]))
        node.timelineIsInUse(.makeVersion4())
        #expect(node.advertisedObjectIDs.count == limit)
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
