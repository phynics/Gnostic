// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import AxolotyWire
import Foundation
@testable import GnosticCore
import GnosticProtocol
import Testing

/// A paginated list page must fit the embedded payload budget together with
/// its `nextOffset`, otherwise a page chosen to fit fails at encoding time.
@Suite("List pagination budget")
struct ListPaginationBudgetTests {
    // The fields understood by the 0.5.0-rc.1 reader.
    private struct PreviousStatus: Codable, Equatable {
        let protocolMajor: Int
        let timelineID: UUID
        let title: String
        let attachedWorkspaceIDs: [UUID]
        let isArchived: Bool
        let isPrivate: Bool
        let runtimeInstanceID: UUID?
        let project: Project?
    }

    @Test("older readers ignore activity and the Turn ID, and newer readers keep rows without them")
    func activityCompatibility() throws {
        let makeStatus: (UUID, String, [UUID], Bool, Bool, UUID?, Project?, Int) -> TimelineStatus = TimelineStatus.init
        var status = makeStatus(UUID(), "Timeline", [UUID()], false, true, UUID(), nil, 3)
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        let original = try encoder.encode(status)
        #expect(!String(decoding: original, as: UTF8.self).contains("activity"))
        #expect(!String(decoding: original, as: UTF8.self).contains("activeClientTurnID"))
        let previous = try decoder.decode(PreviousStatus.self, from: original)
        let legacy = try encoder.encode(previous)
        #expect(try decoder.decode(TimelineStatus.self, from: legacy).activity == nil)
        #expect(try decoder.decode(TimelineStatus.self, from: legacy).activeClientTurnID == nil)
        for activity in [TimelineActivity.running, .waiting, .idle, .blocked] {
            status.activity = activity
            let current = try encoder.encode(status)
            #expect(try decoder.decode(PreviousStatus.self, from: current) == previous)
            #expect(try decoder.decode(TimelineStatus.self, from: current).activity == activity)
        }
        status.activity = .running
        status.activeClientTurnID = "turn-1"
        let named = try encoder.encode(status)
        #expect(try decoder.decode(PreviousStatus.self, from: named) == previous)
        #expect(try decoder.decode(TimelineStatus.self, from: named).activeClientTurnID == "turn-1")
        #expect(try !decoder.decode(TimelineStatus.self, from: named).activeTurnIDIsUnknown)
        var fields = try #require(JSONSerialization.jsonObject(with: legacy) as? [String: Any])
        // A 0.6.0 Node reports a busy row and cannot name its Turn.
        for (activity, unknown) in [("running", true), ("waiting", true), ("idle", false)] {
            fields["activity"] = activity
            let data = try JSONSerialization.data(withJSONObject: fields)
            #expect(try decoder.decode(TimelineStatus.self, from: data).activeTurnIDIsUnknown == unknown)
        }
        for value in ["future", 7, NSNull()] as [Any] {
            fields["activity"] = value
            let data = try JSONSerialization.data(withJSONObject: ["protocolMajor": 3, "timelines": [fields]])
            let page = try decoder.decode(TimelineListResult.self, from: data)
            #expect(page.timelines.map(\.timelineID) == [status.timelineID])
            #expect(page.timelines.first?.activity == nil)
        }
    }

    @Test(
        "the largest list row fits with a full-width offset",
        arguments: [WireProfile.coaty3JSON, .axoloty1CBOR], [TimelineActivity.waiting, .blocked]
    )
    func maximumActivityRow(profile: WireProfile, activity: TimelineActivity) throws {
        var status = TimelineStatus(
            timelineID: UUID(),
            title: String(repeating: "\"", count: GnosticWirePayload.maximumLabelBytes / 2),
            attachedWorkspaceIDs: (0..<GnosticWirePayload.maximumAttachedWorkspaceIDs).map { _ in UUID() },
            runtimeInstanceID: UUID()
        )
        status.activity = activity
        let result = TimelineListResult(timelines: [status], nextOffset: Int.max)
        let data = try GnosticWirePayload.encode(result, context: "timeline.list result")
        let codec = AxolotyPayloadCodec(profile: profile)
        let payload = try codec.encodeReturn(result: String(decoding: data, as: UTF8.self))
        #expect(payload.count <= GnosticWirePayload.maximumStandardEventBytes)
        let envelope = try codec.object(payload, family: .returnEvent)
        let json = try JSONSerialization.data(withJSONObject: #require(envelope["result"]))
        let decoded = try JSONDecoder().decode(TimelineListResult.self, from: json)
        #expect(decoded.nextOffset == Int.max)
        #expect(decoded.timelines.first?.title == status.title)
        #expect(decoded.timelines.first?.attachedWorkspaceIDs == status.attachedWorkspaceIDs)
        #expect(decoded.timelines.first?.activity == activity)
    }

    @Test("a list drops a Turn ID that does not fit in its row, and returns every Timeline")
    func turnIDOverBudget() async throws {
        // The longest identifier. In JSON, each of these characters takes six bytes.
        let longestID = String(repeating: "\u{1}", count: GnosticWirePayload.maximumIdentifierBytes)
        #expect(try GnosticWirePayload.canonicalClientTurnID(longestID) == longestID)
        func row(_ title: String, workspaces: Int, turnID: String) -> TimelineStatus {
            var status = TimelineStatus(
                timelineID: UUID(),
                title: title,
                attachedWorkspaceIDs: (0..<workspaces).map { _ in UUID() },
                runtimeInstanceID: UUID()
            )
            status.activity = .waiting
            status.activeClientTurnID = turnID
            return status
        }
        let largest = row(
            String(repeating: "\"", count: GnosticWirePayload.maximumLabelBytes / 2),
            workspaces: GnosticWirePayload.maximumAttachedWorkspaceIDs,
            turnID: longestID
        )
        let statuses = [row("First", workspaces: 0, turnID: "turn-1"), largest, row("Last", workspaces: 1, turnID: "turn-3")]
        // Even alone, the largest row is over the budget while it names its Turn.
        let namedRow = try JSONEncoder().encode(TimelineListResult(timelines: [largest], nextOffset: Int.max))
        #expect(namedRow.count > GnosticWirePayload.maximumEmbeddedValueBytes)
        let provider = TimelineManagementProvider(
            create: { _ in throw CancellationError() },
            list: { statuses },
            update: { _ in throw CancellationError() }
        )

        var listed: [TimelineStatus] = []
        var offset: Int? = 0
        while let start = offset {
            let request = String(decoding: try JSONEncoder().encode(TimelineListRequest(offset: start)), as: UTF8.self)
            let result = try await provider.handle(operation: TimelineManagementProvider.listOperation, parameters: request)
            guard case let .success(payload, _) = result else {
                Issue.record("The page at \(start) failed: \(result)")
                return
            }
            let page = try JSONDecoder().decode(TimelineListResult.self, from: Data(payload.utf8))
            try #require(!page.timelines.isEmpty, "The page at \(start) is empty.")
            listed += page.timelines
            offset = page.nextOffset
        }

        #expect(listed.map(\.timelineID) == statuses.map(\.timelineID))
        #expect(listed.map(\.activeClientTurnID) == ["turn-1", nil, "turn-3"])
        #expect(listed.map(\.activeTurnIDIsUnknown) == [false, true, false])
    }

    @Test("timeline.list pages fit the budget with their continuation offset at every size")
    func timelineListPagesFitWithNextOffset() async throws {
        let sizes = (0...GnosticWirePayload.maximumAttachedWorkspaceIDs).flatMap { workspaceCount in
            (1...GnosticWirePayload.maximumLabelBytes).map { (workspaceCount, $0) }
        }
        // In JSON, these characters take 1, 2, 2 and 6 bytes.
        for character in ["t", "\"", "/", "\u{1}"] {
            try await expectPagesFit(sizes, character: character)
        }
    }

    private func expectPagesFit(_ sizes: [(Int, Int)], character: String) async throws {
        for (workspaceCount, titleLength) in sizes where character == "t" || titleLength.isMultiple(of: 16) {
            let statuses = (0..<3).map { _ in
                var row = TimelineStatus(
                    timelineID: UUID(),
                    title: String(repeating: character, count: titleLength),
                    attachedWorkspaceIDs: (0..<workspaceCount).map { _ in UUID() },
                    runtimeInstanceID: UUID()
                )
                row.activity = .waiting
                return row
            }
            let provider = TimelineManagementProvider(
                create: { _ in throw CancellationError() },
                list: { statuses },
                update: { _ in throw CancellationError() }
            )
            let request = String(decoding: try JSONEncoder().encode(TimelineListRequest()), as: UTF8.self)

            let result = try await provider.handle(operation: TimelineManagementProvider.listOperation, parameters: request)

            guard case let .success(payload, _) = result else {
                Issue.record("\(workspaceCount) workspaces, title length \(titleLength) failed: \(result)")
                return
            }
            let page = try JSONDecoder().decode(TimelineListResult.self, from: Data(payload.utf8))
            #expect(!page.timelines.isEmpty)
            #expect(page.nextOffset == (page.timelines.count < statuses.count ? page.timelines.count : nil))
        }
    }
}
