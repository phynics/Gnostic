// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticProtocol

/// The durable events that make up one identified Turn's lifecycle.
public enum TurnEventKind: Codable, Sendable, Equatable {
    /// A Turn began. The digest identifies the prompt without persisting it.
    case started(messageDigest: String?)
    /// One bounded update was emitted.
    case update(TurnUpdate)
    /// The Turn's retention slot was released.
    case finished
    /// A bounded snapshot of one retained Turn, written by journal compaction.
    case checkpoint(TurnJournalCheckpoint)
    /// The Turn's terminal outcome, journaled when the coordinator commits it.
    /// Recovery replays a successful outcome and never reruns the Turn.
    case outcome(TurnJournalOutcome)

    /// The stored shape. Its synthesized coding is the JSON of a record.
    private enum Stored: Codable {
        case started(messageDigest: String?)
        case update(StoredTurnUpdate)
        case finished
        case checkpoint(TurnJournalCheckpoint)
        case outcome(TurnJournalOutcome)
    }

    public init(from decoder: Decoder) throws {
        self = switch try Stored(from: decoder) {
        case let .started(messageDigest): .started(messageDigest: messageDigest)
        case let .update(stored): .update(stored.update)
        case .finished: .finished
        case let .checkpoint(checkpoint): .checkpoint(checkpoint)
        case let .outcome(outcome): .outcome(outcome)
        }
    }

    public func encode(to encoder: Encoder) throws {
        let stored: Stored = switch self {
        case let .started(messageDigest): .started(messageDigest: messageDigest)
        case let .update(update): .update(StoredTurnUpdate(update: update))
        case .finished: .finished
        case let .checkpoint(checkpoint): .checkpoint(checkpoint)
        case let .outcome(outcome): .outcome(outcome)
        }
        try stored.encode(to: encoder)
    }
}

/// A ``TurnUpdate`` as the Turn event log stores it.
private struct StoredTurnUpdate: Codable {
    let update: TurnUpdate

    init(update: TurnUpdate) {
        self.update = update
    }

    init(from decoder: Decoder) throws {
        update = try TurnUpdate(storedIn: decoder)
    }

    func encode(to encoder: Encoder) throws {
        try update.encode(storedIn: encoder, protocolMajor: StoredRecord.protocolMajor)
    }
}

/// The durable terminal outcome of one identified Turn.
///
/// `text` is the bounded assistant text of a successful Turn, so a restarted
/// serve can replay it. `truncated` records that the full text exceeded that
/// bound, and a unary replay then reports `replayUnavailable` instead of
/// returning a partial answer. A failed Turn stores no detail; recovery
/// reports it as unavailable rather than widening the journal. The one
/// exception is `reasonCode`: a Turn that ended `insertionUnknown` keeps it, so
/// a restarted serve answers the retry with that state instead of unavailable.
public struct TurnJournalOutcome: Codable, Sendable, Equatable {
    public let succeeded: Bool
    public let text: String?
    public let truncated: Bool
    public let reasonCode: String?

    public init(succeeded: Bool, text: String?, truncated: Bool, reasonCode: String? = nil) {
        self.succeeded = succeeded
        self.text = text
        self.truncated = truncated
        self.reasonCode = reasonCode
    }
}

/// The bounded state of one retained Turn at the moment of journal compaction.
///
/// A checkpoint record carries the same information recovery would rebuild
/// from the `started`/`update`/`finished` records it supersedes, so replacing
/// the journal with checkpoints does not change the recovered ledger.
public struct TurnJournalCheckpoint: Codable, Sendable, Equatable {
    public let messageDigest: String?
    public let nextSequence: Int
    public let updates: [TurnUpdate]
    public let compacted: Bool
    public let terminal: Bool
    public let finished: Bool
    /// The journaled terminal outcome, when one was committed before compaction.
    public let outcome: TurnJournalOutcome?

    public init(
        messageDigest: String?,
        nextSequence: Int,
        updates: [TurnUpdate],
        compacted: Bool,
        terminal: Bool,
        finished: Bool,
        outcome: TurnJournalOutcome? = nil
    ) {
        self.messageDigest = messageDigest
        self.nextSequence = nextSequence
        self.updates = updates
        self.compacted = compacted
        self.terminal = terminal
        self.finished = finished
        self.outcome = outcome
    }

    private enum CodingKeys: String, CodingKey {
        case messageDigest, nextSequence, updates, compacted, terminal, finished, outcome
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        messageDigest = try container.decodeIfPresent(String.self, forKey: .messageDigest)
        nextSequence = try container.decode(Int.self, forKey: .nextSequence)
        updates = try container.decode([StoredTurnUpdate].self, forKey: .updates).map(\.update)
        compacted = try container.decode(Bool.self, forKey: .compacted)
        terminal = try container.decode(Bool.self, forKey: .terminal)
        finished = try container.decode(Bool.self, forKey: .finished)
        outcome = try container.decodeIfPresent(TurnJournalOutcome.self, forKey: .outcome)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(messageDigest, forKey: .messageDigest)
        try container.encode(nextSequence, forKey: .nextSequence)
        try container.encode(updates.map(StoredTurnUpdate.init(update:)), forKey: .updates)
        try container.encode(compacted, forKey: .compacted)
        try container.encode(terminal, forKey: .terminal)
        try container.encode(finished, forKey: .finished)
        try container.encodeIfPresent(outcome, forKey: .outcome)
    }
}

/// One durable record in the Turn event journal.
///
/// The journal never stores prompt text or tool arguments beyond the bounded
/// update payload that already crosses the wire. ``TurnEventKind/started``
/// carries only the prompt digest, so a restart can still detect a conflicting
/// replay without the prompt text at rest. The updates do hold the text of the
/// Runtime's answers.
public struct TurnEventRecord: Codable, Sendable, Equatable {
    public let protocolMajor: Int
    public let timelineID: UUID
    public let clientTurnID: String
    public let event: TurnEventKind

    public init(
        protocolMajor: Int = GnosticProtocol.currentMajor,
        timelineID: UUID,
        clientTurnID: String,
        event: TurnEventKind
    ) {
        self.protocolMajor = protocolMajor
        self.timelineID = timelineID
        self.clientTurnID = clientTurnID
        self.event = event
    }

    private enum CodingKeys: String, CodingKey { case protocolMajor, timelineID, clientTurnID, event }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(StoredRecord.protocolMajor, forKey: .protocolMajor)
        try container.encode(timelineID, forKey: .timelineID)
        try container.encode(try GnosticWirePayload.canonicalClientTurnID(clientTurnID), forKey: .clientTurnID)
        try container.encode(event, forKey: .event)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        protocolMajor = GnosticProtocol.currentMajor
        timelineID = try container.decode(UUID.self, forKey: .timelineID)
        clientTurnID = try GnosticWirePayload.canonicalClientTurnID(
            container.decode(String.self, forKey: .clientTurnID)
        )
        event = try container.decode(TurnEventKind.self, forKey: .event)
    }
}

extension TurnUpdate {
    /// Both individual records and compacted checkpoints cross this boundary.
    var forTurnLog: TurnUpdate {
        guard permissionState != nil || !permissionStates.isEmpty else { return self }
        func scrub(_ state: TurnPermissionState) -> TurnPermissionState {
            // Runtime titles and option names can repeat the command or its arguments,
            // even on resolution.
            return TurnPermissionState(
                correlationID: state.correlationID, toolCallID: state.toolCallID, title: "Permission request",
                status: state.status, detailUnavailable: true, options: nil,
                optionsTruncated: state.options == nil ? state.optionsTruncated : true,
                selectedOptionID: state.selectedOptionID
            )
        }
        return TurnUpdate(
            sequence: sequence, kind: kind, text: text, toolState: toolState, toolStates: toolStates,
            permissionState: permissionState.map(scrub), permissionStates: permissionStates.map(scrub),
            plan: plan, plans: plans, terminal: terminal, reasonCode: reasonCode, statusCode: statusCode,
            retryable: retryable, protocolMajor: protocolMajor
        )
    }
}
