// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticACPWire
@testable import GnosticCore
import GnosticProtocol
import Synchronization
import Testing

/// A Node keeps an index of a Timeline journal in memory and reads the records
/// from the file (#882).
@Suite("Timeline journal memory")
struct TimelineJournalMemoryTests {
    private static func withDirectory(_ body: (URL) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("timeline-journal-memory-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await body(directory)
    }

    private static func turn(
        _ number: Int, bytes: Int, on timelineID: UUID, in journal: TimelineJournal
    ) async throws {
        let text = "\(number) " + String(repeating: "x", count: bytes)
        let prompt = [ACPContentBlock.text(.init(text: text))]
        try await journal.append(.turnAdmitted(
            clientTurnID: "turn-\(number)",
            admissionDigest: try TurnAdmissionDigest.hex(prompt: prompt, acpVersionTag: ACPv2Protocol.versionTag),
            turnSequence: number, acpVersionTag: ACPv2Protocol.versionTag, prompt: prompt
        ))
        try await journal.append(.acpUpdate(sessionID: "session", update: TurnSessionUpdate(
            timelineID: timelineID, clientTurnID: "turn-\(number)", sequence: 1,
            update: .agentMessageChunk(.init(messageId: "m\(number)", content: .text(.init(text: text))))
        )))
        try await journal.append(.turnCompleted(clientTurnID: "turn-\(number)", outcome: .completed, messageID: nil))
    }

    #if os(Linux)
    private static func residentBytes() throws -> Int {
        let status = try String(contentsOfFile: "/proc/self/status", encoding: .utf8)
        let line = try #require(status.split(separator: "\n").first { $0.hasPrefix("VmRSS:") })
        return try #require(line.split(whereSeparator: \.isWhitespace).dropFirst().first.flatMap { Int($0) }) * 1_024
    }

    @Test("memory does not grow with the text a Timeline records, and a restart does not load it")
    func memoryStaysLevel() async throws {
        try await Self.withDirectory { directory in
            let timelineID = UUID()
            let store = TimelineJournalStore(directoryURL: directory)
            let journal = try await store.journal(for: timelineID)
            // The first Turns fill the caches of the allocator and of Foundation.
            for number in 1...20 { try await Self.turn(number, bytes: 60_000, on: timelineID, in: journal) }
            let before = try Self.residentBytes()
            for number in 21...220 { try await Self.turn(number, bytes: 60_000, on: timelineID, in: journal) }
            let afterTurns = try Self.residentBytes()
            let reopened = TimelineJournalStore(directoryURL: directory)
            let projection = try await reopened.timelineProjection(for: timelineID)
            let afterRestart = try Self.residentBytes()

            #expect(projection == nil, "The journal has no creation record.")
            let written = try FileManager.default.attributesOfItem(
                atPath: TimelineJournalStore.fileURL(for: timelineID, in: directory).path
            )[.size] as? Int ?? 0
            #expect(written > 24_000_000)
            // With every record in memory, these were 13 MB and 28 MB.
            #expect(afterTurns - before < 4_000_000, "\(afterTurns - before) bytes for \(written) bytes of journal")
            #expect(afterRestart - afterTurns < 4_000_000, "\(afterRestart - afterTurns) bytes after a restart")
            #expect(try await store.history(.init(timelineID: timelineID, anchor: .oldest, limit: 1)).entries.count == 1)
        }
    }
    #endif

    /// Documentation/Architecture/Timeline-Journal-Format.md states these sizes.
    @Test("the index keeps a small fixed size for each Turn and each permission decision")
    func entrySizes() {
        #expect(MemoryLayout<TimelineJournalIndex.Turn>.stride == 80)
        #expect(MemoryLayout<TimelineJournalIndex.Entry>.stride == 48)
    }

    /// The answer that a scan of every record gives, as the journal answered before
    /// it had an index.
    private static func scannedAdmission(
        of clientTurnID: String, in records: [TimelineJournalRecord]
    ) -> (prior: TimelineJournal.PriorAdmission?, nextTurnSequence: Int) {
        var admitted = 0, highest = 0
        var prior: TimelineJournal.PriorAdmission?
        for record in records {
            switch record.payload {
            case let .turnAdmitted(id, digest, turnSequence, _, _, _):
                admitted += 1
                highest = max(highest, turnSequence)
                if id == clientTurnID { prior = .init(digest: digest, outcome: nil) }
            case let .turnCompleted(id, outcome, _, _) where id == clientTurnID:
                if let found = prior { prior = .init(digest: found.digest, outcome: outcome) }
            default:
                break
            }
        }
        return (prior, max(highest, admitted) + 1)
    }

    @Test("a repeated Turn gets the answer that a scan of the journal gives, before and after a restart", arguments: 0..<8)
    func admissionsMatchAScan(seed: Int) async throws {
        try await Self.withDirectory { directory in
            var random = SeededGenerator(state: UInt64(seed) &* 7_919 &+ 1)
            let timelineID = UUID()
            var store = TimelineJournalStore(directoryURL: directory)
            // Few identities, so that some are admitted twice, completed late,
            // completed twice, or never completed.
            let identities = (0..<6).map { "turn-\($0)" }
            for step in 0..<60 {
                let id = identities.randomElement(using: &random)!
                let journal = try await store.journal(for: timelineID)
                switch Int.random(in: 0..<10, using: &random) {
                case 0..<4:
                    let prompt = [ACPContentBlock.text(.init(text: "prompt \(step)"))]
                    try await journal.append(.turnAdmitted(
                        clientTurnID: id,
                        admissionDigest: try TurnAdmissionDigest.hex(prompt: prompt, acpVersionTag: ACPv2Protocol.versionTag),
                        turnSequence: Int.random(in: 1...80, using: &random),
                        acpVersionTag: ACPv2Protocol.versionTag, prompt: prompt
                    ))
                case 4..<9:
                    let outcomes: [TurnTerminalOutcome] = [.completed, .failed, .cancelled, .insertionUnknown]
                    try await journal.append(.turnCompleted(
                        clientTurnID: id, outcome: outcomes.randomElement(using: &random)!, messageID: nil
                    ))
                default:
                    store = TimelineJournalStore(directoryURL: directory)
                }
            }
            for store in [store, TimelineJournalStore(directoryURL: directory)] {
                let journal = try await store.journal(for: timelineID)
                let records = try await journal.replay()
                for id in identities + ["unknown"] {
                    let expected = Self.scannedAdmission(of: id, in: records)
                    let found = try await journal.admission(of: id)
                    #expect(found.prior == expected.prior, "\(id)")
                    #expect(found.nextTurnSequence == expected.nextTurnSequence)
                }
            }
        }
    }

    private struct SeededGenerator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return (state ^ (state >> 29)) &* 0xbf58_476d_1ce4_e5b9
        }
    }

    @Test("a permission decision from before a restart is still committed once and still refuses another value")
    func permissionDecisionSurvivesRestart() async throws {
        try await Self.withDirectory { directory in
            let timelineID = UUID()
            func decide(_ decision: String, _ correlation: String, in store: TimelineJournalStore) async throws {
                try await TimelineJournalRecorder(journals: store).appendPermissionDecision(
                    timelineID: timelineID, clientTurnID: "turn-1", correlationID: correlation,
                    decision: decision, approved: decision == "approved"
                )
            }
            let first = TimelineJournalStore(directoryURL: directory)
            try await decide("approved", "one", in: first)
            try await decide("denied", "two", in: first)
            let second = TimelineJournalStore(directoryURL: directory)
            try await decide("approved", "one", in: second)
            try await decide("denied", "two", in: second)
            await #expect(throws: TimelineJournalError.self) { try await decide("denied", "one", in: second) }
            let decisions = try await second.journal(for: timelineID).replay().filter {
                if case .permissionDecision = $0.payload { true } else { false }
            }
            #expect(decisions.count == 2)
        }
    }

    @Test("a journal that another writer changed takes no more records and keeps its own readable")
    func foreignRecordQuarantines() async throws {
        try await Self.withDirectory { directory in
            let timelineID = UUID()
            let store = TimelineJournalStore(directoryURL: directory)
            let journal = try await store.journal(for: timelineID)
            try await Self.turn(1, bytes: 10, on: timelineID, in: journal)
            // A second Node appends to the same journal.
            try await TimelineJournalStore(directoryURL: directory).journal(for: timelineID)
                .append(.timelineRenamed(title: "other writer"))
            let url = TimelineJournalStore.fileURL(for: timelineID, in: directory)
            let mixed = try Data(contentsOf: url)

            await #expect(throws: TimelineJournalError.self) {
                try await journal.append(.timelineRenamed(title: "second writer"))
            }
            #expect(try Data(contentsOf: url) == mixed, "The refused record must not reach the file.")
            guard case .quarantined = await journal.status() else {
                Issue.record("The journal is writable.")
                return
            }
            let page = try await store.history(.init(timelineID: timelineID, anchor: .newest, limit: 10))
            #expect(page.journalState == .quarantined)
            #expect(page.entries.count == 3)
        }
    }

    @Test("a journal file that lost committed records fails a read and never answers with less")
    func missingRecordsFailTheRead() async throws {
        try await Self.withDirectory { directory in
            let timelineID = UUID()
            let store = TimelineJournalStore(directoryURL: directory)
            let journal = try await store.journal(for: timelineID)
            let start = try await journal.append(.timelineRenamed(title: "start"))
            for number in 1...3 { try await Self.turn(number, bytes: 10, on: timelineID, in: journal) }
            let url = TimelineJournalStore.fileURL(for: timelineID, in: directory)
            let whole = try Data(contentsOf: url)

            let newlines = whole.indices.filter { whole[$0] == 0x0A }
            let lastTurn = newlines[newlines.count - 4] + 1
            let firstAdmission = whole[(newlines[1] + 1)...newlines[2]]
            // The end of a frame, the middle of a frame, nothing at all, and a valid
            // record of another Turn in the place of the last one.
            for damaged in [
                whole.prefix(lastTurn), whole.prefix(lastTurn + 8), Data(), whole.prefix(lastTurn) + firstAdmission,
            ] {
                try damaged.write(to: url)
                await #expect(throws: TimelineJournalError.self) { try await journal.replay() }
                await #expect(throws: TimelineJournalError.self) {
                    try await journal.replay(after: .init(replayEpoch: start.replayEpoch, sequence: start.sequence))
                }
                await #expect(throws: TimelineJournalError.self) {
                    try await store.history(.init(timelineID: timelineID, anchor: .newest, limit: 10))
                }
                await #expect(throws: TimelineJournalError.self) { try await journal.admission(of: "turn-3") }
            }
            try whole.write(to: url)
            #expect(try await journal.replay().count == 11)
        }
    }

    @Test("the operator is told once about a damaged record, whichever read finds it")
    func damagedRecordIsReportedOnce() async throws {
        try await Self.withDirectory { directory in
            let timelineID = UUID()
            let url = TimelineJournalStore.fileURL(for: timelineID, in: directory)
            let reports = Mutex<[String]>([])
            let journal = try TimelineJournal(fileURL: url, timelineID: timelineID, onQuarantine: { _ in }, onFailedRead: { reason in
                reports.withLock { $0.append(reason) }
            })
            try await Self.turn(1, bytes: 10, on: timelineID, in: journal)
            await #expect(throws: TimelineJournalError.invalidReplayCursor) {
                try await journal.replay(after: .init(replayEpoch: UUID(), sequence: 900))
            }
            #expect(reports.withLock { $0 }.isEmpty)
            try Data().write(to: url)
            await #expect(throws: TimelineJournalError.self) { try await journal.admission(of: "turn-1") }
            await #expect(throws: TimelineJournalError.self) { try await journal.replay() }
            #expect(reports.withLock { $0 }.count == 1)

            let other = UUID()
            let store = TimelineJournalStore(directoryURL: directory)
            let stored = try await store.journal(for: other)
            try await Self.turn(1, bytes: 10, on: other, in: stored)
            try Data().write(to: TimelineJournalStore.fileURL(for: other, in: directory))
            await #expect(throws: TimelineJournalError.self) {
                try await store.history(.init(timelineID: other, anchor: .newest, limit: 10))
            }
            #expect(await stored.hasFailedRead)
        }
    }

    @Test("the operator is told when the journal file cannot be read")
    func unreadableFileIsReported() async throws {
        try await Self.withDirectory { directory in
            let timelineID = UUID()
            let url = TimelineJournalStore.fileURL(for: timelineID, in: directory)
            let reports = Mutex<[String]>([])
            let journal = try TimelineJournal(fileURL: url, timelineID: timelineID, onQuarantine: { _ in }, onFailedRead: { reason in
                reports.withLock { $0.append(reason) }
            })
            try await Self.turn(1, bytes: 10, on: timelineID, in: journal)
            // An error of the request says nothing about the file.
            await journal.report(TimelineJournalError.reservedPayload)
            #expect(reports.withLock { $0 }.isEmpty)
            // A folder opens as a file, but every read of it fails.
            let failure = try #require(throws: (any Error).self) {
                try FileHandle(forReadingFrom: directory).read(upToCount: 1)
            }
            await journal.report(failure)
            await journal.report(failure)
            #expect(reports.withLock { $0 }.count == 1, "\(type(of: failure)): \(failure)")
        }
    }
}
