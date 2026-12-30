// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import Testing

import GnosticCore

@Suite("Durable replay journal")
struct DurableReplayJournalTests {
    private struct Record: Codable, Sendable, Equatable {
        let id: Int
        let message: String
    }

    private enum ReplayError: Error, Equatable {
        case rejected(id: Int)
    }

    private func makeURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("durable-replay-journal-tests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("events.jsonl")
    }

    @Test("a journal replays its records through the supplied closure in order")
    func replaysInOrder() throws {
        let url = makeURL()
        let writer = DurableReplayJournal<Record>(fileURL: url)
        for index in 0..<3 {
            try writer.append(Record(id: index, message: "message-\(index)"))
        }

        var replayed: [Record] = []
        let reader = DurableReplayJournal<Record>(fileURL: url)
        try reader.recover { replayed.append($0) }
        #expect(replayed == [
            Record(id: 0, message: "message-0"),
            Record(id: 1, message: "message-1"),
            Record(id: 2, message: "message-2"),
        ])
    }

    @Test("a missing journal replays no records")
    func missingJournalReplaysNothing() throws {
        var replayed: [Record] = []
        let journal = DurableReplayJournal<Record>(fileURL: makeURL())
        try journal.recover { replayed.append($0) }
        #expect(replayed.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: journal.fileURL.path))
    }

    @Test("recovery repairs a torn suffix before the first callback")
    func repairsBeforeReplay() throws {
        let url = makeURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let journal = DurableReplayJournal<Record>(fileURL: url)
        try journal.append(Record(id: 1, message: "one"))
        let prefix = try Data(contentsOf: url)
        try (prefix + Data("partial".utf8)).write(to: url)

        var replayed: [Int] = []
        try journal.recover { record in
            let repaired = try Data(contentsOf: url)
            #expect(repaired == prefix)
            replayed.append(record.id)
        }
        #expect(replayed == [1])
    }

    @Test("committed corruption preserves the file and prevents even earlier callbacks")
    func validatesBeforeReplay() throws {
        let url = makeURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let journal = DurableReplayJournal<Record>(fileURL: url)
        try journal.append(Record(id: 1, message: "one"))
        let prefix = try Data(contentsOf: url)
        let damaged = prefix + Data("invalid\npartial".utf8)
        try damaged.write(to: url)

        var replayed: [Int] = []
        #expect(throws: EventLogError.committedCorruption(
            reason: EventLogError.malformedRecord.localizedDescription, validByteCount: prefix.count
        )) {
            try journal.recover { replayed.append($0.id) }
        }
        #expect(replayed.isEmpty)
        #expect(try Data(contentsOf: url) == damaged)
    }

    @Test("a throwing replay surfaces to the caller")
    func throwingReplaySurfaces() throws {
        let url = makeURL()
        let writer = DurableReplayJournal<Record>(fileURL: url)
        try writer.append(Record(id: 1, message: "one"))
        try writer.append(Record(id: 2, message: "two"))
        try writer.append(Record(id: 3, message: "three"))

        let reader = DurableReplayJournal<Record>(fileURL: url)
        var attempted: [Int] = []
        #expect(throws: ReplayError.rejected(id: 2)) {
            try reader.recover { record in
                attempted.append(record.id)
                guard record.id != 2 else { throw ReplayError.rejected(id: record.id) }
            }
        }
        #expect(attempted == [1, 2])
    }

    #if os(Linux)
    @Test("recovery keeps peak memory bounded across a large replay journal")
    func boundedRecoveryMemory() async throws {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent]) {
            try DurableReplayJournalTests().measureRecovery()
        }
        let output = try #require(result?.standardOutputContent)
        let report = String(decoding: output, as: UTF8.self)
        print(report)
        let growthKiB = try #require(report.split(separator: " ").first.flatMap { Int($0) })
        // Allow allocator variation but less than a third of the 50 MiB of text.
        #expect(growthKiB < 16 * 1_024)
    }

    private func measureRecovery() throws {
        let url = makeURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let journal = DurableReplayJournal<Record>(fileURL: url, synchronizeEachAppend: false)
        // Warm the decoder and allocator on one block, then repeat its frames
        // without ever materializing the large file in the test process.
        let message = String(repeating: "x", count: 800)
        let blockCount = 1_024
        for id in 0..<blockCount {
            try journal.append(Record(id: id, message: message))
        }
        try journal.recover { _ in }
        let block = try Data(contentsOf: url)
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        for _ in 1..<64 { try handle.write(contentsOf: block) }
        try handle.close()

        let warm = try counter("VmHWM:", in: "status")
        let reads = try counter("rchar:", in: "io")
        var count = 0
        let start = ContinuousClock.now
        try journal.recover { record in
            guard record.id == count % blockCount, record.message == message else {
                throw ReplayError.rejected(id: record.id)
            }
            count += 1
        }
        let elapsed = start.duration(to: .now)
        let readBytes = try counter("rchar:", in: "io") - reads
        let peak = try counter("VmHWM:", in: "status")
        guard count == 64 * blockCount else { throw POSIXError(.EIO) }
        print("\(peak - warm) KiB growth, VmHWM \(warm) -> \(peak) KiB, \(count) records, " +
              "\(try journal.byteCount()) bytes, rchar delta \(readBytes), elapsed \(elapsed)")
    }

    private func counter(_ key: String, in file: String) throws -> Int {
        let text = try String(contentsOfFile: "/proc/self/\(file)", encoding: .utf8)
        guard let line = text.split(separator: "\n").first(where: { $0.hasPrefix(key) }),
              let value = line.split(whereSeparator: \.isWhitespace).dropFirst().first,
              let number = Int(value) else { throw POSIXError(.EIO) }
        return number
    }
    #endif

    @Test("a journal reports its byte count and replaces its contents")
    func byteCountAndReplaceAll() throws {
        let url = makeURL()
        let journal = DurableReplayJournal<Record>(fileURL: url)
        try journal.append(Record(id: 1, message: "one"))
        let single = try journal.byteCount()
        #expect(single > 0)

        try journal.replaceAll(with: [Record(id: 2, message: "two"), Record(id: 3, message: "three")])
        var replayed: [Record] = []
        try journal.recover { replayed.append($0) }
        #expect(replayed.map(\.id) == [2, 3])
    }
}
