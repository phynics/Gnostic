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

    @Test("older readers ignore activity and newer readers keep rows with absent or unfamiliar activity")
    func activityCompatibility() throws {
        let makeStatus: (UUID, String, [UUID], Bool, Bool, UUID?, Project?, Int) -> TimelineStatus = TimelineStatus.init
        var status = makeStatus(UUID(), "Timeline", [UUID()], false, true, UUID(), nil, 3)
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        let original = try encoder.encode(status)
        #expect(!String(decoding: original, as: UTF8.self).contains("activity"))
        let previous = try decoder.decode(PreviousStatus.self, from: original)
        let legacy = try encoder.encode(previous)
        #expect(try decoder.decode(TimelineStatus.self, from: legacy).activity == nil)
        for activity in [TimelineActivity.running, .waiting, .idle] {
            status.activity = activity
            let current = try encoder.encode(status)
            #expect(try decoder.decode(PreviousStatus.self, from: current) == previous)
            #expect(try decoder.decode(TimelineStatus.self, from: current).activity == activity)
        }
        var fields = try #require(JSONSerialization.jsonObject(with: legacy) as? [String: Any])
        for value in ["future", 7, NSNull()] as [Any] {
            fields["activity"] = value
            let data = try JSONSerialization.data(withJSONObject: ["protocolMajor": 3, "timelines": [fields]])
            let page = try decoder.decode(TimelineListResult.self, from: data)
            #expect(page.timelines.map(\.timelineID) == [status.timelineID])
            #expect(page.timelines.first?.activity == nil)
        }
    }

    @Test("the largest list row fits with a full-width offset", arguments: [WireProfile.coaty3JSON, .axoloty1CBOR])
    func maximumActivityRow(profile: WireProfile) throws {
        var status = TimelineStatus(
            timelineID: UUID(),
            title: String(repeating: "\"", count: GnosticWirePayload.maximumLabelBytes / 2),
            attachedWorkspaceIDs: (0..<GnosticWirePayload.maximumAttachedWorkspaceIDs).map { _ in UUID() },
            runtimeInstanceID: UUID()
        )
        status.activity = .waiting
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
        #expect(decoded.timelines.first?.activity == .waiting)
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
