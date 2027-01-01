// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import Testing

@testable import GnosticEventLog

@Suite("Append-only event log")
struct AppendOnlyEventLogTests {
    private struct Record: Codable, Sendable, Equatable {
        let id: Int
        let message: String
    }

    private func makeURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("append-only-event-log-tests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("events.jsonl")
    }

    @Test("A failed replacement leaves the original file and no partial checkpoint")
    func checkpointFailure() throws {
        let url = makeURL()
        let directory = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = AppendOnlyEventLog<Double>(fileURL: url)
        try log.append(42)
        let previous = try Data(contentsOf: url)
        #expect(throws: EncodingError.self) {
            try log.replaceAll(with: Array(repeating: 1.0, count: 8192) + [.nan])
        }
        #expect(try Data(contentsOf: url) == previous)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == [url.lastPathComponent])
    }

    #if os(Linux)
    /// An isolated process keeps earlier tests' allocator high-water marks out of this measurement.
    private static func peakKiB() throws -> Int {
        let status = try String(contentsOfFile: "/proc/self/status", encoding: .utf8)
        guard let row = status.split(separator: "\n").first(where: { $0.hasPrefix("VmHWM:") }),
              let size = Int(row.split(whereSeparator: \.isWhitespace)[1]) else { throw CocoaError(.fileReadCorruptFile) }
        return size
    }

    @Test("A checkpoint and a torn final line use less temporary memory than the whole log")
    func boundedLogMemory() async throws {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent]) {
            let url = AppendOnlyEventLogTests().makeURL()
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            let log = AppendOnlyEventLog<Record>(fileURL: url, synchronizeEachAppend: false)
            let record = Record(id: 1, message: String(repeating: "x", count: 65_536))
            try log.replaceAll(with: [record])
            let before = try Self.peakKiB()
            try log.replaceAll(with: Array(repeating: record, count: 256))
            let checkpoint = try Self.peakKiB()
            let file = try FileHandle(forWritingTo: url)
            let end = try file.seekToEnd()
            try file.write(contentsOf: Data("torn".utf8))
            try file.close()
            try log.append(record)
            let repaired = try Self.peakKiB()
            let values = "\(before) \(checkpoint) \(repaired) \(end)\n"
            try FileHandle.standardOutput.write(contentsOf: Data(values.utf8))
        }
        let output = try #require(result?.standardOutputContent)
        let values = String(decoding: output, as: UTF8.self).split(whereSeparator: \.isWhitespace).compactMap { Int($0) }
        try #require(values.count == 4)
        print("Peak KiB before, checkpoint, repair and file bytes: \(values)")
        #expect(values[3] > 16 * 1024 * 1024)
        #expect(values[1] - values[0] < 8192)
        #expect(values[2] - values[0] < 8192)
    }
    #endif

    @Test("A partial line can span many read chunks", arguments: [true, false])
    func multiChunkTail(_ hasPriorRecord: Bool) throws {
        let url = makeURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let log = AppendOnlyEventLog<Record>(fileURL: url)
        let first = Record(id: 1, message: "first")
        let next = Record(id: 2, message: "after")
        if hasPriorRecord { try log.append(first) }
        else { try log.replaceAll(with: []) }
        let file = try FileHandle(forWritingTo: url)
        try file.seekToEnd()
        try file.write(contentsOf: Data(repeating: 65, count: 700_000))
        try file.close()
        try log.append(next)
        #expect(try log.recover().map(\.payload) == (hasPriorRecord ? [first, next] : [next]))
    }

    @Test("records survive a round trip through the file")
    func roundTrip() throws {
        let url = makeURL()
        let log = AppendOnlyEventLog<Record>(fileURL: url)
        for index in 0..<3 {
            try log.append(Record(id: index, message: "message-\(index)"))
        }

        let recovered = try log.recover()
        #expect(recovered.map(\.payload) == [
            Record(id: 0, message: "message-0"),
            Record(id: 1, message: "message-1"),
            Record(id: 2, message: "message-2"),
        ])
        #expect(recovered[1].recordedAt >= recovered[0].recordedAt)
    }

    @Test("a missing file recovers no records")
    func missingFile() throws {
        let log = AppendOnlyEventLog<Record>(fileURL: makeURL())
        #expect(try log.recover().isEmpty)
    }

    @Test("the log creates its parent directory")
    func createsParentDirectory() throws {
        let url = makeURL()
        #expect(!FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path))
        let log = AppendOnlyEventLog<Record>(fileURL: url)
        try log.append(Record(id: 1, message: "one"))
        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    @Test("recovery drops and truncates a torn tail")
    func tornTailRecovery() throws {
        let url = makeURL()
        let log = AppendOnlyEventLog<Record>(fileURL: url)
        try log.append(Record(id: 1, message: "one"))
        let validSize = try fileSize(url)
        // Simulate a crash mid-write: no trailing newline and a bad checksum.
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("deadbeef 1700000000000 {\"id\":2,\"message\":\"two\"}".utf8))
        try handle.close()

        let recovered = try log.recover()
        #expect(recovered.map(\.payload) == [Record(id: 1, message: "one")])
        #expect(try fileSize(url) == validSize)
    }

    @Test("recovery refuses to truncate a corrupt committed record")
    func corruptMiddleRecordStopsRecovery() throws {
        let url = makeURL()
        let log = AppendOnlyEventLog<Record>(fileURL: url)
        try log.append(Record(id: 1, message: "one"))
        let validSize = try fileSize(url)
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("0000000000000000 1700000000000 {\"id\":2,\"message\":\"two\"}\n".utf8))
        try handle.close()
        // A valid record after the corrupt one is not recovered.
        try log.append(Record(id: 3, message: "three"))
        let corruptSize = try fileSize(url)

        var recoveryFailed = false
        do {
            _ = try log.recover()
        } catch {
            recoveryFailed = true
        }
        #expect(recoveryFailed)
        #expect(try fileSize(url) == corruptSize)
        #expect(corruptSize > validSize)
    }

    @Test("appending after recovery resumes at the end of the file")
    func appendAfterRecovery() throws {
        let url = makeURL()
        let log = AppendOnlyEventLog<Record>(fileURL: url)
        try log.append(Record(id: 1, message: "one"))
        _ = try log.recover()
        try log.append(Record(id: 2, message: "two"))
        #expect(try log.recover().map(\.payload) == [
            Record(id: 1, message: "one"),
            Record(id: 2, message: "two"),
        ])
    }

    @Test("byte count tracks the file and is zero when it is missing")
    func byteCountTracksFile() throws {
        let url = makeURL()
        let log = AppendOnlyEventLog<Record>(fileURL: url)
        #expect(try log.byteCount() == 0)
        try log.append(Record(id: 1, message: "one"))
        #expect(try log.byteCount() == fileSize(url))
        #expect(try log.byteCount() > 0)
    }

    @Test("replaceAll rewrites the log and drops the previous records")
    func replaceAllRewritesLog() throws {
        let url = makeURL()
        let log = AppendOnlyEventLog<Record>(fileURL: url)
        try log.append(Record(id: 1, message: "one"))
        try log.append(Record(id: 2, message: "two"))

        try log.replaceAll(with: [Record(id: 9, message: "checkpoint")])

        #expect(try log.recover().map(\.payload) == [Record(id: 9, message: "checkpoint")])
        #expect(try log.byteCount() == fileSize(url))
    }

    @Test("replaceAll creates the log when it is missing")
    func replaceAllCreatesLog() throws {
        let url = makeURL()
        let log = AppendOnlyEventLog<Record>(fileURL: url)
        try log.replaceAll(with: [Record(id: 1, message: "one")])
        #expect(try log.recover().map(\.payload) == [Record(id: 1, message: "one")])
    }

    @Test("appending after replaceAll resumes after the replacement")
    func appendAfterReplaceAll() throws {
        let url = makeURL()
        let log = AppendOnlyEventLog<Record>(fileURL: url)
        try log.append(Record(id: 1, message: "one"))
        try log.replaceAll(with: [Record(id: 9, message: "checkpoint")])
        try log.append(Record(id: 10, message: "ten"))
        #expect(try log.recover().map(\.payload) == [
            Record(id: 9, message: "checkpoint"),
            Record(id: 10, message: "ten"),
        ])
    }

    @Test("a read-only scan reports a torn tail without truncating")
    func scanReportsTornTailWithoutTruncating() throws {
        let url = makeURL()
        let log = AppendOnlyEventLog<Record>(fileURL: url)
        try log.append(Record(id: 1, message: "one"))
        let completeSize = try fileSize(url)
        // Simulate a crash mid-write: no trailing newline and a bad checksum.
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("deadbeef 1700000000000 {\"id\":2,\"message\":\"two\"}".utf8))
        try handle.close()
        let tornSize = try fileSize(url)

        let scan = try log.scan()
        #expect(scan.records.map(\.payload) == [Record(id: 1, message: "one")])
        #expect(scan.tail?.kind == .torn)
        #expect(scan.tail?.validByteCount == Int(completeSize))
        #expect(scan.tail?.totalByteCount == Int(tornSize))
        // The scan leaves the file byte-for-byte unchanged.
        #expect(try fileSize(url) == tornSize)

        // A later writer-owned recovery still truncates the tail.
        _ = try log.recover()
        #expect(try fileSize(url) == completeSize)
    }

    @Test("a read-only scan classifies damage before the end as corrupt")
    func scanReportsCorruptRecord() throws {
        let url = makeURL()
        let log = AppendOnlyEventLog<Record>(fileURL: url)
        try log.append(Record(id: 1, message: "one"))
        let validSize = try fileSize(url)
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("0000000000000000 1700000000000 {\"id\":2,\"message\":\"two\"}\n".utf8))
        try handle.close()
        // A valid record after the corrupt one makes the damage non-final.
        try log.append(Record(id: 3, message: "three"))
        let scannedSize = try fileSize(url)

        let scan = try log.scan()
        #expect(scan.records.map(\.payload) == [Record(id: 1, message: "one")])
        #expect(scan.tail?.kind == .corrupt)
        #expect(scan.tail?.validByteCount == Int(validSize))
        #expect(try fileSize(url) == scannedSize)
    }

    @Test("a complete corrupt final frame is committed damage and is never truncated")
    func completeCorruptFinalFrameIsCommittedDamage() throws {
        let url = makeURL()
        let log = AppendOnlyEventLog<Record>(fileURL: url)
        try log.append(Record(id: 1, message: "one"))
        let validSize = try fileSize(url)
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("0000000000000000 1700000000000 {\"id\":2,\"message\":\"two\"}\n".utf8))
        try handle.close()
        let corruptSize = try fileSize(url)

        let scan = try log.scan()
        #expect(scan.records.map(\.payload) == [Record(id: 1, message: "one")])
        #expect(scan.tail?.kind == .corrupt)

        var recoveryFailed = false
        do {
            _ = try log.recover()
        } catch {
            recoveryFailed = true
        }
        #expect(recoveryFailed)
        #expect(try fileSize(url) == corruptSize)
        #expect(corruptSize > validSize)
    }

    @Test("a scan of a missing file reports nothing and creates nothing")
    func scanMissingFile() throws {
        let url = makeURL()
        let log = AppendOnlyEventLog<Record>(fileURL: url)
        let scan = try log.scan()
        #expect(scan.records.isEmpty)
        #expect(scan.tail == nil)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test("scan and recover agree on a healthy log")
    func scanMatchesRecover() throws {
        let url = makeURL()
        let log = AppendOnlyEventLog<Record>(fileURL: url)
        for index in 0..<3 {
            try log.append(Record(id: index, message: "message-\(index)"))
        }
        let scanned = try log.scan()
        let recovered = try log.recover()
        #expect(scanned.records == recovered)
        #expect(scanned.tail == nil)
    }

    @Test("an append after a partial write removes the partial line and keeps every complete record", arguments: [true, false])
    func appendAfterPartialWrite(_ hasEarlierRecord: Bool) throws {
        let url = makeURL()
        let log = AppendOnlyEventLog<Record>(fileURL: url)
        let first = Record(id: 1, message: "one"), third = Record(id: 3, message: "three")
        try log.append(first)
        if !hasEarlierRecord { try Data().write(to: url) }
        // A full disk can leave the start of a line in the file (#856).
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("deadbeef 17000000".utf8))
        try handle.close()

        try log.append(third)

        #expect(try log.recover().map(\.payload) == (hasEarlierRecord ? [first, third] : [third]))
    }

    @Test("a failed append leaves no record behind")
    func failedAppendLeavesNoRecord() throws {
        struct DiskFailure: Error {}
        let url = makeURL()
        let log = AppendOnlyEventLog<Record>(fileURL: url)
        let first = Record(id: 1, message: "one"), third = Record(id: 3, message: "three")
        try log.append(first)
        let size = try fileSize(url)

        var failing = log
        failing.synchronize = { _ in throw DiskFailure() }
        #expect(throws: DiskFailure.self) { try failing.append(Record(id: 2, message: "two")) }
        #expect(try fileSize(url) == size)

        try log.append(third)
        #expect(try log.recover().map(\.payload) == [first, third])
    }

    @Test("a record that the disk refuses to remove stays readable, and an append at a known end stops")
    func failedRemovalLeavesTheRecord() throws {
        struct DiskFailure: Error {}
        let url = makeURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let log = AppendOnlyEventLog<Record>(fileURL: url)
        let first = Record(id: 1, message: "one"), second = Record(id: 2, message: "two")
        let third = Record(id: 3, message: "three")
        try log.append(first)
        let knownEnd = try log.byteCount()

        var failing = log
        // A closed handle also refuses the removal that follows the failed flush.
        failing.synchronize = { handle in
            try handle.close()
            throw DiskFailure()
        }
        #expect(throws: DiskFailure.self) { try failing.append(second) }
        let actual = try log.byteCount()
        try #require(actual > knownEnd)

        // The Timeline journal writes at a known end, so it changes nothing more.
        #expect(throws: EventLogError.changedByAnotherWriter(
            expectedByteCount: knownEnd, actualByteCount: actual
        )) { try log.append(third, at: knownEnd) }
        // The Turn event log continues after the record.
        try log.append(third)
        #expect(try log.recover().map(\.payload) == [first, second, third])
    }

    @Test("records of every size around a chunk keep their content and their place in the file")
    func recordsAcrossChunks() throws {
        let log = AppendOnlyEventLog<Record>(fileURL: makeURL(), synchronizeEachAppend: false)
        let chunk = 256 * 1_024
        // The frame has some bytes around the message, so these lengths put a
        // newline before, on and after the end of a chunk.
        let lengths = [1, chunk - 1, 0, 3 * chunk, 2] + (chunk - 80..<chunk + 5).map { $0 } + [7]
        var expected: [Record] = []
        var frames: [Range<UInt64>] = []
        for (id, length) in lengths.enumerated() {
            let record = Record(id: id, message: String(repeating: "m", count: length))
            frames.append(try log.append(record, at: frames.last?.upperBound ?? 0))
            expected.append(record)
        }
        var found: [Record] = []
        var places: [Range<UInt64>] = []
        let tail = try log.walk { record, frame in
            found.append(record.payload)
            places.append(frame)
            return true
        }
        #expect(tail == nil)
        #expect(found == expected)
        #expect(places == frames)
        #expect(try log.byteCount() == frames.last?.upperBound)

        for (index, frame) in frames.enumerated() {
            var record: Record?
            _ = try log.walk(from: frame.lowerBound) { envelope, _ in
                record = envelope.payload
                return false
            }
            #expect(record == expected[index])
        }
    }

    @Test("an append at a known end changes no byte of a file that ends somewhere else", arguments: ["", "torn"])
    func appendAtKnownEndRefusesOtherContent(suffix: String) throws {
        let log = AppendOnlyEventLog<Record>(fileURL: makeURL())
        let first = try log.append(Record(id: 1, message: "first"), at: 0)
        let second = try log.append(Record(id: 2, message: "second"), at: first.upperBound)
        let handle = try FileHandle(forWritingTo: log.fileURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(suffix.utf8))
        try handle.close()
        let content = try Data(contentsOf: log.fileURL)

        // Without a suffix the file has one record more than the caller knows.
        let known = suffix.isEmpty ? first.upperBound : second.upperBound
        #expect(throws: EventLogError.changedByAnotherWriter(
            expectedByteCount: known, actualByteCount: UInt64(content.count)
        )) { try log.append(Record(id: 3, message: "third"), at: known) }
        #expect(try Data(contentsOf: log.fileURL) == content)
    }

    @Test("a file that becomes shorter during a read fails the read, also when it ends after a complete record")
    func shrinkDuringRead() throws {
        let log = AppendOnlyEventLog<Record>(fileURL: makeURL())
        // More than one chunk, so that the read has to come back to the file.
        for id in 0..<8 { _ = try log.append(Record(id: id, message: String(repeating: "x", count: 100_000))) }
        let size = try log.byteCount()
        var read = 0
        #expect(throws: EventLogError.self) {
            _ = try log.walk { _, frame in
                read += 1
                if read == 1 { try log.truncate(to: Int(frame.upperBound) * 4) }
                return true
            }
        }
        #expect(try log.byteCount() < size)
        #expect(read < 8)
    }

    private func fileSize(_ url: URL) throws -> UInt64 {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes[.size] as? NSNumber)?.uint64Value ?? 0
    }
}
