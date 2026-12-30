// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticACPWire
import GnosticProtocol
import Synchronization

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
    /// No Session ID exists yet when a configuration read first asks the
    /// Runtime to open a Session. Hold retries until a transition or refusal.
    case sessionSetup(pending: TimelineJournalSessionSetup?)
    /// `unused` is `true` while the Session accepted no prompt. A record
    /// without it, as in an older journal, counts as used.
    case sessionTransition(
        sessionID: String,
        runtimeInstanceID: UUID,
        state: TimelineJournalSessionState,
        projectKind: Project.Kind?,
        cwd: String,
        unused: Bool? = nil,
        operatorAbandoned: Bool? = nil,
        effectiveOptions: [String: GnosticJSONValue]? = nil
    )
    case turnAdmitted(
        clientTurnID: String,
        admissionDigest: String,
        turnSequence: Int,
        acpVersionTag: String,
        prompt: [ACPContentBlock]
    )
    case acpUpdate(sessionID: String, update: TurnSessionUpdate)
    case rawACPUpdate(sessionID: String, clientTurnID: String?, update: ReceivedACPUpdate)
    case turnCompleted(
        clientTurnID: String,
        outcome: TurnTerminalOutcome,
        messageID: String?
    )
    case permissionDecision(
        correlationID: String,
        clientTurnID: String,
        decision: String,
        approved: Bool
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

/// A configuration request whose outcome the Node has not confirmed.
public enum TimelineJournalSessionSetup: String, Codable, Sendable {
    case open
    case resume
}

/// The Gnostic-owned state recorded when a Runtime Session changes.
public enum TimelineJournalSessionState: String, Codable, Sendable, Equatable {
    case live
    case resumable
    case lost
    case ambiguous
}

/// How the Session projection should treat choices in this single record.
package enum SessionOptionDisposition: String, Codable, Sendable {
    case newSession
    case newSessionOptionsUnavailable
    case verified
    case superseded
    case pendingResume
    case unavailable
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
    // Only the Runtime adapter knows the launch and gateway credentials.
    // Replay cannot make that decision from the original ACP frame alone.
    let sessionOptions: SessionOptionDisposition?

    internal init(
        formatVersion: Int = TimelineJournalRecord.currentFormatVersion,
        timelineID: UUID,
        replayEpoch: UUID,
        sequence: UInt64,
        timestamp: Date,
        causalSpanID: UUID?,
        payload: TimelineJournalPayload,
        sessionOptions: SessionOptionDisposition? = nil
    ) {
        self.formatVersion = formatVersion
        self.timelineID = timelineID
        self.replayEpoch = replayEpoch
        self.sequence = sequence
        self.timestamp = timestamp
        self.causalSpanID = causalSpanID
        self.payload = payload
        self.sessionOptions = sessionOptions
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
    /// Remains true for this binding even if later choices cannot be projected.
    package internal(set) var hasConfigurationEvidence = false
    /// Last observed option IDs and values. Never used to configure a Runtime.
    public internal(set) var effectiveOptions: [String: GnosticJSONValue]?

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

extension TimelineJournalSessionProjection {
    /// Keep only the effective choices. Labels, descriptions, available choices
    /// and arbitrary metadata in a reply have no place in the Session record.
    package static func values(in options: [ACPValue]) -> [String: GnosticJSONValue]? {
        guard let data = try? JSONEncoder().encode(options), data.count <= SessionConfigPage.maximumBytes else { return nil }
        var values: [String: GnosticJSONValue] = [:]
        for option in options {
            guard case let .object(fields) = option, case let .string(id)? = fields["configId"],
                  let selected = fields["currentValue"], values[id] == nil else { return nil }
            values[id] = GnosticJSONValue(acp: selected)
        }
        return TimelineJournal.validOptions(values) ? values : nil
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
    package var pendingSessionSetup: TimelineJournalSessionSetup?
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
/// Opening the journal replays and validates its committed prefix. It
/// truncates only a final frame without its commit newline. A complete invalid
/// frame or invalid sequence/epoch quarantines the journal without modifying
/// the file. Every append synchronizes its frame before returning.
public actor TimelineJournal {
    public let timelineID: UUID
    public let fileURL: URL

    private let log: AppendOnlyEventLog<TimelineJournalRecord>
    private var index: TimelineJournalIndex
    /// Order a synchronous queue handoff against quarantine. Callers must
    /// never wait for a write or perform I/O while holding this lock.
    package final class WriteAdmission: Sendable {
        fileprivate let state: Mutex<TimelineJournalAvailability>

        fileprivate init(_ availability: TimelineJournalAvailability) {
            state = Mutex(availability)
        }

        package var isWritable: Bool { state.withLock { $0 == .writable } }

        package func ifWritable(_ enqueue: () throws -> Void) rethrows -> Bool {
            try state.withLock { status in
                guard case .writable = status else { return false }
                try enqueue()
                return true
            }
        }
    }

    fileprivate let admission: WriteAdmission
    private var availability: TimelineJournalAvailability { admission.state.withLock { $0 } }
    private let onQuarantine: @Sendable (TimelineJournalDiagnostic) -> Void
    private let onFailedRead: @Sendable (_ reason: String) -> Void
    /// Whether a read found a committed record damaged since the journal opened.
    private(set) var hasFailedRead = false

    /// Inspect under the state-folder lock before opening a writer, which
    /// starts an epoch even when the operator's confirmation is stale.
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
        if let tail { throw TimelineJournalError.readFailed(tail.reason) }
        guard let cursor, let timeline = fields.projection(of: timelineID),
              let session = timeline.latestSession, session.state == .ambiguous, !session.isUnused,
              timeline.runtimeInstanceID == nil || timeline.runtimeInstanceID == session.runtimeInstanceID else {
            throw TimelineJournalError.invalidPayload("No ambiguous used Session on this Timeline.")
        }
        return (session, cursor)
    }

    /// Opens the journal for `timelineID` and starts a new replay epoch.
    ///
    /// - Throws: ``TimelineJournalError/unsupportedFormatVersion(actual:supported:)``
    ///   if a committed event uses a newer storage format, or a file-system
    ///   error if a new epoch cannot be committed.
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
        var index = TimelineJournalIndex()
        var validator = Validator(timelineID: timelineID)
        var invalidReason: String?
        let tail = try log.walk { record, frame in
            invalidReason = try validator.invalidReason(of: record.payload)
            guard invalidReason == nil else { return false }
            index.add(record.payload, at: frame)
            return true
        }

        // The committed prefix is validated before any bytes change. An unknown
        // format or corrupt sequence must preserve even its uncommitted suffix.
        var availability = TimelineJournalAvailability.writable
        if let reason = invalidReason ?? (tail?.kind == .corrupt ? tail?.reason : nil) {
            availability = .quarantined(TimelineJournalDiagnostic(
                timelineID: timelineID, validThroughSequence: index.last?.sequence ?? 0, reason: reason
            ))
        } else {
            if let tail { try log.truncate(to: tail.validByteCount) }
            let previous = index.last
            let record = TimelineJournalRecord(
                timelineID: timelineID,
                replayEpoch: UUID(),
                sequence: try Self.nextSequence(after: previous?.sequence ?? 0),
                timestamp: Date(),
                causalSpanID: nil,
                payload: .replayEpochStarted(
                    previousEpoch: previous?.replayEpoch,
                    afterSequence: previous?.sequence ?? 0
                )
            )
            index.add(record, at: try log.append(record, at: index.byteCount))
        }

        self.timelineID = timelineID
        self.fileURL = fileURL
        self.log = log
        self.index = index
        self.admission = WriteAdmission(availability)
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

    /// The last committed position, or `nil` when a corrupt journal has no
    /// valid prefix.
    public func currentCursor() -> TimelineReplayCursor? {
        index.last
    }

    /// The current Timeline fields and Session view, folded from committed events.
    public func timelineProjection() -> TimelineJournalTimelineProjection? {
        index.fields.projection(of: timelineID)
    }

    fileprivate func clearSessionSetup(ifCurrent: @Sendable () -> Bool) throws -> Bool {
        guard ifCurrent() else { return false }
        try append(.sessionSetup(pending: nil))
        return true
    }

    /// The reader discarded the frame, so there is no ACP payload to store.
    /// Read and copy the binding in this actor turn to preserve concurrent use
    /// markers. A Session transition must never clear an unresolved setup.
    fileprivate func discardSessionOptions(sessionID: String, confirmedPriorBinding: Bool) throws {
        guard let timeline = timelineProjection(),
              let session = timeline.latestSession, session.state != .lost,
              session.sessionID.utf8.elementsEqual(sessionID.utf8) else { return }
        if confirmedPriorBinding, timeline.pendingSessionSetup == .open {
            // Invalidate the prior values without declaring setup complete.
            // A crash before the last queued frame must leave the hold intact.
            try append(.sessionSetup(pending: .open), causalSpanID: nil, sessionOptions: .unavailable)
            return
        }
        guard timeline.pendingSessionSetup == nil,
              session.effectiveOptions != nil || !session.hasConfigurationEvidence else { return }
        try append(.sessionTransition(
            sessionID: session.sessionID, runtimeInstanceID: session.runtimeInstanceID, state: session.state,
            projectKind: session.projectKind, cwd: session.cwd, unused: session.isUnused ? true : nil
        ), causalSpanID: nil, sessionOptions: .unavailable)
    }

    /// The title and the attachments the Timeline was created with, or `nil`
    /// before its creation record.
    func creation() -> (title: String, attachments: [TimelineJournalWorkspaceAttachment])? {
        index.fields.creation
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
        try append(payload, causalSpanID: causalSpanID, sessionOptions: nil)
    }

    @discardableResult
    fileprivate func append(
        _ payload: TimelineJournalPayload, causalSpanID: UUID?, sessionOptions: SessionOptionDisposition?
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
        guard let last = index.last else {
            throw TimelineJournalError.quarantined("journal has no replay epoch")
        }

        let record = TimelineJournalRecord(
            timelineID: timelineID,
            replayEpoch: last.replayEpoch,
            sequence: try Self.nextSequence(after: last.sequence),
            timestamp: Date(),
            causalSpanID: causalSpanID,
            payload: payload,
            sessionOptions: sessionOptions
        )
        let frame: Range<UInt64>
        do {
            frame = try log.append(record, at: index.byteCount)
        } catch {
            let reason = error.localizedDescription
            let diagnostic = TimelineJournalDiagnostic(
                timelineID: timelineID,
                validThroughSequence: last.sequence,
                reason: "append failed: \(reason)"
            )
            admission.state.withLock { $0 = .quarantined(diagnostic) }
            onQuarantine(diagnostic)
            throw TimelineJournalError.writeFailed(reason)
        }
        index.add(record, at: frame)
        return record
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
        correlationID: String, clientTurnID: String, decision: String, approved: Bool
    ) throws {
        let payload = TimelineJournalPayload.permissionDecision(
            correlationID: correlationID, clientTurnID: clientTurnID, decision: decision, approved: approved
        )
        for location in index.permissionDecisions(matching: correlationID, clientTurnID: clientTurnID) {
            let prior = try reportingFailedRead { try log.committedRecord(at: location).payload }
            guard case .permissionDecision(correlationID, clientTurnID, _, _) = prior else { continue }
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
        for turn in index.turns(matching: clientTurnID) {
            guard case .turnAdmitted(clientTurnID, let digest, _, _, _) = try log.committedRecord(at: index.turns[turn].admission).payload else {
                continue
            }
            var outcome = index.turns[turn].end.flatMap { $0.mark.kind == .completed ? $0.outcome : nil }
            for location in index.lateCompletions(matching: clientTurnID, after: turn) {
                guard case .turnCompleted(clientTurnID, let late, _) = try log.committedRecord(at: location).payload else { continue }
                outcome = late
                break
            }
            return (PriorAdmission(digest: digest, outcome: outcome), index.nextTurnSequence)
        }
        return (nil, index.nextTurnSequence)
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
        case let .sessionTransition(sessionID, _, state, _, cwd, unused, operatorAbandoned, options):
            if let options, !Self.validOptions(options) { return "Invalid effective Session options" }
            if operatorAbandoned == true, state != .lost || unused == true {
                return "Operator abandonment requires a lost, used Session"
            }
            if sessionID.isEmpty || cwd.isEmpty { return "Session transition is missing its session ID or cwd" }
        case let .turnAdmitted(clientTurnID, digest, turnSequence, acpVersionTag, prompt):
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
        case let .permissionDecision(correlationID, clientTurnID, _, _):
            guard !correlationID.isEmpty,
                  (try? GnosticWirePayload.canonicalClientTurnID(clientTurnID)) == clientTurnID else {
                return "Permission decision has an invalid correlation or Turn ID"
            }
        case let .turnCompleted(clientTurnID, _, _):
            if (try? GnosticWirePayload.canonicalClientTurnID(clientTurnID)) != clientTurnID {
                return "Turn completion has an invalid clientTurnID"
            }
        case .workspaceDetached, .replayEpochStarted, .sessionSetup:
            break
        }
        return nil
    }

    static func validOptions(_ options: [String: GnosticJSONValue]) -> Bool {
        guard options.values.allSatisfy({ value in
            switch value {
            case .boolean, .string: true
            default: false
            }
        }), let data = try? JSONEncoder().encode(options) else { return false }
        return data.count <= SessionConfigPage.maximumBytes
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

/// Owns the per-Timeline journal handles for one Node state directory.
///
/// Repeated requests for one Timeline return the same actor, so Timeline
/// operations and Turn updates share one serialized sequence allocator.
public actor TimelineJournalStore {
    public let directoryURL: URL
    private var journals: [UUID: TimelineJournal] = [:]
    private let historyCache = TimelineHistoryCache()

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
public struct TimelineJournalRecorder: AscendantBackendOptionalCapability, Sendable {
    private let journals: TimelineJournalStore
    private var sessionOptions: SessionOptionDisposition?

    /// Use this copy only for the frame or reply the Runtime adapter checked.
    package func withSessionOptions(_ disposition: SessionOptionDisposition) -> Self {
        var recorder = self
        recorder.sessionOptions = disposition
        return recorder
    }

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
            causalSpanID: causalSpanID, sessionOptions: sessionOptions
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
            causalSpanID: causalSpanID, sessionOptions: sessionOptions
        )
    }

    package func recordSessionSetup(_ pending: TimelineJournalSessionSetup?, for timelineID: UUID) async throws {
        let journal = try await journals.journal(for: timelineID)
        try await journal.append(.sessionSetup(pending: pending))
    }

    /// Admit the clear on the journal actor, immediately before append.
    /// A reader that won admission first keeps the existing hold intact.
    package func clearSessionSetup(
        for timelineID: UUID, ifCurrent: @Sendable () -> Bool
    ) async throws -> Bool {
        let journal = try await journals.journal(for: timelineID)
        return try await journal.clearSessionSetup(ifCurrent: ifCurrent)
    }

    /// Commits one Session transition to its owning Timeline journal.
    ///
    /// Pass `unused` only while the Session accepted no prompt.
    public func appendSessionTransition(
        timelineID: UUID,
        sessionID: String,
        runtimeInstanceID: UUID,
        state: TimelineJournalSessionState,
        projectKind: Project.Kind?,
        cwd: String,
        unused: Bool = false,
        effectiveOptions: [String: GnosticJSONValue]? = nil
    ) async throws {
        let journal = try await journals.journal(for: timelineID)
        try await journal.append(.sessionTransition(
            sessionID: sessionID,
            runtimeInstanceID: runtimeInstanceID,
            state: state,
            projectKind: projectKind,
            cwd: cwd,
            unused: unused ? true : nil,
            effectiveOptions: effectiveOptions
        ), causalSpanID: nil, sessionOptions: sessionOptions)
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

    package func discardSessionOptions(timelineID: UUID, sessionID: String, confirmedPriorBinding: Bool = false) async throws {
        try await journals.journal(for: timelineID).discardSessionOptions(
            sessionID: sessionID, confirmedPriorBinding: confirmedPriorBinding
        )
    }

    /// Reads desired placement and Session state from the authoritative journal.
    public func timelineProjection(for timelineID: UUID) async throws -> TimelineJournalTimelineProjection? {
        try await journals.timelineProjection(for: timelineID)
    }

    package func writeAdmission(for timelineID: UUID) async throws -> TimelineJournal.WriteAdmission {
        try await journals.journal(for: timelineID).admission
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
