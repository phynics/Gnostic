// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticACPWire
import GnosticProtocol
import Testing

@testable import GnosticCore

@Suite("Turn update replay")
struct TurnUpdateStoreTests {
    @Test("finishing the store closes its event stream")
    func finishingClosesEventStream() async throws {
        let store = TurnUpdateStore()
        let events = await store.events()
        let consumer = Task {
            var count = 0
            for await _ in events { count += 1 }
            return count
        }

        await store.finish()

        #expect(await consumer.value == 0)
    }

    @Test("retains ordered updates and reports terminal state")
    func orderedUpdates() async throws {
        let store = TurnUpdateStore(maxEvents: 4, maxBytes: 10_000)
        let timelineID = UUID()
        try await store.start(timelineID: timelineID, clientTurnID: "turn-1")
        _ = try await store.append(timelineID: timelineID, clientTurnID: "turn-1", kind: "assistant_text", text: "hello")
        _ = try await store.append(timelineID: timelineID, clientTurnID: "turn-1", kind: "completion", terminal: true)

        let replay = try await store.replay(timelineID: timelineID, clientTurnID: "turn-1")
        #expect(replay.updates.map(\.sequence) == [1, 2])
        #expect(replay.updates.last?.terminal == true)
        #expect(replay.terminal)
        #expect(!replay.compacted)
    }

    @Test("compaction retains an accumulated text snapshot and the newest update")
    func compaction() async throws {
        let store = TurnUpdateStore(maxEvents: 2, maxBytes: 10_000)
        let timelineID = UUID()
        try await store.start(timelineID: timelineID, clientTurnID: "turn-2")
        for index in 0..<4 {
            _ = try await store.append(timelineID: timelineID, clientTurnID: "turn-2", kind: "assistant_text", text: "\(index)")
        }

        let replay = try await store.replay(timelineID: timelineID, clientTurnID: "turn-2", afterSequence: 0)
        #expect(replay.compacted)
        #expect(replay.updates.count == 2)
        #expect(replay.updates.first?.kind == "assistant_text_snapshot")
        #expect(replay.updates.first?.text == "012")
        #expect(replay.updates.last?.text == "3")
    }

    @Test("compaction retains the authoritative terminal result")
    func terminalSurvivesCompaction() async throws {
        let store = TurnUpdateStore(maxEvents: 2, maxBytes: 10_000)
        let timelineID = UUID()
        try await store.start(timelineID: timelineID, clientTurnID: "turn-terminal")
        _ = try await store.append(timelineID: timelineID, clientTurnID: "turn-terminal", kind: "assistant_text", text: "a")
        _ = try await store.append(timelineID: timelineID, clientTurnID: "turn-terminal", kind: "assistant_text", text: "b")
        _ = try await store.append(timelineID: timelineID, clientTurnID: "turn-terminal", kind: "completion", text: "ab", terminal: true)

        let replay = try await store.replay(timelineID: timelineID, clientTurnID: "turn-terminal")
        #expect(replay.compacted)
        #expect(replay.updates.first?.kind == "assistant_text_snapshot")
        #expect(replay.updates.first?.text == "ab")
        #expect(replay.updates.last?.kind == "completion")
        #expect(replay.updates.last?.terminal == true)
    }

    @Test("a recorded success appends the bounded terminal update")
    func recordOutcomeAppendsSuccessUpdate() async throws {
        let store = TurnUpdateStore()
        let timelineID = UUID()
        let clientTurnID = try await store.validatedClientTurnID("recorded-success")
        _ = try await store.admit(timelineID: timelineID, clientTurnID: clientTurnID, message: "hello")
        try await store.recordOutcome(timelineID: timelineID, clientTurnID: clientTurnID, outcome: .succeeded(text: "done"))

        let replay = try await store.replay(timelineID: timelineID, clientTurnID: "recorded-success")
        #expect(replay.updates.map(\.kind) == [
            TurnUpdateKind.assistantText.rawValue,
            TurnUpdateKind.completion.rawValue
        ])
        #expect(replay.updates.last?.terminal == true)
        #expect(replay.updates.last?.text == "done")
    }

    @Test("a recorded cancellation appends one terminal cancellation update")
    func recordOutcomeAppendsCancellationUpdate() async throws {
        let store = TurnUpdateStore()
        let timelineID = UUID()
        let clientTurnID = try await store.validatedClientTurnID("recorded-cancel")
        _ = try await store.admit(timelineID: timelineID, clientTurnID: clientTurnID, message: "hello")
        try await store.recordOutcome(
            timelineID: timelineID,
            clientTurnID: clientTurnID,
            outcome: .failed(.cancelled(timelineID: timelineID, clientTurnID: "recorded-cancel"))
        )

        let replay = try await store.replay(timelineID: timelineID, clientTurnID: "recorded-cancel")
        #expect(replay.updates.map(\.kind) == [TurnUpdateKind.cancellation.rawValue])
        #expect(replay.updates.last?.terminal == true)
        #expect(replay.updates.last?.reasonCode == TurnError.cancelled(
            timelineID: timelineID,
            clientTurnID: "recorded-cancel"
        ).reasonCode)
    }

    @Test("a recorded outcome never duplicates a terminal the backend already emitted")
    func recordOutcomeIsIdempotentWithStreamedTerminal() async throws {
        let store = TurnUpdateStore()
        let timelineID = UUID()
        let clientTurnID = try await store.validatedClientTurnID("streamed-terminal")
        _ = try await store.admit(timelineID: timelineID, clientTurnID: clientTurnID, message: "hello")
        _ = try await store.append(
            timelineID: timelineID,
            clientTurnID: "streamed-terminal",
            kind: TurnUpdateKind.assistantText.rawValue,
            text: "done"
        )
        _ = try await store.append(
            timelineID: timelineID,
            clientTurnID: "streamed-terminal",
            kind: TurnUpdateKind.completion.rawValue,
            text: "done",
            terminal: true
        )
        try await store.recordOutcome(timelineID: timelineID, clientTurnID: clientTurnID, outcome: .succeeded(text: "done"))

        let replay = try await store.replay(timelineID: timelineID, clientTurnID: "streamed-terminal")
        #expect(replay.updates.map(\.kind) == [
            TurnUpdateKind.assistantText.rawValue,
            TurnUpdateKind.completion.rawValue
        ])
        #expect(replay.updates.filter(\.terminal).count == 1)
    }

    @Test("compaction retains tool state snapshots")
    func toolStateSurvivesCompaction() async throws {
        let store = TurnUpdateStore(maxEvents: 2, maxBytes: 10_000)
        let timelineID = UUID()
        try await store.start(timelineID: timelineID, clientTurnID: "turn-tools")
        _ = try await store.append(
            timelineID: timelineID,
            clientTurnID: "turn-tools",
            kind: "tool_state",
            toolState: TurnToolState(toolCallID: "call-1", title: "Read file", status: "in_progress")
        )
        _ = try await store.append(
            timelineID: timelineID,
            clientTurnID: "turn-tools",
            kind: "tool_state",
            toolState: TurnToolState(toolCallID: "call-1", title: "Read file", status: "completed")
        )
        _ = try await store.append(timelineID: timelineID, clientTurnID: "turn-tools", kind: "assistant_text", text: "done")

        let replay = try await store.replay(timelineID: timelineID, clientTurnID: "turn-tools")
        #expect(replay.updates.first?.toolStates == [
            TurnToolState(toolCallID: "call-1", title: "Read file", status: "completed")
        ])
        #expect(replay.updates.last?.text == "done")
    }

    @Test("a compacted replay shows the folded state of a patched tool call")
    func patchedToolStateSurvivesCompaction() async throws {
        let store = TurnUpdateStore(maxEvents: 2, maxBytes: 10_000)
        let timelineID = UUID()
        try await store.start(timelineID: timelineID, clientTurnID: "turn-patches")
        var fold = ACPToolCallFold()
        for patch in [
            ACPToolCallUpdate(toolCallId: "call-1", title: "Read file", status: "pending"),
            ACPToolCallUpdate(
                toolCallId: "call-1", kind: "read", status: "completed",
                locations: [ACPToolCallLocation(path: "/notes.txt", line: 3)]
            ),
            ACPToolCallUpdate(toolCallId: "call-1", title: "Read the notes"),
        ] {
            _ = try await store.append(
                timelineID: timelineID, clientTurnID: "turn-patches", kind: "tool_state",
                toolState: TurnUpdateStore.toolState(for: fold.apply(patch))
            )
        }
        _ = try await store.append(timelineID: timelineID, clientTurnID: "turn-patches", kind: "assistant_text", text: "done")

        let replay = try await store.replay(timelineID: timelineID, clientTurnID: "turn-patches")
        #expect(replay.compacted)
        #expect(replay.updates.first?.toolStates == [TurnToolState(
            toolCallID: "call-1", title: "Read the notes", status: "completed",
            kind: "read", locations: [TurnToolLocation(path: "/notes.txt", line: 3)]
        )])
    }

    @Test("a Runtime's own status stays whole while the tool state fits")
    func longStatusStaysWhole() async throws {
        let status = String(repeating: "s", count: 129)
        let store = TurnUpdateStore(maxEvents: 2, maxBytes: 10_000)
        let timelineID = UUID()
        var fold = ACPToolCallFold()
        var live: [TurnToolState] = []
        for patch in [
            ACPToolCallUpdate(toolCallId: "call", status: status),
            ACPToolCallUpdate(toolCallId: "call", title: "Run"),
        ] {
            let update = try await store.append(
                timelineID: timelineID, clientTurnID: "turn", kind: "tool_state",
                toolState: TurnUpdateStore.toolState(for: fold.apply(patch))
            )
            live.append(try #require(update.toolState))
        }
        _ = try await store.append(timelineID: timelineID, clientTurnID: "turn", kind: "assistant_text", text: "done")

        #expect(live.map(\.status) == [status, status])
        #expect(live.map(\.truncated) == [nil, nil])
        let replay = try await store.replay(timelineID: timelineID, clientTurnID: "turn")
        #expect(replay.compacted)
        #expect(replay.updates.first?.toolStates.map(\.status) == [status])
        #expect(replay.updates.first?.toolStates.map(\.truncated) == [nil])
    }

    @Test("a status that cannot fit one update is cut, and the tool state says so")
    func oversizedStatusIsMarked() async throws {
        let status = String(repeating: "s", count: 2_000)
        let state = try await Self.storedToolState(ACPToolCallUpdate(toolCallId: "call", status: status))

        #expect(state.status == String(status.prefix(128)))
        #expect(state.truncated == true)
    }

    @Test("a tool state loses whole locations first, and says that it was cut")
    func toolStateLosesLocationsFirst() async throws {
        let paths = (1...200).map { "/workspace/sources/file-\($0).swift" }
        let state = try await Self.storedToolState(ACPToolCallUpdate(
            toolCallId: "call", title: "Edit files", status: "completed",
            locations: paths.map { ACPToolCallLocation(path: $0) }, rawOutput: ["ok": true]
        ))

        let kept = try #require(state.locations).map(\.path)
        #expect(!kept.isEmpty)
        #expect(kept == Array(paths.prefix(kept.count)))
        #expect(state.title == "Edit files")
        #expect(state.content == #"{"ok":true}"#)
        #expect(state.truncated == true)
    }

    @Test("a tool state with a long escaped title and many paths fits one update")
    func escapedToolStateFitsOneUpdate() async throws {
        let control = String(repeating: "\u{1}", count: 400)
        let state = try await Self.storedToolState(ACPToolCallUpdate(
            toolCallId: String(repeating: "\"", count: 400), title: control, kind: control, status: control,
            locations: (1...50).map { ACPToolCallLocation(path: "/\($0)/\(control)") },
            rawOutput: .string(control)
        ))

        #expect(state.locations == [])
        #expect(state.content == nil)
        #expect(state.status.utf8.count == 128)
        #expect((state.title?.utf8.count ?? 0) < 256)
        #expect(state.truncated == true)
    }

    @Test("a tool state that was not cut carries no mark")
    func shortToolStateIsNotMarked() async throws {
        let state = try await Self.storedToolState(ACPToolCallUpdate(toolCallId: "call", name: "fs.read"))

        #expect(state == TurnToolState(
            toolCallID: "call", title: "fs.read", status: "pending", kind: nil, locations: []
        ))
    }

    /// Stores the state of one patch and reads it back. The stored update must fit
    /// the bound of an update without a permission detail.
    private static func storedToolState(_ patch: ACPToolCallUpdate) async throws -> TurnToolState {
        let store = TurnUpdateStore()
        let timelineID = UUID()
        var fold = ACPToolCallFold()
        let state = TurnUpdateStore.toolState(for: fold.apply(patch))
        let update = try await store.append(
            timelineID: timelineID, clientTurnID: "turn", kind: "tool_state", toolState: state
        )
        #expect(try JSONEncoder().encode(update).count <= 1_200)
        #expect(update.toolState == state)
        return try #require(update.toolState)
    }

    @Test("retained updates obey the byte bound")
    func byteBound() async throws {
        let maxBytes = 512
        let store = TurnUpdateStore(maxEvents: 8, maxBytes: maxBytes)
        let timelineID = UUID()
        try await store.start(timelineID: timelineID, clientTurnID: "turn-bytes")
        for _ in 0..<4 {
            _ = try await store.append(
                timelineID: timelineID,
                clientTurnID: "turn-bytes",
                kind: "assistant_text",
                text: String(repeating: "🧭", count: 200)
            )
        }

        let replay = try await store.replay(timelineID: timelineID, clientTurnID: "turn-bytes")
        let retainedBytes = try replay.updates.reduce(0) { total, update in
            total + (try JSONEncoder().encode(update).count)
        }
        #expect(replay.compacted)
        #expect(retainedBytes <= maxBytes)
    }

    @Test("live events retain only the newest bounded buffer entries")
    func eventBufferIsBounded() async throws {
        let store = TurnUpdateStore(eventBufferCapacity: 2)
        let events = await store.events()
        let timelineID = UUID()
        try await store.start(timelineID: timelineID, clientTurnID: "buffered")
        for index in 0..<4 {
            _ = try await store.append(
                timelineID: timelineID,
                clientTurnID: "buffered",
                kind: "assistant_text",
                text: "event-\(index)"
            )
        }
        var iterator = events.makeAsyncIterator()
        var buffered: [TurnUpdateStore.Event] = []
        for _ in 0..<2 {
            if let event = await iterator.next() { buffered.append(event) }
        }
        #expect(buffered.count == 2)
        #expect(buffered.map { $0.update.text } == ["event-2", "event-3"])
    }

    @Test("active entries are not evicted, including after terminal append")
    func activeEntriesReserveCapacity() async throws {
        let store = TurnUpdateStore(maxEntries: 2)
        let firstTimeline = UUID()
        let secondTimeline = UUID()
        try await store.start(timelineID: firstTimeline, clientTurnID: "first")
        _ = try await store.append(timelineID: firstTimeline, clientTurnID: "first", kind: "completion", terminal: true)
        try await store.start(timelineID: secondTimeline, clientTurnID: "second")
        await #expect(throws: TurnUpdateStore.Error.self) {
            try await store.start(timelineID: UUID(), clientTurnID: "third")
        }
        try await store.finish(timelineID: firstTimeline, clientTurnID: "first")
        try await store.start(timelineID: UUID(), clientTurnID: "third")
        #expect((await store.retainedStateCounts).entries == 2)
    }

    @Test("public store operations reject invalid client turn ids")
    func invalidIDsAreReported() async throws {
        let store = TurnUpdateStore()
        let timelineID = UUID()
        await #expect(throws: GnosticWirePayload.Error.self) {
            try await store.start(timelineID: timelineID, clientTurnID: "   ")
        }
        await #expect(throws: GnosticWirePayload.Error.self) {
            _ = try await store.append(timelineID: timelineID, clientTurnID: "", kind: "completion")
        }
        await #expect(throws: GnosticWirePayload.Error.self) {
            _ = try await store.replay(timelineID: timelineID, clientTurnID: "\n")
        }
    }

    @Test("retention is bounded globally across many turn ids")
    func globalRetentionBound() async throws {
        let store = TurnUpdateStore(maxEvents: 8, maxBytes: 10_000, maxEntries: 2)
        for index in 0..<8 {
            let timelineID = UUID()
            let clientTurnID = "turn-\(index)"
            try await store.start(timelineID: timelineID, clientTurnID: clientTurnID)
            _ = try await store.append(timelineID: timelineID, clientTurnID: clientTurnID, kind: "completion", terminal: true)
            try await store.finish(timelineID: timelineID, clientTurnID: clientTurnID)
        }

        let counts = await store.retainedStateCounts
        #expect(counts.entries <= 2)
        #expect(counts.bytes > 0)
    }

}
