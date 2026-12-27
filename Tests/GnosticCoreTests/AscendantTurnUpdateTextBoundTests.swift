// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticProtocol
import Testing

@testable import GnosticCore

/// How the update store keeps or visibly cuts text over one update's bound (issue #698).
@Suite("Ascendant turn update text bound")
struct AscendantTurnUpdateTextBoundTests {
    /// All retained updates. One replay page holds what fits the wire bound.
    private static func allUpdates(_ store: AscendantTurnUpdateStore, timelineID: UUID) async throws -> [TurnUpdate] {
        var updates: [TurnUpdate] = []
        var after = 0
        while true {
            let page = try await store.replay(timelineID: timelineID, clientTurnID: "turn", afterSequence: after)
            updates += page.updates
            guard let next = page.nextSequence else { return updates }
            after = next
        }
    }

    @Test("a page holds up to 65,536 bytes of updates, and the pages together hold all of them once")
    func pagesAreLarge() async throws {
        let store = AscendantTurnUpdateStore()
        let timelineID = UUID()
        let text = String(repeating: "\u{1}", count: 65_536)
        _ = try await store.append(timelineID: timelineID, clientTurnID: "turn", kind: "assistant_text", text: text)
        var updates: [TurnUpdate] = []
        var pages = 0, after: Int? = 0
        while let cursor = after {
            let page = try await store.replay(timelineID: timelineID, clientTurnID: "turn", afterSequence: cursor)
            let size = try GnosticWirePayload.encode(page, context: "page").count
            #expect(size <= GnosticWirePayload.maximumReplayPageBytes + 512)
            updates += page.updates
            pages += 1
            after = page.nextSequence
        }
        #expect((2..<12).contains(pages))
        #expect(updates.map(\.sequence) == Array(1...updates.count))
        #expect(Self.assembled(updates) == text)
    }

    @Test("A large compacted tool snapshot still uses the ordinary replay page budget")
    func ordinarySnapshotPage() async throws {
        let store = AscendantTurnUpdateStore(maxEvents: 3)
        let timeline = UUID()
        let label = String(repeating: "x", count: 256)
        try await store.append(timelineID: timeline, clientTurnID: "turn", kind: "assistant_text", text: "Keep this answer.")
        for index in 1...130 {
            try await store.append(
                timelineID: timeline, clientTurnID: "turn", kind: TurnUpdateKind.toolState.rawValue,
                toolState: TurnToolState(toolCallID: String(index), title: label, status: "done", content: label)
            )
        }
        let first = try await store.replay(timelineID: timeline, clientTurnID: "turn")
        #expect(first.compacted)
        let snapshot = try #require(first.updates.first)
        #expect(snapshot.updateKind == .assistantTextSnapshot)
        #expect(snapshot.text == "Keep this answer.")
        #expect(try JSONEncoder().encode(snapshot).count <= GnosticWirePayload.maximumReplayPageBytes)
        let cursor = try #require(first.nextSequence)
        let next = try await store.replay(timelineID: timeline, clientTurnID: "turn", afterSequence: cursor)
        #expect(next.updates.first?.sequence == cursor + 1)
        #expect(next.updates.last?.sequence == 131)
    }

    @Test("Replay keeps an unanswered permission ahead of plans and completed decisions", arguments: [true, false])
    func pendingPermissionSnapshot(withPlans: Bool) async throws {
        let store = AscendantTurnUpdateStore(maxEvents: 3)
        let timeline = UUID(), correlation = UUID().uuidString
        try await store.append(timelineID: timeline, clientTurnID: "turn", kind: "assistant_text", text: "Keep this answer.")
        try await store.append(
            timelineID: timeline, clientTurnID: "turn", kind: "permission_state",
            permissionState: TurnPermissionState(
                correlationID: correlation, toolCallID: "pending", title: "Run", status: "pending",
                detail: .init(kind: .command, text: "private-action")
            )
        )
        let step = TurnPlanEntry(content: String(repeating: "x", count: 120), priority: "medium", status: "pending")
        let title = String(repeating: "a", count: 256)
        for index in 1...(withPlans ? 80 : 200) {
            if withPlans {
                try await store.append(
                    timelineID: timeline, clientTurnID: "turn", kind: "plan",
                    plan: TurnPlan(planID: String(index), entries: Array(repeating: step, count: 6))
                )
            } else {
                try await store.append(
                    timelineID: timeline, clientTurnID: "turn", kind: "permission_state",
                    permissionState: .init(correlationID: UUID().uuidString, toolCallID: String(index), title: title, status: .denied)
                )
            }
        }
        let page = try await store.replay(timelineID: timeline, clientTurnID: "turn")
        #expect(page.compacted)
        let snapshot = try #require(page.updates.first)
        #expect(snapshot.text == "Keep this answer.")
        #expect(try JSONEncoder().encode(snapshot).count <= GnosticWirePayload.maximumReplayPageBytes)
        let pending = try #require(snapshot.permissionStates.first { $0.correlationID == correlation })
        #expect(pending.permissionStatus == .pending)
        #expect(pending.detail == nil)
        #expect(pending.detailUnavailable == true)
    }

    @Test("A snapshot can drop even the last plan, then a permission that cannot fit", arguments: [512, 256])
    func pendingPermissionSnapshotSmallBudget(maxBytes: Int) async throws {
        let store = AscendantTurnUpdateStore(maxEvents: 2, maxBytes: maxBytes)
        let timeline = UUID(), correlation = UUID().uuidString
        try await store.append(
            timelineID: timeline, clientTurnID: "turn", kind: "permission_state",
            permissionState: .init(
                correlationID: correlation, toolCallID: "tool", title: "Run", status: "pending",
                detail: .init(kind: .command, text: "private-action")
            )
        )
        try await store.append(
            timelineID: timeline, clientTurnID: "turn", kind: "plan",
            plan: TurnPlan(planID: String(repeating: "p", count: 96), entries: [])
        )
        try await store.append(timelineID: timeline, clientTurnID: "turn", kind: "status", text: "latest")
        let page = try await store.replay(timelineID: timeline, clientTurnID: "turn")
        let bytes = try page.updates.reduce(0) { $0 + (try JSONEncoder().encode($1).count) }
        #expect(bytes <= maxBytes)
        #expect(page.updates.last?.sequence == 3)
        let states = page.updates.flatMap(\.permissionStates)
        if maxBytes == 512 {
            #expect(states.map(\.correlationID) == [correlation])
            #expect(states.first?.detailUnavailable == true)
        } else {
            #expect(states.isEmpty)
        }
    }

    private static func assembled(_ updates: [TurnUpdate]) -> String {
        updates.filter(\.carriesAssistantText).compactMap(\.text).joined()
    }

    @Test(
        "assistant text over the bound assembles whole, in order, on scalar boundaries",
        arguments: [
            String(repeating: "a", count: 2_455),
            String(repeating: "a", count: 798) + String(repeating: "\u{1F600}\u{E9}\u{65E5}", count: 200),
            // JSON escaping grows these past the encoded limit well before 800 bytes.
            String(repeating: "\"", count: 3_000),
            String(repeating: "\n\\/", count: 1_000),
            String(repeating: "\u{1}", count: 2_000),
        ]
    )
    func longTextAssemblesWhole(text: String) async throws {
        let store = AscendantTurnUpdateStore()
        let timelineID = UUID()
        _ = try await store.append(timelineID: timelineID, clientTurnID: "turn", kind: "assistant_text", text: text)

        let updates = try await Self.allUpdates(store, timelineID: timelineID)
        #expect(Array(Self.assembled(updates).unicodeScalars) == Array(text.unicodeScalars))
        #expect(updates.count > 1)
        #expect(updates.map(\.sequence) == Array(1...updates.count))
        #expect(updates.allSatisfy { ($0.text?.utf8.count ?? 0) <= 800 })
    }

    @Test("assistant text within the bound stays one update")
    func shortTextStaysOneUpdate() async throws {
        let store = AscendantTurnUpdateStore()
        let timelineID = UUID()
        let text = String(repeating: "a", count: 800)
        _ = try await store.append(timelineID: timelineID, clientTurnID: "turn", kind: "assistant_text", text: text)

        let updates = try await Self.allUpdates(store, timelineID: timelineID)
        #expect(updates.map(\.text) == [text])
    }

    @Test("a diagnostic text field is cut, not split")
    func errorTextIsNotSplit() async throws {
        let store = AscendantTurnUpdateStore()
        let timelineID = UUID()
        _ = try await store.append(
            timelineID: timelineID, clientTurnID: "turn", kind: "error",
            text: String(repeating: "a", count: 2_000), terminal: true
        )

        let updates = try await Self.allUpdates(store, timelineID: timelineID)
        #expect(updates.count == 1)
        #expect(updates.first?.text?.utf8.count == 800)
    }

    @Test("tool content over its bound ends in a visible marker")
    func toolContentIsVisiblyCut() async throws {
        let store = AscendantTurnUpdateStore()
        let timelineID = UUID()
        _ = try await store.append(
            timelineID: timelineID, clientTurnID: "turn", kind: "tool_state",
            toolState: TurnToolState(
                toolCallID: "call", status: "completed", content: String(repeating: "\u{65E5}", count: 200)
            )
        )

        let content = try #require(try await store.replay(timelineID: timelineID, clientTurnID: "turn").updates.first?.toolState?.content)
        #expect(content.hasSuffix("…[truncated]"))
        #expect(content.utf8.count <= 256)
    }

    @Test("tool content within its bound carries no marker")
    func shortToolContentIsUnchanged() async throws {
        let store = AscendantTurnUpdateStore()
        let timelineID = UUID()
        let text = String(repeating: "a", count: 256)
        _ = try await store.append(
            timelineID: timelineID, clientTurnID: "turn", kind: "tool_state",
            toolState: TurnToolState(toolCallID: "call", status: "completed", content: text)
        )

        let content = try await store.replay(timelineID: timelineID, clientTurnID: "turn").updates.first?.toolState?.content
        #expect(content == text)
    }

    @Test("a retention snapshot that loses text says so, across repeated compaction")
    func compactedSnapshotIsVisiblyCut() async throws {
        let store = AscendantTurnUpdateStore(maxEvents: 4, maxBytes: 10_000)
        let timelineID = UUID()
        for _ in 0..<6 {
            _ = try await store.append(
                timelineID: timelineID, clientTurnID: "turn", kind: "assistant_text",
                text: String(repeating: "a", count: 2_000)
            )
        }

        let replay = try await store.replay(timelineID: timelineID, clientTurnID: "turn")
        #expect(replay.compacted)
        let snapshot = try #require(replay.updates.first)
        #expect(snapshot.updateKind == .assistantTextSnapshot)
        #expect(snapshot.text?.hasSuffix("…[truncated]") == true)
        #expect((snapshot.text?.utf8.count ?? 0) <= 800)
    }
}
