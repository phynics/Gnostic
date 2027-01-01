// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation

/// A failure while reading or writing a durable event log.
package enum EventLogError: Swift.Error, Sendable, Equatable, LocalizedError {
    /// A record is not framed as `checksum timestamp payload`.
    case malformedRecord
    /// A record's checksum does not match its bytes.
    case checksumMismatch
    /// A newline-terminated record is invalid, so recovery cannot discard it.
    case committedCorruption(reason: String, validByteCount: Int)
    /// The log file could not be created.
    case cannotOpenFile(path: String)
    /// The file does not end where its writer left it, so something else changed it.
    case changedByAnotherWriter(expectedByteCount: UInt64, actualByteCount: UInt64)

    package var errorDescription: String? {
        switch self {
        case .malformedRecord:
            "the event log record is not framed correctly"
        case .checksumMismatch:
            "the event log record failed its checksum"
        case let .committedCorruption(reason, validByteCount):
            "the event log contains committed corruption after byte \(validByteCount): \(reason)"
        case .cannotOpenFile(let path):
            "the event log file could not be created at \(path)"
        case let .changedByAnotherWriter(expected, actual):
            "something else changed the event log: it has \(actual) bytes and not \(expected)"
        }
    }
}

/// One decoded record in an ``AppendOnlyEventLog``.
package struct EventLogEnvelope<Payload: Codable & Sendable & Equatable>: Sendable, Equatable {
    /// The wall-clock time the record was appended.
    package let recordedAt: Date
    /// The caller-owned payload.
    package let payload: Payload

    package init(recordedAt: Date, payload: Payload) {
        self.recordedAt = recordedAt
        self.payload = payload
    }
}

/// Why a read-only scan stopped before the end of an ``AppendOnlyEventLog``.
package enum EventLogTailKind: String, Codable, Sendable, Equatable {
    /// The final record is incomplete or fails verification, as after a crash.
    case torn
    /// A record before the end of the file is malformed or unreadable.
    case corrupt
}

/// The unreadable suffix a read-only scan found.
package struct EventLogTail: Sendable, Equatable {
    /// Whether the suffix looks like an interrupted final write or real damage.
    package let kind: EventLogTailKind
    /// A human-readable explanation of why decoding stopped.
    package let reason: String
    /// The number of bytes that decoded successfully.
    package let validByteCount: Int
    /// The total size of the scanned file.
    package let totalByteCount: Int

    package init(
        kind: EventLogTailKind,
        reason: String,
        validByteCount: Int,
        totalByteCount: Int
    ) {
        self.kind = kind
        self.reason = reason
        self.validByteCount = validByteCount
        self.totalByteCount = totalByteCount
    }
}

/// The result of a read-only ``AppendOnlyEventLog/scan()``.
package struct EventLogScan<Payload: Codable & Sendable & Equatable>: Sendable, Equatable {
    /// Every record that decoded successfully, in append order.
    package let records: [EventLogEnvelope<Payload>]
    /// The unreadable suffix, or `nil` when the whole file decoded.
    package let tail: EventLogTail?

    package init(records: [EventLogEnvelope<Payload>], tail: EventLogTail?) {
        self.records = records
        self.tail = tail
    }
}

/// A crash-safe, append-only record log.
///
/// The log stores one self-framed record per line:
///
/// ```
/// <fnv1a64-hex> <unix-milliseconds> <utf8-json>\n
/// ```
///
/// `append` writes the frame, flushes it, and returns. It opens, writes, and
/// closes the file per call, so the value is `Sendable` and safe to hold from
/// any actor. `recover` verifies each record. Because the format is
/// append-only and self-framing, a missing final newline identifies an
/// uncommitted torn tail. A newline-terminated invalid record is committed
/// corruption and recovery refuses to discard it.
///
/// The log owns no Gnostic types. Any layer that can define a `Codable`
/// payload can persist through this shared interface.
package struct AppendOnlyEventLog<Payload: Codable & Sendable & Equatable>: Sendable {
    /// The file records are appended to.
    package let fileURL: URL
    /// Whether each append flushes to disk before returning.
    package let synchronizeEachAppend: Bool
    /// Flushes a file to disk. A test can make it fail.
    package var synchronize: @Sendable (FileHandle) throws -> Void = { try $0.synchronize() }

    package init(fileURL: URL, synchronizeEachAppend: Bool = true) {
        self.fileURL = fileURL
        self.synchronizeEachAppend = synchronizeEachAppend
    }

    /// Appends one record and returns its decoded form.
    ///
    /// The record is durable when this method returns. When it throws, for
    /// example on a full disk, it removes what it wrote. Otherwise the next record
    /// would follow a partial line, and recovery would refuse the whole log. If the
    /// disk refuses the removal too, recovery can still read a complete record.
    ///
    /// Only one writer may use the file at a time. A second one could remove a
    /// record of the first.
    @discardableResult
    package func append(_ payload: Payload) throws -> EventLogEnvelope<Payload> {
        try write(payload, at: nil).envelope
    }

    /// Appends one record at `byteCount`, the end of the records the caller knows.
    ///
    /// It throws ``EventLogError/changedByAnotherWriter(expectedByteCount:actualByteCount:)``
    /// and changes no byte when the file ends somewhere else.
    ///
    /// - Returns: Where the file has the record's frame, with its newline.
    package func append(_ payload: Payload, at byteCount: UInt64) throws -> Range<UInt64> {
        try write(payload, at: byteCount).frame
    }

    private func write(
        _ payload: Payload, at expectedEnd: UInt64?
    ) throws -> (envelope: EventLogEnvelope<Payload>, frame: Range<UInt64>) {
        // A missing file that had records is a change and not a new log.
        if (expectedEnd ?? 0) == 0 { try createFileIfNeeded() }
        let recordedAt = Date()
        let frame = try encodedFrame(payload, at: recordedAt)

        let handle = try FileHandle(forUpdating: fileURL)
        defer { try? handle.close() }
        let end: UInt64
        if let expectedEnd {
            end = try handle.seekToEnd()
            guard end == expectedEnd else {
                throw EventLogError.changedByAnotherWriter(expectedByteCount: expectedEnd, actualByteCount: end)
            }
        } else {
            end = try discardPartialLine(in: handle)
        }
        try handle.seek(toOffset: end)
        do {
            try handle.write(contentsOf: frame)
            if synchronizeEachAppend { try synchronize(handle) }
        } catch {
            if (try? handle.truncate(atOffset: end)) != nil { try? handle.synchronize() }
            throw error
        }
        return (
            EventLogEnvelope(recordedAt: recordedAt, payload: payload),
            end..<(end + UInt64(frame.count))
        )
    }

    /// Removes a final line without a newline, which an interrupted append left.
    /// ``recover()`` removes such a line too, but it validates all earlier lines first.
    ///
    /// - Returns: The length of the file.
    private func discardPartialLine(in handle: FileHandle) throws -> UInt64 {
        let length = try handle.seekToEnd()
        guard length > 0 else { return 0 }
        try handle.seek(toOffset: length - 1)
        guard try handle.read(upToCount: 1) != Data([0x0A]) else { return length }
        // Search backwards without reading the complete journal into memory.
        var upper = length
        while upper > 0 {
            let count = Int(min(upper, UInt64(Self.chunkBytes)))
            let lower = upper - UInt64(count)
            try handle.seek(toOffset: lower)
            var bytes = Data()
            while bytes.count < count {
                guard let chunk = try handle.read(upToCount: count - bytes.count), !chunk.isEmpty else {
                    throw EventLogError.changedByAnotherWriter(
                        expectedByteCount: length, actualByteCount: lower + UInt64(bytes.count)
                    )
                }
                bytes.append(chunk)
            }
            if let newline = bytes.lastIndex(of: 0x0A) {
                let end = lower + UInt64(newline + 1)
                try handle.truncate(atOffset: end)
                return end
            }
            upper = lower
        }
        try handle.truncate(atOffset: 0)
        return 0
    }

    /// The current size of the log file in bytes, or zero when it does not exist.
    package func byteCount() throws -> UInt64 {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return 0 }
        let attributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        return (attributes[.size] as? NSNumber)?.uint64Value ?? 0
    }

    /// Atomically replaces the entire log with `payloads`.
    ///
    /// Use this only to write a bounded checkpoint that supersedes the current
    /// contents; normal writes must use ``append(_:)``. The replacement is
    /// written to a temporary sibling file, flushed, and renamed over the log,
    /// so a crash leaves either the previous log or the complete replacement,
    /// never a partial file. The replacement keeps `0o600` permissions, and the
    /// next ``append(_:)`` resumes after the replacement.
    package func replaceAll(with payloads: [Payload]) throws {
        try createFileIfNeeded()
        let temporaryURL = fileURL
            .deletingLastPathComponent()
            .appendingPathComponent(".\(fileURL.lastPathComponent).\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(
            atPath: temporaryURL.path,
            contents: nil,
            attributes: [.posixPermissions: 0o600]
        ) else {
            throw EventLogError.cannotOpenFile(path: temporaryURL.path)
        }
        defer { try? FileManager.default.removeItem(at: temporaryURL) }

        let handle = try FileHandle(forWritingTo: temporaryURL)
        do {
            var buffer = Data()
            for payload in payloads {
                let frame = try encodedFrame(payload, at: Date())
                if !buffer.isEmpty, buffer.count + frame.count > Self.chunkBytes {
                    try handle.write(contentsOf: buffer)
                    buffer.removeAll(keepingCapacity: true)
                }
                if frame.count >= Self.chunkBytes {
                    try handle.write(contentsOf: frame)
                } else {
                    buffer.append(frame)
                }
            }
            if !buffer.isEmpty { try handle.write(contentsOf: buffer) }
            if synchronizeEachAppend {
                try handle.synchronize()
            }
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }
        _ = try FileManager.default.replaceItemAt(fileURL, withItemAt: temporaryURL)
    }

    /// Reads every valid record without modifying the file.
    ///
    /// The scan verifies each record checksum and reports the first unreadable
    /// record as a ``EventLogTail``. Unlike ``recover()``, it never truncates or
    /// creates the file, so a read-only viewer can inspect the log while the
    /// writer keeps ownership of recovery.
    package func scan() throws -> EventLogScan<Payload> {
        var records: [EventLogEnvelope<Payload>] = []
        let tail = try walk { record, _ in
            records.append(record)
            return true
        }
        return EventLogScan(records: records, tail: tail)
    }

    /// Reads every valid record, in append order.
    ///
    /// An uncommitted torn tail is truncated so it cannot accumulate. A
    /// newline-terminated corrupt record throws and leaves the file unchanged.
    /// Recovery uses the same decode walk as ``scan()`` so the two cannot
    /// diverge.
    package func recover() throws -> [EventLogEnvelope<Payload>] {
        let scan = try scan()
        if let tail = scan.tail {
            guard tail.kind == .torn else {
                throw EventLogError.committedCorruption(
                    reason: tail.reason,
                    validByteCount: tail.validByteCount
                )
            }
            try truncate(to: tail.validByteCount)
        }
        return scan.records
    }

    /// Reads valid records one at a time, in append order, without modifying the file.
    ///
    /// It keeps no more of the file in memory than the largest record and one
    /// chunk. A missing file has no records.
    ///
    /// - Parameters:
    ///   - start: Where the first record starts.
    ///   - end: Where to stop reading, or `nil` for the end of the file.
    ///   - body: Receives each record and the bytes of its frame, with its newline.
    ///     It returns `false` to stop.
    /// - Returns: The unreadable suffix, or `nil` when there is none or `body` stopped.
    /// - Throws: ``EventLogError/changedByAnotherWriter(expectedByteCount:actualByteCount:)``
    ///   if the file becomes shorter during the read.
    package func walk(
        from start: UInt64 = 0, to end: UInt64? = nil,
        _ body: (EventLogEnvelope<Payload>, Range<UInt64>) throws -> Bool
    ) throws -> EventLogTail? {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        let limit = min(end ?? size, size)
        func tail(_ kind: EventLogTailKind, _ reason: String, at offset: UInt64) -> EventLogTail {
            EventLogTail(kind: kind, reason: reason, validByteCount: Int(offset), totalByteCount: Int(size))
        }

        try handle.seek(toOffset: min(start, limit))
        var readOffset = min(start, limit)
        var frameStart = readOffset
        // The bytes from `frameStart` on. No byte before `searched` is a newline.
        var pending = Data()
        var searched = 0
        while readOffset < limit {
            let count = Int(min(UInt64(Self.chunkBytes), limit - readOffset))
            guard let chunk = try handle.read(upToCount: count), !chunk.isEmpty else { break }
            readOffset += UInt64(chunk.count)
            pending.append(chunk)

            var lineStart = 0
            while let newline = pending[searched...].firstIndex(of: 0x0A) {
                let record: EventLogEnvelope<Payload>
                do {
                    record = try decode(pending[lineStart..<newline])
                } catch {
                    return tail(.corrupt, Self.reason(for: error), at: frameStart)
                }
                let frameEnd = frameStart + UInt64(newline + 1 - lineStart)
                guard try body(record, frameStart..<frameEnd) else { return nil }
                frameStart = frameEnd
                lineStart = newline + 1
                searched = lineStart
            }
            // A copy, so that its indices start at zero again.
            if lineStart > 0 { pending = Data(pending[lineStart...]) }
            searched = pending.count
        }
        // A file that ends early can end after a complete record, and then it looks
        // like a complete log.
        guard readOffset >= limit else {
            throw EventLogError.changedByAnotherWriter(expectedByteCount: limit, actualByteCount: readOffset)
        }
        return pending.isEmpty ? nil : tail(.torn, "the final record has no terminating newline", at: frameStart)
    }

    private static var chunkBytes: Int { 256 * 1_024 }

    private static func reason(for error: any Swift.Error) -> String {
        if let localized = error as? LocalizedError, let description = localized.errorDescription {
            return description
        }
        return "\(error)"
    }

    private func decode(_ line: Data) throws -> EventLogEnvelope<Payload> {
        guard let firstSpace = line.firstIndex(of: 0x20) else { throw EventLogError.malformedRecord }
        guard let checksumText = String(bytes: line[line.startIndex..<firstSpace], encoding: .utf8),
              let expected = UInt64(checksumText, radix: 16) else {
            throw EventLogError.malformedRecord
        }
        let bodyStart = line.index(after: firstSpace)
        guard bodyStart < line.endIndex else { throw EventLogError.malformedRecord }
        let body = line[bodyStart...]
        guard Self.checksum(body) == expected else { throw EventLogError.checksumMismatch }
        guard let secondSpace = body.firstIndex(of: 0x20) else { throw EventLogError.malformedRecord }
        guard let millisecondsText = String(bytes: body[body.startIndex..<secondSpace], encoding: .utf8),
              let milliseconds = Int64(millisecondsText) else {
            throw EventLogError.malformedRecord
        }
        let jsonStart = body.index(after: secondSpace)
        guard jsonStart <= body.endIndex else { throw EventLogError.malformedRecord }
        let payload = try JSONDecoder().decode(Payload.self, from: Data(body[jsonStart...]))
        return EventLogEnvelope(
            recordedAt: Date(timeIntervalSince1970: Double(milliseconds) / 1_000),
            payload: payload
        )
    }

    private func encodedFrame(_ payload: Payload, at recordedAt: Date) throws -> Data {
        let milliseconds = Int64((recordedAt.timeIntervalSince1970 * 1_000).rounded())
        let json = try JSONEncoder().encode(payload)
        var body = Data(String(milliseconds).utf8)
        body.append(0x20)
        body.append(json)

        var frame = Data(Self.hex(Self.checksum(body)).utf8)
        frame.append(0x20)
        frame.append(body)
        frame.append(0x0A)
        return frame
    }

    private func createFileIfNeeded() throws {
        let fileManager = FileManager.default
        let directory = fileURL.deletingLastPathComponent()
        if !fileManager.fileExists(atPath: directory.path) {
            try fileManager.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        guard !fileManager.fileExists(atPath: fileURL.path) else { return }
        guard fileManager.createFile(
            atPath: fileURL.path,
            contents: nil,
            attributes: [.posixPermissions: 0o600]
        ) else {
            throw EventLogError.cannotOpenFile(path: fileURL.path)
        }
    }

    /// Removes everything after `offset`, for example a torn tail.
    package func truncate(to offset: Int) throws {
        let handle = try FileHandle(forWritingTo: fileURL)
        defer { try? handle.close() }
        try handle.truncate(atOffset: UInt64(offset))
        try handle.synchronize()
    }

    /// The FNV-1a 64-bit checksum used for torn-write detection.
    static func checksum(_ bytes: some Sequence<UInt8>) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in bytes {
            hash ^= UInt64(byte)
            hash &*= 0x0000_0100_0000_01b3
        }
        return hash
    }

    private static func hex(_ value: UInt64) -> String {
        let digits = String(value, radix: 16)
        return String(repeating: "0", count: max(0, 16 - digits.count)) + digits
    }
}
