// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation

/// Where one read of a Timeline's history starts, and in which direction it goes.
///
/// A cursor is opaque. Take it from ``TimelineHistoryPage/startCursor`` or
/// ``TimelineHistoryPage/endCursor`` and pass it back unchanged.
public enum TimelineHistoryAnchor: Sendable, Equatable {
    /// The latest entries. Read older ones with ``before(cursor:)``.
    case newest
    /// The first entries. Read later ones with ``after(cursor:)``.
    case oldest
    /// The entries directly before the cursor's entry.
    case before(cursor: String)
    /// The entries directly after the cursor's entry.
    case after(cursor: String)
}

/// The declared vocabulary of ``TimelineHistoryEntry/kind`` values.
///
/// The wire value stays a `String`, so an entry of a kind from a newer build
/// decodes without loss. Skip an entry whose kind this build does not know.
public enum TimelineHistoryEntryKind: String, Codable, Sendable, Equatable, CaseIterable {
    /// Text the client sent to start the Turn.
    case prompt
    /// Text the Runtime answered with.
    case assistantText = "assistant_text"
    /// How the Turn ended. It is the last entry of its Turn.
    case outcome
}

/// One part of a Turn in a Timeline's history.
///
/// A Turn is one or more `prompt` entries, then any `assistant_text` entries,
/// then one `outcome` entry when the Turn has ended. Text that does not fit one
/// entry continues in the next entry of the same kind: join them in
/// ``part`` order. Text is never truncated.
///
/// An entry keeps its position and content after a Node has returned it. Only
/// ``turnIsRunning`` changes, when the Turn ends. The exception is a Timeline's last
/// Turn while ``TimelineHistoryPage/journalState`` is `quarantined`: when it has no
/// recorded end, a restarted Node can recover more of it. A cursor after that
/// Turn's prompt then fails instead of skipping what was recovered.
public struct TimelineHistoryEntry: Codable, Sendable, Equatable {
    /// The Turn this entry belongs to.
    public let clientTurnID: String
    /// The Turn's number on its Timeline, starting at 1.
    public let turnSequence: Int
    /// The entry's position in its Turn, starting at 0. It is not a
    /// ``TurnUpdate/sequence``.
    public let part: Int
    /// What the entry holds. See ``entryKind``.
    public let kind: String
    /// The text of a `prompt` or `assistant_text` entry.
    public let text: String?
    /// How the Turn ended, on an `outcome` entry, as the Node wrote it. See
    /// ``outcome``.
    public let outcomeCode: String?
    /// When the owning Node recorded what the entry holds.
    public let timestamp: Date
    /// Whether the Turn was still running when the Node read it. Such a Turn has
    /// only `prompt` entries. Observe the rest live with this ``clientTurnID``,
    /// or read again after this entry once the Turn has ended.
    public let turnIsRunning: Bool
    /// Why the Turn ended, on an `outcome` entry, for example `maxTokens` or
    /// `refusal`. It is `nil` on other entries, when the Turn ended with nothing
    /// to add to ``outcome``, and on a Turn that a Node up to 0.6.0 recorded.
    public let reasonCode: String?

    /// The declared kind, or `nil` when the Node sent a kind this build does not know.
    public var entryKind: TimelineHistoryEntryKind? { .init(rawValue: kind) }

    /// How the Turn ended, on an `outcome` entry. It is
    /// ``TurnTerminalOutcome/insertionUnknown`` when the owning Node has no
    /// record of the end and the Turn can no longer finish. It is `nil` on other
    /// entries, and when the Node sent an outcome this build does not know.
    public var outcome: TurnTerminalOutcome? { outcomeCode.flatMap(TurnTerminalOutcome.init(rawValue:)) }

    public init(
        clientTurnID: String,
        turnSequence: Int,
        part: Int,
        kind: TimelineHistoryEntryKind,
        text: String? = nil,
        outcome: TurnTerminalOutcome? = nil,
        timestamp: Date,
        turnIsRunning: Bool = false,
        reasonCode: String? = nil
    ) {
        self.clientTurnID = clientTurnID
        self.turnSequence = turnSequence
        self.part = part
        self.kind = kind.rawValue
        self.text = text
        self.outcomeCode = outcome?.rawValue
        self.timestamp = timestamp
        self.turnIsRunning = turnIsRunning
        self.reasonCode = reasonCode
    }

    private enum CodingKeys: String, CodingKey {
        case clientTurnID, turnSequence, part, kind, text, outcomeCode = "outcome", timestamp, turnIsRunning, reasonCode
    }
}

/// One page of a Timeline's history, folded from its journal by the owning Node.
public struct TimelineHistoryPage: Codable, Sendable, Equatable {
    public let protocolMajor: Int
    public let timelineID: UUID
    /// The page's entries in conversation order, oldest first, for every anchor.
    public let entries: [TimelineHistoryEntry]
    /// The cursor of the first entry, or `nil` when the page has no entries.
    public let startCursor: String?
    /// The cursor of the last entry, or `nil` when the page has no entries. An
    /// empty page after a cursor means nothing is new: keep the cursor you have.
    public let endCursor: String?
    /// Whether more entries exist in the direction of the read: older ones for
    /// `newest` and `before`, later ones for `oldest` and `after`.
    public let hasMore: Bool
    /// The state of the journal the page was read from, as the Node wrote it.
    /// See ``journalState``.
    public let journalStateCode: String

    /// The state of the journal the page was read from. A quarantined journal is
    /// read-only, and its latest Turns can be missing from the history. It is
    /// `nil` when the Node sent a state this build does not know: do not treat
    /// such a journal as writable.
    public var journalState: DiagnosticsTimelineJournalState? { .init(rawValue: journalStateCode) }

    public init(
        timelineID: UUID,
        entries: [TimelineHistoryEntry],
        startCursor: String? = nil,
        endCursor: String? = nil,
        hasMore: Bool = false,
        journalState: DiagnosticsTimelineJournalState = .writable,
        protocolMajor: Int = GnosticProtocol.currentMajor
    ) {
        self.protocolMajor = protocolMajor
        self.timelineID = timelineID
        self.entries = entries
        self.startCursor = startCursor
        self.endCursor = endCursor
        self.hasMore = hasMore
        self.journalStateCode = journalState.rawValue
    }

    private enum CodingKeys: String, CodingKey {
        case protocolMajor, timelineID, entries, startCursor, endCursor, hasMore, journalStateCode = "journalState"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        protocolMajor = try GnosticProtocol.decodeMajor(from: container, key: .protocolMajor)
        timelineID = try container.decode(UUID.self, forKey: .timelineID)
        entries = try container.decode([TimelineHistoryEntry].self, forKey: .entries)
        startCursor = try container.decodeIfPresent(String.self, forKey: .startCursor)
        endCursor = try container.decodeIfPresent(String.self, forKey: .endCursor)
        hasMore = try container.decode(Bool.self, forKey: .hasMore)
        journalStateCode = try container.decode(String.self, forKey: .journalStateCode)
    }
}
