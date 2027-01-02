// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticACPWire
@testable import GnosticCore
import GnosticEventLog
import GnosticProtocol
import Testing

/// The history a consumer reads is a fold of the Timeline journal and nothing
/// else (#672). These tests write journals through the production writers and read
/// pages through the wire provider, so the payload budget applies.
@Suite("Timeline history")
struct TimelineHistoryTests {
    private final class Fixture: Sendable {
        let timelineID = UUID()
        let directory: URL
        let journals: TimelineJournalStore

        init(directory: URL? = nil) {
            self.directory = directory ?? FileManager.default.temporaryDirectory
                .appendingPathComponent("timeline-history-tests-\(UUID().uuidString)", isDirectory: true)
            journals = TimelineJournalStore(directoryURL: self.directory)
        }

        /// The same journal files, opened by a new store as a restarted Node does.
        func reopened() -> TimelineJournalStore { TimelineJournalStore(directoryURL: directory) }

        var fileURL: URL { TimelineJournalStore.fileURL(for: timelineID, in: directory) }

        func admit(_ id: String, _ prompt: String, sequence: Int, in store: TimelineJournalStore? = nil) async throws {
            let blocks = [ACPContentBlock.text(ACPTextContent(text: prompt))]
            try await (store ?? journals).journal(for: timelineID).append(.turnAdmitted(
                clientTurnID: id,
                admissionDigest: try TurnAdmissionDigest.hex(prompt: blocks, acpVersionTag: ACPv2Protocol.versionTag),
                turnSequence: sequence,
                acpVersionTag: ACPv2Protocol.versionTag,
                prompt: blocks
            ))
        }

        func update(_ id: String, _ update: ACPSessionUpdate) async throws {
            try await journals.journal(for: timelineID).append(.acpUpdate(
                sessionID: "session",
                update: TurnSessionUpdate(timelineID: timelineID, clientTurnID: id, sequence: 1, update: update)
            ))
        }

        func chunk(_ id: String, _ text: String, message: String = "m1") async throws {
            try await update(id, .agentMessageChunk(.init(messageId: message, content: .text(.init(text: text)))))
        }

        func complete(_ id: String, _ outcome: TurnTerminalOutcome = .completed) async throws {
            try await journals.journal(for: timelineID).append(.turnCompleted(clientTurnID: id, outcome: outcome, messageID: nil))
        }

        func turn(_ sequence: Int, prompt: String, answer: String, id: String? = nil) async throws {
            let id = id ?? "turn-\(sequence)"
            try await admit(id, prompt, sequence: sequence)
            try await chunk(id, answer)
            try await complete(id)
        }

        /// One page through the production wire handler.
        func read(
            _ anchor: TimelineHistoryAnchor, limit: Int = 16, from store: TimelineJournalStore? = nil
        ) async throws -> TimelineHistoryPage {
            let store = store ?? journals
            let provider = TimelineHistoryProvider { try await store.history($0) }
            let request = try JSONEncoder().encode(TimelineHistoryRequest(timelineID: timelineID, anchor: anchor, limit: limit))
            switch try await provider.handle(parameters: String(decoding: request, as: UTF8.self)) {
            case let .success(result, _):
                #expect(result.utf8.count <= GnosticWirePayload.maximumEmbeddedValueBytes)
                return try JSONDecoder().decode(TimelineHistoryPage.self, from: Data(result.utf8))
            case let .failure(code, message, _):
                throw Rejected(code: code, message: message)
            }
        }

        /// Reads to the end in one direction and returns the entries in conversation order.
        func readAll(backwards: Bool, limit: Int = 16, from store: TimelineJournalStore? = nil) async throws -> [TimelineHistoryEntry] {
            var page = try await read(backwards ? .newest : .oldest, limit: limit, from: store)
            var entries = page.entries
            while page.hasMore {
                if backwards {
                    page = try await read(.before(cursor: try #require(page.startCursor)), limit: limit, from: store)
                    entries = page.entries + entries
                } else {
                    page = try await read(.after(cursor: try #require(page.endCursor)), limit: limit, from: store)
                    entries += page.entries
                }
                try #require(!page.entries.isEmpty, "hasMore promised entries that the next page did not have.")
            }
            return entries
        }
    }

    private struct Rejected: Error {
        let code: Int
        let message: String
    }

    private func text(_ entries: [TimelineHistoryEntry], _ id: String, _ kind: TimelineHistoryEntryKind) -> String {
        entries.filter { $0.clientTurnID == id && $0.entryKind == kind }.compactMap(\.text).joined()
    }

    @Test("a page lists prompts, answers and outcomes of Turns the caller cannot name")
    func listsTurns() async throws {
        let fixture = Fixture()
        try await fixture.turn(1, prompt: "first question", answer: "first answer")
        try await fixture.admit("turn-2", "second question", sequence: 2)
        try await fixture.complete("turn-2", .cancelled)

        let page = try await fixture.read(.newest)
        #expect(page.timelineID == fixture.timelineID)
        #expect(!page.hasMore)
        #expect(page.journalState == .writable)
        #expect(page.entries.map(\.entryKind) == [.prompt, .assistantText, .outcome, .prompt, .outcome])
        #expect(page.entries.map(\.clientTurnID) == ["turn-1", "turn-1", "turn-1", "turn-2", "turn-2"])
        #expect(page.entries.map(\.turnSequence) == [1, 1, 1, 2, 2])
        #expect(page.entries.map(\.part) == [0, 1, 2, 0, 1])
        #expect(page.entries.map(\.text) == ["first question", "first answer", nil, "second question", nil])
        #expect(page.entries.map(\.outcome) == [nil, nil, .completed, nil, .cancelled])
        #expect(page.entries.allSatisfy { !$0.turnIsRunning })
    }

    @Test("a Timeline without Turns has an empty history")
    func emptyTimeline() async throws {
        let fixture = Fixture()
        for anchor in [TimelineHistoryAnchor.newest, .oldest] {
            let page = try await fixture.read(anchor)
            #expect(page.entries.isEmpty)
            #expect(!page.hasMore)
            #expect(page.startCursor == nil && page.endCursor == nil)
        }
    }

    @Test("both directions return every entry once and whole", arguments: [1, 3, 16])
    func pagingIsComplete(limit: Int) async throws {
        let fixture = Fixture()
        // Characters that grow in JSON, and scalars that straddle a split.
        let hostile = String(repeating: "\"/\\\u{1}\u{0}\n\u{2028}\u{7F}", count: 300)
        let wide = String(repeating: "\u{1F600}\u{E9}\u{65E5}e\u{301}", count: 400)
        // The largest client Turn ID, whose every byte takes six in JSON.
        let longID = "x" + String(repeating: "\u{1}", count: 126) + "x"
        try await fixture.turn(1, prompt: hostile, answer: wide)
        try await fixture.turn(2, prompt: "", answer: hostile, id: longID)
        for sequence in 3...12 { try await fixture.turn(sequence, prompt: "q\(sequence)", answer: "a\(sequence)") }

        let backwards = try await fixture.readAll(backwards: true, limit: limit)
        let forwards = try await fixture.readAll(backwards: false, limit: limit)
        #expect(backwards == forwards)
        #expect(text(forwards, "turn-1", .prompt) == hostile)
        #expect(text(forwards, "turn-1", .assistantText) == wide)
        #expect(text(forwards, longID, .prompt) == "")
        #expect(text(forwards, longID, .assistantText) == hostile)
        #expect(Set(forwards.map { "\($0.turnSequence).\($0.part)" }).count == forwards.count)
        for (sequence, entries) in Dictionary(grouping: forwards, by: \.turnSequence) {
            #expect(entries.map(\.part) == Array(0..<entries.count), "Turn \(sequence) has a gap.")
            #expect(entries.last?.entryKind == .outcome)
        }
    }

    @Test("a running Turn shows only its prompt, and a kept cursor picks up the rest once it ends")
    func runningTurnHandsOff() async throws {
        let fixture = Fixture()
        try await fixture.turn(1, prompt: "q1", answer: "a1")
        try await fixture.admit("turn-2", "q2", sequence: 2)
        try await fixture.chunk("turn-2", "partial ")

        let running = try await fixture.read(.newest)
        let last = try #require(running.entries.last)
        #expect(last.clientTurnID == "turn-2" && last.entryKind == .prompt && last.turnIsRunning)
        let cursor = try #require(running.endCursor)
        #expect(try await fixture.read(.after(cursor: cursor)).entries.isEmpty)

        try await fixture.chunk("turn-2", "answer")
        try await fixture.complete("turn-2")
        try await fixture.turn(3, prompt: "q3", answer: "a3")
        let missed = try await fixture.read(.after(cursor: cursor))
        #expect(missed.entries.map(\.text) == ["partial answer", nil, "q3", "a3", nil])
        #expect(missed.entries.allSatisfy { !$0.turnIsRunning })
    }

    #if os(Linux)
    @Test("a cold history page reads a large finished admission once")
    func readsAdmissionOnce() async throws {
        // rchar counts bytes returned by read, including the filesystem cache.
        // Keep both samples and the synchronous page read on this thread.
        func bytesRead() throws -> Int {
            let io = try String(contentsOfFile: "/proc/thread-self/io", encoding: .utf8)
            let line = try #require(io.split(separator: "\n").first { $0.hasPrefix("rchar:") })
            return try #require(line.split(separator: " ").last.flatMap { Int($0) })
        }

        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let bytes = 1_100_000
        try await fixture.turn(1, prompt: String(repeating: "p", count: bytes), answer: "answer")
        let journal = try await fixture.journals.journal(for: fixture.timelineID)
        let reader = await journal.historyReader(cache: TimelineHistoryCache())
        let before = try bytesRead()
        let page = try reader.page(from: .newest, limit: 2)
        let read = try bytesRead() - before
        #expect(page.entries.map(\.text) == ["answer", nil])
        // Allow for framing, the update and reading the counter itself.
        #expect(read >= bytes && read < bytes + 16_384, "read \(read) bytes for a \(bytes)-byte prompt")
    }
    #endif

    @Test("paging through a large Turn reads its records from the file once")
    func largeTurnIsReadOnce() async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        try await fixture.admit("large", "prompt", sequence: 1)
        for number in 0..<20 { try await fixture.chunk("large", "\(number) " + String(repeating: "x", count: 100_000)) }
        try await fixture.complete("large")
        try await fixture.turn(2, prompt: "small", answer: "small")
        let expected = try await fixture.readAll(backwards: true)

        let store = fixture.reopened()
        var page = try await fixture.read(.newest, limit: 5, from: store)
        // From here on the file cannot give the Turn again.
        let handle = try FileHandle(forWritingTo: fixture.fileURL)
        try handle.seek(toOffset: 500_000)
        try handle.write(contentsOf: Data("damaged".utf8))
        try handle.close()
        var entries = page.entries
        while page.hasMore {
            page = try await fixture.read(.before(cursor: try #require(page.startCursor)), from: store)
            entries = page.entries + entries
        }
        #expect(entries == expected)
    }

    @Test("a cursor and the entries survive a Node restart")
    func cursorSurvivesRestart() async throws {
        let fixture = Fixture()
        for sequence in 1...4 { try await fixture.turn(sequence, prompt: "q\(sequence)", answer: "a\(sequence)") }
        let before = try await fixture.readAll(backwards: false)
        let page = try await fixture.read(.newest, limit: 5)
        let cursor = try #require(page.startCursor)

        let restarted = fixture.reopened()
        #expect(try await fixture.readAll(backwards: false, from: restarted) == before)
        let older = try await fixture.read(.before(cursor: cursor), from: restarted)
        #expect(older.entries + page.entries == Array(before.suffix(older.entries.count + 5)))
    }

    @Test("a Turn the restart interrupted keeps its text and has an unknown outcome")
    func interruptedTurnIsUnknown() async throws {
        let fixture = Fixture()
        try await fixture.admit("turn-1", "q1", sequence: 1)
        try await fixture.chunk("turn-1", "half an ans")

        let restarted = fixture.reopened()
        let page = try await fixture.read(.newest, from: restarted)
        #expect(page.entries.map(\.text) == ["q1", "half an ans", nil])
        #expect(page.entries.last?.outcome == .insertionUnknown)
        #expect(page.entries.allSatisfy { !$0.turnIsRunning })

        try await fixture.admit("turn-2", "q2", sequence: 2, in: restarted)
        let next = try await fixture.read(.after(cursor: try #require(page.endCursor)), from: restarted)
        #expect(next.entries.map(\.text) == ["q2"])
    }

    @Test("messages fold as the Runtime sent them, and text outside the Turn stays out")
    func foldsMessages() async throws {
        let fixture = Fixture()
        let journal = try await fixture.journals.journal(for: fixture.timelineID)
        func outside(_ text: String) async throws {
            try await journal.append(.rawACPUpdate(
                sessionID: "session", clientTurnID: nil,
                update: ReceivedACPUpdate(.agentMessageChunk(.init(messageId: "raw", content: .text(.init(text: text)))))
            ))
        }
        try await outside("replayed by the Runtime")
        try await fixture.admit("turn-1", "q1", sequence: 1)
        try await fixture.chunk("turn-1", "draft", message: "a")
        try await fixture.chunk("turn-1", " second", message: "b")
        try await fixture.update("turn-1", .agentThoughtChunk(.init(messageId: "t", content: .text(.init(text: "thinking")))))
        // A whole message replaces its own text and leaves the other message alone.
        try await fixture.update("turn-1", .agentMessage(.init(messageId: "a", content: [.text(.init(text: "final"))])))
        try await fixture.complete("turn-1")
        // The backend can commit an update it had already accepted for the Turn.
        try await fixture.chunk("turn-1", " too late", message: "b")
        try await outside("background output")

        let entries = try await fixture.readAll(backwards: false)
        #expect(entries.map(\.text) == ["q1", "final second", nil])
    }

    @Test("a replacement and a raw message share the last bytes of an entry and its cursor")
    func splitAcrossMessages() async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        try await fixture.admit("t", "", sequence: 1)
        try await fixture.chunk("t", "draft", message: "a")
        let journal = try await fixture.journals.journal(for: fixture.timelineID)
        let frame = #"""
        {"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"agent_message_chunk","messageId":"b","content":{"type":"text","text":"\/\u0001e\u0301😀"}}}}
        """#
        try await journal.append(.acpUpdate(sessionID: "s", update: TurnSessionUpdate(
            timelineID: fixture.timelineID, clientTurnID: "t", sequence: 2, receivedUpdate: ReceivedACPUpdate(frame: frame)
        )))
        // The ID leaves 1,249 bytes. Slash, control and e take the last nine,
        // so the combining mark starts the next entry even though it joins e.
        let replacement = String(repeating: "x", count: 1_240)
        try await fixture.update("t", .agentMessage(.init(messageId: "a", content: [.text(.init(text: replacement))])))
        try await fixture.complete("t")

        let entries = try await fixture.readAll(backwards: false, limit: 1)
        #expect(entries.map(\.text) == ["", replacement + "/\u{1}e", "\u{301}😀", nil])
        #expect(entries.map(\.part) == [0, 1, 2, 3])
        #expect(try await fixture.readAll(backwards: true, limit: 1) == entries)
        let prompt = try #require(try await fixture.read(.oldest, limit: 1).endCursor)
        let first = try await fixture.read(.after(cursor: prompt), limit: 1)
        let cursor = try #require(first.endCursor)
        #expect(cursor == String(prompt.dropLast()) + "1.c6")
        let next = try await fixture.read(.after(cursor: cursor), limit: 1, from: fixture.reopened())
        #expect(next.entries.map(\.text) == ["\u{301}😀"])
    }

    @Test("a valid admission frame must match the indexed epoch and sequence")
    func mismatchedAdmission() throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let log = AppendOnlyEventLog<TimelineJournalRecord>(fileURL: fixture.fileURL, synchronizeEachAppend: false)
        let epoch = UUID()
        func admission(_ epoch: UUID, _ sequence: UInt64) -> TimelineJournalRecord {
            TimelineJournalRecord(
                timelineID: fixture.timelineID, replayEpoch: epoch, sequence: sequence, timestamp: Date(), causalSpanID: nil,
                payload: .turnAdmitted(clientTurnID: "t", admissionDigest: "", turnSequence: 1, acpVersionTag: "v2", prompt: [])
            )
        }
        let frame = try log.append(admission(epoch, 2), at: 0)
        for expected in [admission(UUID(), 2), admission(epoch, 3)] {
            var index = TimelineJournalIndex()
            index.add(expected, at: frame)
            index.interruptRunningTurn(recordsMayBeMissing: false)
            let reader = TimelineHistoryReader(timelineID: fixture.timelineID, index: index, log: log, isQuarantined: false)
            #expect(throws: TimelineJournalError.readFailed("the file has another record in its place")) {
                try reader.page(from: .newest, limit: 1)
            }
        }
    }

    @Test("a cursor from another journal or a malformed one is rejected with one stable code")
    func rejectsForeignCursors() async throws {
        let fixture = Fixture()
        try await fixture.turn(1, prompt: "q1", answer: "a1")
        let other = Fixture()
        try await other.turn(1, prompt: "q1", answer: "a1")
        let foreign = try #require(try await other.read(.newest).endCursor)
        let own = try #require(try await fixture.read(.newest).endCursor)

        for cursor in [foreign, "", "1", own + "9", own + ".1", "2" + own.dropFirst(), "1.x.1.0"] {
            for anchor in [TimelineHistoryAnchor.before(cursor: cursor), .after(cursor: cursor)] {
                let error = await #expect(throws: Rejected.self) { try await fixture.read(anchor) }
                #expect(error?.code == 410, "\(cursor)")
                #expect(error?.message.contains("historyCursorInvalid") == true, "\(cursor)")
            }
        }
    }

    @Test("a journal restored from an older copy rejects the cursor of a Turn it lost")
    func restoredJournalRejectsLostTurn() async throws {
        let fixture = Fixture()
        try await fixture.turn(1, prompt: "q1", answer: "a1")
        let copy = try Data(contentsOf: fixture.fileURL)
        let kept = try #require(try await fixture.read(.newest).endCursor)
        try await fixture.turn(2, prompt: "q2", answer: "a2")
        let lost = try #require(try await fixture.read(.newest).endCursor)

        try copy.write(to: fixture.fileURL)
        let restored = fixture.reopened()
        // The epoch record of the new open takes the lost admission's sequence.
        for sequence in 2...4 { try await fixture.admit("other-\(sequence)", "other", sequence: sequence, in: restored) }
        let error = await #expect(throws: Rejected.self) { try await fixture.read(.after(cursor: lost), from: restored) }
        #expect(error?.code == 410)
        #expect(try await fixture.read(.after(cursor: kept), from: restored).entries.first?.clientTurnID == "other-2")
    }

    @Test("a journal restored from a copy made during a Turn rejects cursors into the part it lost")
    func restoredJournalRejectsRewrittenTurn() async throws {
        let fixture = Fixture()
        try await fixture.admit("turn-1", "q1", sequence: 1)
        let prompt = try #require(try await fixture.read(.newest).endCursor)
        try await fixture.chunk("turn-1", "par")
        let copy = try Data(contentsOf: fixture.fileURL)
        try await fixture.complete("turn-1")
        let whole = try await fixture.read(.newest)
        #expect(whole.entries.map(\.text) == ["q1", "par", nil])
        let outcome = try #require(whole.endCursor)
        let answer = try #require(try await fixture.read(.before(cursor: outcome)).endCursor)

        // The copy folds to the same number of entries, and its epoch record takes
        // the sequence of the completion it lost.
        try copy.write(to: fixture.fileURL)
        let restored = fixture.reopened()
        #expect(try await fixture.read(.newest, from: restored).entries.last?.outcome == .insertionUnknown)
        for cursor in [answer, outcome] {
            let error = await #expect(throws: Rejected.self) { try await fixture.read(.after(cursor: cursor), from: restored) }
            #expect(error?.code == 410)
        }
        let again = try await fixture.read(.after(cursor: prompt), from: restored)
        #expect(again.entries.map(\.text) == ["par", nil])
    }

    /// A reader of records that no journal would write, such as ones with a chosen time.
    private static func reader(
        _ timelineID: UUID, records: [TimelineJournalRecord], isQuarantined: Bool
    ) throws -> TimelineHistoryReader {
        let log = AppendOnlyEventLog<TimelineJournalRecord>(
            fileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("timeline-history-reader-\(UUID().uuidString)/records.jsonl"),
            synchronizeEachAppend: false
        )
        var index = TimelineJournalIndex()
        for record in records { index.add(record, at: try log.append(record, at: index.byteCount)) }
        return TimelineHistoryReader(timelineID: timelineID, index: index, log: log, isQuarantined: isQuarantined)
    }

    @Test("a page that ends the history fits the payload at every size")
    func finalPageFitsAtEveryLength() throws {
        // One more prompt byte is one more page byte, because the timestamps are
        // fixed. So the sweep meets every page size around the bound.
        let timelineID = UUID(), epoch = UUID()
        var fullPages: Set<Int> = []
        for length in 1_000...1_240 {
            let prompt = String(repeating: "p", count: length)
            let payloads: [TimelineJournalPayload] = [
                .replayEpochStarted(previousEpoch: nil, afterSequence: 0),
                .turnAdmitted(
                    clientTurnID: "turn-1", admissionDigest: "", turnSequence: 1,
                    acpVersionTag: ACPv2Protocol.versionTag, prompt: [.text(.init(text: prompt))]
                ),
                .acpUpdate(sessionID: "session", update: TurnSessionUpdate(
                    timelineID: timelineID, clientTurnID: "turn-1", sequence: 1,
                    update: .agentMessageChunk(.init(messageId: "m1", content: .text(.init(text: "a1"))))
                )),
                .turnCompleted(clientTurnID: "turn-1", outcome: .completed, messageID: nil),
            ]
            let records = payloads.enumerated().map { index, payload in
                TimelineJournalRecord(
                    timelineID: timelineID, replayEpoch: epoch, sequence: UInt64(index + 1),
                    timestamp: Date(timeIntervalSinceReferenceDate: 1_000), causalSpanID: nil, payload: payload
                )
            }
            let page = try Self.reader(timelineID, records: records, isQuarantined: false)
                .page(from: .newest, limit: 16)
            let bytes = try JSONEncoder().encode(page).count
            #expect(bytes <= GnosticWirePayload.maximumEmbeddedValueBytes, "\(length)")
            if !page.hasMore { fullPages.insert(bytes) }
        }
        #expect(fullPages.contains(GnosticWirePayload.maximumEmbeddedValueBytes), "The sweep missed the exact bound.")
    }

    @Test("a quarantined journal still returns its valid prefix and says so")
    func quarantinedJournalIsReadable() async throws {
        let fixture = Fixture()
        try await fixture.turn(1, prompt: "q1", answer: "a1")
        try await fixture.admit("turn-2", "q2", sequence: 2)
        // A newline-terminated frame with a bad checksum is committed corruption.
        let handle = try FileHandle(forWritingTo: fixture.fileURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("0000000000000000 1700000000000 {\"invalid\":true}\n".utf8))
        try handle.close()

        let page = try await fixture.read(.newest, from: fixture.reopened())
        #expect(page.journalState == .quarantined)
        #expect(page.entries.map(\.text) == ["q1", "a1", nil, "q2", nil])
        #expect(page.entries.last?.outcome == .insertionUnknown)
        #expect(page.entries.allSatisfy { !$0.turnIsRunning })
    }

    @Test("a cursor into a Turn cut off by a quarantine fails once a restart recovers more of the Turn")
    func recoveredTurnRejectsProvisionalCursor() async throws {
        let timelineID = UUID(), epoch = UUID()
        let blocks = [ACPContentBlock.text(ACPTextContent(text: "q1"))]
        func record(_ sequence: UInt64, _ payload: TimelineJournalPayload, epoch: UUID = epoch) -> TimelineJournalRecord {
            TimelineJournalRecord(
                timelineID: timelineID, replayEpoch: epoch, sequence: sequence, timestamp: Date(), causalSpanID: nil,
                payload: payload
            )
        }
        let committed = [
            record(1, .replayEpochStarted(previousEpoch: nil, afterSequence: 0)),
            record(2, .turnAdmitted(
                clientTurnID: "turn-1", admissionDigest: "", turnSequence: 1,
                acpVersionTag: ACPv2Protocol.versionTag, prompt: blocks
            )),
        ]
        // The sync of the first answer chunk fails, so the running Node quarantines the
        // journal without the record, but the whole frame reached the disk.
        let running = try Self.reader(timelineID, records: committed, isQuarantined: true)
        let page = try running.page(from: .newest, limit: 16)
        #expect(page.entries.map(\.text) == ["q1", nil])
        let outcome = try #require(page.endCursor)
        #expect(try running.page(from: .before(cursor: outcome), limit: 16).entries.map(\.text) == ["q1"])

        let recovered = committed + [
            record(3, .acpUpdate(sessionID: "session", update: TurnSessionUpdate(
                timelineID: timelineID, clientTurnID: "turn-1", sequence: 1,
                update: .agentMessageChunk(.init(messageId: "m1", content: .text(.init(text: "a1"))))
            ))),
            record(4, .replayEpochStarted(previousEpoch: epoch, afterSequence: 3), epoch: UUID()),
        ]
        let restarted = try Self.reader(timelineID, records: recovered, isQuarantined: false)
        #expect(throws: TimelineHistoryError.invalidCursor) { try restarted.page(from: .after(cursor: outcome), limit: 16) }
        // When the frame did not reach the disk, the Turn is the same and so is the cursor.
        let unchanged = try Self.reader(
            timelineID, records: committed + [record(3, .replayEpochStarted(previousEpoch: epoch, afterSequence: 2), epoch: UUID())],
            isQuarantined: false
        )
        #expect(try unchanged.page(from: .before(cursor: outcome), limit: 16).entries.map(\.text) == ["q1"])
        let prompt = try #require(try running.page(from: .oldest, limit: 1).endCursor)
        #expect(try restarted.page(from: .after(cursor: prompt), limit: 16).entries.map(\.text) == ["a1", nil])
    }

    @Test("an invalid request is rejected before any journal is read", arguments: [
        #"{"protocolMajor":PROTOCOL,"timelineID":"nope"}"#,
        #"{"protocolMajor":PROTOCOL,"timelineID":"9B2F7C1E-3A2D-4F3B-8C1D-2E5F6A7B8C9D","limit":0}"#,
        #"{"protocolMajor":PROTOCOL,"timelineID":"9B2F7C1E-3A2D-4F3B-8C1D-2E5F6A7B8C9D","from":"middle"}"#,
        #"{"protocolMajor":PROTOCOL,"timelineID":"9B2F7C1E-3A2D-4F3B-8C1D-2E5F6A7B8C9D","from":"after"}"#,
    ])
    func rejectsInvalidRequests(payload: String) async throws {
        let provider = TimelineHistoryProvider { _ in
            Issue.record("The executor ran for an invalid request.")
            throw CancellationError()
        }
        let result = try await provider.handle(
            parameters: payload.replacingOccurrences(of: "PROTOCOL", with: "\(GnosticProtocol.currentMajor)")
        )
        guard case let .failure(code, message, _) = result else { return #expect(Bool(false), "accepted \(payload)") }
        #expect(code == 400)
        #expect(message.contains("invalidTimelineHistoryPayload"))
    }
}
