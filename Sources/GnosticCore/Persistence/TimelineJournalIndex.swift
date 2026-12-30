// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticACPWire
import GnosticProtocol

/// What a Node keeps in memory of one Timeline journal.
///
/// The journal file holds the prompts, the answers and the tool output. The
/// index holds the current Timeline fields and a small entry of fixed size for
/// each Turn and permission decision, which says where the file has the rest. So
/// the memory of a Node grows with the number of its Turns and not with their
/// text (#882).
///
/// It is a fold of the committed records, so an opened journal and the running
/// one that wrote it have the same index.
struct TimelineJournalIndex: Sendable {
    /// Where the file has one record. The cursor says which record a read must
    /// find there.
    struct Location: Sendable {
        let cursor: TimelineReplayCursor
        /// Where the frame of the record starts in the file.
        let offset: UInt64
    }

    /// One admitted Turn.
    struct Turn: Sendable {
        /// Where the file has the admission record.
        let admission: Location
        fileprivate let identity: UInt64
        /// `nil` while the Turn is running.
        fileprivate(set) var end: End?
    }

    /// How a Turn stopped growing.
    struct End: Sendable {
        let outcome: TurnTerminalOutcome
        let timestamp: Date
        let mark: Mark
        /// Where the records of the Turn end in the file.
        let offset: UInt64
    }

    /// The journal position that fixed a Turn's content.
    ///
    /// The admission alone does not fix it: a journal restored from a copy made
    /// during the Turn has the same admission and less text. An epoch writes each
    /// sequence once, so the admission's epoch with this mark names one content.
    struct Mark: Sendable, Equatable {
        enum Kind: String, Sendable {
            /// The Turn's own completion record.
            case completed = "c"
            /// The last record before the next admission, the next epoch, or the end
            /// of a quarantined journal, which left the Turn without an outcome. A
            /// restarted Node can find more of a quarantined Turn, because a frame
            /// whose sync failed can still be on disk. The mark then differs.
            case interrupted = "i"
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

    /// A record to find again by the identity it names.
    struct Entry: Sendable {
        fileprivate let identity: UInt64
        let location: Location
        /// The number of Turns admitted before the record.
        let turnCount: Int
    }

    /// The last committed position.
    private(set) var last: TimelineReplayCursor?
    /// The length of the committed records in the file.
    private(set) var byteCount: UInt64 = 0
    private(set) var turns: [Turn] = []
    private(set) var fields = TimelineJournalFields()
    /// The next Turn's place in the admission order.
    var nextTurnSequence: Int { max(highestTurnSequence, turns.count) + 1 }

    private var lastTimestamp = Date.distantPast
    private var highestTurnSequence = 0
    /// The client Turn ID of the last Turn while it has no end.
    private var runningTurnID: String?
    /// Retirement can fail a Turn without a Runtime stop. Keep the evidence
    /// for the latest admission only, folding the same records on recovery.
    private(set) var lastTurnReportedIdle = false
    /// Completions that ended no running Turn, such as one written after a restart.
    private var lateCompletions: [Entry] = []
    private var permissionDecisions: [Entry] = []

    /// Adds the next committed record, which `frame` holds in the file.
    mutating func add(_ record: TimelineJournalRecord, at frame: Range<UInt64>) {
        let location = Location(
            cursor: TimelineReplayCursor(replayEpoch: record.replayEpoch, sequence: record.sequence),
            offset: frame.lowerBound
        )
        switch record.payload {
        case let .turnAdmitted(clientTurnID, _, turnSequence, _, _):
            interruptRunningTurn()
            turns.append(Turn(admission: location, identity: Self.identity(clientTurnID), end: nil))
            runningTurnID = clientTurnID
            lastTurnReportedIdle = false
            highestTurnSequence = max(highestTurnSequence, turnSequence)
        case let .acpUpdate(_, update) where update.terminal && update.timelineID == record.timelineID
            && update.clientTurnID == runningTurnID:
            if case let .stateUpdate(state)? = update.update, state.isIdle {
                lastTurnReportedIdle = true
            }
        case let .turnCompleted(clientTurnID, outcome, _):
            if let turn = turns.indices.last, runningTurnID == clientTurnID {
                turns[turn].end = End(
                    outcome: outcome, timestamp: record.timestamp,
                    mark: Mark(.completed, record.sequence), offset: frame.lowerBound
                )
                runningTurnID = nil
            } else {
                lateCompletions.append(Entry(
                    identity: Self.identity(clientTurnID), location: location, turnCount: turns.count
                ))
            }
        case .replayEpochStarted:
            interruptRunningTurn()
        case let .permissionDecision(correlationID, clientTurnID, _, _):
            permissionDecisions.append(Entry(
                identity: Self.identity(correlationID, clientTurnID), location: location, turnCount: turns.count
            ))
        default:
            break
        }
        fields.add(record)
        last = location.cursor
        lastTimestamp = record.timestamp
        byteCount = frame.upperBound
    }

    /// Ends a Turn that can no longer get an outcome.
    ///
    /// One foreground Turn runs at a time, and its outcome is journaled before
    /// the next admission. A Turn that a later admission or epoch follows without
    /// an outcome can therefore never get one, and neither can the last Turn of a
    /// journal that accepts no more records.
    mutating func interruptRunningTurn() {
        guard runningTurnID != nil, let turn = turns.indices.last, let last else { return }
        turns[turn].end = End(
            outcome: .insertionUnknown, timestamp: lastTimestamp,
            mark: Mark(.interrupted, last.sequence), offset: byteCount
        )
        runningTurnID = nil
    }

    // MARK: - Finding records

    // Two identities can have the same hash, so a caller compares the record that
    // it reads with the identity it looks for.

    /// The Turns that can have `clientTurnID`, the last one first.
    func turns(matching clientTurnID: String) -> some Sequence<Int> {
        let identity = Self.identity(clientTurnID)
        return turns.indices.reversed().lazy.filter { turns[$0].identity == identity }
    }

    /// Where the file can have a completion of `clientTurnID` that did not end the
    /// running Turn `turn`, the last one first.
    func lateCompletions(matching clientTurnID: String, after turn: Int) -> some Sequence<Location> {
        let identity = Self.identity(clientTurnID)
        return lateCompletions.reversed().lazy
            .filter { $0.identity == identity && $0.turnCount > turn }.map(\.location)
    }

    /// Where the file can have a decision about this permission, the last one first.
    func permissionDecisions(matching correlationID: String, clientTurnID: String) -> some Sequence<Location> {
        let identity = Self.identity(correlationID, clientTurnID)
        return permissionDecisions.reversed().lazy.filter { $0.identity == identity }.map(\.location)
    }

    /// A hash that is valid in this process only. The index is never stored.
    private static func identity(_ parts: String...) -> UInt64 {
        var hasher = Hasher()
        hasher.combine(parts)
        return UInt64(truncatingIfNeeded: hasher.finalize())
    }
}

/// The Gnostic-owned fields of one Timeline, folded from its records in order.
struct TimelineJournalFields: Sendable {
    /// The title and the attachments the Timeline was created with.
    private(set) var creation: (title: String, attachments: [TimelineJournalWorkspaceAttachment])?

    private var title: String?
    private var runtimeInstanceID: UUID?
    private var attachments: [UUID: TimelineJournalWorkspaceAttachment] = [:]
    private var attachmentOrder: [UUID] = []
    private var createdAt: Date?
    private var updatedAt: Date?
    private var project: Project?
    private var latestSession: TimelineJournalSessionProjection?
    private var pendingSessionSetup: TimelineJournalSessionSetup?
    private var hasLostSession = false
    private var hasAbandonedSession = false
    private var hasReplacedUnusedSession = false
    private var projectChangeRetiredUnusedSession = false

    mutating func add(_ record: TimelineJournalRecord) {
        switch record.payload {
        case let .timelineCreated(createdTitle, runtimeID, initialAttachments):
            if creation == nil { creation = (createdTitle, initialAttachments) }
            title = createdTitle
            runtimeInstanceID = runtimeID
            attachments = initialAttachments.reduce(into: [:]) { result, attachment in
                result[attachment.workspaceID] = attachment
            }
            attachmentOrder = initialAttachments.reduce(into: []) { order, attachment in
                if !order.contains(attachment.workspaceID) { order.append(attachment.workspaceID) }
            }
            createdAt = record.timestamp
            updatedAt = record.timestamp
        case let .sessionSetup(pending):
            pendingSessionSetup = pending
            if pending == .open, record.sessionOptions == .unavailable {
                latestSession?.effectiveOptions = nil
                latestSession?.hasConfigurationEvidence = true
            }
        case let .projectChanged(nextProject):
            pendingSessionSetup = nil
            project = nextProject
            if latestSession?.isUnused == true { projectChangeRetiredUnusedSession = true }
            latestSession = nil
        case let .timelineRenamed(newTitle):
            title = newTitle
            updatedAt = record.timestamp
        case let .workspaceAttached(workspaceID, uri, scope):
            if attachments[workspaceID] == nil { attachmentOrder.append(workspaceID) }
            attachments[workspaceID] = TimelineJournalWorkspaceAttachment(
                workspaceID: workspaceID,
                uri: scope == .local ? nil : uri,
                scope: scope
            )
            updatedAt = record.timestamp
        case let .workspaceDetached(workspaceID):
            attachments.removeValue(forKey: workspaceID)
            attachmentOrder.removeAll { $0 == workspaceID }
            updatedAt = record.timestamp
        case let .sessionTransition(sessionID, runtimeID, state, projectKind, cwd, unused, operatorAbandoned, options):
            pendingSessionSetup = nil
            var effective = options
            var hasConfiguration = options?.isEmpty == false || record.sessionOptions == .unavailable
                || record.sessionOptions == .newSessionOptionsUnavailable
            if state == .lost {
                if operatorAbandoned == true { hasAbandonedSession = true }
                else { hasLostSession = true }
            }
            if let projectKind {
                project = projectKind == .local ? .local(cwd) : .scratch
            }
            let startedAt: Date
            // A replacement may reuse the opaque ID of a retired Session.
            if record.sessionOptions != .newSession, record.sessionOptions != .newSessionOptionsUnavailable,
               let previousSession = latestSession,
               previousSession.runtimeInstanceID == runtimeID, previousSession.state != .lost,
               previousSession.sessionID.utf8.elementsEqual(sessionID.utf8) {
                startedAt = previousSession.startedAt
                hasConfiguration = hasConfiguration || previousSession.hasConfigurationEvidence
                effective = record.sessionOptions == .unavailable ? nil : (options ?? previousSession.effectiveOptions)
            } else {
                if latestSession?.isUnused == true || projectChangeRetiredUnusedSession { hasReplacedUnusedSession = true }
                startedAt = record.timestamp
            }
            latestSession = TimelineJournalSessionProjection(
                sessionID: sessionID,
                runtimeInstanceID: runtimeID,
                state: state,
                projectKind: projectKind,
                cwd: cwd,
                startedAt: startedAt,
                isUnused: unused == true
            )
            latestSession?.hasConfigurationEvidence = hasConfiguration
            latestSession?.effectiveOptions = effective
        case let .rawACPUpdate(id, _, update):
            applyConfiguration(update, sessionID: id, from: record)
        case let .acpUpdate(id, update):
            applyConfiguration(update.receivedUpdate, sessionID: id, from: record)
        default:
            break
        }
        updatedAt = record.timestamp
    }

    private mutating func applyConfiguration(_ update: ReceivedACPUpdate, sessionID: String, from record: TimelineJournalRecord) {
        guard record.sessionOptions != .pendingResume, record.sessionOptions != .superseded,
              update.isConfigurationUpdate, let session = latestSession, session.state != .lost,
              session.sessionID.utf8.elementsEqual(sessionID.utf8) else { return }
        // Older queues could drain a frame under a canonically equivalent ID.
        if let source = update.frameSessionID, !source.utf8.elementsEqual(sessionID.utf8) { return }
        guard case let .configOptionUpdate(config)? = update.update else {
            latestSession?.hasConfigurationEvidence = true
            latestSession?.effectiveOptions = nil
            return
        }
        // A bound advertisement can exceed the projection limit. It still
        // protects setup, but only verified choices can become effective.
        if !config.configOptions.isEmpty { latestSession?.hasConfigurationEvidence = true }
        latestSession?.effectiveOptions = record.sessionOptions == .verified
            ? TimelineJournalSessionProjection.values(in: config.configOptions) : nil
    }

    func projection(of timelineID: UUID) -> TimelineJournalTimelineProjection? {
        guard let title, let createdAt, let updatedAt else { return nil }
        // Preserve the previous values internally so a confirmed refusal
        // can restore them. They are not current while setup is unresolved.
        var visibleSession = latestSession
        if pendingSessionSetup != nil { visibleSession?.effectiveOptions = nil }
        var timeline = TimelineJournalTimelineProjection(
            timelineID: timelineID,
            title: title,
            runtimeInstanceID: runtimeInstanceID,
            attachments: attachmentOrder.compactMap { attachments[$0] },
            createdAt: createdAt,
            updatedAt: updatedAt,
            latestSession: visibleSession,
            project: project,
            hasLostSession: hasLostSession,
            hasAbandonedSession: hasAbandonedSession,
            hasReplacedUnusedSession: hasReplacedUnusedSession
        )
        timeline.pendingSessionSetup = pendingSessionSetup
        return timeline
    }
}
