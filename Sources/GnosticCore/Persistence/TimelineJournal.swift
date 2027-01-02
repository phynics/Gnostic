// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticACPWire
import GnosticEventLog
import GnosticProtocol

/// One Gnostic-owned or ACP event in a Timeline's authoritative journal.
///
/// ACP updates are retained as the text of the frame the Runtime sent, so the
/// journal keeps fields the typed form does not model, `_meta`, update kinds
/// this version of Gnostic does not recognize, and updates that do not fit
/// their type. A Turn admission
/// retains the prompt blocks and their canonical digest.
public enum TimelineJournalPayload: Codable, Sendable, Equatable {
    case timelineCreated(
        title: String,
        runtimeInstanceID: UUID?,
        attachments: [TimelineJournalWorkspaceAttachment]
    )
    case timelineRenamed(title: String)
    case projectChanged(project: Project)
    case workspaceAttached(workspaceID: UUID, uri: String, scope: NodeManifest.AttachmentScope)
    case workspaceDetached(workspaceID: UUID)
    /// `unused` is `true` while the Session accepted no prompt. A record
    /// without it, as in an older journal, counts as used.
    ///
    /// `dispatchedTurnID` names the Turn whose prompt is about to leave. The
    /// record is stored before the prompt is sent.
    case sessionTransition(
        sessionID: String,
        runtimeInstanceID: UUID,
        state: TimelineJournalSessionState,
        projectKind: Project.Kind?,
        cwd: String,
        unused: Bool? = nil,
        operatorAbandoned: Bool? = nil,
        dispatchedTurnID: String? = nil
    )
    /// `recordsDispatch` is `true` when the writer stores a
    /// `dispatchedTurnID` before it sends the prompt of the Turn. A Turn with
    /// that promise, no such record and no end sent no prompt. A record without
    /// it, as in an older journal, makes no promise.
    case turnAdmitted(
        clientTurnID: String,
        admissionDigest: String,
        turnSequence: Int,
        acpVersionTag: String,
        prompt: [ACPContentBlock],
        recordsDispatch: Bool? = nil
    )
    case acpUpdate(sessionID: String, update: TurnSessionUpdate)
    case rawACPUpdate(sessionID: String, clientTurnID: String?, update: ReceivedACPUpdate)
    /// `reasonCode` says why the Turn ended. A record without it, as in an
    /// older journal, names no reason.
    case turnCompleted(
        clientTurnID: String,
        outcome: TurnTerminalOutcome,
        messageID: String?,
        reasonCode: String? = nil
    )
    case permissionDecision(
        correlationID: String,
        clientTurnID: String,
        decision: String,
        approved: Bool,
        toolCallID: String? = nil,
        optionID: String? = nil,
        optionKind: String? = nil
    )
    case replayEpochStarted(previousEpoch: UUID?, afterSequence: UInt64)
}

/// A credential-free Workspace attachment reference stored in a Timeline log.
public struct TimelineJournalWorkspaceAttachment: Codable, Sendable, Equatable {
    public let workspaceID: UUID
    public let uri: String?
    public let scope: NodeManifest.AttachmentScope

    public init(workspaceID: UUID, uri: String?, scope: NodeManifest.AttachmentScope) {
        self.workspaceID = workspaceID
        self.uri = uri
        self.scope = scope
    }

    init(_ attachment: NodeManifest.WorkspaceAttachment) {
        self.init(workspaceID: attachment.workspaceID, uri: attachment.uri, scope: attachment.scope)
    }
}

/// The Gnostic-owned state recorded when a Runtime Session changes.
public enum TimelineJournalSessionState: String, Codable, Sendable, Equatable {
    case live
    case resumable
    case lost
    case ambiguous
}

/// One versioned and checksummed event in a Timeline journal.
///
/// The on-disk JSON-lines frame supplies the checksum. The record carries the
/// logical sequence, replay epoch, causal span, and event timestamp used by
/// replay and diagnostics.
public struct TimelineJournalRecord: Codable, Sendable, Equatable {
    /// The one storage schema this implementation can read and write.
    public static let currentFormatVersion = 1

    public let formatVersion: Int
    public let timelineID: UUID
    public let replayEpoch: UUID
    public let sequence: UInt64
    public let timestamp: Date
    public let causalSpanID: UUID?
    public let payload: TimelineJournalPayload

    internal init(
        formatVersion: Int = TimelineJournalRecord.currentFormatVersion,
        timelineID: UUID,
        replayEpoch: UUID,
        sequence: UInt64,
        timestamp: Date,
        causalSpanID: UUID?,
        payload: TimelineJournalPayload
    ) {
        self.formatVersion = formatVersion
        self.timelineID = timelineID
        self.replayEpoch = replayEpoch
        self.sequence = sequence
        self.timestamp = timestamp
        self.causalSpanID = causalSpanID
        self.payload = payload
    }
}

/// The latest Session transition folded from a Timeline journal.
public struct TimelineJournalSessionProjection: Sendable, Equatable {
    public let sessionID: String
    public let runtimeInstanceID: UUID
    public let state: TimelineJournalSessionState
    public let projectKind: Project.Kind?
    public let cwd: String
    public let startedAt: Date
    /// Whether the journal proves that the Session accepted no prompt.
    public let isUnused: Bool

    public init(
        sessionID: String,
        runtimeInstanceID: UUID,
        state: TimelineJournalSessionState,
        projectKind: Project.Kind?,
        cwd: String,
        startedAt: Date,
        isUnused: Bool = false
    ) {
        self.sessionID = sessionID
        self.runtimeInstanceID = runtimeInstanceID
        self.state = state
        self.projectKind = projectKind
        self.cwd = cwd
        self.startedAt = startedAt
        self.isUnused = isUnused
    }
}

/// The current Gnostic-owned Timeline fields folded from one journal.
public struct TimelineJournalTimelineProjection: Sendable, Equatable {
    public let timelineID: UUID
    public let title: String
    public let runtimeInstanceID: UUID?
    public let attachments: [TimelineJournalWorkspaceAttachment]
    public let createdAt: Date
    public let updatedAt: Date
    /// Desired placement, retained even between Project change and Session creation.
    public let project: Project?
    public let latestSession: TimelineJournalSessionProjection?
    /// Confirmed loss and operator abandonment have different evidence.
    public let hasLostSession: Bool
    public let hasAbandonedSession: Bool
    /// Whether a new Session replaced one that accepted no prompt, so no context was lost.
    public let hasReplacedUnusedSession: Bool

    public init(
        timelineID: UUID,
        title: String,
        runtimeInstanceID: UUID?,
        attachments: [TimelineJournalWorkspaceAttachment],
        createdAt: Date,
        updatedAt: Date,
        latestSession: TimelineJournalSessionProjection?,
        project: Project? = nil,
        hasLostSession: Bool = false,
        hasAbandonedSession: Bool = false,
        hasReplacedUnusedSession: Bool = false
    ) {
        self.timelineID = timelineID
        self.title = title
        self.runtimeInstanceID = runtimeInstanceID
        self.attachments = attachments
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.latestSession = latestSession
        self.project = project
        self.hasLostSession = hasLostSession
        self.hasAbandonedSession = hasAbandonedSession
        self.hasReplacedUnusedSession = hasReplacedUnusedSession
    }
}

/// A cursor names one exact committed position in a Timeline journal.
public struct TimelineReplayCursor: Codable, Sendable, Equatable {
    public let replayEpoch: UUID
    public let sequence: UInt64

    public init(replayEpoch: UUID, sequence: UInt64) {
        self.replayEpoch = replayEpoch
        self.sequence = sequence
    }
}

/// A committed integrity failure that prevents further writes to a Timeline.
public struct TimelineJournalDiagnostic: Sendable, Equatable, LocalizedError {
    public let timelineID: UUID
    public let validThroughSequence: UInt64
    public let reason: String

    public init(timelineID: UUID, validThroughSequence: UInt64, reason: String) {
        self.timelineID = timelineID
        self.validThroughSequence = validThroughSequence
        self.reason = reason
    }

    public var errorDescription: String? {
        "Timeline \(timelineID.uuidString.lowercased()) is quarantined after sequence \(validThroughSequence): \(reason)"
    }
}

/// Whether a Timeline journal accepts writes.
public enum TimelineJournalAvailability: Sendable, Equatable {
    case writable
    case quarantined(TimelineJournalDiagnostic)
}

/// Errors returned by a Timeline journal.
public enum TimelineJournalError: Error, Sendable, Equatable, LocalizedError {
    case unsupportedFormatVersion(actual: Int, supported: Int)
    case quarantined(String)
    case replayEpochDivergence(expected: UUID, actual: UUID)
    case invalidReplayCursor
    case invalidPayload(String)
    case invalidJournalFileName(String)
    case sequenceExhausted
    case reservedPayload
    case writeFailed(String)
    /// The file no longer has a record that was committed to it.
    case readFailed(String)

    /// The fixed text a client and `gnostic inspect` see for a quarantined
    /// Timeline. It carries no path, frame, or Turn content.
    public static let quarantinedPublicMessage =
        "The Timeline journal is quarantined and read-only. Gnostic admits no new Turn on this Timeline."

    public var errorDescription: String? {
        switch self {
        case let .unsupportedFormatVersion(actual, supported):
            "Timeline journal format version \(actual) is unsupported; this version reads \(supported)"
        case let .quarantined(reason):
            "Timeline journal is read-only because it is quarantined: \(reason)"
        case let .replayEpochDivergence(expected, actual):
            "Timeline replay epoch diverged: expected \(expected.uuidString.lowercased()), found \(actual.uuidString.lowercased())"
        case .invalidReplayCursor:
            "Timeline replay cursor does not name a committed journal position"
        case let .invalidPayload(reason):
            "Timeline journal event is invalid: \(reason)"
        case let .invalidJournalFileName(name):
            "Timeline journal file name is invalid or has an unsupported version: \(name)"
        case .sequenceExhausted:
            "Timeline journal sequence is exhausted"
        case .reservedPayload:
            "Replay epoch markers can only be written by the Timeline journal"
        case let .writeFailed(reason):
            "Timeline journal could not commit the event: \(reason)"
        case let .readFailed(reason):
            "Timeline journal could not read a committed event: \(reason)"
        }
    }
}

/// One serialized writer and replay reader for one owning-Node Timeline.
///
/// The records stay in the file. The journal keeps a ``TimelineJournalIndex`` of
/// them in memory and reads a record again when a caller needs it.
///
/// Opening the journal replays and validates its committed prefix. It changes
/// nothing. The first append of the process truncates a final frame without its
/// commit newline and starts a replay epoch. A complete invalid frame or invalid
/// sequence/epoch quarantines the journal without modifying the file. Every
/// append synchronizes its frame before returning.
public actor TimelineJournal {
    public let timelineID: UUID
    public let fileURL: URL

    private let log: AppendOnlyEventLog<TimelineJournalRecord>
    private var index: TimelineJournalIndex
    private var availability: TimelineJournalAvailability
    /// The replay epoch of this process, or `nil` before its first append.
    private var epoch: UUID?
    /// The uncommitted end that the file had at the open and still has.
    private var incompleteTail: EventLogTail?
    private let onQuarantine: @Sendable (TimelineJournalDiagnostic) -> Void
    private let onFailedRead: @Sendable (_ reason: String) -> Void
    /// Whether a read found a committed record damaged since the journal opened.
    private(set) var hasFailedRead = false

    /// Inspect under the state-folder lock before an append, which cuts an
    /// incomplete last record and starts an epoch. This reads the file only, and
    /// refuses a damaged complete record.
    package static func ambiguousSession(
        fileURL: URL, timelineID: UUID
    ) throws -> (session: TimelineJournalSessionProjection, cursor: TimelineReplayCursor) {
        let log = AppendOnlyEventLog<TimelineJournalRecord>(fileURL: fileURL)
        var validator = Validator(timelineID: timelineID)
        var fields = TimelineJournalFields()
        var cursor: TimelineReplayCursor?
        let tail = try log.walk { envelope, _ in
            let record = envelope.payload
            if let reason = try validator.invalidReason(of: record) {
                throw TimelineJournalError.quarantined(reason)
            }
            fields.add(record)
            cursor = TimelineReplayCursor(replayEpoch: record.replayEpoch, sequence: record.sequence)
            return true
        }
        if let tail, tail.kind == .corrupt { throw TimelineJournalError.readFailed(tail.reason) }
        guard let cursor, let timeline = fields.projection(of: timelineID),
              let session = timeline.latestSession, session.state == .ambiguous, !session.isUnused,
              timeline.runtimeInstanceID == nil || timeline.runtimeInstanceID == session.runtimeInstanceID else {
            throw TimelineJournalError.invalidPayload("No ambiguous used Session on this Timeline.")
        }
        return (session, cursor)
    }

    /// Opens the journal for `timelineID`. It writes nothing.
    ///
    /// - Throws: ``TimelineJournalError/unsupportedFormatVersion(actual:supported:)``
    ///   if a committed event uses a newer storage format, or a file-system
    ///   error if the file cannot be read.
    public init(fileURL: URL, timelineID: UUID) throws {
        try self.init(fileURL: fileURL, timelineID: timelineID) { diagnostic in
            ServeLogging.warn(
                "\(diagnostic.localizedDescription). It stays readable, but it accepts no new Turn.",
                component: "timeline-journal"
            )
        }
    }

    /// - Parameter onQuarantine: Called once, when the journal opens or becomes
    ///   quarantined.
    /// - Parameter onFailedRead: Called once, when a read first finds a committed
    ///   record damaged.
    init(
        fileURL: URL, timelineID: UUID, onQuarantine: @escaping @Sendable (TimelineJournalDiagnostic) -> Void,
        onFailedRead: (@Sendable (_ reason: String) -> Void)? = nil
    ) throws {
        let log = AppendOnlyEventLog<TimelineJournalRecord>(fileURL: fileURL)
        let scan = try Self.scan(log, timelineID: timelineID)
        var index = scan.index
        // No append of this process is in the file, so no Turn in it still runs.
        index.interruptRunningTurn(recordsMayBeMissing: scan.corruption != nil)

        var availability = TimelineJournalAvailability.writable
        if let reason = scan.corruption {
            availability = .quarantined(TimelineJournalDiagnostic(
                timelineID: timelineID, validThroughSequence: index.last?.sequence ?? 0, reason: reason
            ))
        }

        self.timelineID = timelineID
        self.fileURL = fileURL
        self.log = log
        self.index = index
        self.availability = availability
        // A quarantined journal accepts no append, so nothing cuts its file.
        incompleteTail = scan.tail
        self.onQuarantine = onQuarantine
        self.onFailedRead = onFailedRead ?? { reason in
            ServeLogging.warn(
                "A committed record in the journal of Timeline \(timelineID.uuidString.lowercased()) cannot be read: \(reason). "
                    + "Each read that needs it fails.",
                component: "timeline-journal"
            )
        }
        if case let .quarantined(diagnostic) = availability { onQuarantine(diagnostic) }
    }

    /// Reads and validates the committed records of a journal file. It changes nothing.
    ///
    /// - Returns: The index of the valid prefix, why the journal must be
    ///   quarantined, and the unreadable end of the file.
    private static func scan(
        _ log: AppendOnlyEventLog<TimelineJournalRecord>, timelineID: UUID
    ) throws -> (index: TimelineJournalIndex, corruption: String?, tail: EventLogTail?) {
        var index = TimelineJournalIndex()
        var validator = Validator(timelineID: timelineID)
        var invalidReason: String?
        let tail = try log.walk { record, frame in
            invalidReason = try validator.invalidReason(of: record.payload)
            guard invalidReason == nil else { return false }
            index.add(record.payload, at: frame)
            return true
        }
        return (index, invalidReason ?? (tail?.kind == .corrupt ? tail?.reason : nil), tail)
    }

    /// The current write status, including a diagnostic when quarantined.
    public func status() -> TimelineJournalAvailability { availability }

    /// An epoch can close an interrupted Turn in the history index without
    /// supplying evidence that the Runtime finished it.
    fileprivate var confirmsIdle: Bool {
        guard case .writable = availability, !hasFailedRead, index.fields.creation != nil else { return false }
        guard let last = index.turns.last else { return true }
        guard let end = last.end, end.mark.kind == .completed else { return false }
        switch end.outcome {
        case .completed, .cancelled, .endedUnspecified: return true
        case .failed: return index.lastTurnReportedIdle
        case .insertionUnknown, .unavailable: return false
        }
    }

    /// The last committed position, or `nil` when the journal has no record or
    /// a corrupt journal has no valid prefix.
    public func currentCursor() -> TimelineReplayCursor? {
        index.last
    }

    /// The current Timeline fields and Session view, folded from committed events.
    public func timelineProjection() -> TimelineJournalTimelineProjection? {
        index.fields.projection(of: timelineID)
    }

    /// The title and the attachments the Timeline was created with, or `nil`
    /// before its creation record.
    func creation() -> (title: String, attachments: [TimelineJournalWorkspaceAttachment])? {
        index.fields.creation
    }

    /// What a list row reports for the Timeline while no Turn is active. An
    /// ambiguous Session goes before quiescence, which a failed Turn can lack.
    var restingActivity: TimelineActivity? {
        guard case .writable = availability, !hasFailedRead else { return nil }
        if index.fields.projection(of: timelineID)?.latestSession?.state == .ambiguous { return .blocked }
        return confirmsIdle ? .idle : nil
    }

    /// Appends one event after the current committed position.
    ///
    /// The record is synced before it is added to the index or returned to the
    /// caller. Callers must forward or publish the event only
    /// after this method succeeds.
    @discardableResult
    public func append(
        _ payload: TimelineJournalPayload,
        causalSpanID: UUID? = nil
    ) throws -> TimelineJournalRecord {
        guard case .writable = availability else {
            if case let .quarantined(diagnostic) = availability {
                throw TimelineJournalError.quarantined(diagnostic.localizedDescription)
            }
            throw TimelineJournalError.quarantined("journal is not writable")
        }
        guard !Self.isReserved(payload) else { throw TimelineJournalError.reservedPayload }
        if let reason = Self.invalidPayloadReason(payload) {
            throw TimelineJournalError.invalidPayload(reason)
        }
        if case let .acpUpdate(_, update) = payload, update.timelineID != timelineID {
            throw TimelineJournalError.invalidPayload("ACP update names a different Timeline")
        }
        return try commit(payload, in: try startedEpoch(), causalSpanID: causalSpanID)
    }

    /// The replay epoch of this process. The first append starts it, so a process
    /// that only reads writes nothing.
    private func startedEpoch() throws -> UUID {
        if let epoch { return epoch }
        let started = UUID()
        _ = try commit(.replayEpochStarted(
            previousEpoch: index.last?.replayEpoch,
            afterSequence: index.last?.sequence ?? 0
        ), in: started, causalSpanID: nil)
        epoch = started
        return started
    }

    /// Writes the next record at the committed end of the file, or quarantines
    /// the journal.
    private func commit(
        _ payload: TimelineJournalPayload, in epoch: UUID, causalSpanID: UUID?
    ) throws -> TimelineJournalRecord {
        let previousSequence = index.last?.sequence ?? 0
        let record = TimelineJournalRecord(
            timelineID: timelineID,
            replayEpoch: epoch,
            sequence: try Self.nextSequence(after: previousSequence),
            timestamp: Date(),
            causalSpanID: causalSpanID,
            payload: payload
        )
        let frame: Range<UInt64>
        do {
            try cutIncompleteTail()
            frame = try log.append(record, at: index.byteCount)
        } catch {
            let reason = error.localizedDescription
            let diagnostic = TimelineJournalDiagnostic(
                timelineID: timelineID,
                validThroughSequence: previousSequence,
                reason: "append failed: \(reason)"
            )
            availability = .quarantined(diagnostic)
            onQuarantine(diagnostic)
            throw TimelineJournalError.writeFailed(reason)
        }
        index.add(record, at: frame)
        return record
    }

    /// Removes the uncommitted end that the open found. It cuts nothing from a
    /// file whose size changed since then.
    private func cutIncompleteTail() throws {
        guard let tail = incompleteTail else { return }
        let size = try log.byteCount()
        guard size == tail.totalByteCount else {
            throw EventLogError.changedByAnotherWriter(
                expectedByteCount: UInt64(tail.totalByteCount), actualByteCount: size
            )
        }
        try log.truncate(to: tail.validByteCount)
        incompleteTail = nil
    }

    /// Tells the operator once that a committed record is damaged or that the
    /// file cannot be read. An error of the request, such as a wrong cursor, is
    /// not reported.
    func report(_ error: any Error) {
        let reason: String
        switch error {
        case let TimelineJournalError.readFailed(cause): reason = cause
        case is EventLogError, is CocoaError, is POSIXError: reason = error.localizedDescription
        default: return
        }
        guard !hasFailedRead else { return }
        hasFailedRead = true
        onFailedRead(reason)
    }

    private func reportingFailedRead<Value>(_ read: () throws -> Value) throws -> Value {
        do {
            return try read()
        } catch {
            report(error)
            throw error
        }
    }

    // Permission adapters and the shared coordinator may observe the same
    // decision. Commit it once within this journal's serialized writer.
    func recordPermissionDecision(
        correlationID: String, clientTurnID: String, decision: String, approved: Bool,
        toolCallID: String? = nil, optionID: String? = nil, optionKind: String? = nil
    ) throws {
        let payload = TimelineJournalPayload.permissionDecision(
            correlationID: correlationID, clientTurnID: clientTurnID, decision: decision, approved: approved,
            toolCallID: toolCallID, optionID: optionID, optionKind: optionKind
        )
        for location in index.permissionDecisions(matching: correlationID, clientTurnID: clientTurnID) {
            let prior = try reportingFailedRead { try log.committedRecord(at: location).payload }
            guard case .permissionDecision(correlationID, clientTurnID, _, _, _, _, _) = prior else { continue }
            guard prior == payload else {
                throw TimelineJournalError.invalidPayload("Permission decision conflicts with its committed value")
            }
            // A duplicate must still fail closed if the journal was quarantined.
            guard case .writable = availability else {
                throw TimelineJournalError.quarantined("journal is not writable")
            }
            return
        }
        try append(payload)
    }

    /// An earlier admission of one client Turn ID, as the journal has it.
    struct PriorAdmission: Sendable, Equatable {
        let digest: String
        /// `nil` when the journal has no completion of the Turn.
        let outcome: TurnTerminalOutcome?
    }

    /// The last admission of `clientTurnID`, if there is one, and the place that a
    /// new Turn takes in the admission order.
    func admission(of clientTurnID: String) throws -> (prior: PriorAdmission?, nextTurnSequence: Int) {
        try reportingFailedRead { try readAdmission(of: clientTurnID) }
    }

    private func readAdmission(of clientTurnID: String) throws -> (prior: PriorAdmission?, nextTurnSequence: Int) {
        guard let (turn, digest) = try index.lastAdmission(of: clientTurnID, in: log) else {
            return (nil, index.nextTurnSequence)
        }
        var outcome = index.turns[turn].end.flatMap { $0.mark.kind == .completed ? $0.outcome : nil }
        for location in index.lateCompletions(matching: clientTurnID, after: turn) {
            guard case .turnCompleted(clientTurnID, let late, _, _) = try log.committedRecord(at: location).payload else { continue }
            outcome = late
            break
        }
        return (PriorAdmission(digest: digest, outcome: outcome), index.nextTurnSequence)
    }

    /// A reader of the history that is committed now. It works outside this actor,
    /// because later appends change neither its index nor the bytes it names.
    func historyReader(cache: TimelineHistoryCache? = nil) -> TimelineHistoryReader {
        let isQuarantined = if case .quarantined = availability { true } else { false }
        return TimelineHistoryReader(timelineID: timelineID, index: index, log: log, isQuarantined: isQuarantined, cache: cache)
    }

    /// Reads the committed events after `cursor` from the file, in logical append order.
    ///
    /// The result is in memory as a whole, so it can be as large as the journal.
    /// The cursor must name an exact persisted sequence and epoch. This rejects
    /// stale cursors from another replay branch instead of merging them.
    public func replay(after cursor: TimelineReplayCursor? = nil) throws -> [TimelineJournalRecord] {
        try reportingFailedRead { try readRecords(after: cursor) }
    }

    private func readRecords(after cursor: TimelineReplayCursor?) throws -> [TimelineJournalRecord] {
        var records: [TimelineJournalRecord] = []
        guard let cursor else {
            try log.walkCommitted(0..<index.byteCount) { records.append($0) }
            return records
        }
        guard cursor.sequence > 0, let last = index.last, cursor.sequence <= last.sequence else {
            throw TimelineJournalError.invalidReplayCursor
        }
        try log.walkCommitted(0..<index.byteCount) { record in
            if record.sequence == cursor.sequence, record.replayEpoch != cursor.replayEpoch {
                throw TimelineJournalError.replayEpochDivergence(expected: cursor.replayEpoch, actual: record.replayEpoch)
            }
            if record.sequence > cursor.sequence { records.append(record) }
        }
        return records
    }

    /// Checks the records of a journal in order while it opens.
    private struct Validator {
        let timelineID: UUID
        private var previousSequence: UInt64 = 0
        private var previousEpoch: UUID?
        private var seenEpochs: Set<UUID> = []

        init(timelineID: UUID) { self.timelineID = timelineID }

        /// Why `record` cannot follow the records before it, or `nil` when it can.
        ///
        /// The first record must start an epoch without a parent, because an event
        /// needs an epoch before it.
        mutating func invalidReason(of record: TimelineJournalRecord) throws -> String? {
            guard record.formatVersion == TimelineJournalRecord.currentFormatVersion else {
                throw TimelineJournalError.unsupportedFormatVersion(
                    actual: record.formatVersion,
                    supported: TimelineJournalRecord.currentFormatVersion
                )
            }
            guard previousSequence < UInt64.max else { return "sequence is exhausted" }
            guard record.timelineID == timelineID else {
                return "record names Timeline \(record.timelineID.uuidString.lowercased())"
            }
            guard record.sequence == previousSequence + 1 else {
                return "expected sequence \(previousSequence + 1), found \(record.sequence)"
            }

            switch record.payload {
            case let .replayEpochStarted(parentEpoch, afterSequence):
                guard afterSequence == previousSequence,
                      parentEpoch == previousEpoch,
                      seenEpochs.insert(record.replayEpoch).inserted else {
                    return "invalid replay epoch transition at sequence \(record.sequence)"
                }
            default:
                guard previousSequence > 0, record.replayEpoch == previousEpoch else {
                    return "event is outside its replay epoch at sequence \(record.sequence)"
                }
                if let reason = TimelineJournal.invalidPayloadReason(record.payload) {
                    return "\(reason) at sequence \(record.sequence)"
                }
                if case let .acpUpdate(_, update) = record.payload, update.timelineID != timelineID {
                    return "ACP update names a different Timeline at sequence \(record.sequence)"
                }
            }

            previousSequence = record.sequence
            previousEpoch = record.replayEpoch
            return nil
        }
    }

    private static func nextSequence(after sequence: UInt64) throws -> UInt64 {
        guard sequence < UInt64.max else { throw TimelineJournalError.sequenceExhausted }
        return sequence + 1
    }

    private static func isReserved(_ payload: TimelineJournalPayload) -> Bool {
        if case .replayEpochStarted = payload { return true }
        return false
    }

    fileprivate static func invalidPayloadReason(_ payload: TimelineJournalPayload) -> String? {
        switch payload {
        case let .timelineCreated(title, _, attachments):
            if title.isEmpty { return "Timeline title is empty" }
            if !attachments.allSatisfy(isValid) { return "Timeline creation has an invalid Workspace attachment" }
        case let .projectChanged(project):
            do { try project.validate() }
            catch { return "Project change is invalid: \(error.localizedDescription)" }
        case let .timelineRenamed(title):
            if title.isEmpty { return "Timeline title is empty" }
        case let .workspaceAttached(_, uri, scope):
            if !isValid(uri: uri, scope: scope) { return "Workspace attachment has an invalid scope or URI" }
        case let .sessionTransition(sessionID, _, state, _, cwd, unused, operatorAbandoned, dispatchedTurnID):
            if let dispatchedTurnID,
               (try? GnosticWirePayload.canonicalClientTurnID(dispatchedTurnID)) != dispatchedTurnID {
                return "Session transition names an invalid dispatched Turn"
            }
            if operatorAbandoned == true, state != .lost || unused == true {
                return "Operator abandonment requires a lost, used Session"
            }
            if sessionID.isEmpty || cwd.isEmpty { return "Session transition is missing its session ID or cwd" }
        case let .turnAdmitted(clientTurnID, digest, turnSequence, acpVersionTag, prompt, _):
            guard (try? GnosticWirePayload.canonicalClientTurnID(clientTurnID)) == clientTurnID,
                  turnSequence > 0,
                  !acpVersionTag.isEmpty,
                  (try? TurnAdmissionDigest.hex(prompt: prompt, acpVersionTag: acpVersionTag)) == digest else {
                return "Turn admission has an invalid identity, digest, or sequence"
            }
        case let .rawACPUpdate(sessionID, _, _):
            if sessionID.isEmpty { return "ACP update has no session ID" }
        case let .acpUpdate(_, update):
            guard (try? GnosticWirePayload.canonicalClientTurnID(update.clientTurnID)) == update.clientTurnID else {
                return "ACP update has an invalid clientTurnID"
            }
        case let .permissionDecision(correlationID, clientTurnID, _, _, _, _, _):
            guard !correlationID.isEmpty,
                  (try? GnosticWirePayload.canonicalClientTurnID(clientTurnID)) == clientTurnID else {
                return "Permission decision has an invalid correlation or Turn ID"
            }
        case let .turnCompleted(clientTurnID, _, _, reasonCode):
            if (try? GnosticWirePayload.canonicalClientTurnID(clientTurnID)) != clientTurnID {
                return "Turn completion has an invalid clientTurnID"
            }
            if let reasonCode, !isReasonCode(reasonCode) { return "Turn completion has an invalid reason code" }
        case .workspaceDetached, .replayEpochStarted:
            break
        }
        return nil
    }

    /// Whether a completion can hold `code`: at most 64 bytes of ASCII letters,
    /// digits, `.`, `_` and `-`.
    static func isReasonCode(_ code: String) -> Bool {
        (1...64).contains(code.utf8.count) && code.utf8.allSatisfy { byte in
            switch UnicodeScalar(byte) {
            case "a"..."z", "A"..."Z", "0"..."9", ".", "_", "-": true
            default: false
            }
        }
    }

    private static func isValid(_ attachment: TimelineJournalWorkspaceAttachment) -> Bool {
        isValid(
            uri: attachment.uri ?? "",
            scope: attachment.scope
        )
    }

    private static func isValid(uri: String, scope: NodeManifest.AttachmentScope) -> Bool {
        scope != .network || !uri.isEmpty
    }
}

// The bytes of a committed record do not change. A read that does not find them
// means that something else changed the file.
extension AppendOnlyEventLog where Payload == TimelineJournalRecord {
    /// Reads every record of a range of whole committed frames.
    func walkCommitted(_ range: Range<UInt64>, _ body: (TimelineJournalRecord) throws -> Void) throws {
        var end = range.lowerBound
        let tail = try walk(from: range.lowerBound, to: range.upperBound) { record, frame in
            try body(record.payload)
            end = frame.upperBound
            return true
        }
        guard tail == nil, end == range.upperBound else {
            throw TimelineJournalError.readFailed(tail?.reason ?? "the file is too short")
        }
    }

    /// Reads the committed record that the index has at `location`.
    func committedRecord(at location: TimelineJournalIndex.Location) throws -> TimelineJournalRecord {
        var found: TimelineJournalRecord?
        let tail = try walk(from: location.offset) { record, _ in
            found = record.payload
            return false
        }
        guard let found else { throw TimelineJournalError.readFailed(tail?.reason ?? "the file is too short") }
        guard found.sequence == location.cursor.sequence, found.replayEpoch == location.cursor.replayEpoch else {
            throw TimelineJournalError.readFailed("the file has another record in its place")
        }
        return found
    }
}

extension TimelineJournalIndex {
    /// The last admission of `clientTurnID`, read from the file of the index.
    ///
    /// - Returns: The place of the Turn in ``turns`` and its admission digest.
    func lastAdmission(
        of clientTurnID: String, in log: AppendOnlyEventLog<TimelineJournalRecord>
    ) throws -> (turn: Int, digest: String)? {
        for turn in turns(matching: clientTurnID) {
            guard case .turnAdmitted(clientTurnID, let digest, _, _, _, _) = try log.committedRecord(at: turns[turn].admission).payload else {
                continue
            }
            return (turn, digest)
        }
        return nil
    }
}

/// Owns the per-Timeline journal handles for one Node state directory.
///
/// Repeated requests for one Timeline return the same actor, so Timeline
/// operations and Turn updates share one serialized sequence allocator.
public actor TimelineJournalStore {
    public let directoryURL: URL
    private var journals: [UUID: TimelineJournal] = [:]
    private let historyCache = TimelineHistoryCache()
    /// Runs between the choice of a journal handle and the read of a lookup. A
    /// test uses it to order other work into that interval.
    private var lookupPause: (@Sendable (UUID) async -> Void)?

    public init(directoryURL: URL) {
        self.directoryURL = directoryURL
    }

    /// The same Node namespace for live operation and offline recovery.
    package static func nodeDirectory(for nodeID: UUID, in root: URL) -> URL {
        root.appendingPathComponent(nodeID.uuidString.lowercased(), isDirectory: true)
    }

    /// Opens or returns the one journal handle for `timelineID`.
    public func journal(for timelineID: UUID) throws -> TimelineJournal {
        if let existing = journals[timelineID] { return existing }
        let url = Self.fileURL(for: timelineID, in: directoryURL)
        let journal = try TimelineJournal(fileURL: url, timelineID: timelineID)
        journals[timelineID] = journal
        return journal
    }

    /// The handle of a Timeline that has one open or has a journal file, or
    /// `nil`. A caller that only reads uses it.
    ///
    /// - Throws: An error when there is something at the file's place that
    ///   cannot be read.
    func existingJournal(for timelineID: UUID) throws -> TimelineJournal? {
        if let existing = journals[timelineID] { return existing }
        // The event log takes every file it cannot see for a missing one.
        do {
            let path = Self.fileURL(for: timelineID, in: directoryURL).path
            let attributes = try FileManager.default.attributesOfItem(atPath: path)
            if attributes[.type] as? FileAttributeType == .typeDirectory {
                throw TimelineJournalError.readFailed("a folder is in the place of the file")
            }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        }
        return try journal(for: timelineID)
    }

    /// Listing must never create a journal or start a replay epoch.
    func confirmsIdle(for timelineID: UUID) async -> Bool {
        await journals[timelineID]?.confirmsIdle == true
    }

    /// Writes the initial Timeline state only when its journal has no genesis
    /// event. Later configuration changes must use their own journal events.
    public func ensureTimelineCreated(
        timelineID: UUID,
        title: String,
        runtimeInstanceID: UUID?,
        attachments: [NodeManifest.WorkspaceAttachment]
    ) async throws {
        let journal = try journal(for: timelineID)
        if case .quarantined = await journal.status() { return }
        guard await journal.creation() == nil else { return }
        try await journal.append(.timelineCreated(
            title: title,
            runtimeInstanceID: runtimeInstanceID,
            attachments: attachments.map(TimelineJournalWorkspaceAttachment.init)
        ))
    }

    /// Rebuilds the current Timeline projection for every journal in this Node.
    public func timelineProjections() async throws -> [UUID: TimelineJournalTimelineProjection] {
        let identifiers = Set(try timelineIDs()).union(journals.keys)
        var projections: [UUID: TimelineJournalTimelineProjection] = [:]
        for timelineID in identifiers.sorted(by: { $0.uuidString < $1.uuidString }) {
            let journal = try journal(for: timelineID)
            if let projection = await journal.timelineProjection() {
                projections[timelineID] = projection
            }
        }
        return projections
    }

    /// The manifest values of an existing Timeline that changed since the
    /// Timeline was created and that have no effect, because its journal decides.
    ///
    /// A title or an attachment that a client changed is not such a value.
    func ignoredManifestChanges(of timeline: NodeManifest.Timeline) async throws -> [String] {
        let journal = try journal(for: timeline.id)
        guard case .writable = await journal.status(), let current = await journal.timelineProjection(),
              let created = await journal.creation() else { return [] }
        var changes: [String] = []
        if timeline.title != created.title, timeline.title != current.title { changes.append("title") }
        let configured = Self.byWorkspace(timeline.attachments.map(TimelineJournalWorkspaceAttachment.init))
        if configured != Self.byWorkspace(created.attachments),
           configured != Self.byWorkspace(current.attachments) { changes.append("Workspace attachments") }
        return changes
    }

    private static func byWorkspace(
        _ attachments: [TimelineJournalWorkspaceAttachment]
    ) -> [UUID: TimelineJournalWorkspaceAttachment] {
        Dictionary(attachments.map { ($0.workspaceID, $0) }) { _, last in last }
    }

    /// Rebuilds one Timeline projection without opening unrelated journal files.
    public func timelineProjection(for timelineID: UUID) async throws -> TimelineJournalTimelineProjection? {
        let journal = try journal(for: timelineID)
        return await journal.timelineProjection()
    }

    /// Listing must never create a journal or start a replay epoch.
    func restingActivity(for timelineID: UUID) async -> TimelineActivity? {
        await journals[timelineID]?.restingActivity
    }

    /// Folds one history page from the authoritative journal.
    ///
    /// The fold and its file reads run outside this actor and the journal's, so an
    /// append does not wait for them. An append during the fold copies the index once.
    @concurrent
    nonisolated func history(_ request: TimelineHistoryRequest) async throws -> TimelineHistoryPage {
        let journal = try await journal(for: request.timelineID)
        do {
            return try await journal.historyReader(cache: historyCache).page(from: request.anchor, limit: request.limit)
        } catch {
            await journal.report(error)
            throw error
        }
    }

    /// What the journal of a Timeline has of the last admission of `clientTurnID`,
    /// for a retry of that Turn.
    ///
    /// It never creates a file and never writes.
    ///
    /// - Returns: `nil` when the Timeline has no journal file or no such Turn.
    /// - Throws: An error when the journal cannot be read.
    @concurrent
    nonisolated func recordedTurn(_ clientTurnID: String, of timelineID: UUID) async throws -> RecordedTurn? {
        try await lookUp(in: timelineID) { try $0.recordedTurn(clientTurnID) }
    }

    /// Whether the journal of a Timeline has an admission of `clientTurnID`. Like
    /// ``recordedTurn(_:of:)``, it writes nothing.
    @concurrent
    nonisolated func holdsAdmission(_ clientTurnID: String, of timelineID: UUID) async throws -> Bool {
        try await lookUp(in: timelineID) { try $0.holdsAdmission(of: clientTurnID) } == true
    }

    /// Reads the journal of a Timeline. `nil` when there is none.
    @concurrent
    private nonisolated func lookUp<Value: Sendable>(
        in timelineID: UUID, _ read: @Sendable (TimelineHistoryReader) throws -> Value?
    ) async throws -> Value? {
        let opened = try await existingJournal(for: timelineID)
        if let pause = await lookupPause { await pause(timelineID) }
        guard let journal = opened else { return nil }
        do {
            return try await read(journal.historyReader(cache: historyCache))
        } catch {
            await journal.report(error)
            throw error
        }
    }

    func pauseLookups(_ pause: @escaping @Sendable (UUID) async -> Void) { lookupPause = pause }

    /// Lists journal filenames without opening or modifying them.
    public func timelineIDs() throws -> [UUID] {
        guard FileManager.default.fileExists(atPath: directoryURL.path) else { return [] }
        let files = try FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: nil
        )
        var identifiers: [UUID] = []
        for file in files {
            let name = file.lastPathComponent
            guard name.hasPrefix("timeline-"), name.hasSuffix(".jsonl") else { continue }
            guard let timelineID = Self.timelineID(from: file) else {
                throw TimelineJournalError.invalidJournalFileName(name)
            }
            identifiers.append(timelineID)
        }
        return identifiers.sorted { $0.uuidString < $1.uuidString }
    }

    /// Resolves the stable versioned journal filename for one Timeline.
    public static func fileURL(for timelineID: UUID, in directoryURL: URL) -> URL {
        directoryURL.appendingPathComponent(
            "timeline-\(timelineID.uuidString.lowercased())-v1.jsonl",
            isDirectory: false
        )
    }

    private static func timelineID(from url: URL) -> UUID? {
        let prefix = "timeline-"
        let suffix = "-v1.jsonl"
        let name = url.lastPathComponent
        guard name.hasPrefix(prefix), name.hasSuffix(suffix) else { return nil }
        let lower = name.index(name.startIndex, offsetBy: prefix.count)
        let upper = name.index(name.endIndex, offsetBy: -suffix.count)
        guard lower <= upper else { return nil }
        let value = String(name[lower..<upper])
        guard let timelineID = UUID(uuidString: value),
              value == timelineID.uuidString.lowercased() else { return nil }
        return timelineID
    }
}

/// Optional backend capability for journaling ACP updates before the backend
/// forwards them into Gnostic's Turn stream.
public struct TimelineJournalRecorder: RuntimeBackendOptionalCapability, Sendable {
    private let journals: TimelineJournalStore

    public init(journals: TimelineJournalStore) {
        self.journals = journals
    }

    /// Commits one ACP update that is outside an identified Turn.
    public func appendRawACPUpdate(
        timelineID: UUID,
        sessionID: String,
        clientTurnID: String?,
        update: ACPSessionUpdate,
        causalSpanID: UUID? = nil
    ) async throws {
        try await appendRawACPUpdate(
            timelineID: timelineID,
            sessionID: sessionID,
            clientTurnID: clientTurnID,
            receivedUpdate: ReceivedACPUpdate(update),
            causalSpanID: causalSpanID
        )
    }

    /// Commits one ACP update that is outside an identified Turn, exactly as received.
    public func appendRawACPUpdate(
        timelineID: UUID,
        sessionID: String,
        clientTurnID: String?,
        receivedUpdate: ReceivedACPUpdate,
        causalSpanID: UUID? = nil
    ) async throws {
        let journal = try await journals.journal(for: timelineID)
        try await journal.append(
            .rawACPUpdate(sessionID: sessionID, clientTurnID: clientTurnID, update: receivedUpdate),
            causalSpanID: causalSpanID
        )
    }

    /// Commits one turn-correlated ACP update with its Gnostic replay envelope.
    public func appendTurnUpdate(
        sessionID: String,
        update: TurnSessionUpdate,
        causalSpanID: UUID? = nil
    ) async throws {
        let journal = try await journals.journal(for: update.timelineID)
        try await journal.append(
            .acpUpdate(sessionID: sessionID, update: update),
            causalSpanID: causalSpanID
        )
    }

    /// Commits one Session transition to its owning Timeline journal.
    ///
    /// Pass `unused` only while the Session accepted no prompt. Pass
    /// `dispatchedTurnID` before the prompt of that Turn is sent.
    public func appendSessionTransition(
        timelineID: UUID,
        sessionID: String,
        runtimeInstanceID: UUID,
        state: TimelineJournalSessionState,
        projectKind: Project.Kind?,
        cwd: String,
        unused: Bool = false,
        dispatchedTurnID: String? = nil
    ) async throws {
        let journal = try await journals.journal(for: timelineID)
        try await journal.append(.sessionTransition(
            sessionID: sessionID,
            runtimeInstanceID: runtimeInstanceID,
            state: state,
            projectKind: projectKind,
            cwd: cwd,
            unused: unused ? true : nil,
            dispatchedTurnID: dispatchedTurnID
        ))
    }

    /// Commits desired placement and retires the old Session projection.
    public func appendProjectChange(timelineID: UUID, project: Project) async throws {
        let journal = try await journals.journal(for: timelineID)
        try await journal.append(.projectChanged(project: project))
    }

    /// Commits a permission decision before replying to the Runtime.
    public func appendPermissionDecision(
        timelineID: UUID, clientTurnID: String, correlationID: String, decision: String, approved: Bool
    ) async throws {
        let journal = try await journals.journal(for: timelineID)
        try await journal.recordPermissionDecision(
            correlationID: correlationID, clientTurnID: clientTurnID, decision: decision, approved: approved
        )
    }

    /// Commits the decision about `request`, with its tool call and the chosen
    /// option. Both writers of one decision use this, so their records are equal.
    package func appendPermissionDecision(
        _ decision: PermissionDecision, for request: BackendPermissionRequest
    ) async throws {
        let resolution = request.resolution(of: decision)
            ?? PermissionResolution(decision: "unavailable", approved: false, status: .unavailable, option: nil)
        let journal = try await journals.journal(for: request.timelineID)
        try await journal.recordPermissionDecision(
            correlationID: request.correlationID, clientTurnID: request.clientTurnID,
            decision: resolution.decision, approved: resolution.approved, toolCallID: request.runtimeToolCallID,
            optionID: resolution.option?.optionID, optionKind: resolution.option?.kind
        )
    }

    /// Reads desired placement and Session state from the authoritative journal.
    public func timelineProjection(for timelineID: UUID) async throws -> TimelineJournalTimelineProjection? {
        try await journals.timelineProjection(for: timelineID)
    }

    /// Whether the Timeline's journal is read-only, so that it takes no Session.
    public func isQuarantined(_ timelineID: UUID) async throws -> Bool {
        if case .quarantined = try await journals.journal(for: timelineID).status() { return true }
        return false
    }

    /// Reads the latest Session binding from the authoritative Timeline journal.
    public func sessionProjection(for timelineID: UUID) async throws -> TimelineJournalSessionProjection? {
        try await journals.timelineProjection(for: timelineID)?.latestSession
    }
}
