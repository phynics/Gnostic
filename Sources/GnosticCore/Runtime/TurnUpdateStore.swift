// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticACPWire
import GnosticEventLog
import GnosticProtocol

/// The ledger's classification of one identified Turn admission.
///
/// Only ``new`` may run backend work. Every other case answers the request
/// from the ledger without starting the backend.
internal enum TurnLedgerAdmission: Sendable, Equatable {
    /// The identity was journaled as started. The caller owns the Turn.
    case new
    /// The identity is admitted and has no outcome yet.
    case inFlight
    /// The Turn has a terminal outcome to replay.
    case replay(TurnLedgerOutcome)
    /// The identity was admitted with a different message.
    case conflict
    /// The identity was admitted but its outcome cannot be replayed: no source
    /// has the whole answer of a successful Turn. Without Timeline journals this
    /// also covers a failed recovered Turn and an evicted outcome.
    case unavailable
    /// The identity is new, but the caller reported that another Turn is active
    /// on its Timeline (or an admission for this key is already in progress).
    /// Nothing was admitted or journaled.
    case busy
}

/// A terminal outcome of one identified Turn, as committed in this process.
internal enum TurnLedgerOutcome: Sendable, Equatable {
    case succeeded(text: String)
    case failed(TurnError)
}

/// The outcome retained for one entry. Live outcomes keep the full result for
/// this process; recovered outcomes keep only what the journal stored.
fileprivate enum RetainedOutcome: Sendable, Equatable {
    case live(TurnLedgerOutcome)
    case recovered(TurnJournalOutcome)
}

/// Keeps bounded identified-turn updates for one serve lifetime. It never
/// stores prompt text or tool arguments beyond the bounded update payload.
/// Live events use a bounded best-effort buffer; replay is authoritative recovery.
public actor TurnUpdateStore {
    public enum Error: Swift.Error, Sendable, Equatable, LocalizedError {
        case capacityExceeded

        public var errorDescription: String? {
            "identified turn update retention capacity is full of active turns"
        }
    }

    public struct Event: Codable, Sendable, Equatable {
        public let protocolMajor: Int
        public let timelineID: UUID
        public let clientTurnID: String
        public let update: TurnUpdate

        public init(protocolMajor: Int = GnosticProtocol.currentMajor, timelineID: UUID, clientTurnID: String, update: TurnUpdate) {
            self.protocolMajor = protocolMajor
            self.timelineID = timelineID
            self.clientTurnID = clientTurnID
            self.update = update
        }

        private enum CodingKeys: String, CodingKey { case protocolMajor, timelineID, clientTurnID, update }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(protocolMajor, forKey: .protocolMajor)
            try container.encode(timelineID, forKey: .timelineID)
            try container.encode(try GnosticWirePayload.canonicalClientTurnID(clientTurnID), forKey: .clientTurnID)
            try container.encode(update, forKey: .update)
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            protocolMajor = try GnosticProtocol.decodeMajor(from: container, key: .protocolMajor)
            timelineID = try container.decode(UUID.self, forKey: .timelineID)
            clientTurnID = try GnosticWirePayload.canonicalClientTurnID(
                container.decode(String.self, forKey: .clientTurnID)
            )
            update = try container.decode(TurnUpdate.self, forKey: .update)
        }
    }

    private struct Key: Hashable, Sendable {
        let timelineID: UUID
        let clientTurnID: String
    }

    /// An ID that has passed the wire validator. Internal update producers use
    /// this seam so an impossible validation failure cannot be swallowed.
    internal struct ValidatedClientTurnID: Sendable, Hashable {
        let rawValue: String
    }

    private struct Entry: Sendable {
        var updates: [TurnUpdate]
        var nextSequence: Int
        var bytes: Int
        var terminal: Bool
        var finished: Bool
        var compacted: Bool
        var messageDigest: String?
        /// True when the entry was rebuilt from the journal rather than admitted here.
        var recovered: Bool = false
        var outcome: RetainedOutcome? = nil
        /// The end record of a Turn log without Timeline journals, from its write
        /// until the entry has its outcome. A compaction keeps it.
        var storedEnd: TurnJournalOutcome? = nil
    }

    private let maxEvents: Int
    private let maxBytes: Int
    private let maxEntries: Int
    private let eventBufferCapacity: Int
    /// The journal is compacted once its on-disk size exceeds this bound.
    /// Zero or less disables compaction.
    private let maxJournalBytes: Int
    /// Size left by the last attempt when the journal could not fit the bound.
    private var oversizedJournalBytes: UInt64 = 0
    private(set) var checkpointBuildCount = 0
    private let timelineJournals: TimelineJournalStore?
    private var entries: [Key: Entry] = [:]
    private var entryOrder: [Key] = []
    private var persistingOutcomes: Set<Key> = []
    private var journal: DurableReplayJournal<TurnEventRecord>?
    private let completedCapacity: Int
    private let identityCapacity: Int
    /// Admitted identities and their message digests, bounded by
    /// ``identityCapacity``. A finished identity leaves only when the Timeline
    /// journals can still answer for it, so no identity ever reruns.
    private var identityDigests: [Key: String] = [:]
    /// In-flight durable admissions that have reserved an identity and entry
    /// slot while awaiting the authoritative Timeline journal append.
    private var reservingAdmissions: Set<Key> = []
    /// Identities that the Turn log recovered and no Timeline journal is known to
    /// hold. Nothing else may remember them, so they never leave memory, and they
    /// do not count against ``identityCapacity``.
    private var logOnlyIdentities: Set<Key> = []
    /// Whether the journals were asked which of ``logOnlyIdentities`` they hold.
    private var askedJournalsForLogIdentities = false
    /// The Runtime message identifiers that confirmed prompts bound to their
    /// Turns, kept until the Turn's outcome is journaled.
    private var boundMessageIDs: [Key: String] = [:]
    /// The backends' own final updates, kept until the Turn's end record is stored.
    private var heldFinalUpdates: [Key: RuntimeBackendUpdate] = [:]

    internal var retainedStateCounts: (entries: Int, bytes: Int) {
        (entries.count, entries.values.reduce(0) { $0 + $1.bytes })
    }

    /// Identity and outcome counts for the Turn ledger. `retired` counts
    /// admitted identities whose entry was evicted.
    internal var retainedIdentityCounts: (identities: Int, outcomes: Int, retired: Int, outcomeBytes: Int) {
        var outcomes = 0
        var bytes = 0
        for entry in entries.values {
            guard let outcome = entry.outcome else { continue }
            outcomes += 1
            bytes += Self.outcomeBytes(outcome)
        }
        let retired = identityDigests.keys.reduce(0) { $0 + (entries[$1] == nil ? 1 : 0) }
        return (identityDigests.count, outcomes, retired, bytes)
    }

    /// The configured bounds for admitted identities and retained outcomes.
    internal var admissionCapacities: (identities: Int, completed: Int) {
        (identityCapacity, completedCapacity)
    }
    internal var requiresDurableTimelineAdmission: Bool { timelineJournals != nil }
    private let eventStream: AsyncStream<Event>
    private let eventContinuation: AsyncStream<Event>.Continuation

    public init(
        maxEvents: Int = 1_024,
        maxBytes: Int = 1_048_576,
        maxEntries: Int = 256,
        eventBufferCapacity: Int = 256,
        maxJournalBytes: Int = TurnUpdateStore.defaultMaxJournalBytes,
        completedCapacity: Int = 256,
        identityCapacity: Int = TurnUpdateStore.defaultIdentityCapacity,
        timelineJournals: TimelineJournalStore? = nil
    ) {
        // Compacted replay needs room for both a snapshot and the newest (often
        // terminal) update.
        self.maxEvents = max(2, maxEvents)
        self.maxBytes = max(256, maxBytes)
        self.maxEntries = max(1, maxEntries)
        self.eventBufferCapacity = max(1, eventBufferCapacity)
        self.maxJournalBytes = max(0, maxJournalBytes)
        self.timelineJournals = timelineJournals
        self.completedCapacity = max(1, completedCapacity)
        self.identityCapacity = max(1, identityCapacity)
        (eventStream, eventContinuation) = AsyncStream<Event>.makeStream(
            bufferingPolicy: .bufferingNewest(self.eventBufferCapacity)
        )
    }

    /// The default on-disk bound for the durable Turn event log.
    public static let defaultMaxJournalBytes = 4 * 1_048_576

    /// The default bound on identities held in memory. Without Timeline
    /// journals it also bounds the Turns of one serve lifetime.
    public static let defaultIdentityCapacity = 1_024

    /// The most assistant text a journaled outcome keeps. It matches the
    /// bounded update payload, so a longer outcome replays as unavailable.
    private static let maxJournaledTextBytes = 800

    /// The most memory finished outcomes use together: 64 results of the
    /// largest size.
    static let maxCompletedBytes = 64 * GnosticWirePayload.maximumTurnResultTextBytes
    /// The most text one update holds. Longer assistant text continues in the
    /// next update, so this bounds an update and not the text a client receives.
    private static let maxAssistantTextBytes = 800
    /// Ends text that retention cut, so a client can tell it is incomplete.
    private static let truncationMarker = TurnUpdate.truncationMarker

    func events() -> AsyncStream<Event> { eventStream }

    func finish() {
        eventContinuation.finish()
    }

    /// Enables durable journaling at `url` and rebuilds retained turns from the
    /// records already on disk.
    ///
    /// Call before the first `start`. Recovery replays the bounded updates that
    /// were journaled, so a restarted process sees the same replay ledger.
    public func enableDurability(at url: URL) throws {
        let candidate = DurableReplayJournal<TurnEventRecord>(fileURL: url)
        try candidate.recover { try applyJournalRecord($0) }
        // No Turn from an earlier process still runs, so none may hold an
        // active slot. Each entry is recovered, also one whose start record the
        // log lost.
        for key in entries.keys {
            entries[key]?.finished = true
            entries[key]?.recovered = true
        }
        rebuildTerminalUpdates()
        journal = candidate
        oversizedJournalBytes = 0
        compactJournalIfNeeded()
    }

    private func applyJournalRecord(_ record: TurnEventRecord) throws {
        let clientTurnID = ValidatedClientTurnID(rawValue: record.clientTurnID)
        let key = Key(timelineID: record.timelineID, clientTurnID: record.clientTurnID)
        if entries[key] == nil, entries.count >= maxEntries, let oldest = entryOrder.first {
            // Recovery keeps the newest Turns, and none of them is running.
            entries[oldest]?.finished = true
        }
        do {
            switch record.event {
            case .started(let messageDigest):
                recoverIdentity(key, messageDigest: messageDigest)
                guard entries[key] == nil else { return }
                try insert(key: key, timelineID: record.timelineID, messageDigest: messageDigest, recovered: true)
            case .update(let update):
                try applyRecoveredUpdate(timelineID: record.timelineID, clientTurnID: clientTurnID, update: update)
            case .finished:
                finish(timelineID: record.timelineID, clientTurnID: clientTurnID)
            case .outcome(let outcome):
                applyRecoveredOutcome(key, outcome)
            case .checkpoint(let snapshot):
                try applyCheckpoint(snapshot, timelineID: record.timelineID, clientTurnID: clientTurnID)
            }
        } catch Error.capacityExceeded {
            // The journal outgrew the live retention bound. This is a
            // deterministic skip, not a recovery failure: the journal may
            // legitimately hold more than the live bound. Every other error
            // surfaces to `enableDurability` so silent partial recovery cannot
            // be reported as success.
        }
    }

    /// Restores an admitted identity's digest. Recovery records identities even
    /// when their entries are skipped, so a skipped Turn still never reruns.
    private func recoverIdentity(_ key: Key, messageDigest: String?) {
        guard let messageDigest, identityDigests[key] == nil else { return }
        if timelineJournals == nil {
            guard makeRoomForIdentity(key) else { return }
        } else {
            logOnlyIdentities.insert(key)
        }
        identityDigests[key] = messageDigest
    }

    /// Whether one more identity fits, after dropping finished ones.
    ///
    /// The Timeline journal records every admission, and ``admit(timelineID:clientTurnID:message:admitNew:)``
    /// reads it for an identity it doesn't hold. So only an identity that a
    /// journal holds is dropped. Without journals nothing else remembers an
    /// identity, so none is dropped and the bound is final.
    private func makeRoomForIdentity(_ incoming: Key) -> Bool {
        let reserved = reservingAdmissions.subtracting([incoming]).count
        func isFull() -> Bool { identityDigests.count - logOnlyIdentities.count + reserved >= identityCapacity }
        guard isFull() else { return true }
        guard timelineJournals != nil else { return false }
        for key in identityDigests.keys where entries[key] == nil && !logOnlyIdentities.contains(key) {
            identityDigests.removeValue(forKey: key)
            if !isFull() { return true }
        }
        while let oldest = entryOrder.first(where: {
            entries[$0]?.finished == true && identityDigests[$0] != nil && !logOnlyIdentities.contains($0)
        }) {
            entryOrder.removeAll { $0 == oldest }
            entries.removeValue(forKey: oldest)
            identityDigests.removeValue(forKey: oldest)
            if !isFull() { return true }
        }
        return false
    }

    /// Asks the journals once, when the identities of the Turn log fill the bound,
    /// which of them they hold. Such an identity can then leave memory. A failed
    /// read keeps the identity.
    private func confirmLogIdentities(in journals: TimelineJournalStore) async {
        guard !askedJournalsForLogIdentities, identityDigests.count >= identityCapacity else { return }
        askedJournalsForLogIdentities = true
        for key in logOnlyIdentities {
            guard (try? await journals.holdsAdmission(key.clientTurnID, of: key.timelineID)) == true else { continue }
            logOnlyIdentities.remove(key)
        }
    }

    private func applyRecoveredOutcome(_ key: Key, _ outcome: TurnJournalOutcome) {
        guard var entry = entries[key] else { return }
        entry.outcome = .recovered(outcome)
        entry.terminal = true
        entry.finished = true
        entries[key] = entry
    }

    /// The sequence of a rebuilt terminal update. A client can have seen live
    /// updates that the log lost, so the next free number of the log is not safe.
    /// Live numbers count from 1 and nothing follows this update.
    private static let rebuiltTerminalSequence = Int(Int32.max)

    /// Rebuilds the last update of each Turn whose log has the outcome but not that
    /// update, because its write failed. The log keeps the reason of a failure only
    /// for `insertionUnknown`. Any other failure replays as `replayUnavailable`.
    /// A lost answer is not sent as a new text update, because a client can have shown
    /// it already. The last update carries its text, up to the 800 bytes that the log keeps.
    private func rebuildTerminalUpdates() {
        for (key, var entry) in entries {
            guard case let .recovered(journaled)? = entry.outcome,
                  !entry.updates.contains(where: \.terminal) else { continue }
            let outcome: TurnLedgerOutcome = if journaled.succeeded {
                .succeeded(text: journaled.text ?? "")
            } else if case let .replay(known) = Self.admission(for: entry, key: key) {
                known
            } else {
                .failed(.replayUnavailable(timelineID: key.timelineID, clientTurnID: key.clientTurnID))
            }
            let update = Self.terminalUpdate(for: outcome, sequence: Self.rebuiltTerminalSequence)
            apply(Self.bounded(update, maxBytes: min(maxBytes / 2, 1_200)), into: &entry)
            entries[key] = entry
        }
        evictIfNeeded()
    }

    private func journalRecord(_ record: TurnEventRecord) throws {
        try journal?.append(record)
        compactJournalIfNeeded()
    }

    /// When the retained ledger itself exceeds the trigger, wait for a quarter
    /// of that size in new records before building it again. This amortizes the
    /// full encoding over journal growth and bounds the extra tail to a quarter
    /// of the previous size plus the record that crosses the threshold.
    private func compactJournalIfNeeded() {
        guard let journal, maxJournalBytes > 0 else { return }
        guard let currentBytes = try? journal.byteCount(),
              currentBytes > UInt64(maxJournalBytes),
              currentBytes >= oversizedJournalBytes,
              currentBytes - oversizedJournalBytes >= oversizedJournalBytes / 4
        else { return }
        // A skipped or failed rewrite leaves the original append log intact.
        // Charge the build even then, so the next small append won't retry it.
        oversizedJournalBytes = currentBytes
        checkpointBuildCount += 1
        let records = checkpointRecords()
        guard !records.isEmpty, let projectedBytes = Self.encodedSize(records),
              UInt64(projectedBytes) < currentBytes,
              (try? journal.replaceAll(with: records)) != nil
        else { return }
        oversizedJournalBytes = projectedBytes > maxJournalBytes ? UInt64(projectedBytes) : 0
    }

    /// One checkpoint per retained Turn, in retention order, preceded by a
    /// started/finished pair for each retired identity. The pair keeps the
    /// identity's digest across compaction without retaining any state for it.
    private func checkpointRecords() -> [TurnEventRecord] {
        var records: [TurnEventRecord] = []
        for (key, digest) in identityDigests where entries[key] == nil {
            records.append(TurnEventRecord(
                timelineID: key.timelineID,
                clientTurnID: key.clientTurnID,
                event: .started(messageDigest: digest)
            ))
            records.append(TurnEventRecord(
                timelineID: key.timelineID,
                clientTurnID: key.clientTurnID,
                event: .finished
            ))
        }
        records += entryOrder.compactMap { key in
            guard let entry = entries[key] else { return nil }
            return TurnEventRecord(
                timelineID: key.timelineID,
                clientTurnID: key.clientTurnID,
                event: .checkpoint(TurnJournalCheckpoint(
                    messageDigest: entry.messageDigest,
                    nextSequence: entry.nextSequence,
                    updates: entry.updates.map(\.forTurnLog),
                    compacted: entry.compacted,
                    terminal: entry.terminal,
                    finished: entry.finished,
                    outcome: Self.journaledOutcome(entry.outcome) ?? entry.storedEnd
                ))
            )
        }
        return records
    }

    /// Replaces one retained Turn's state with a compaction checkpoint.
    private func applyCheckpoint(
        _ snapshot: TurnJournalCheckpoint,
        timelineID: UUID,
        clientTurnID: ValidatedClientTurnID
    ) throws {
        let key = Key(timelineID: timelineID, clientTurnID: clientTurnID.rawValue)
        recoverIdentity(key, messageDigest: snapshot.messageDigest)
        if entries[key] == nil {
            let reserved = reservingAdmissions.count
            guard activeEntryCount + reserved < maxEntries else { throw Error.capacityExceeded }
            evictFinishedEntriesIfNeeded(for: key, reservedSlots: reserved)
            guard entries.count + reserved < maxEntries else { throw Error.capacityExceeded }
        }
        var entry = Entry(
            updates: snapshot.updates,
            nextSequence: snapshot.nextSequence,
            bytes: snapshot.updates.reduce(0) { $0 + Self.encodedSize($1) },
            terminal: snapshot.terminal,
            finished: snapshot.finished,
            compacted: snapshot.compacted,
            messageDigest: snapshot.messageDigest,
            recovered: true,
            outcome: snapshot.outcome.map { RetainedOutcome.recovered($0) }
        )
        // The store that wrote the checkpoint can have had a larger budget.
        compactIfNeeded(&entry)
        entries[key] = entry
        touch(key)
        evictIfNeeded()
    }

    public func start(timelineID: UUID, clientTurnID: String, message: String? = nil) throws {
        let validated = try validatedClientTurnID(clientTurnID)
        try start(timelineID: timelineID, clientTurnID: validated, message: message)
    }

    internal func validatedClientTurnID(_ value: String) throws -> ValidatedClientTurnID {
        ValidatedClientTurnID(rawValue: try GnosticWirePayload.canonicalClientTurnID(value))
    }

    internal func start(timelineID: UUID, clientTurnID: ValidatedClientTurnID, message: String? = nil) throws {
        try start(timelineID: timelineID, clientTurnID: clientTurnID, messageDigest: message.map { Self.messageDigest($0) })
    }

    internal func start(timelineID: UUID, clientTurnID: ValidatedClientTurnID, messageDigest: String?) throws {
        let key = Key(timelineID: timelineID, clientTurnID: clientTurnID.rawValue)
        guard !reservingAdmissions.contains(key) else { throw Error.capacityExceeded }
        guard entries[key] == nil else { return }
        // An admitted identity without an entry was evicted, with its outcome. An
        // entry for it would answer in place of the Turn, so none is opened.
        if identityDigests[key] != nil {
            guard messageDigest != nil else { throw Error.capacityExceeded }
            return
        }
        try insert(key: key, timelineID: timelineID, messageDigest: messageDigest, recovered: false)
    }

    /// Opens an entry for a Turn that has none.
    ///
    /// - Returns: Whether the entry is new.
    internal func startIfNeeded(timelineID: UUID, clientTurnID: ValidatedClientTurnID) throws -> Bool {
        let isNew = entries[Key(timelineID: timelineID, clientTurnID: clientTurnID.rawValue)] == nil
        try start(timelineID: timelineID, clientTurnID: clientTurnID)
        return isNew
    }

    /// Admits one identified Turn, or classifies a retry against the ledger.
    ///
    /// ``TurnLedgerAdmission/new`` means the identity was journaled as started and the
    /// caller may run the backend. Every other case answers the request without
    /// running the backend, so an admitted identity never reruns.
    ///
    /// A live entry of this process answers first, then the Timeline journal, and
    /// then an entry recovered from the Turn log. A journal that cannot be read
    /// is an error, and admits nothing.
    ///
    /// - Parameter admitNew: Whether the Timeline can take a new Turn. When it
    ///   cannot, a request for an identity the ledger does not know is answered
    ///   ``TurnLedgerAdmission/busy`` without admitting or journaling it. A retry
    ///   of a known identity is classified as usual, because it never starts a
    ///   second Turn.
    /// - Parameter recordsDispatch: Whether the backend that runs a new Turn
    ///   stores a dispatch record before it sends the prompt.
    internal func admit(
        timelineID: UUID,
        clientTurnID: ValidatedClientTurnID,
        message: String,
        admitNew: Bool = true,
        recordsDispatch: Bool = false
    ) async throws -> TurnLedgerAdmission {
        let key = Key(timelineID: timelineID, clientTurnID: clientTurnID.rawValue)
        let digest = Self.messageDigest(message)
        if let answer = admissionFromMemory(key, digest: digest) { return answer }
        if let timelineJournals {
            if let answer = try await recordedAdmission(key, digest: digest, in: timelineJournals) { return answer }
            let journal = try await timelineJournals.journal(for: timelineID)
            let (prior, nextTurnSequence) = try await journal.admission(of: key.clientTurnID)
            // Committed since the lookup above.
            if prior != nil {
                return try await recordedAdmission(key, digest: digest, in: timelineJournals) ?? .unavailable
            }
            await confirmLogIdentities(in: timelineJournals)
            // The journal calls let other work run, so look at memory again.
            if let answer = admissionFromMemory(key, digest: digest) { return answer }
            guard entries[key] == nil, identityDigests[key] == nil else { return .unavailable }
            guard admitNew else { return .busy }
            // Reserve identity and entry capacity before committing admission
            // to the authoritative Timeline journal so a definite capacity
            // rejection never records a phantom turnAdmitted or races another
            // Timeline across the await boundary (#785).
            guard hasCapacityForNewAdmission(key) else { throw Error.capacityExceeded }
            reservingAdmissions.insert(key)
            defer { reservingAdmissions.remove(key) }
            try await journal.append(.turnAdmitted(
                clientTurnID: key.clientTurnID,
                admissionDigest: digest,
                turnSequence: nextTurnSequence,
                acpVersionTag: ACPv2Protocol.versionTag,
                prompt: Self.timelineAdmissionPrompt(message),
                recordsDispatch: recordsDispatch ? true : nil
            ))
            reservingAdmissions.remove(key)
            do {
                try insert(key: key, timelineID: timelineID, messageDigest: digest, recovered: false)
            } catch {
                // The Timeline journal holds the admission, but this Turn never
                // starts and its prompt is never sent (#840). If this write fails
                // too, the original error is still the one to report.
                _ = try? await journal.append(.turnCompleted(
                    clientTurnID: key.clientTurnID, outcome: .failed, messageID: nil
                ))
                throw error
            }
            return .new
        }
        guard admitNew else { return .busy }
        try insert(key: key, timelineID: timelineID, messageDigest: digest, recovered: false)
        return .new
    }

    /// What memory alone answers for an admission. `nil` when the identity is
    /// new, or when the Timeline journal decides. With journals, only a live
    /// entry of this process answers before them.
    private func admissionFromMemory(_ key: Key, digest: String) -> TurnLedgerAdmission? {
        if timelineJournals == nil || entries[key]?.recovered == false,
           let answer = Self.admission(
               from: entries[key], admitted: identityDigests[key], key: key, digest: digest
           ) {
            return answer
        }
        return reservingAdmissions.contains(key) ? .busy : nil
    }

    /// The answer of an identity and its entry, or `nil` when there is neither.
    private static func admission(
        from entry: Entry?, admitted: String?, key: Key, digest: String
    ) -> TurnLedgerAdmission? {
        if let admitted, admitted != digest { return .conflict }
        guard let entry else { return admitted == nil ? nil : .unavailable }
        // An entry without an admitted identity came from a non-admitted path,
        // or the Turn log lost its start record. Admission never adopts it, so
        // it fails closed.
        guard admitted != nil else { return .unavailable }
        return admission(for: entry, key: key)
    }

    /// The answer of the Timeline journal, or else of what the Turn log
    /// recovered, for an identity without a live entry. `nil` when the identity
    /// is new.
    private func recordedAdmission(
        _ key: Key, digest: String, in journals: TimelineJournalStore
    ) async throws -> TurnLedgerAdmission? {
        // Another Turn can take the recovered entry out of memory during the read.
        let admittedBefore = identityDigests[key]
        let entryBefore = entries[key]
        let recorded = try await journals.recordedTurn(key.clientTurnID, of: key.timelineID)
        // The read let other work run, so memory can have a live entry now.
        if let answer = admissionFromMemory(key, digest: digest) { return answer }
        let admitted = identityDigests[key] ?? admittedBefore
        let entry = entries[key] ?? entryBefore
        if let recorded {
            return Self.admission(
                for: recorded, key: key, digest: digest, logged: admitted == digest ? entry?.outcome : nil
            )
        }
        return Self.admission(from: entry, admitted: admitted, key: key, digest: digest)
    }

    /// The answer to a retry of a Turn that the Timeline journal has. A Turn with
    /// no end, or one recorded `insertionUnknown`, may or may not have been
    /// inserted. It is never dispatched again.
    ///
    /// - Parameter logged: The outcome that the Turn log recovered, if any.
    private static func admission(
        for recorded: RecordedTurn, key: Key, digest: String, logged: RetainedOutcome?
    ) -> TurnLedgerAdmission {
        guard recorded.admissionDigest == digest else { return .conflict }
        switch recorded.end {
        case .running:
            return .inFlight
        case .ended(.unavailable):
            return .unavailable
        case .interrupted, .ended(.insertionUnknown), .ended(.cancelled), .ended(.failed):
            return failure(of: recorded.end, reasonCode: recorded.reasonCode, key: key)
                .map { .replay(.failed($0)) } ?? .unavailable
        case .ended(.completed), .ended(.endedUnspecified):
            if let text = recorded.assistantText {
                return .replay(retainedOutcome(.succeeded(text: text)))
            }
            // A backend can end a Turn without journaling an update. The Turn log
            // then has the answer, unless it cut it.
            if case let .recovered(outcome)? = logged, outcome.succeeded, !outcome.truncated, let text = outcome.text {
                return .replay(.succeeded(text: text))
            }
            return .unavailable
        }
    }

    /// The error of a recorded end, or `nil` when the Turn runs or completed.
    private static func failure(of end: RecordedTurn.End, reasonCode: String?, key: Key) -> TurnError? {
        let timelineID = key.timelineID
        let clientTurnID = key.clientTurnID
        return switch end {
        case .running, .ended(.completed), .ended(.endedUnspecified):
            nil
        case .interrupted, .ended(.insertionUnknown):
            .insertionUnknown(timelineID: timelineID, clientTurnID: clientTurnID)
        case .ended(.cancelled):
            .cancelled(timelineID: timelineID, clientTurnID: clientTurnID)
        case .ended(.failed):
            // A record without a code, and the code of `failed` itself, are the
            // plain failure.
            if let reasonCode, reasonCode != "turnFailed" {
                .terminal(
                    timelineID: timelineID, clientTurnID: clientTurnID, code: reasonCode,
                    detail: "The Turn failed.", retryable: false
                )
            } else {
                .failed(timelineID: timelineID, clientTurnID: clientTurnID, detail: "The Turn failed.")
            }
        case .ended(.unavailable):
            .replayUnavailable(timelineID: timelineID, clientTurnID: clientTurnID)
        }
    }

    /// Binds an admitted Turn to the Runtime's message identifier. The outcome
    /// record carries it. An identifier for a Turn that already ended is ignored.
    internal func bindMessageID(timelineID: UUID, clientTurnID: ValidatedClientTurnID, messageID: String) {
        let key = Key(timelineID: timelineID, clientTurnID: clientTurnID.rawValue)
        guard entries[key]?.outcome == nil else { return }
        boundMessageIDs[key] = messageID
    }

    /// Keeps a backend's final update until ``recordOutcome(timelineID:clientTurnID:outcome:)``
    /// has stored the Turn's end record. Nothing is written or published here. The
    /// first held update of a Turn wins, and a Turn with an outcome takes none.
    func holdFinalUpdate(timelineID: UUID, clientTurnID: ValidatedClientTurnID, _ update: RuntimeBackendUpdate) {
        let key = Key(timelineID: timelineID, clientTurnID: clientTurnID.rawValue)
        guard let entry = entries[key], entry.outcome == nil, heldFinalUpdates[key] == nil else { return }
        heldFinalUpdates[key] = update
    }

    /// Insertion and a terminal completion together confirm settlement even
    /// if another Timeline retired the backend while updates were draining.
    func hasBoundCompletion(timelineID: UUID, clientTurnID: ValidatedClientTurnID) -> Bool {
        let key = Key(timelineID: timelineID, clientTurnID: clientTurnID.rawValue)
        return boundMessageIDs[key] != nil && heldFinalUpdates[key]?.kind == .completion
    }

    /// Records the terminal outcome of one admitted Turn and appends the
    /// bounded terminal update it replays as. The outcome is the replay record:
    /// a restarted node answers the same identity from it.
    ///
    /// This is the one ledger call the runtime makes to terminalize a Turn. Only the
    /// journal's end record ends a Turn, so that record comes first, then the release
    /// of the Timeline, then the outcome record of the Turn log, and then the final
    /// update. A reader of the final update thus finds the Timeline free. The append
    /// is idempotent because ``append`` returns the retained terminal update once an
    /// entry holds one, so a Turn never gets two.
    ///
    /// Without Timeline journals, the outcome record of the Turn log is the end record,
    /// so it comes before the release.
    ///
    /// - Parameter releaseTimeline: Runs after the end record is stored, or has failed,
    ///   and before the final update. The entry has no outcome while it runs, so an
    ///   identical retry still joins the Turn.
    /// - Throws: ``TurnError/insertionUnknown(timelineID:clientTurnID:)`` when the end
    ///   record cannot be stored. The Turn then ends with that outcome. A Turn that
    ///   failed already keeps its own error when only its outcome record fails.
    internal func recordOutcome(
        timelineID: UUID,
        clientTurnID: ValidatedClientTurnID,
        outcome: TurnLedgerOutcome,
        releaseTimeline: @Sendable () async -> Void = {}
    ) async throws {
        let key = Key(timelineID: timelineID, clientTurnID: clientTurnID.rawValue)
        guard entries[key]?.outcome == nil,
              persistingOutcomes.insert(key).inserted else { return }
        defer {
            persistingOutcomes.remove(key)
            boundMessageIDs.removeValue(forKey: key)
            heldFinalUpdates.removeValue(forKey: key)
        }
        var retryAnswer = outcome
        var unstoredEnd: TurnError?
        if let timelineJournals {
            do {
                let journal = try await timelineJournals.journal(for: timelineID)
                let reasonCode = endReasonCode(of: outcome, key: key)
                try await journal.append(.turnCompleted(
                    clientTurnID: clientTurnID.rawValue,
                    outcome: Self.timelineOutcome(outcome, endedUnspecified: endedUnspecified(key)),
                    messageID: boundMessageIDs[key],
                    reasonCode: reasonCode
                ))
                retryAnswer = Self.retryAnswer(to: outcome, recordedReason: reasonCode, key: key)
            } catch {
                // No reader may take the Turn for ended as the backend said, because
                // history cannot say so (ADR 0021). An observer still needs an end.
                unstoredEnd = .insertionUnknown(timelineID: timelineID, clientTurnID: key.clientTurnID)
            }
        } else {
            unstoredEnd = storeLogEnd(of: key, outcome)
        }
        await releaseTimeline()
        if let unstoredEnd {
            heldFinalUpdates.removeValue(forKey: key)
            publishOutcome(timelineID: timelineID, clientTurnID: clientTurnID, outcome: .failed(unstoredEnd))
            throw unstoredEnd
        }
        publishOutcome(timelineID: timelineID, clientTurnID: clientTurnID, outcome: outcome, retryAnswer: retryAnswer)
    }

    /// Writes the end record of a Turn without Timeline journals. The Turn log then
    /// has the only durable copy, and a restart without it does not know that the
    /// Turn succeeded. Recovery never reruns such a Turn. The entry gets no outcome
    /// here, so it stays in flight until its final update.
    ///
    /// - Returns: `insertionUnknown` when a success cannot be stored.
    private func storeLogEnd(of key: Key, _ outcome: TurnLedgerOutcome) -> TurnError? {
        guard entries[key] != nil else { return nil }
        let end = Self.journalOutcome(outcome)
        // The entry holds the end first, because this write can compact the log.
        entries[key]?.storedEnd = end
        do {
            try journalRecord(TurnEventRecord(
                timelineID: key.timelineID, clientTurnID: key.clientTurnID, event: .outcome(end)
            ))
        } catch {
            guard case .succeeded = outcome else { return nil }
            entries[key]?.storedEnd = nil
            return .insertionUnknown(timelineID: key.timelineID, clientTurnID: key.clientTurnID)
        }
        return nil
    }

    /// What a retry gets while the Turn stays in memory. A failed Turn answers
    /// with the code of its end record, as it does after the entry is gone. The
    /// call that ran the Turn keeps its own error.
    private static func retryAnswer(
        to outcome: TurnLedgerOutcome, recordedReason: String?, key: Key
    ) -> TurnLedgerOutcome {
        guard case let .failed(error) = outcome, timelineOutcome(outcome, endedUnspecified: false) == .failed,
              error.reasonCode != recordedReason,
              let recorded = failure(of: .ended(.failed), reasonCode: recordedReason, key: key) else { return outcome }
        return .failed(recorded)
    }

    /// Gives the entry its outcome, publishes its final update and releases its slot.
    private func publishOutcome(
        timelineID: UUID,
        clientTurnID: ValidatedClientTurnID,
        outcome: TurnLedgerOutcome,
        retryAnswer: TurnLedgerOutcome? = nil
    ) {
        let key = Key(timelineID: timelineID, clientTurnID: clientTurnID.rawValue)
        guard var entry = entries[key], entry.outcome == nil else { return }
        entry.outcome = .live(Self.retainedOutcome(retryAnswer ?? outcome))
        entry.terminal = true
        entries[key] = entry
        touch(key)
        if timelineJournals != nil {
            // The entry holds the outcome first, because this write can compact the
            // log. The end is in the journal, so a failed write loses nothing.
            try? journalRecord(TurnEventRecord(
                timelineID: timelineID,
                clientTurnID: key.clientTurnID,
                event: .outcome(Self.journalOutcome(outcome))
            ))
        }
        appendTerminalUpdate(timelineID: timelineID, clientTurnID: clientTurnID, outcome: outcome)
        // Only a finished entry can be evicted. Before its last update that
        // would open a second entry, which nothing ever finishes.
        entries[key]?.finished = true
        enforceCompletedCapacity()
        evictIfNeeded()
    }

    /// Commits permission before the coordinator publishes or releases it.
    internal func recordPermissionDecision(
        request: BackendPermissionRequest, decision: PermissionDecision
    ) async throws {
        guard let timelineJournals else { return }
        try await TimelineJournalRecorder(journals: timelineJournals).appendPermissionDecision(decision, for: request)
    }

    /// Whether the Runtime ended the Turn with an idle update that carried no stop
    /// reason. The backend marks that on the Turn's held completion update.
    private func endedUnspecified(_ key: Key) -> Bool {
        guard let held = heldFinalUpdates[key] else { return false }
        return held.kind == .completion && held.reasonCode == TurnTerminalOutcome.endedUnspecified.rawValue
    }

    /// The backend's own final update. It stands for `built` when it names the
    /// same kind of end.
    private func heldFinalUpdate(for key: Key, as built: TurnUpdate) -> RuntimeBackendUpdate? {
        heldFinalUpdates[key].flatMap { $0.kind.rawValue == built.kind ? $0 : nil }
    }

    /// The reason code of the final update that `outcome` publishes, for the end
    /// record. A code that no record can hold is left out.
    private func endReasonCode(of outcome: TurnLedgerOutcome, key: Key) -> String? {
        let built = Self.terminalUpdate(for: outcome, sequence: 0)
        let code = if let held = heldFinalUpdate(for: key, as: built) { held.reasonCode } else { built.reasonCode }
        return code.flatMap { TimelineJournal.isReasonCode($0) ? $0 : nil }
    }

    private static func timelineOutcome(
        _ outcome: TurnLedgerOutcome,
        endedUnspecified: Bool
    ) -> TurnTerminalOutcome {
        switch outcome {
        case .succeeded:
            endedUnspecified ? .endedUnspecified : .completed
        case let .failed(error):
            switch error {
            case .cancelled: .cancelled
            case .insertionUnknown: .insertionUnknown
            default: .failed
            }
        }
    }

    /// Appends the bounded update a committed outcome replays as. A capacity
    /// rejection is swallowed: the outcome is already the replay record, and the
    /// identity never reruns, so a missing update must not fail the Turn.
    private func appendTerminalUpdate(
        timelineID: UUID,
        clientTurnID: ValidatedClientTurnID,
        outcome: TurnLedgerOutcome
    ) {
        // `append` assigns the real sequence.
        let built = Self.terminalUpdate(for: outcome, sequence: 0)
        // The backend's own final update stands when it names the same kind of end.
        // Its backend also sent the text of the Turn, so none is added here.
        let key = Key(timelineID: timelineID, clientTurnID: clientTurnID.rawValue)
        if let held = heldFinalUpdate(for: key, as: built) {
            _ = try? append(
                timelineID: timelineID,
                clientTurnID: clientTurnID,
                kind: held.kind.rawValue,
                text: held.text,
                toolState: held.toolState,
                permissionState: held.permissionState,
                plan: held.plan,
                terminal: true,
                reasonCode: held.reasonCode,
                statusCode: held.statusCode,
                retryable: held.retryable
            )
            return
        }
        if case let .succeeded(text) = outcome,
           !replay(timelineID: timelineID, clientTurnID: clientTurnID).updates.contains(where: \.carriesAssistantText) {
            _ = try? append(
                timelineID: timelineID,
                clientTurnID: clientTurnID,
                kind: TurnUpdateKind.assistantText.rawValue,
                text: text
            )
        }
        _ = try? append(
            timelineID: timelineID,
            clientTurnID: clientTurnID,
            kind: built.kind,
            text: built.text,
            terminal: true,
            reasonCode: built.reasonCode,
            statusCode: built.statusCode,
            retryable: built.retryable
        )
    }

    /// - Parameter recordedReason: The code of a recorded end, which stands for
    ///   the code of a failure.
    private static func terminalUpdate(
        for outcome: TurnLedgerOutcome, sequence: Int, recordedReason: String? = nil
    ) -> TurnUpdate {
        switch outcome {
        case let .succeeded(text):
            return TurnUpdate(sequence: sequence, kind: .completion, text: text, terminal: true)
        case let .failed(error):
            let kind: TurnUpdateKind = if case .cancelled = error { .cancellation } else { .error }
            return TurnUpdate(
                sequence: sequence, kind: kind, text: error.publicMessage, terminal: true,
                reasonCode: recordedReason ?? error.reasonCode, statusCode: error.statusCode, retryable: error.retryable
            )
        }
    }

    private var activeEntryCount: Int {
        entries.values.reduce(0) { $0 + ($1.finished ? 0 : 1) }
    }

    private func hasCapacityForNewAdmission(_ key: Key) -> Bool {
        guard activeEntryCount + reservingAdmissions.count < maxEntries else { return false }
        return makeRoomForIdentity(key)
    }

    /// Opens an entry for a new admission or a recovered start. Both identity
    /// and entry bounds are verified before evicting finished entries or
    /// recording the identity, so a capacity rejection leaves state unchanged.
    private func insert(key: Key, timelineID: UUID, messageDigest: String?, recovered: Bool) throws {
        let reserved = reservingAdmissions.count
        if messageDigest != nil, identityDigests[key] == nil {
            guard makeRoomForIdentity(key) else { throw Error.capacityExceeded }
        }
        guard activeEntryCount + reserved < maxEntries else { throw Error.capacityExceeded }
        evictFinishedEntriesIfNeeded(for: key, reservedSlots: reserved)
        guard entries.count + reserved < maxEntries else { throw Error.capacityExceeded }
        let isNewIdentity = messageDigest != nil && identityDigests[key] == nil
        if let messageDigest, isNewIdentity {
            identityDigests[key] = messageDigest
        }
        entries[key] = Entry(
            updates: [], nextSequence: 1, bytes: 0, terminal: false, finished: false, compacted: false,
            messageDigest: messageDigest, recovered: recovered
        )
        touch(key)
        evictIfNeeded()
        do {
            try journalRecord(TurnEventRecord(
                timelineID: timelineID,
                clientTurnID: key.clientTurnID,
                event: .started(messageDigest: messageDigest)
            ))
        } catch {
            // Without its start record the Turn does not run. An entry left here
            // would stay active and count against the entry limit.
            entries.removeValue(forKey: key)
            entryOrder.removeAll { $0 == key }
            if isNewIdentity { identityDigests.removeValue(forKey: key) }
            throw error
        }
    }

    /// Keeps at most ``completedCapacity`` retained outcomes, and at most
    /// ``maxCompletedBytes`` of them. An evicted entry keeps its identity, so it
    /// replays as unavailable and never reruns. The newest outcome always stays.
    private func enforceCompletedCapacity() {
        var sizes = entries.compactMapValues { $0.outcome.map(Self.outcomeBytes) }
        var bytes = sizes.values.reduce(0, +)
        while sizes.count > completedCapacity || (bytes > Self.maxCompletedBytes && sizes.count > 1),
              let oldest = entryOrder.first(where: { sizes[$0] != nil }) {
            entryOrder.removeAll { $0 == oldest }
            entries.removeValue(forKey: oldest)
            bytes -= sizes.removeValue(forKey: oldest) ?? 0
        }
    }

    /// The part of an outcome a replay can send. A Turn result never carries
    /// more text than this, so more would only use memory.
    private static func retainedOutcome(_ outcome: TurnLedgerOutcome) -> TurnLedgerOutcome {
        guard case let .succeeded(text) = outcome else { return outcome }
        return .succeeded(text: GnosticWirePayload.prefix(
            text, maximumBytes: GnosticWirePayload.maximumTurnResultTextBytes
        ))
    }

    private static func admission(for entry: Entry, key: Key) -> TurnLedgerAdmission {
        let insertionUnknown = TurnError.insertionUnknown(
            timelineID: key.timelineID, clientTurnID: key.clientTurnID
        )
        switch entry.outcome {
        case nil:
            // A recovered start without an outcome may have lost the prompt
            // response with the process. It never dispatches again.
            return entry.recovered ? .replay(.failed(insertionUnknown)) : .inFlight
        case let .live(outcome)?:
            return .replay(outcome)
        case let .recovered(journaled)?:
            if !journaled.succeeded, journaled.reasonCode == insertionUnknown.reasonCode {
                return .replay(.failed(insertionUnknown))
            }
            guard journaled.succeeded, !journaled.truncated, let text = journaled.text else {
                return .unavailable
            }
            return .replay(.succeeded(text: text))
        }
    }

    private static func journalOutcome(_ outcome: TurnLedgerOutcome) -> TurnJournalOutcome {
        switch outcome {
        case let .succeeded(text):
            let bounded = GnosticWirePayload.prefix(text, maximumBytes: maxJournaledTextBytes)
            return TurnJournalOutcome(succeeded: true, text: bounded, truncated: bounded != text)
        case let .failed(error):
            // Only the reason that changes what a retry may do is kept, so a
            // restarted ledger still answers insertionUnknown without a rerun.
            var keptReason: String?
            if case .insertionUnknown = error { keptReason = error.reasonCode }
            return TurnJournalOutcome(succeeded: false, text: nil, truncated: false, reasonCode: keptReason)
        }
    }

    private static func journaledOutcome(_ outcome: RetainedOutcome?) -> TurnJournalOutcome? {
        switch outcome {
        case nil:
            return nil
        case let .live(live)?:
            return journalOutcome(live)
        case let .recovered(journaled)?:
            return journaled
        }
    }

    private static func outcomeBytes(_ outcome: RetainedOutcome) -> Int {
        switch outcome {
        case let .live(.succeeded(text)):
            return text.utf8.count + 96
        case let .live(.failed(error)):
            return error.reasonCode.utf8.count + error.localizedDescription.utf8.count + 64
        case let .recovered(journaled):
            return (journaled.text?.utf8.count ?? 0) + 96
        }
    }

    public func finish(timelineID: UUID, clientTurnID: String) throws {
        let validated = try validatedClientTurnID(clientTurnID)
        finish(timelineID: timelineID, clientTurnID: validated)
    }

    internal func finish(timelineID: UUID, clientTurnID: ValidatedClientTurnID) {
        let key = Key(timelineID: timelineID, clientTurnID: clientTurnID.rawValue)
        guard var entry = entries[key] else { return }
        entry.finished = true
        entries[key] = entry
        evictIfNeeded()
        // The finish marker is an eviction hint. A dropped marker costs only a
        // recovered entry that stays unfinished until it is finished again.
        try? journalRecord(TurnEventRecord(
            timelineID: timelineID,
            clientTurnID: clientTurnID.rawValue,
            event: .finished
        ))
    }

    @discardableResult
    public func append(
        timelineID: UUID,
        clientTurnID: String,
        kind: String,
        text: String? = nil,
        toolState: TurnToolState? = nil,
        permissionState: TurnPermissionState? = nil,
        plan: TurnPlan? = nil,
        terminal: Bool = false,
        reasonCode: String? = nil,
        statusCode: Int? = nil,
        retryable: Bool? = nil,
        protocolMajor: Int = GnosticProtocol.currentMajor
    ) throws -> TurnUpdate {
        let validated = try validatedClientTurnID(clientTurnID)
        return try append(timelineID: timelineID, clientTurnID: validated, kind: kind, text: text, toolState: toolState, permissionState: permissionState, plan: plan, terminal: terminal, reasonCode: reasonCode, statusCode: statusCode, retryable: retryable, protocolMajor: protocolMajor)
    }

    internal func append(
        timelineID: UUID,
        clientTurnID: ValidatedClientTurnID,
        kind: String,
        text: String? = nil,
        toolState: TurnToolState? = nil,
        permissionState: TurnPermissionState? = nil,
        plan: TurnPlan? = nil,
        terminal: Bool = false,
        reasonCode: String? = nil,
        statusCode: Int? = nil,
        retryable: Bool? = nil,
        protocolMajor: Int = GnosticProtocol.currentMajor
    ) throws -> TurnUpdate {
        let isLarge = kind == TurnUpdateKind.permissionState.rawValue && permissionState?.takesLargeBudget == true
        let limit = min(maxBytes / 2, isLarge ? GnosticWirePayload.maximumLargeValueBytes : Self.maxUpdateBytes)
        // Assistant and thought text longer than one update continues in the next
        // one, so a client assembles all of it. Other text fields are diagnostics.
        if kind == TurnUpdateKind.assistantText.rawValue || kind == TurnUpdateKind.thought.rawValue,
           !terminal, toolState == nil, permissionState == nil, plan == nil, let text {
            let pieces = Self.assistantTextPieces(text, kind: kind, maxBytes: limit)
            if pieces.count > 1 {
                var last: TurnUpdate?
                for piece in pieces {
                    last = try appendBounded(
                        timelineID: timelineID, clientTurnID: clientTurnID, kind: kind, text: piece,
                        toolState: nil, permissionState: nil, plan: nil, terminal: false, reasonCode: reasonCode,
                        statusCode: statusCode, retryable: retryable, protocolMajor: protocolMajor, maxBytes: limit
                    )
                }
                if let last { return last }
            }
        }
        return try appendBounded(
            timelineID: timelineID, clientTurnID: clientTurnID, kind: kind, text: text,
            toolState: toolState, permissionState: permissionState, plan: plan, terminal: terminal, reasonCode: reasonCode,
            statusCode: statusCode, retryable: retryable, protocolMajor: protocolMajor, maxBytes: limit
        )
    }

    private func appendBounded(
        timelineID: UUID,
        clientTurnID: ValidatedClientTurnID,
        kind: String,
        text: String?,
        toolState: TurnToolState?,
        permissionState: TurnPermissionState?,
        plan: TurnPlan?,
        terminal: Bool,
        reasonCode: String?,
        statusCode: Int?,
        retryable: Bool?,
        protocolMajor: Int,
        maxBytes limit: Int
    ) throws -> TurnUpdate {
        let key = Key(timelineID: timelineID, clientTurnID: clientTurnID.rawValue)
        guard !reservingAdmissions.contains(key) else { throw Error.capacityExceeded }
        if entries[key] == nil {
            // A late update opens no entry for an evicted Turn (#1062). A decided
            // permission is always late here, because its request had an entry,
            // and the identity can have left memory since.
            let isDecision = permissionState.map { $0.status != TurnPermissionStatus.pending.rawValue } ?? false
            guard identityDigests[key] == nil, !isDecision else { throw Error.capacityExceeded }
            let reserved = reservingAdmissions.count
            guard activeEntryCount + reserved < maxEntries else { throw Error.capacityExceeded }
            evictFinishedEntriesIfNeeded(for: key, reservedSlots: reserved)
            guard entries.count + reserved < maxEntries else { throw Error.capacityExceeded }
        }
        var entry = entries[key] ?? Entry(
            updates: [], nextSequence: 1, bytes: 0, terminal: false, finished: false,
            compacted: false, messageDigest: nil
        )
        if entry.terminal, let terminalUpdate = entry.updates.last(where: \.terminal) {
            return terminalUpdate
        }
        let update = Self.bounded(
            TurnUpdate(
                sequence: entry.nextSequence,
                kind: kind,
                text: text,
                toolState: toolState,
                permissionState: permissionState,
                plan: plan,
                terminal: terminal,
                reasonCode: reasonCode,
                statusCode: statusCode,
                retryable: retryable,
                protocolMajor: protocolMajor
            ),
            maxBytes: limit
        )
        apply(update, into: &entry)
        entries[key] = entry
        touch(key)
        evictIfNeeded()
        eventContinuation.yield(Event(protocolMajor: protocolMajor, timelineID: timelineID, clientTurnID: clientTurnID.rawValue, update: update))
        try journalRecord(TurnEventRecord(
            protocolMajor: protocolMajor,
            timelineID: timelineID,
            clientTurnID: clientTurnID.rawValue,
            event: .update(update.forTurnLog)
        ))
        return update
    }

    /// Applies one bounded update to an entry and compacts if needed.
    private func apply(_ update: TurnUpdate, into entry: inout Entry) {
        entry.nextSequence = max(entry.nextSequence, update.sequence + 1)
        entry.updates.append(update)
        entry.bytes += Self.encodedSize(update)
        entry.terminal = entry.terminal || update.terminal
        compactIfNeeded(&entry)
    }

    /// Removes retained thoughts, oldest first, until retention is back in bounds.
    /// A thought has no lasting value in a replay, so it goes before any assistant
    /// text is folded into a snapshot, which keeps at most 800 bytes of it.
    private func dropThoughts(from entry: inout Entry) {
        var index = 0
        while entry.updates.count >= maxEvents || entry.bytes > maxBytes / 2, index < entry.updates.count {
            guard entry.updates[index].updateKind == .thought else {
                index += 1
                continue
            }
            let removed = entry.updates.remove(at: index)
            entry.bytes -= Self.encodedSize(removed)
            entry.compacted = true
        }
    }

    private func compactIfNeeded(_ entry: inout Entry) {
        guard entry.updates.count > maxEvents || entry.bytes > maxBytes else { return }
        dropThoughts(from: &entry)
        guard entry.updates.count > maxEvents || entry.bytes > maxBytes else { return }
        var snapshotText = ""
        var snapshotToolStates: [TurnToolState] = []
        var snapshotPermissionStates: [TurnPermissionState] = []
        var snapshotPlans: [TurnPlan] = []
        var snapshotSequence = 0
        // Reserve half of the byte budget for the accumulated snapshot.
        while entry.updates.count >= maxEvents || entry.bytes > maxBytes / 2 {
            // A custom budget can be smaller than the newest update alone. The snapshot
            // then replaces that update too, with what fits. The last update of a Turn
            // stays, because it carries the outcome.
            let isOversized = entry.updates.count == 1 && entry.bytes > maxBytes && entry.updates[0].terminal == false
            guard entry.updates.count > 1 || isOversized else { break }
            var removed = entry.updates.removeFirst()
            entry.bytes -= Self.encodedSize(removed)
            if isOversized { removed = Self.shorteningPermissionTitle(of: removed, toFit: maxBytes) }
            snapshotSequence = max(snapshotSequence, removed.sequence)
            // Only assistant text folds into the snapshot. A removed thought is dropped,
            // so the snapshot never mixes thought text into assistant text. A plan
            // replaces the plan with its ID, so only the latest of each is kept.
            if removed.carriesAssistantText {
                snapshotText += removed.text ?? ""
            }
            for plan in removed.plans + [removed.plan].compactMap({ $0 }) {
                Self.upsert(plan, into: &snapshotPlans)
            }
            if let toolState = removed.toolState {
                Self.upsert(toolState, into: &snapshotToolStates)
            }
            for toolState in removed.toolStates {
                Self.upsert(toolState, into: &snapshotToolStates)
            }
            if let permissionState = removed.permissionState {
                Self.upsert(permissionState, into: &snapshotPermissionStates)
            }
            for permissionState in removed.permissionStates {
                Self.upsert(permissionState, into: &snapshotPermissionStates)
            }
            entry.compacted = true
        }
        if !snapshotText.isEmpty || !snapshotToolStates.isEmpty || !snapshotPermissionStates.isEmpty
            || !snapshotPlans.isEmpty || entry.updates.isEmpty {
            let snapshot = Self.bounded(TurnUpdate(
                sequence: snapshotSequence,
                kind: TurnUpdateKind.assistantTextSnapshot.rawValue,
                text: snapshotText.isEmpty ? nil : snapshotText,
                toolStates: snapshotToolStates,
                permissionStates: snapshotPermissionStates,
                plans: snapshotPlans
            ), maxBytes: max(1, maxBytes - entry.bytes))
            // A tiny retention budget may not even fit an empty snapshot beside the newest update.
            let snapshotBytes = Self.encodedSize(snapshot)
            guard snapshotBytes <= maxBytes - entry.bytes else { return }
            entry.updates.insert(snapshot, at: 0)
            entry.bytes += snapshotBytes
        }
    }

    /// A pending request needs its identifiers in a replay more than its whole title.
    private static func shorteningPermissionTitle(of update: TurnUpdate, toFit maxBytes: Int) -> TurnUpdate {
        guard let state = update.permissionState else { return update }
        // The snapshot form and the mark of a cut title take up to 48 more bytes.
        let room = state.title.utf8.count - (encodedSize(update) - maxBytes) - 48
        return TurnUpdate(
            sequence: update.sequence, kind: update.kind,
            permissionState: TurnPermissionState(
                correlationID: state.correlationID, toolCallID: state.toolCallID,
                title: GnosticWirePayload.prefix(state.title, maximumBytes: max(room, 0)), status: state.status,
                titleTruncated: true, detailUnavailable: state.detailUnavailable, options: nil,
                optionsTruncated: state.options == nil ? state.optionsTruncated : true,
                selectedOptionID: state.selectedOptionID
            )
        )
    }

    private func applyRecoveredUpdate(
        timelineID: UUID,
        clientTurnID: ValidatedClientTurnID,
        update: TurnUpdate
    ) throws {
        let key = Key(timelineID: timelineID, clientTurnID: clientTurnID.rawValue)
        if entries[key] == nil {
            let reserved = reservingAdmissions.count
            guard activeEntryCount + reserved < maxEntries else { throw Error.capacityExceeded }
            evictFinishedEntriesIfNeeded(for: key, reservedSlots: reserved)
            guard entries.count + reserved < maxEntries else { throw Error.capacityExceeded }
        }
        var entry = entries[key] ?? Entry(
            updates: [], nextSequence: 1, bytes: 0, terminal: false, finished: false, compacted: false,
            messageDigest: nil, recovered: true
        )
        apply(update, into: &entry)
        entries[key] = entry
        touch(key)
        evictIfNeeded()
    }

    /// One page of the updates of a Turn, and whether the Node holds the Turn.
    ///
    /// A live entry of this process answers first, then the Timeline journal, and
    /// then an entry recovered from the Turn log. A Turn that the journal has ends
    /// here as it ends in the Timeline history.
    ///
    /// - Throws: An error when the journal cannot be read.
    public func replay(
        timelineID: UUID, clientTurnID: String, message: String? = nil, afterSequence: Int = 0
    ) async throws -> TurnReplay {
        let validated = try validatedClientTurnID(clientTurnID)
        let key = Key(timelineID: timelineID, clientTurnID: validated.rawValue)
        var recovered = entries[key]
        if let timelineJournals, !answersFromMemory(key) {
            let recorded = try await timelineJournals.recordedTurn(key.clientTurnID, of: timelineID)
            // The read let other work run. Memory can have a live entry now, and
            // another Turn can have taken the recovered one.
            recovered = entries[key] ?? recovered
            if let recorded, !answersFromMemory(key) {
                return Self.recordedReplay(
                    recorded, key: key, logged: recovered,
                    digest: message.map { Self.messageDigest($0) }, afterSequence: afterSequence
                )
            }
        }
        return heldReplay(key, entries[key] ?? recovered, message: message, afterSequence: afterSequence)
    }

    /// The page of what memory holds, without a look at the journal.
    internal func replay(timelineID: UUID, clientTurnID: ValidatedClientTurnID, message: String? = nil, afterSequence: Int = 0) -> TurnReplay {
        let key = Key(timelineID: timelineID, clientTurnID: clientTurnID.rawValue)
        return heldReplay(key, entries[key], message: message, afterSequence: afterSequence)
    }

    private func answersFromMemory(_ key: Key) -> Bool {
        entries[key]?.recovered == false || reservingAdmissions.contains(key)
    }

    private func heldReplay(_ key: Key, _ entry: Entry?, message: String?, afterSequence: Int) -> TurnReplay {
        guard let entry else {
            let state: TurnReplayState = reservingAdmissions.contains(key) ? .running : .notHeld
            return TurnReplay(updates: [], compacted: false, terminal: false, state: state.rawValue)
        }
        if let message, let digest = entry.messageDigest, digest != Self.messageDigest(message) {
            return Self.conflictingReplay
        }
        var updates = entry.updates
        var terminal = entry.terminal
        // A recovered admission without an outcome never runs again, and a retry
        // of it gets insertionUnknown. The replay ends the same way.
        if entry.recovered, entry.messageDigest != nil, entry.outcome == nil,
           let end = Self.finalUpdate(for: .interrupted, reasonCode: nil, key: key) {
            updates = Self.ending(updates, with: end)
            terminal = true
        }
        // A finished entry without a last update does not run, and has no end.
        let state: TurnReplayState = terminal ? .ended : entry.finished ? .notHeld : .running
        return Self.page(
            updates, compacted: entry.compacted, terminal: terminal,
            state: state, afterSequence: afterSequence
        )
    }

    /// `logged` with `end` as its last update. A logged one that names the same end stays.
    ///
    /// - Parameter recordedReason: The reason code that the journal has, if any.
    private static func ending(
        _ logged: [TurnUpdate], with end: TurnUpdate, recordedReason: String? = nil
    ) -> [TurnUpdate] {
        var updates = logged
        guard let index = updates.lastIndex(where: \.terminal) else { return updates + [end] }
        let last = updates[index]
        guard !reportsTheSameEnd(last, as: end, recordedReason: recordedReason) else { return updates }
        updates.remove(at: index)
        // A completion keeps the answer that the log has only in it.
        updates.append(last.updateKind == end.updateKind && end.updateKind == .completion
            ? TurnUpdate(
                sequence: end.sequence, kind: .completion, text: last.text, terminal: true,
                reasonCode: end.reasonCode
            )
            : end)
        return updates
    }

    private static let conflictingReplay = TurnReplay(
        updates: [], compacted: false, terminal: true, conflict: true, state: TurnReplayState.ended.rawValue
    )

    /// The page of a Turn that the Timeline journal has and that no live entry holds.
    ///
    /// The updates that the Turn log recovered stay, and the journal decides how
    /// they end. When their text is not the journal's, the journal's answer
    /// replaces it as one snapshot.
    private static func recordedReplay(
        _ recorded: RecordedTurn, key: Key, logged: Entry?, digest: String?, afterSequence: Int
    ) -> TurnReplay {
        if let digest, digest != recorded.admissionDigest { return conflictingReplay }
        // The Turn log can have another admission of this identity.
        let logged = logged?.messageDigest == recorded.admissionDigest ? logged : nil
        var updates = logged?.updates ?? []
        var compacted = logged?.compacted ?? false
        guard let end = finalUpdate(for: recorded.end, reasonCode: recorded.reasonCode, key: key) else {
            return page(
                updates, compacted: compacted, terminal: false, state: .running, afterSequence: afterSequence
            )
        }
        if updates.isEmpty { compacted = true }
        updates = ending(updates, with: end, recordedReason: recorded.reasonCode)
        // The journal has the text of the Turn. The Turn log can lack it, for
        // example when the Runtime sent it after a cancellation request.
        if let text = recorded.assistantText, !text.isEmpty,
           updates.filter(\.carriesAssistantText).compactMap(\.text).joined() != text,
           let index = updates.lastIndex(where: \.terminal) {
            let last = updates.remove(at: index)
            updates = updates.compactMap(\.withoutAssistantText)
            // The snapshot comes before the last update, and pages go by sequence.
            let final = TurnUpdate(
                sequence: rebuiltTerminalSequence, kind: last.kind, text: last.text, terminal: true,
                reasonCode: last.reasonCode, statusCode: last.statusCode, retryable: last.retryable,
                protocolMajor: last.protocolMajor
            )
            updates += [snapshot(of: text, before: final), final]
            compacted = true
        }
        return page(updates, compacted: compacted, terminal: true, state: .ended, afterSequence: afterSequence)
    }

    /// The last update of a recorded end, or `nil` when the Turn runs.
    private static func finalUpdate(for end: RecordedTurn.End, reasonCode: String?, key: Key) -> TurnUpdate? {
        if let error = failure(of: end, reasonCode: reasonCode, key: key) {
            return terminalUpdate(for: .failed(error), sequence: rebuiltTerminalSequence, recordedReason: reasonCode)
        }
        if end == .running { return nil }
        // A record of 0.6.0 names `endedUnspecified` by its outcome only.
        let unspecified = end == .ended(.endedUnspecified) ? TurnTerminalOutcome.endedUnspecified.rawValue : nil
        return TurnUpdate(
            sequence: rebuiltTerminalSequence, kind: .completion, terminal: true,
            reasonCode: reasonCode ?? unspecified
        )
    }

    /// Whether a last update of the Turn log names the end that the journal has.
    /// A reason code of the journal decides. A record without one keeps no code
    /// of a failure, so a logged code stands unless it, or the journal, names an
    /// end of its own.
    private static func reportsTheSameEnd(
        _ logged: TurnUpdate, as recorded: TurnUpdate, recordedReason: String?
    ) -> Bool {
        if let recordedReason, logged.reasonCode != recordedReason { return false }
        let ownEnds = ["insertionUnknown", "replayUnavailable", TurnTerminalOutcome.endedUnspecified.rawValue]
        return logged.kind == recorded.kind
            && ownEnds.allSatisfy { (logged.reasonCode == $0) == (recorded.reasonCode == $0) }
    }

    /// The whole answer as one snapshot, cut to share one replay page with `end`.
    private static func snapshot(of text: String, before end: TurnUpdate) -> TurnUpdate {
        // One byte is the comma between the two updates.
        let room = GnosticWirePayload.maximumReplayPageBytes - encodedSize(end) - 1
        var maximumBytes = room
        while true {
            let update = TurnUpdate(
                sequence: rebuiltTerminalSequence - 1, kind: .assistantTextSnapshot,
                text: markedPrefix(text, maximumBytes: maximumBytes)
            )
            let size = encodedSize(update)
            guard size > room, maximumBytes > 0 else { return update }
            // JSON escapes can make the text several times as long.
            maximumBytes = min(maximumBytes - 1, maximumBytes * room / size)
        }
    }

    private static func page(
        _ retained: [TurnUpdate], compacted: Bool, terminal: Bool, state: TurnReplayState, afterSequence: Int
    ) -> TurnReplay {
        let available = retained.filter { $0.sequence > afterSequence }
        var updates: [TurnUpdate] = []
        var pageBytes = 0
        for update in available {
            let size = Self.encodedSize(update)
            let limit = GnosticWirePayload.maximumReplayPageBytes
            if pageBytes + size > limit {
                guard updates.isEmpty else { break }
                // D77 allows only a pending action to take a larger page.
                // Older compacted snapshots may predate this page bound.
                if update.updateKind == .permissionState, update.permissionState?.takesLargeBudget == true {
                    updates.append(update)
                } else {
                    updates.append(Self.bounded(update, maxBytes: limit))
                }
                break
            }
            updates.append(update)
            pageBytes += size + 1 // Include the comma before the next update.
        }
        let nextSequence = updates.last?.sequence != available.last?.sequence ? updates.last?.sequence : nil
        return TurnReplay(
            updates: updates,
            compacted: compacted && afterSequence < (retained.first?.sequence ?? 0),
            terminal: terminal,
            nextSequence: nextSequence,
            state: state.rawValue
        )
    }

    private func touch(_ key: Key) {
        entryOrder.removeAll { $0 == key }
        entryOrder.append(key)
    }

    private func evictFinishedEntriesIfNeeded(for incoming: Key, reservedSlots: Int = 0) {
        while entries.count + reservedSlots >= maxEntries {
            guard let oldest = entryOrder.first(where: { key in
                key != incoming && entries[key]?.finished == true
            }) else { return }
            entryOrder.removeAll { $0 == oldest }
            entries.removeValue(forKey: oldest)
        }
    }

    private func evictIfNeeded() {
        while entryOrder.count > maxEntries || retainedBytes > maxBytes {
            guard let oldest = entryOrder.first(where: { entries[$0]?.finished == true }) else { return }
            entryOrder.removeAll { $0 == oldest }
            entries.removeValue(forKey: oldest)
        }
    }

    private var retainedBytes: Int {
        entries.values.reduce(0) { $0 + $1.bytes }
    }

    private static func encodedSize(_ update: TurnUpdate) -> Int {
        (try? JSONEncoder().encode(update).count) ?? 0
    }

    /// The projected on-disk size of `records`, including framing overhead, or
    /// `nil` when a record cannot be encoded.
    private static func encodedSize(_ records: [TurnEventRecord]) -> Int? {
        var total = 0
        for record in records {
            guard let size = try? JSONEncoder().encode(record).count else { return nil }
            total += size + 32
        }
        return total
    }

    /// Splits assistant text on scalar boundaries into pieces that each survive
    /// ``bounded(_:maxBytes:)`` whole. JSON escaping counts: 800 quotes encode to
    /// 1,600 bytes, so a piece can hold fewer than `maxAssistantTextBytes` bytes.
    private static func assistantTextPieces(_ text: String, kind: String, maxBytes: Int) -> [String] {
        guard text.utf8.count > maxAssistantTextBytes || !fits(text, kind: kind, maxBytes: maxBytes) else {
            return [text]
        }
        var pieces: [String] = []
        var rest = text.unicodeScalars[...]
        while !rest.isEmpty {
            var end = rest.startIndex
            var bytes = 0
            while end != rest.endIndex {
                let width = UTF8.width(rest[end])
                guard bytes + width <= maxAssistantTextBytes else { break }
                bytes += width
                end = rest.index(after: end)
            }
            var window = rest[..<end]
            while window.count > 1, !fits(String(window), kind: kind, maxBytes: maxBytes) {
                window = window.prefix(window.count / 2)
            }
            pieces.append(String(window))
            rest = rest[window.endIndex...]
        }
        return pieces
    }

    private static func fits(_ text: String, kind: String, maxBytes: Int) -> Bool {
        // The sequence is set high so a piece still fits once a real one is assigned.
        encodedSize(TurnUpdate(sequence: Int(Int32.max), kind: kind, text: text)) <= maxBytes
    }

    /// `text` within `maximumBytes`. A retention snapshot that loses text says so.
    private static func clipped(_ text: String, maximumBytes: Int, kind: String) -> String {
        guard text.utf8.count > maximumBytes,
              kind == TurnUpdateKind.assistantTextSnapshot.rawValue else {
            return GnosticWirePayload.prefix(text, maximumBytes: maximumBytes)
        }
        return markedPrefix(text, maximumBytes: maximumBytes)
    }

    /// A prefix ending in ``truncationMarker``, within `maximumBytes` in total.
    private static func markedPrefix(_ text: String, maximumBytes: Int) -> String {
        guard text.utf8.count > maximumBytes else { return text }
        let room = maximumBytes - truncationMarker.utf8.count
        guard room > 0 else { return GnosticWirePayload.prefix(truncationMarker, maximumBytes: maximumBytes) }
        return GnosticWirePayload.prefix(text, maximumBytes: room) + truncationMarker
    }

    private static func bounded(_ update: TurnUpdate, maxBytes: Int) -> TurnUpdate {
        var text = update.text.map { clipped($0, maximumBytes: maxAssistantTextBytes, kind: update.kind) }
        var toolStates = update.toolStates.map(bounded)
        // A snapshot has no separate allowance for action text. Preserve the
        // pending correlation when the display copy cannot travel with it.
        var permissionStates = update.permissionStates.map { bounded($0).withoutActionDetail }
        var plan = update.plan.map(bounded)
        var plans = update.plans.map(bounded)
        var toolState = update.toolState.map(bounded)
        var permissionState = update.permissionState.map(bounded)
        let kind = GnosticWirePayload.boundedIdentifier(update.kind)
        func candidate() -> TurnUpdate {
            TurnUpdate(
                sequence: update.sequence, kind: kind, text: text, toolState: toolState,
                toolStates: toolStates, permissionState: permissionState,
                permissionStates: permissionStates, plan: plan, plans: plans, terminal: update.terminal,
                reasonCode: update.reasonCode, statusCode: update.statusCode,
                retryable: update.retryable
            )
        }
        if permissionState?.takesLargeBudget == true, encodedSize(candidate()) > maxBytes {
            permissionState = permissionState?.withoutActionDetail
        }
        // A replay page can be smaller than the retained snapshot. Trim
        // collections before cutting the assistant's answer a second time.
        while encodedSize(candidate()) > maxBytes, !toolStates.isEmpty {
            toolStates.removeFirst()
        }
        // A client still needs the correlation and omission marker to act on
        // an unanswered request. Discard completed decisions and plans first.
        while let index = permissionStates.firstIndex(where: { $0.permissionStatus != .pending }),
              encodedSize(candidate()) > maxBytes {
            permissionStates.remove(at: index)
        }
        // A plan is never partial: it loses trailing entries and says so. A snapshot
        // drops its oldest plans first, because the latest of each ID is the one
        // that matters and the journal keeps the rest.
        while encodedSize(candidate()) > maxBytes, plans.count > 1 {
            plans.removeFirst()
        }
        while encodedSize(candidate()) > maxBytes, let current = plans.last, let shrunk = shrunk(current) {
            plans[plans.count - 1] = shrunk
        }
        // Even a plan with no entries has an ID. Drop it before a pending
        // request, and bound the snapshot even if the requests alone overflow.
        if !plans.isEmpty, encodedSize(candidate()) > maxBytes {
            plans.removeAll()
        }
        while !permissionStates.isEmpty, encodedSize(candidate()) > maxBytes {
            permissionStates.removeFirst()
        }
        while encodedSize(candidate()) > maxBytes, let current = plan, let shrunk = shrunk(current) {
            plan = shrunk
        }
        if let current = toolState, encodedSize(candidate()) > maxBytes {
            toolState = fitted(current, maxBytes: maxBytes)
        }
        while encodedSize(candidate()) > maxBytes, let current = text, !current.isEmpty {
            // A single byte halves to nothing, so this loop always ends.
            text = clipped(current, maximumBytes: current.utf8.count / 2, kind: update.kind)
        }
        return candidate()
    }

    /// The most entries a plan keeps. A plan also loses trailing entries until its
    /// update fits.
    private static let maxPlanEntries = 32
    /// The most bytes one plan entry's content keeps.
    private static let maxPlanEntryBytes = 120

    private static func bounded(_ plan: TurnPlan) -> TurnPlan {
        TurnPlan(
            planID: boundedPlanID(plan.planID),
            entries: plan.entries.prefix(maxPlanEntries).map { entry in
                TurnPlanEntry(
                    content: markedPrefix(entry.content, maximumBytes: maxPlanEntryBytes),
                    priority: GnosticWirePayload.boundedIdentifier(entry.priority),
                    status: GnosticWirePayload.boundedIdentifier(entry.status)
                )
            },
            truncated: plan.truncated || plan.entries.count > maxPlanEntries
        )
    }

    /// A plan's ID within the identifier bound. A later update replaces a plan with
    /// the same ID, so a long ID keeps a digest: two distinct plans must not merge.
    private static func boundedPlanID(_ id: String) -> String {
        let bounded = GnosticWirePayload.boundedIdentifier(id)
        guard bounded != id else { return id }
        let digest = SHA256.hexDigest(id)
        let room = bounded.utf8.count - digest.utf8.count - 1
        return GnosticWirePayload.prefix(id, maximumBytes: max(room, 0)) + "-" + digest
    }

    /// `plan` without its last entry and marked cut, or `nil` when it has none.
    private static func shrunk(_ plan: TurnPlan) -> TurnPlan? {
        guard !plan.entries.isEmpty else { return nil }
        return TurnPlan(planID: plan.planID, entries: Array(plan.entries.dropLast()), truncated: true)
    }

    /// Use the same display reference in tool updates and permission requests.
    /// The two enclosing JSON quotes do not count toward the identifier limit.
    private static func displayToolID(_ id: String) -> String {
        let limit = GnosticWirePayload.maximumIdentifierBytes
        if id.utf8.count <= limit, let encoded = try? JSONEncoder().encode(id), encoded.count <= limit + 2 {
            return id
        }
        return "sha256:" + SHA256.hexDigest(id)
    }

    /// The ID under which a client sees and names a permission option.
    static func displayOptionID(_ id: String) -> String { displayToolID(id) }

    private static func bounded(_ option: TurnPermissionOption) -> TurnPermissionOption {
        let name = GnosticWirePayload.boundedJSONLabel(option.name)
        return TurnPermissionOption(
            optionID: displayOptionID(option.optionID),
            name: name,
            kind: GnosticWirePayload.boundedIdentifier(option.kind),
            nameTruncated: name.utf8.count < option.name.utf8.count ? true : option.nameTruncated
        )
    }

    /// The most bytes of an update without a permission detail.
    private static let maxUpdateBytes = 1_200
    /// More locations than this never fit one update.
    private static let maxToolLocations = 100

    /// The state that a folded tool call publishes, cut to fit one update.
    package static func toolState(for call: ACPToolCallFold.Call) -> TurnToolState {
        let output = call.rawOutput.flatMap { try? JSONEncoder().encode($0) }
        let state = bounded(TurnToolState(
            toolCallID: call.toolCallID,
            title: call.title ?? call.name,
            // Some Runtimes spell this status in camel case. Any other word stays as it is.
            status: call.status == "inProgress" ? TurnToolStatus.inProgress.rawValue : call.status,
            content: output.map { String(decoding: $0, as: UTF8.self) },
            kind: call.kind,
            locations: call.locations.map { TurnToolLocation(path: $0.path, line: $0.line) }
        ))
        return fitted(state, maxBytes: maxUpdateBytes)
    }

    private static func bounded(_ state: TurnToolState) -> TurnToolState {
        let title = state.title.map { GnosticWirePayload.boundedLabel($0) }
        let content = state.content.map { markedPrefix($0, maximumBytes: 256) }
        let kind = state.kind.map(GnosticWirePayload.boundedIdentifier)
        let locations = state.locations.map { Array($0.prefix(maxToolLocations)) }
        let cut = title != state.title || content != state.content || kind != state.kind
            || locations?.count != state.locations?.count
        return TurnToolState(
            toolCallID: displayToolID(state.toolCallID),
            title: title,
            // A Runtime's own word stays whole. `fitted` cuts it only when it must.
            status: state.status,
            content: content,
            kind: kind,
            locations: locations,
            truncated: cut ? true : state.truncated
        )
    }

    /// Cuts `state` until an update that holds it fits `maxBytes`: locations from
    /// the end, then the output, the title, the kind and the status. The limits of
    /// single fields in `bounded` apply before. JSON escaping counts, so a value
    /// within its own limit can still be too large.
    private static func fitted(_ state: TurnToolState, maxBytes: Int) -> TurnToolState {
        var title = state.title
        var status = state.status
        var content = state.content
        var kind = state.kind
        var locations = state.locations
        var truncated = state.truncated
        func candidate() -> TurnToolState {
            TurnToolState(
                toolCallID: state.toolCallID, title: title, status: status, content: content,
                kind: kind, locations: locations, truncated: truncated
            )
        }
        func isTooLarge() -> Bool {
            // The sequence is set high so the state still fits once a real one is assigned.
            encodedSize(TurnUpdate(sequence: Int(Int32.max), kind: .toolState, toolState: candidate())) > maxBytes
        }
        while isTooLarge(), locations?.isEmpty == false {
            locations?.removeLast()
            truncated = true
        }
        while isTooLarge(), let current = content {
            let half = current.utf8.count / 2
            content = half > TurnUpdate.truncationMarker.utf8.count ? markedPrefix(current, maximumBytes: half) : nil
            truncated = true
        }
        while isTooLarge(), let current = title {
            let shorter = GnosticWirePayload.prefix(current, maximumBytes: current.utf8.count / 2)
            title = shorter.isEmpty ? nil : shorter
            truncated = true
        }
        // A real kind or status is one short word. Only one made to overflow reaches these.
        if isTooLarge(), kind != nil {
            kind = nil
            truncated = true
        }
        if isTooLarge(), status.utf8.count > GnosticWirePayload.maximumIdentifierBytes {
            status = GnosticWirePayload.boundedIdentifier(status)
            truncated = true
        }
        return candidate()
    }

    private static func bounded(_ state: TurnPermissionState) -> TurnPermissionState {
        let title = GnosticWirePayload.boundedJSONLabel(state.title)
        return TurnPermissionState(
            correlationID: GnosticWirePayload.boundedIdentifier(state.correlationID),
            toolCallID: displayToolID(state.toolCallID),
            title: title,
            status: GnosticWirePayload.boundedIdentifier(state.status),
            detail: state.detail,
            titleTruncated: title.utf8.count < state.title.utf8.count ? true : state.titleTruncated,
            detailUnavailable: state.detailUnavailable,
            options: state.options.map { $0.prefix(TurnPermissionOption.maximumCount).map(bounded) },
            optionsTruncated: (state.options?.count ?? 0) > TurnPermissionOption.maximumCount ? true : state.optionsTruncated,
            selectedOptionID: state.selectedOptionID.map(displayOptionID)
        )
    }

    private static func upsert(_ state: TurnToolState, into states: inout [TurnToolState]) {
        if let index = states.firstIndex(where: { $0.toolCallID == state.toolCallID }) {
            states[index] = state
        } else {
            states.append(state)
        }
    }

    private static func upsert(_ plan: TurnPlan, into plans: inout [TurnPlan]) {
        if let index = plans.firstIndex(where: { $0.planID == plan.planID }) {
            plans[index] = plan
        } else {
            plans.append(plan)
        }
    }

    private static func upsert(
        _ state: TurnPermissionState,
        into states: inout [TurnPermissionState]
    ) {
        if let index = states.firstIndex(where: { $0.correlationID == state.correlationID }) {
            states[index] = state
        } else {
            states.append(state)
        }
    }

    /// The admission digest of an identified Turn's message: the SHA-256 of the
    /// RFC 8785 canonical form of its prompt content and the ACP version tag
    /// (ADR 0021 Turn semantics). It is process-stable and never stores the
    /// message itself.
    static func messageDigest(_ message: String) -> String {
        // A text prompt always canonicalizes, so the fallback is unreachable.
        // It stays deterministic rather than trapping on an impossible failure.
        (try? TurnAdmissionDigest.hex(
            prompt: timelineAdmissionPrompt(message),
            acpVersionTag: ACPv2Protocol.versionTag
        )) ?? SHA256.hexDigest(message)
    }

    private static func timelineAdmissionPrompt(_ message: String) -> [ACPContentBlock] {
        [.text(ACPTextContent(text: message))]
    }
}

extension TurnPermissionState {
    /// Whether the state carries a display copy or options, which take an update
    /// beyond the ordinary size.
    var takesLargeBudget: Bool { detail != nil || options != nil }

    /// Without the display copy and the options. An option name can repeat a command.
    fileprivate var withoutActionDetail: Self {
        guard takesLargeBudget else { return self }
        return Self(
            correlationID: correlationID, toolCallID: toolCallID, title: title, status: status,
            titleTruncated: titleTruncated, detailUnavailable: detail == nil ? detailUnavailable : true,
            options: nil, optionsTruncated: options == nil ? optionsTruncated : true,
            selectedOptionID: selectedOptionID
        )
    }
}
