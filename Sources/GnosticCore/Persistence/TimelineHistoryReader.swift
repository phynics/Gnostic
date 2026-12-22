// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticACPWire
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

/// Folds bounded history pages out of one Timeline's journal records.
///
/// The records are the only input, so the same journal gives the same entries
/// after a restart. An entry's position is its Turn's admission record plus a
/// part number. Everything a Turn contributes lies between its admission and the
/// record that ended it, so no later record moves or changes an entry.
struct TimelineHistoryReader: Sendable {
    /// One admitted Turn and the records it owns.
    private struct Turn {
        let admission: TimelineJournalRecord
        let clientTurnID: String
        let turnSequence: Int
        let prompt: [ACPContentBlock]
        /// The journal positions after the admission, up to the record that ended the Turn.
        var body: Range<Int>
        /// `nil` while the Turn is running.
        var end: End?
    }

    /// How a Turn stopped growing.
    private struct End {
        let outcome: TurnTerminalOutcome
        let timestamp: Date
        let mark: Mark
    }

    /// The journal position that fixed a Turn's content.
    ///
    /// The admission alone does not fix it: a journal restored from a copy made
    /// during the Turn has the same admission and less text. An epoch writes each
    /// sequence once, so the admission's epoch with this mark names one content.
    private struct Mark: Equatable {
        enum Kind: String {
            /// The Turn's own completion record.
            case completed = "c"
            /// The next admission or epoch, which left the Turn without an outcome.
            case interrupted = "i"
            /// The end of a quarantined journal. A frame whose sync failed can
            /// still be on disk, so a restarted Node can find more of the Turn.
            case quarantined = "q"
        }
        let kind: Kind
        let sequence: UInt64

        init(_ kind: Kind, _ sequence: UInt64) {
            self.kind = kind
            self.sequence = sequence
        }

        init?(_ encoded: Substring) {
            guard let kind = encoded.first.flatMap({ Kind(rawValue: String($0)) }),
                  let sequence = UInt64(encoded.dropFirst()) else { return nil }
            self.init(kind, sequence)
        }

        var encoded: String { "\(kind.rawValue)\(sequence)" }
    }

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
    private let records: [TimelineJournalRecord]
    private let journalState: DiagnosticsTimelineJournalState
    private let turns: [Turn]

    init(timelineID: UUID, records: [TimelineJournalRecord], isQuarantined: Bool) {
        self.timelineID = timelineID
        self.records = records
        journalState = isQuarantined ? .quarantined : .writable
        turns = Self.turns(in: records, isQuarantined: isQuarantined)
    }

    /// Reads one page from `anchor`, bounded by `limit` and the wire payload budget.
    func page(from anchor: TimelineHistoryAnchor, limit: Int) throws -> TimelineHistoryPage {
        var parts: [Int: [TimelineHistoryEntry]] = [:]
        func entries(of turn: Int) -> [TimelineHistoryEntry] {
            if let folded = parts[turn] { return folded }
            let folded = self.entries(of: turns[turn])
            parts[turn] = folded
            return folded
        }
        /// The position next to `position`. Every Turn has at least one entry.
        func next(_ position: Position, _ direction: Direction) -> Position? {
            switch direction {
            case .older:
                if position.part > 0 { return Position(turn: position.turn, part: position.part - 1) }
                guard position.turn > 0 else { return nil }
                return Position(turn: position.turn - 1, part: entries(of: position.turn - 1).count - 1)
            case .newer:
                if position.part + 1 < entries(of: position.turn).count {
                    return Position(turn: position.turn, part: position.part + 1)
                }
                guard position.turn + 1 < turns.count else { return nil }
                return Position(turn: position.turn + 1, part: 0)
            }
        }
        func position(of cursor: String) throws -> Position {
            guard let cursor = Cursor(cursor),
                  let turn = turns.firstIndex(where: { $0.admission.sequence == cursor.sequence }),
                  entries(of: turn).indices.contains(cursor.part) else {
                throw TimelineHistoryError.invalidCursor
            }
            let position = Position(turn: turn, part: cursor.part)
            guard self.cursor(of: position, kind: entries(of: turn)[cursor.part].entryKind) == cursor else {
                throw TimelineHistoryError.invalidCursor
            }
            return position
        }

        let direction: Direction
        var candidate: Position?
        switch anchor {
        case .newest:
            direction = .older
            candidate = turns.isEmpty ? nil : Position(turn: turns.count - 1, part: entries(of: turns.count - 1).count - 1)
        case .oldest:
            direction = .newer
            candidate = turns.isEmpty ? nil : Position(turn: 0, part: 0)
        case let .before(cursor):
            direction = .older
            candidate = next(try position(of: cursor), .older)
        case let .after(cursor):
            direction = .newer
            candidate = next(try position(of: cursor), .newer)
        }

        // `selected` is in reading order, which runs backwards for older entries.
        var selected: [Position] = []
        func makePage(_ positions: [Position], hasMore: Bool) -> TimelineHistoryPage {
            let ordered = direction == .older ? positions.reversed() : positions
            return TimelineHistoryPage(
                timelineID: timelineID,
                entries: ordered.map { entries(of: $0.turn)[$0.part] },
                startCursor: ordered.first.map { cursor(of: $0, kind: entries(of: $0.turn)[$0.part].entryKind).encoded },
                endCursor: ordered.last.map { cursor(of: $0, kind: entries(of: $0.turn)[$0.part].entryKind).encoded },
                hasMore: hasMore,
                journalState: journalState
            )
        }
        while let position = candidate, selected.count < min(limit, GnosticWirePayload.maximumListItems) {
            // `false` is the longer value, so the page still fits with either one.
            let page = makePage(selected + [position], hasMore: false)
            // The first entry always fits, because its size is bounded. Keeping it
            // regardless means an oversized one fails the read instead of hiding.
            guard selected.isEmpty
                    || (try? GnosticWirePayload.encode(page, context: "timeline.history result")) != nil else { break }
            selected.append(position)
            candidate = next(position, direction)
        }
        return makePage(selected, hasMore: candidate != nil)
    }

    /// The admission fixes the prompt. Every later entry also depends on where the
    /// Turn ended, so its cursor carries that mark.
    private func cursor(of position: Position, kind: TimelineHistoryEntryKind?) -> Cursor {
        let turn = turns[position.turn]
        return Cursor(
            replayEpoch: turn.admission.replayEpoch, sequence: turn.admission.sequence, part: position.part,
            end: kind == .prompt ? nil : turn.end?.mark
        )
    }

    // MARK: - Folding

    /// Finds each admitted Turn and the records it owns.
    ///
    /// One foreground Turn runs at a time, and its outcome is journaled before
    /// the next admission. A Turn that a later admission or epoch follows without
    /// an outcome can therefore never get one, and neither can the last Turn of a
    /// journal that accepts no more records.
    private static func turns(in records: [TimelineJournalRecord], isQuarantined: Bool) -> [Turn] {
        var turns: [Turn] = []
        func closeUnknown(at index: Int, _ kind: Mark.Kind) {
            guard let last = turns.indices.last, turns[last].end == nil else { return }
            let final = records[index - 1]
            turns[last].body = turns[last].body.lowerBound..<index
            turns[last].end = End(
                outcome: .insertionUnknown, timestamp: final.timestamp, mark: Mark(kind, final.sequence)
            )
        }
        for (index, record) in records.enumerated() {
            switch record.payload {
            case let .turnAdmitted(clientTurnID, _, turnSequence, _, prompt):
                closeUnknown(at: index, .interrupted)
                turns.append(Turn(
                    admission: record, clientTurnID: clientTurnID, turnSequence: turnSequence,
                    prompt: prompt, body: (index + 1)..<records.count
                ))
            case let .turnCompleted(clientTurnID, outcome, _):
                guard let last = turns.indices.last, turns[last].end == nil,
                      turns[last].clientTurnID == clientTurnID else { continue }
                turns[last].body = turns[last].body.lowerBound..<index
                turns[last].end = End(
                    outcome: outcome, timestamp: record.timestamp, mark: Mark(.completed, record.sequence)
                )
            case .replayEpochStarted:
                closeUnknown(at: index, .interrupted)
            default:
                break
            }
        }
        if isQuarantined { closeUnknown(at: records.count, .quarantined) }
        return turns
    }

    /// Every entry of one Turn. A running Turn has only its prompt, because its
    /// text can still grow and an entry must never change.
    private func entries(of turn: Turn) -> [TimelineHistoryEntry] {
        var entries: [TimelineHistoryEntry] = []
        func append(_ kind: TimelineHistoryEntryKind, text: String? = nil, outcome: TurnTerminalOutcome? = nil, at timestamp: Date) {
            entries.append(TimelineHistoryEntry(
                clientTurnID: turn.clientTurnID, turnSequence: turn.turnSequence, part: entries.count,
                kind: kind, text: text, outcome: outcome, timestamp: timestamp, turnIsRunning: turn.end == nil
            ))
        }
        let textBytes = Self.entryContentBytes - Self.encodedBytes(of: turn.clientTurnID)
        for piece in Self.pieces(of: Self.text(in: turn.prompt), maximumBytes: textBytes) {
            append(.prompt, text: piece, at: turn.admission.timestamp)
        }
        guard let end = turn.end else { return entries }
        if let (text, timestamp) = assistantText(of: turn), !text.isEmpty {
            for piece in Self.pieces(of: text, maximumBytes: textBytes) {
                append(.assistantText, text: piece, at: timestamp)
            }
        }
        append(.outcome, outcome: end.outcome, at: end.timestamp)
        return entries
    }

    /// The Turn's assistant text and the time of its last change.
    ///
    /// A chunk extends its message, and a whole-message update replaces that
    /// message. The messages join in the order the Runtime started them.
    private func assistantText(of turn: Turn) -> (String, Date)? {
        var order: [String] = []
        var messages: [String: String] = [:]
        var timestamp: Date?
        for index in turn.body {
            guard case let .acpUpdate(_, journaled) = records[index].payload,
                  journaled.clientTurnID == turn.clientTurnID else { continue }
            let messageID: String
            switch journaled.update {
            case let .agentMessageChunk(chunk)?:
                guard case let .text(content) = chunk.content else { continue }
                messageID = chunk.messageId
                messages[messageID, default: ""] += content.text
            case let .agentMessage(message)?:
                guard let content = message.content else { continue }
                messageID = message.messageId
                messages[messageID] = Self.text(in: content)
            default:
                continue
            }
            if !order.contains(messageID) { order.append(messageID) }
            timestamp = records[index].timestamp
        }
        return timestamp.map { (order.map { messages[$0] ?? "" }.joined(), $0) }
    }

    private static func text(in blocks: [ACPContentBlock]) -> String {
        blocks.reduce(into: "") { text, block in
            if case let .text(content) = block { text += content.text }
        }
    }

    // MARK: - Splitting

    /// Splits text on scalar boundaries into pieces of at most `maximumBytes`
    /// encoded bytes. Empty text is one empty piece.
    static func pieces(of text: String, maximumBytes: Int) -> [String] {
        var pieces: [String] = []
        var piece = String.UnicodeScalarView()
        var bytes = 0
        for scalar in text.unicodeScalars {
            let width = encodedBytes(of: scalar)
            if bytes + width > maximumBytes, !piece.isEmpty {
                pieces.append(String(piece))
                piece = String.UnicodeScalarView()
                bytes = 0
            }
            piece.append(scalar)
            bytes += width
        }
        if !piece.isEmpty || pieces.isEmpty { pieces.append(String(piece)) }
        return pieces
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
        let end: Mark?

        init(replayEpoch: UUID, sequence: UInt64, part: Int, end: Mark?) {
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
            var end: Mark?
            if fields.count == 5 {
                guard let mark = Mark(fields[4]) else { return nil }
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
