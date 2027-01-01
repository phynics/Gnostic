// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticACPWire
import GnosticEventLog
import GnosticProtocol

/// Why a Timeline history read could not return a page.
public enum TimelineHistoryError: Error, Sendable, Equatable, LocalizedError {
    /// The cursor does not name an entry of this Timeline's journal.
    case invalidCursor
    /// This Node keeps no Timeline journal, so it has no history to read.
    case unavailable

    public var reasonCode: String {
        switch self {
        case .invalidCursor: "historyCursorInvalid"
        case .unavailable: "timelineHistoryUnavailable"
        }
    }

    public var statusCode: Int {
        switch self {
        case .invalidCursor: 410
        case .unavailable: 501
        }
    }

    public var errorDescription: String? {
        switch self {
        case .invalidCursor: "The history cursor does not match this Timeline's journal. Read the newest history again."
        case .unavailable: "This Node keeps no Timeline journal."
        }
    }
}

/// The entries of the last large Turn that a history read folded.
///
/// A page needs all entries of a Turn, and a large Turn takes many pages. Without
/// the cache, each page reads all records of the Turn from the file. If the first
/// read takes longer than a client waits, it still fills the cache, so a retry
/// after the end of that read succeeds.
///
/// A Node has one cache. It holds the prompt and answer text of one Turn, split
/// into entries, until a read folds another large Turn. A finished Turn never
/// changes, so the cache is never out of date.
final class TimelineHistoryCache: @unchecked Sendable { // SAFETY: every access to `turn` holds `lock`.
    /// Names one finished Turn and its content, as a history cursor does.
    struct Key: Equatable {
        let timelineID: UUID
        let admission: TimelineReplayCursor
        let end: TimelineJournalIndex.Mark
    }

    /// The size of the records from which a Turn is large. Smaller Turns are read
    /// again, so that they do not replace a large one.
    static let minimumRecordBytes: UInt64 = 1_024 * 1_024

    /// Protects `turn`.
    private let lock = NSLock()
    private var turn: (key: Key, entries: [TimelineHistoryEntry])?

    func entries(for key: Key) -> [TimelineHistoryEntry]? {
        lock.withLock { turn?.key == key ? turn?.entries : nil }
    }

    func store(_ entries: [TimelineHistoryEntry], for key: Key) {
        lock.withLock { turn = (key, entries) }
    }
}

/// Folds bounded history pages out of one Timeline's journal.
///
/// It reads only the Turns that a page needs from the file. The committed records
/// are the only input, so the same journal gives the same entries
/// after a restart. An entry's position is its Turn's admission record plus a
/// part number. Everything a Turn contributes lies between its admission and the
/// record that ended it, so no later record moves or changes an entry.
struct TimelineHistoryReader: Sendable {
    private struct Position: Equatable {
        var turn: Int
        var part: Int
    }

    private enum Direction { case older, newer }

    /// The encoded bytes one entry may spend on its text and client Turn ID. The
    /// rest of a one-entry page takes at most 550 bytes of the 1,800 available.
    ///
    /// It is a constant and not derived from the current wire limit, because it
    /// decides where text splits. A different split would make a cursor that a
    /// consumer kept point at other text.
    static let entryContentBytes = 1_250

    private let timelineID: UUID
    private let log: AppendOnlyEventLog<TimelineJournalRecord>
    private let journalState: DiagnosticsTimelineJournalState
    private let turns: [TimelineJournalIndex.Turn]
    private let cache: TimelineHistoryCache?

    init(
        timelineID: UUID, index: TimelineJournalIndex, log: AppendOnlyEventLog<TimelineJournalRecord>, isQuarantined: Bool,
        cache: TimelineHistoryCache? = nil
    ) {
        var index = index
        if isQuarantined { index.interruptRunningTurn() }
        self.timelineID = timelineID
        self.log = log
        journalState = isQuarantined ? .quarantined : .writable
        turns = index.turns
        self.cache = cache
    }

    /// Reads one page from `anchor`, bounded by `limit` and the wire payload budget.
    func page(from anchor: TimelineHistoryAnchor, limit: Int) throws -> TimelineHistoryPage {
        var parts: [Int: [TimelineHistoryEntry]] = [:]
        func entries(of turn: Int) throws -> [TimelineHistoryEntry] {
            if let folded = parts[turn] { return folded }
            let folded = try cachedEntries(of: turns[turn])
            parts[turn] = folded
            return folded
        }
        /// The position next to `position`. Every Turn has at least one entry.
        func next(_ position: Position, _ direction: Direction) throws -> Position? {
            switch direction {
            case .older:
                if position.part > 0 { return Position(turn: position.turn, part: position.part - 1) }
                guard position.turn > 0 else { return nil }
                return Position(turn: position.turn - 1, part: try entries(of: position.turn - 1).count - 1)
            case .newer:
                if position.part + 1 < (try entries(of: position.turn).count) {
                    return Position(turn: position.turn, part: position.part + 1)
                }
                guard position.turn + 1 < turns.count else { return nil }
                return Position(turn: position.turn + 1, part: 0)
            }
        }
        func position(of cursor: String) throws -> Position {
            guard let cursor = Cursor(cursor),
                  let turn = turns.firstIndex(where: { $0.admission.cursor.sequence == cursor.sequence }),
                  try entries(of: turn).indices.contains(cursor.part) else {
                throw TimelineHistoryError.invalidCursor
            }
            let position = Position(turn: turn, part: cursor.part)
            guard self.cursor(of: position, kind: try entries(of: turn)[cursor.part].entryKind) == cursor else {
                throw TimelineHistoryError.invalidCursor
            }
            return position
        }

        let direction: Direction
        var candidate: Position?
        switch anchor {
        case .newest:
            direction = .older
            candidate = turns.isEmpty ? nil : Position(turn: turns.count - 1, part: try entries(of: turns.count - 1).count - 1)
        case .oldest:
            direction = .newer
            candidate = turns.isEmpty ? nil : Position(turn: 0, part: 0)
        case let .before(cursor):
            direction = .older
            candidate = try next(position(of: cursor), .older)
        case let .after(cursor):
            direction = .newer
            candidate = try next(position(of: cursor), .newer)
        }

        // `selected` is in reading order, which runs backwards for older entries.
        var selected: [Position] = []
        func makePage(_ positions: [Position], hasMore: Bool) throws -> TimelineHistoryPage {
            let ordered = direction == .older ? positions.reversed() : positions
            func encodedCursor(_ position: Position) throws -> String {
                cursor(of: position, kind: try entries(of: position.turn)[position.part].entryKind).encoded
            }
            return TimelineHistoryPage(
                timelineID: timelineID,
                entries: try ordered.map { try entries(of: $0.turn)[$0.part] },
                startCursor: try ordered.first.map(encodedCursor),
                endCursor: try ordered.last.map(encodedCursor),
                hasMore: hasMore,
                journalState: journalState
            )
        }
        while let position = candidate, selected.count < min(limit, GnosticWirePayload.maximumListItems) {
            // `false` is the longer value, so the page still fits with either one.
            let page = try makePage(selected + [position], hasMore: false)
            // The first entry always fits, because its size is bounded. Keeping it
            // regardless means an oversized one fails the read instead of hiding.
            guard selected.isEmpty
                    || (try? GnosticWirePayload.encode(page, context: "timeline.history result")) != nil else { break }
            selected.append(position)
            candidate = try next(position, direction)
        }
        return try makePage(selected, hasMore: candidate != nil)
    }

    /// The admission fixes the prompt. Every later entry also depends on where the
    /// Turn ended, so its cursor carries that mark.
    private func cursor(of position: Position, kind: TimelineHistoryEntryKind?) -> Cursor {
        let turn = turns[position.turn]
        return Cursor(
            replayEpoch: turn.admission.cursor.replayEpoch, sequence: turn.admission.cursor.sequence, part: position.part,
            end: kind == .prompt ? nil : turn.end?.mark
        )
    }

    // MARK: - Folding

    private func cachedEntries(of turn: TimelineJournalIndex.Turn) throws -> [TimelineHistoryEntry] {
        guard let cache, let end = turn.end,
              end.offset - turn.admission.offset >= TimelineHistoryCache.minimumRecordBytes else {
            return try entries(of: turn)
        }
        let key = TimelineHistoryCache.Key(timelineID: timelineID, admission: turn.admission.cursor, end: end.mark)
        if let cached = cache.entries(for: key) { return cached }
        let folded = try entries(of: turn)
        cache.store(folded, for: key)
        return folded
    }

    private struct FoldedTurn {
        let clientTurnID: String
        let turnSequence: Int
        let prompt: [ACPContentBlock]
        let admittedAt: Date
        var assistant = ACPAssistantTextFold()
        var lastChange: Date?

        init(_ record: TimelineJournalRecord, at cursor: TimelineReplayCursor) throws {
            guard record.sequence == cursor.sequence, record.replayEpoch == cursor.replayEpoch,
                  case let .turnAdmitted(id, _, sequence, _, blocks) = record.payload else {
                throw TimelineJournalError.readFailed("the file has another record in its place")
            }
            clientTurnID = id
            turnSequence = sequence
            prompt = blocks
            admittedAt = record.timestamp
        }

        mutating func apply(_ record: TimelineJournalRecord) {
            guard case let .acpUpdate(_, journaled) = record.payload,
                  journaled.clientTurnID == clientTurnID,
                  let update = journaled.update, assistant.apply(update) else { return }
            lastChange = record.timestamp
        }
    }

    /// A finished Turn's verified range starts with the admission itself.
    /// A running Turn has only its prompt, because its text can still grow.
    private func fold(_ turn: TimelineJournalIndex.Turn) throws -> FoldedTurn {
        let admission = turn.admission
        guard let end = turn.end else {
            return try FoldedTurn(log.committedRecord(at: admission), at: admission.cursor)
        }
        var folded: FoldedTurn?
        try log.walkCommitted(admission.offset..<end.offset) { record in
            if folded == nil {
                folded = try FoldedTurn(record, at: admission.cursor)
            } else {
                folded?.apply(record)
            }
        }
        guard let folded else { throw TimelineJournalError.readFailed("the file is too short") }
        return folded
    }

    private func entries(of turn: TimelineJournalIndex.Turn) throws -> [TimelineHistoryEntry] {
        let folded = try fold(turn)
        var entries: [TimelineHistoryEntry] = []
        func append(_ kind: TimelineHistoryEntryKind, text: String? = nil, outcome: TurnTerminalOutcome? = nil, at timestamp: Date) {
            entries.append(TimelineHistoryEntry(
                clientTurnID: folded.clientTurnID, turnSequence: folded.turnSequence, part: entries.count,
                kind: kind, text: text, outcome: outcome, timestamp: timestamp, turnIsRunning: turn.end == nil
            ))
        }
        let textBytes = Self.entryContentBytes - Self.encodedBytes(of: folded.clientTurnID)
        Self.split(folded.prompt.lazy.compactMap(\.textValue), maximumBytes: textBytes, includeEmpty: true) {
            append(.prompt, text: $0, at: folded.admittedAt)
        }
        guard let end = turn.end else { return entries }
        if let timestamp = folded.lastChange {
            Self.split(folded.assistant.orderedMessages(), maximumBytes: textBytes, includeEmpty: false) {
                append(.assistantText, text: $0, at: timestamp)
            }
        }
        append(.outcome, outcome: end.outcome, at: end.timestamp)
        return entries
    }

    // MARK: - Splitting

    /// Carry the byte count across blocks and messages. Only a scalar that
    /// exceeds the remaining budget starts a new entry, preserving old cursors.
    private static func split(
        _ texts: some Sequence<String>, maximumBytes: Int, includeEmpty: Bool, emit: (String) -> Void
    ) {
        var piece = String.UnicodeScalarView()
        var bytes = 0
        for text in texts {
            for scalar in text.unicodeScalars {
                let width = encodedBytes(of: scalar)
                if bytes + width > maximumBytes, !piece.isEmpty {
                    emit(String(piece))
                    piece = String.UnicodeScalarView()
                    bytes = 0
                }
                piece.append(scalar)
                bytes += width
            }
        }
        if !piece.isEmpty || includeEmpty { emit(String(piece)) }
    }

    private static func encodedBytes(of text: String) -> Int {
        text.unicodeScalars.reduce(0) { $0 + encodedBytes(of: $1) }
    }

    /// The most bytes a scalar takes in a JSON string.
    private static func encodedBytes(of scalar: Unicode.Scalar) -> Int {
        switch scalar {
        case "\"", "\\", "/": 2
        case _ where scalar.value < 0x20: 6
        default: UTF8.width(scalar)
        }
    }

    // MARK: - Cursor

    /// Names one entry by its Turn's admission record, its part number, and, after
    /// the prompt, the mark that fixed the Turn's content.
    ///
    /// Each open of a journal starts a new epoch, so a journal that was restored
    /// from a copy and then continued never repeats the epoch and sequence of a
    /// record it lost.
    private struct Cursor: Equatable {
        private static let version = "1"
        let replayEpoch: UUID
        let sequence: UInt64
        let part: Int
        let end: TimelineJournalIndex.Mark?

        init(replayEpoch: UUID, sequence: UInt64, part: Int, end: TimelineJournalIndex.Mark?) {
            self.replayEpoch = replayEpoch
            self.sequence = sequence
            self.part = part
            self.end = end
        }

        init?(_ encoded: String) {
            let fields = encoded.split(separator: ".", omittingEmptySubsequences: false)
            guard fields.count == 4 || fields.count == 5, fields[0] == Self.version,
                  let replayEpoch = UUID(uuidString: String(fields[1])),
                  let sequence = UInt64(fields[2]), let part = Int(fields[3]) else { return nil }
            var end: TimelineJournalIndex.Mark?
            if fields.count == 5 {
                guard let mark = TimelineJournalIndex.Mark(fields[4]) else { return nil }
                end = mark
            }
            self.init(replayEpoch: replayEpoch, sequence: sequence, part: part, end: end)
        }

        var encoded: String {
            let start = "\(Self.version).\(replayEpoch.uuidString.lowercased()).\(sequence).\(part)"
            return end.map { "\(start).\($0.encoded)" } ?? start
        }
    }
}
