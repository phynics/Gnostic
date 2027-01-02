// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticACPWire
import GnosticProtocol
import Testing

@testable import GnosticCore
import GnosticEventLog

@Suite("Turn update journal")
struct TurnUpdateStoreJournalTests {
    private func makeURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("turn-journal-tests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("turn-events.jsonl")
    }

    @Test("a restarted store replays journaled turns")
    func restartReplaysTurns() async throws {
        let url = makeURL()
        let timelineID = UUID()
        let writer = TurnUpdateStore()
        try await writer.enableDurability(at: url)
        try await writer.start(timelineID: timelineID, clientTurnID: "turn-1", message: "hello")
        _ = try await writer.append(timelineID: timelineID, clientTurnID: "turn-1", kind: "assistant_text", text: "hi")
        let key = try await writer.validatedClientTurnID("turn-1")
        try await writer.recordOutcome(timelineID: timelineID, clientTurnID: key, outcome: .succeeded(text: "hi"))

        let reader = TurnUpdateStore()
        try await reader.enableDurability(at: url)
        let replay = try await reader.replay(timelineID: timelineID, clientTurnID: "turn-1", message: "hello")
        #expect(replay.updates.map(\.sequence) == [1, 2])
        #expect(replay.updates.map(\.text) == ["hi", "hi"])
        #expect(replay.terminal)
        #expect(!replay.conflict)
    }

    @Test("identified Turn admission reaches the Timeline journal before the ledger returns it")
    func admissionIsCommittedToTimelineJournal() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("turn-admission-timeline-journal-tests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let timelineID = UUID()
        let journals = TimelineJournalStore(directoryURL: directory)
        let store = TurnUpdateStore(timelineJournals: journals)
        let clientTurnID = try await store.validatedClientTurnID("turn-admission")
        let result = try await store.admit(
            timelineID: timelineID,
            clientTurnID: clientTurnID,
            message: "prompt digest source"
        )
        #expect(result == .new)

        let journal = try await journals.journal(for: timelineID)
        let records = try await journal.replay()
        let admission = try #require(records.first { record in
            if case let .turnAdmitted(id, _, _, _, _, _) = record.payload { return id == "turn-admission" }
            return false
        })
        guard case let .turnAdmitted(_, digest, _, acpVersionTag, prompt, _) = admission.payload else {
            Issue.record("Expected the Timeline admission event")
            return
        }
        #expect(prompt == [.text(ACPTextContent(text: "prompt digest source"))])
        #expect(acpVersionTag == ACPv2Protocol.versionTag)
        #expect(digest == (try TurnAdmissionDigest.hex(
            prompt: [.text(ACPTextContent(text: "prompt digest source"))],
            acpVersionTag: ACPv2Protocol.versionTag
        )))
        try await store.recordOutcome(
            timelineID: timelineID,
            clientTurnID: clientTurnID,
            outcome: .succeeded(text: "answer")
        )
        #expect(try await journal.replay().contains { record in
            if case let .turnCompleted(id, outcome, _, _) = record.payload {
                return id == "turn-admission" && outcome == .completed
            }
            return false
        })

        let restarted = TurnUpdateStore(
            timelineJournals: TimelineJournalStore(directoryURL: directory)
        )
        let restartedID = try await restarted.validatedClientTurnID("turn-admission")
        #expect(try await restarted.admit(
            timelineID: timelineID,
            clientTurnID: restartedID,
            message: "prompt digest source"
        ) == .unavailable)
    }

    @Test("a Turn admission records the ACP version tag and the RFC 8785 SHA-256 digest of its prompt")
    func admissionDigestIsCanonicalSHA256() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("turn-admission-digest-tests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let timelineID = UUID()
        let journals = TimelineJournalStore(directoryURL: directory)
        let store = TurnUpdateStore(timelineJournals: journals)
        let clientTurnID = try await store.validatedClientTurnID("turn-digest-form")
        _ = try await store.admit(timelineID: timelineID, clientTurnID: clientTurnID, message: "caf\u{e9} \"quoted\"")

        let records = try await journals.journal(for: timelineID).replay()
        let admission = try #require(records.compactMap { record -> (String, String)? in
            if case let .turnAdmitted(_, digest, _, tag, _, _) = record.payload { return (digest, tag) }
            return nil
        }.first)
        #expect(admission.1 == ACPv2Protocol.versionTag)
        // The canonical form is written out by hand, so the expectation does
        // not share an implementation with the code under test.
        let canonical = #"{"acpVersionTag":"\#(ACPv2Protocol.versionTag)","prompt":[{"text":"café \"quoted\"","type":"text"}]}"#
        #expect(admission.0 == SHA256.hexDigest(canonical))
    }

    @Test("Turn sequence numbers follow the Timeline's admission order")
    func admissionSequenceIncreases() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("turn-admission-sequence-tests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let timelineID = UUID()
        let journals = TimelineJournalStore(directoryURL: directory)
        let store = TurnUpdateStore(timelineJournals: journals)
        for name in ["sequence-1", "sequence-2", "sequence-3"] {
            let id = try await store.validatedClientTurnID(name)
            #expect(try await store.admit(timelineID: timelineID, clientTurnID: id, message: name) == .new)
            try await store.recordOutcome(timelineID: timelineID, clientTurnID: id, outcome: .succeeded(text: name))
        }
        let sequences = try await journals.journal(for: timelineID).replay().compactMap { record -> Int? in
            if case let .turnAdmitted(_, _, sequence, _, _, _) = record.payload { return sequence }
            return nil
        }
        #expect(sequences == [1, 2, 3])
    }

    @Test("recovery preserves compaction")
    func recoveryPreservesCompaction() async throws {
        let url = makeURL()
        let timelineID = UUID()
        let writer = TurnUpdateStore(maxEvents: 2, maxBytes: 10_000)
        try await writer.enableDurability(at: url)
        try await writer.start(timelineID: timelineID, clientTurnID: "turn-2")
        for index in 0..<4 {
            _ = try await writer.append(timelineID: timelineID, clientTurnID: "turn-2", kind: "assistant_text", text: "\(index)")
        }

        let reader = TurnUpdateStore(maxEvents: 2, maxBytes: 10_000)
        try await reader.enableDurability(at: url)
        let replay = try await reader.replay(timelineID: timelineID, clientTurnID: "turn-2")
        #expect(replay.compacted)
        #expect(replay.updates.count == 2)
        #expect(replay.updates.first?.kind == "assistant_text_snapshot")
        #expect(replay.updates.first?.text == "012")
        #expect(replay.updates.last?.text == "3")
    }

    @Test("recovery keeps the message digest for conflict detection")
    func recoveryKeepsMessageDigest() async throws {
        let url = makeURL()
        let timelineID = UUID()
        let writer = TurnUpdateStore()
        try await writer.enableDurability(at: url)
        try await writer.start(timelineID: timelineID, clientTurnID: "turn-3", message: "hello")
        _ = try await writer.append(timelineID: timelineID, clientTurnID: "turn-3", kind: "assistant_text", text: "hi")

        let reader = TurnUpdateStore()
        try await reader.enableDurability(at: url)
        let conflict = try await reader.replay(timelineID: timelineID, clientTurnID: "turn-3", message: "different")
        #expect(conflict.conflict)
        #expect(conflict.updates.isEmpty)
    }

    @Test("recovery keeps the newest started Turns when more were recorded than fit")
    func recoverySkipsCapacityOverflow() async throws {
        let url = makeURL()
        let writer = TurnUpdateStore(maxEntries: 5)
        try await writer.enableDurability(at: url)
        let timelines = (0..<3).map { _ in UUID() }
        for (index, timelineID) in timelines.enumerated() {
            try await writer.start(timelineID: timelineID, clientTurnID: "turn-\(index)")
            _ = try await writer.append(timelineID: timelineID, clientTurnID: "turn-\(index)", kind: "assistant_text", text: "\(index)")
        }

        let reader = TurnUpdateStore(maxEntries: 2)
        try await reader.enableDurability(at: url)
        #expect(try await reader.replay(timelineID: timelines[0], clientTurnID: "turn-0").updates.isEmpty)
        #expect(try await reader.replay(timelineID: timelines[1], clientTurnID: "turn-1").updates.map(\.text) == ["1"])
        #expect(try await reader.replay(timelineID: timelines[2], clientTurnID: "turn-2").updates.map(\.text) == ["2"])
    }

    @Test("A checkpoint omits permission arguments and titles even when a snapshot contains them")
    func permissionCheckpoint() async throws {
        let url = makeURL()
        let timelineID = UUID()
        let writer = TurnUpdateStore(maxEvents: 3, maxJournalBytes: 1)
        try await writer.enableDurability(at: url)
        try await writer.start(timelineID: timelineID, clientTurnID: "turn", message: "hello")
        let permission = TurnPermissionState(
            correlationID: "c", toolCallID: "t", title: "Run secret-title", status: "pending",
            detail: .init(kind: .toolInput, text: #"{"path":"secret-input"}"#)
        )
        _ = try await writer.append(
            timelineID: timelineID, clientTurnID: "turn", kind: "permission_state", permissionState: permission
        )
        for index in 1...8 {
            _ = try await writer.append(timelineID: timelineID, clientTurnID: "turn", kind: "assistant_text", text: "chunk-\(index)")
        }
        let data = try String(contentsOf: url, encoding: .utf8)
        #expect(data.contains("checkpoint"))
        #expect(!data.contains("secret-"))
        let reader = TurnUpdateStore()
        try await reader.enableDurability(at: url)
        let replay = try await reader.replay(timelineID: timelineID, clientTurnID: "turn")
        let pending = try #require(replay.updates.flatMap(\.permissionStates).first)
        #expect(pending.correlationID == "c")
        #expect(pending.detail == nil)
        #expect(pending.detailUnavailable == true)
    }

    @Test("compaction keeps the journal within its byte bound and preserves recovery")
    func compactionBoundsJournal() async throws {
        let url = makeURL()
        let timelineID = UUID()
        let maxJournalBytes = 2_048
        let writer = TurnUpdateStore(maxEvents: 4, maxBytes: 900, maxJournalBytes: maxJournalBytes)
        try await writer.enableDurability(at: url)
        try await writer.start(timelineID: timelineID, clientTurnID: "turn-bound", message: "hello")
        for index in 0..<300 {
            _ = try await writer.append(
                timelineID: timelineID,
                clientTurnID: "turn-bound",
                kind: "assistant_text",
                text: "chunk-\(index)-" + String(repeating: "x", count: 64)
            )
        }
        #expect(try fileSize(url) <= UInt64(maxJournalBytes))
        let expected = try await writer.replay(
            timelineID: timelineID, clientTurnID: "turn-bound", message: "hello"
        )

        let reader = TurnUpdateStore(maxEvents: 4, maxBytes: 900, maxJournalBytes: maxJournalBytes)
        try await reader.enableDurability(at: url)
        let actual = try await reader.replay(
            timelineID: timelineID, clientTurnID: "turn-bound", message: "hello"
        )
        #expect(actual == Self.cut(expected, timelineID: timelineID, clientTurnID: "turn-bound"))
    }

    @Test("an oversized retained ledger batches checkpoint rewrites and recovers the tail")
    func oversizedCheckpointWork() async throws {
        let url = makeURL()
        let log = AppendOnlyEventLog<TurnEventRecord>(fileURL: url)
        let writer = TurnUpdateStore(maxEvents: 2, maxJournalBytes: 1_024)
        try await writer.enableDurability(at: url)
        // Checkpoints of these active Turns cost more than their start records.
        let timelines = (0..<16).map { _ in UUID() }
        for id in timelines {
            try await writer.start(timelineID: id, clientTurnID: "active", message: "hello")
        }
        let initialBytes = try fileSize(url)
        #expect(initialBytes > 1_024)
        let startBuilds = await writer.checkpointBuildCount
        #expect(startBuilds > 0)
        #expect(startBuilds <= 8)
        let timelineID = timelines[0]
        var rewrites = 0
        var peakBytes = initialBytes
        for _ in 0..<64 {
            try await writer.append(timelineID: timelineID, clientTurnID: "active", kind: "assistant_text", text: "x")
            // Only a rewrite replaces the just-appended update with a checkpoint.
            if case .checkpoint = try log.scan().records.last?.payload.event { rewrites += 1 }
            peakBytes = max(peakBytes, try fileSize(url))
        }
        let updateBuilds = await writer.checkpointBuildCount - startBuilds
        #expect(rewrites > 0)
        #expect(rewrites <= 16)
        #expect(updateBuilds <= 16)
        #expect(peakBytes <= 2 * initialBytes)

        let expected = try await writer.replay(timelineID: timelineID, clientTurnID: "active")
        let reader = TurnUpdateStore(maxEvents: 2, maxJournalBytes: 0)
        try await reader.enableDurability(at: url)
        #expect(try await reader.replay(timelineID: timelineID, clientTurnID: "active") == Self.cut(expected, timelineID: timelineID, clientTurnID: "active"))
        let key = try await reader.validatedClientTurnID("active")
        #expect(try await reader.admit(timelineID: timelineID, clientTurnID: key, message: "different") == .conflict)
        #expect(try await reader.admit(timelineID: timelineID, clientTurnID: key, message: "hello") ==
            .replay(.failed(.insertionUnknown(timelineID: timelineID, clientTurnID: "active"))))
    }

    @Test("disabled compaction and a failed rewrite leave a recoverable append log")
    func checkpointRewriteFailure() async throws {
        let url = makeURL()
        // The log name fits the filesystem's 255-byte limit, but the temporary
        // sibling with its UUID suffix cannot be created during replacement.
        let longURL = url.deletingLastPathComponent().appendingPathComponent(String(repeating: "a", count: 230))
        let timelineID = UUID()
        let writer = TurnUpdateStore(maxEvents: 2, maxJournalBytes: 0)
        try await writer.enableDurability(at: longURL)
        try await writer.start(timelineID: timelineID, clientTurnID: "turn", message: "hello")
        for _ in 0..<32 {
            try await writer.append(timelineID: timelineID, clientTurnID: "turn", kind: "assistant_text", text: "x")
        }
        let log = AppendOnlyEventLog<TurnEventRecord>(fileURL: longURL)
        #expect(await writer.checkpointBuildCount == 0)
        #expect(try log.scan().records.count == 33)
        let expected = try await writer.replay(timelineID: timelineID, clientTurnID: "turn")
        let reader = TurnUpdateStore(maxEvents: 2, maxJournalBytes: 1_024)
        try await reader.enableDurability(at: longURL)
        #expect(try await reader.replay(timelineID: timelineID, clientTurnID: "turn") == Self.cut(expected, timelineID: timelineID, clientTurnID: "turn"))
        try await reader.start(timelineID: UUID(), clientTurnID: "another")
        #expect(await reader.checkpointBuildCount == 1)
        #expect(try log.scan().records.count == 34)

        let key = try await reader.validatedClientTurnID("turn")
        #expect(try await reader.admit(timelineID: timelineID, clientTurnID: key, message: "hello") ==
            .replay(.failed(.insertionUnknown(timelineID: timelineID, clientTurnID: "turn"))))

        try FileManager.default.moveItem(at: longURL, to: url)
        let recovered = TurnUpdateStore(maxEvents: 2, maxJournalBytes: 1_024)
        try await recovered.enableDurability(at: url)
        #expect(try fileSize(url) <= 1_024)
        #expect(try await recovered.replay(timelineID: timelineID, clientTurnID: "turn") == Self.cut(expected, timelineID: timelineID, clientTurnID: "turn"))
    }

    @Test("compaction preserves the message digest for conflict detection")
    func compactionKeepsMessageDigest() async throws {
        let url = makeURL()
        let timelineID = UUID()
        let writer = TurnUpdateStore(maxEvents: 4, maxBytes: 900, maxJournalBytes: 1_024)
        try await writer.enableDurability(at: url)
        try await writer.start(timelineID: timelineID, clientTurnID: "turn-digest", message: "hello")
        for index in 0..<200 {
            _ = try await writer.append(
                timelineID: timelineID, clientTurnID: "turn-digest", kind: "assistant_text",
                text: "chunk-\(index)-" + String(repeating: "y", count: 64)
            )
        }

        let reader = TurnUpdateStore(maxEvents: 4, maxBytes: 900, maxJournalBytes: 1_024)
        try await reader.enableDurability(at: url)
        let conflict = try await reader.replay(
            timelineID: timelineID, clientTurnID: "turn-digest", message: "different"
        )
        #expect(conflict.conflict)
        #expect(conflict.updates.isEmpty)
    }

    @Test("recovery keeps the newest checkpoints when more were recorded than fit")
    func recoverySkipsCheckpointOverflow() async throws {
        let url = makeURL()
        let timelines = (0..<3).map { _ in UUID() }
        let log = AppendOnlyEventLog<TurnEventRecord>(fileURL: url)
        for (index, timelineID) in timelines.enumerated() {
            try log.append(TurnEventRecord(
                timelineID: timelineID,
                clientTurnID: "turn-\(index)",
                event: .checkpoint(TurnJournalCheckpoint(
                    messageDigest: nil,
                    nextSequence: 2,
                    updates: [TurnUpdate(sequence: 1, kind: "assistant_text", text: "\(index)")],
                    compacted: false,
                    terminal: false,
                    finished: false
                ))
            ))
        }

        let reader = TurnUpdateStore(maxEntries: 2)
        try await reader.enableDurability(at: url)
        #expect(try await reader.replay(timelineID: timelines[0], clientTurnID: "turn-0").updates.isEmpty)
        #expect(try await reader.replay(timelineID: timelines[1], clientTurnID: "turn-1").updates.map(\.text) == ["1"])
        #expect(try await reader.replay(timelineID: timelines[2], clientTurnID: "turn-2").updates.map(\.text) == ["2"])
    }

    @Test("a recovered success replays through admission and rejects a different message")
    func recoveredSuccessReplaysThroughAdmission() async throws {
        let url = makeURL()
        let timelineID = UUID()
        let writer = TurnUpdateStore()
        try await writer.enableDurability(at: url)
        let writerID = try await writer.validatedClientTurnID("admit-1")
        #expect(try await writer.admit(timelineID: timelineID, clientTurnID: writerID, message: "hello") == .new)
        try await writer.recordOutcome(timelineID: timelineID, clientTurnID: writerID, outcome: .succeeded(text: "done"))

        let reader = TurnUpdateStore()
        try await reader.enableDurability(at: url)
        let readerID = try await reader.validatedClientTurnID("admit-1")
        #expect(try await reader.admit(timelineID: timelineID, clientTurnID: readerID, message: "hello") == .replay(.succeeded(text: "done")))
        #expect(try await reader.admit(timelineID: timelineID, clientTurnID: readerID, message: "different") == .conflict)
    }

    @Test("a recovered Turn without a terminal record is insertionUnknown and never reruns")
    func recoveredTurnWithoutOutcomeIsInsertionUnknown() async throws {
        let url = makeURL()
        let timelineID = UUID()
        let writer = TurnUpdateStore()
        try await writer.enableDurability(at: url)
        let writerID = try await writer.validatedClientTurnID("admit-2")
        #expect(try await writer.admit(timelineID: timelineID, clientTurnID: writerID, message: "hello") == .new)
        _ = try await writer.append(timelineID: timelineID, clientTurnID: "admit-2", kind: "assistant_text", text: "partial")

        // The restart may have lost the prompt response, so the ledger cannot
        // know whether the prompt was inserted. It never dispatches it again.
        let reader = TurnUpdateStore()
        try await reader.enableDurability(at: url)
        let readerID = try await reader.validatedClientTurnID("admit-2")
        for _ in 0..<2 {
            let admission = try await reader.admit(timelineID: timelineID, clientTurnID: readerID, message: "hello")
            guard case let .replay(.failed(error)) = admission else {
                Issue.record("Expected the recorded insertionUnknown state, observed \(admission).")
                continue
            }
            #expect(error.reasonCode == "insertionUnknown")
            #expect(!error.retryable)
        }
    }

    @Test("a recorded insertionUnknown survives a restart that recovers the event log beside the Timeline journal")
    func recordedInsertionUnknownSurvivesCombinedRecovery() async throws {
        // Production runs the Turn event log together with the Timeline journal.
        // After a restart the event log's identity and outcome answer admission,
        // so the outcome's reason code is the only thing that keeps the Turn
        // insertionUnknown rather than unavailable.
        let url = makeURL()
        let journalDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("turn-insertion-unknown-combined-tests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let timelineID = UUID()
        let writer = TurnUpdateStore(timelineJournals: TimelineJournalStore(directoryURL: journalDirectory))
        try await writer.enableDurability(at: url)
        let writerID = try await writer.validatedClientTurnID("admit-unknown")
        #expect(try await writer.admit(timelineID: timelineID, clientTurnID: writerID, message: "hello") == .new)
        try await writer.recordOutcome(
            timelineID: timelineID,
            clientTurnID: writerID,
            outcome: .failed(.insertionUnknown(timelineID: timelineID, clientTurnID: "admit-unknown"))
        )

        let reader = TurnUpdateStore(timelineJournals: TimelineJournalStore(directoryURL: journalDirectory))
        try await reader.enableDurability(at: url)
        let readerID = try await reader.validatedClientTurnID("admit-unknown")
        for attempt in 1...2 {
            let admission = try await reader.admit(timelineID: timelineID, clientTurnID: readerID, message: "hello")
            guard case let .replay(.failed(error)) = admission else {
                Issue.record("Attempt \(attempt) expected the recorded insertionUnknown, observed \(admission).")
                continue
            }
            #expect(error.reasonCode == "insertionUnknown")
            #expect(!error.retryable)
        }
    }

    @Test("a recovered failed Turn is unavailable rather than rerun")
    func recoveredFailureIsUnavailable() async throws {
        let url = makeURL()
        let timelineID = UUID()
        let writer = TurnUpdateStore()
        try await writer.enableDurability(at: url)
        let writerID = try await writer.validatedClientTurnID("admit-3")
        #expect(try await writer.admit(timelineID: timelineID, clientTurnID: writerID, message: "hello") == .new)
        try await writer.recordOutcome(
            timelineID: timelineID,
            clientTurnID: writerID,
            outcome: .failed(.failed(timelineID: timelineID, clientTurnID: "admit-3", detail: "boom"))
        )

        let reader = TurnUpdateStore()
        try await reader.enableDurability(at: url)
        let readerID = try await reader.validatedClientTurnID("admit-3")
        #expect(try await reader.admit(timelineID: timelineID, clientTurnID: readerID, message: "hello") == .unavailable)
    }

    @Test("a truncated recovered outcome is unavailable for unary replay")
    func truncatedRecoveredOutcomeIsUnavailable() async throws {
        let url = makeURL()
        let timelineID = UUID()
        let writer = TurnUpdateStore()
        try await writer.enableDurability(at: url)
        let writerID = try await writer.validatedClientTurnID("admit-4")
        #expect(try await writer.admit(timelineID: timelineID, clientTurnID: writerID, message: "hello") == .new)
        try await writer.recordOutcome(
            timelineID: timelineID,
            clientTurnID: writerID,
            outcome: .succeeded(text: String(repeating: "a", count: 2_000))
        )

        let reader = TurnUpdateStore()
        try await reader.enableDurability(at: url)
        let readerID = try await reader.validatedClientTurnID("admit-4")
        #expect(try await reader.admit(timelineID: timelineID, clientTurnID: readerID, message: "hello") == .unavailable)
    }

    @Test("an evicted identity stays admitted and never reruns, in process or after recovery")
    func evictedIdentityIsNeverReadmitted() async throws {
        let url = makeURL()
        let timelineID = UUID()
        let writer = TurnUpdateStore(maxEntries: 1, completedCapacity: 1)
        try await writer.enableDurability(at: url)
        let firstID = try await writer.validatedClientTurnID("evict-a")
        let secondID = try await writer.validatedClientTurnID("evict-b")
        #expect(try await writer.admit(timelineID: timelineID, clientTurnID: firstID, message: "a") == .new)
        try await writer.recordOutcome(timelineID: timelineID, clientTurnID: firstID, outcome: .succeeded(text: "a-done"))
        #expect(try await writer.admit(timelineID: timelineID, clientTurnID: secondID, message: "b") == .new)
        try await writer.recordOutcome(timelineID: timelineID, clientTurnID: secondID, outcome: .succeeded(text: "b-done"))

        #expect(try await writer.admit(timelineID: timelineID, clientTurnID: firstID, message: "a") == .unavailable)

        let reader = TurnUpdateStore(maxEntries: 1, completedCapacity: 1)
        try await reader.enableDurability(at: url)
        let readerFirstID = try await reader.validatedClientTurnID("evict-a")
        #expect(try await reader.admit(timelineID: timelineID, clientTurnID: readerFirstID, message: "a") == .unavailable)
    }

    /// The log of a Turn whose last writes failed: `count` lines are missing at its end.
    private func dropLastRecords(_ count: Int, at url: URL) throws {
        let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n")
        try Data(lines.dropLast(count).map { $0 + "\n" }.joined().utf8).write(to: url)
    }

    @Test("a Turn whose last update was not written returns it after a restart", arguments: [
        TurnLedgerOutcome.succeeded(text: "done"),
        .succeeded(text: String(repeating: "a", count: 2_000)),
        .failed(.insertionUnknown(timelineID: UUID(), clientTurnID: "turn")),
        .failed(.cancelled(timelineID: UUID(), clientTurnID: "turn")),
    ])
    func lostTerminalUpdateIsRebuilt(outcome: TurnLedgerOutcome) async throws {
        let url = makeURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let timelineID = UUID()
        let writer = TurnUpdateStore()
        try await writer.enableDurability(at: url)
        let id = try await writer.validatedClientTurnID("turn")
        #expect(try await writer.admit(timelineID: timelineID, clientTurnID: id, message: "hello") == .new)
        _ = try await writer.append(timelineID: timelineID, clientTurnID: id, kind: "assistant_text", text: "do")
        try await writer.recordOutcome(timelineID: timelineID, clientTurnID: id, outcome: outcome)
        let live = try #require(await writer.replay(timelineID: timelineID, clientTurnID: id).updates.last)
        try #require(live.terminal)
        try dropLastRecords(1, at: url)

        for _ in 0..<2 {
            let reader = TurnUpdateStore()
            try await reader.enableDurability(at: url)
            // A connected client can have seen the lost update, so its number is taken.
            let replay = await reader.replay(timelineID: timelineID, clientTurnID: id, afterSequence: live.sequence)
            #expect(replay.terminal)
            let last = try #require(replay.updates.first)
            #expect(replay.updates.count == 1)
            #expect(last.sequence > live.sequence)
            #expect(last.terminal)
            if case .failed(.cancelled) = outcome {
                // The log does not keep the reason of this failure.
                #expect(last.updateKind == .error)
                #expect(last.reasonCode == "replayUnavailable")
            } else {
                #expect(last.kind == live.kind)
                #expect(last.text == live.text)
                #expect(last.reasonCode == live.reasonCode)
                #expect(last.statusCode == live.statusCode)
                #expect(last.retryable == live.retryable)
            }
            // The updates that were written stay in front of it.
            let all = await reader.replay(timelineID: timelineID, clientTurnID: id)
            #expect(all.updates.map(\.text) == ["do", last.text])
        }
    }

    @Test("a client that saw a lost answer does not get it twice after a restart")
    func lostAnswerIsNotRepeated() async throws {
        let url = makeURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let timelineID = UUID()
        let writer = TurnUpdateStore()
        try await writer.enableDurability(at: url)
        let id = try await writer.validatedClientTurnID("turn")
        #expect(try await writer.admit(timelineID: timelineID, clientTurnID: id, message: "hello") == .new)
        try await writer.recordOutcome(timelineID: timelineID, clientTurnID: id, outcome: .succeeded(text: "done"))
        let live = await writer.replay(timelineID: timelineID, clientTurnID: id).updates
        let answer = try #require(live.first { $0.carriesAssistantText })
        #expect(answer.text == "done")
        try dropLastRecords(live.count, at: url)

        let reader = TurnUpdateStore()
        try await reader.enableDurability(at: url)
        let missed = await reader.replay(timelineID: timelineID, clientTurnID: id, afterSequence: answer.sequence).updates
        #expect(missed.map(\.updateKind) == [.completion])
        #expect(missed.first?.terminal == true)
        // A client that saw nothing finds the answer in the last update.
        #expect(missed.first?.text == "done")
    }

    @Test("a protocol 3 checkpoint keeps its stored keys and replays after restart")
    func storedCheckpointCompatibility() async throws {
        // A literal catches a coordinated encoder and decoder rename that a round trip misses.
        let stored = Data("""
        {
          "protocolMajor": 3, "timelineID": "11111111-1111-4111-8111-111111111111", "clientTurnID": "turn-1",
          "event": {"checkpoint": {"_0": {
            "nextSequence": 2, "compacted": false, "terminal": true, "finished": true,
            "updates": [{"protocolMajor": 3, "sequence": 1, "kind": "assistant_text", "text": "done",
                         "toolStates": [], "permissionStates": [], "terminal": true}],
            "outcome": {"succeeded": true, "text": "done", "truncated": false}
          }}}
        }
        """.utf8)
        let decoder = JSONDecoder()
        let record = try decoder.decode(TurnEventRecord.self, from: stored)
        let rewritten = try JSONEncoder().encode(record)
        let expected = try decoder.decode(GnosticJSONValue.self, from: stored)
        #expect(try decoder.decode(GnosticJSONValue.self, from: rewritten) == expected)

        let url = makeURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try AppendOnlyEventLog<TurnEventRecord>(fileURL: url).append(record)
        let reader = TurnUpdateStore()
        try await reader.enableDurability(at: url)
        let replay = try await reader.replay(timelineID: record.timelineID, clientTurnID: "turn-1")
        #expect(replay.terminal)
        #expect(replay.updates.map(\.text) == ["done"])
    }

    private func goldenTurnLog() throws -> Data {
        try Data(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/TurnEventLog/turn-events-v1.golden.jsonl"))
    }

    @Test("every committed Turn log record re-encodes to the committed JSON")
    func goldenTurnLogRoundTrips() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        for line in try goldenTurnLog().split(separator: 0x0A) {
            // A frame is the checksum, the time, and the JSON, which can hold spaces.
            let json = Data(line.split(separator: 0x20, maxSplits: 2)[2])
            let record = try JSONDecoder().decode(TurnEventRecord.self, from: json)
            #expect(try encoder.encode(record) == json)
        }
    }

    @Test("a Turn log with another protocol major replays", arguments: [2, 4, nil] as [Int?])
    func otherProtocolMajorReplays(_ major: Int?) async throws {
        let golden = try goldenTurnLog()
        try #require(try TimelineJournalGoldenTests.replacingProtocolMajor(in: golden, with: 3) == golden)
        let changed = try TimelineJournalGoldenTests.replacingProtocolMajor(in: golden, with: major)
        try #require(changed != golden)
        let url = makeURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try changed.write(to: url)
        let timelineID = try #require(UUID(uuidString: "00000000-0000-4000-8000-000000000001"))

        let reader = TurnUpdateStore()
        try await reader.enableDurability(at: url)

        // One Turn is stored as plain records and the other as a checkpoint.
        for (clientTurnID, text) in [("golden-plain", "plain answer"), ("golden-checkpoint", "folded answer")] {
            let replay = try await reader.replay(timelineID: timelineID, clientTurnID: clientTurnID)
            #expect(replay.updates.map(\.text) == [text, text])
            #expect(replay.updates.map(\.protocolMajor) == Array(repeating: GnosticProtocol.currentMajor, count: 2))
            #expect(replay.terminal)
        }
    }

    @Test("a stored record is written with protocol major 3, whatever the value holds")
    func storedRecordsAreWrittenWithMajor3() throws {
        let timelineID = UUID()
        let update = TurnUpdate(sequence: 1, kind: "assistant_text", text: "hi", protocolMajor: 4)
        let checkpoint = TurnJournalCheckpoint(
            messageDigest: nil, nextSequence: 2, updates: [update], compacted: false, terminal: false, finished: true
        )
        let records = [TurnEventKind.update(update), .checkpoint(checkpoint)].map {
            TurnEventRecord(protocolMajor: 4, timelineID: timelineID, clientTurnID: "turn", event: $0)
        }
        let sessionUpdate = TurnSessionUpdate(
            timelineID: timelineID, clientTurnID: "turn", sequence: 1,
            update: .other(sessionUpdate: "vendor_progress", fields: [:]), protocolMajor: 4
        )
        let encoder = JSONEncoder()
        for data in try records.map({ try encoder.encode($0) }) + [encoder.encode(sessionUpdate)] {
            let json = String(decoding: data, as: UTF8.self)
            #expect(json.contains(#""protocolMajor":3"#))
            #expect(!json.contains(#""protocolMajor":4"#))
        }
    }

    @Test("the wire decoder of a Turn update still refuses another major", arguments: [2, 4])
    func wireDecoderRefusesAnotherMajor(_ major: Int) throws {
        let data = try JSONEncoder().encode(TurnUpdate(sequence: 1, kind: "assistant_text", protocolMajor: major))
        #expect(throws: GnosticProtocolError.unsupported(major)) {
            try JSONDecoder().decode(TurnUpdate.self, from: data)
        }
    }

    @Test("turn event records round trip through JSON")
    func recordRoundTrip() throws {
        let timelineID = UUID()
        let records: [TurnEventRecord] = [
            TurnEventRecord(timelineID: timelineID, clientTurnID: "turn-1", event: .started(messageDigest: "digest-42")),
            TurnEventRecord(timelineID: timelineID, clientTurnID: "turn-1", event: .update(
                TurnUpdate(sequence: 1, kind: "assistant_text", text: "hi")
            )),
            TurnEventRecord(timelineID: timelineID, clientTurnID: "turn-1", event: .finished),
            TurnEventRecord(timelineID: timelineID, clientTurnID: "turn-1", event: .checkpoint(
                TurnJournalCheckpoint(
                    messageDigest: "digest-42",
                    nextSequence: 2,
                    updates: [TurnUpdate(sequence: 1, kind: "assistant_text", text: "hi")],
                    compacted: false,
                    terminal: false,
                    finished: true
                )
            )),
        ]
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        for record in records {
            let decoded = try decoder.decode(TurnEventRecord.self, from: try encoder.encode(record))
            #expect(decoded == record)
        }
    }

    /// The page of a running Turn as a restarted store answers it: the same
    /// updates, and the end that a retry gets, because no process runs the Turn.
    private static func cut(_ running: TurnReplay, timelineID: UUID, clientTurnID: String) -> TurnReplay {
        let error = TurnError.insertionUnknown(timelineID: timelineID, clientTurnID: clientTurnID)
        let end = TurnUpdate(
            sequence: Int(Int32.max), kind: .error, text: error.publicMessage, terminal: true,
            reasonCode: error.reasonCode, statusCode: error.statusCode, retryable: error.retryable
        )
        return TurnReplay(
            updates: running.updates + [end], compacted: running.compacted, terminal: true,
            state: TurnReplayState.ended.rawValue
        )
    }

    private func fileSize(_ url: URL) throws -> UInt64 {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes[.size] as? NSNumber)?.uint64Value ?? 0
    }

    /// 256 bytes cannot hold the request at all. 400 bytes can hold it with a shorter title,
    /// or whole after recovery, because the Turn log replaces the title with a fixed text.
    @Test("an update larger than the retention budget is cut or reported as lost, live and after recovery", arguments: [
        256, 400,
    ])
    func oversizedUpdateFitsBudget(_ maxBytes: Int) async throws {
        let timelineID = UUID(), correlation = UUID().uuidString
        func check(_ store: TurnUpdateStore, _ label: Comment, isCut: Bool) async throws {
            let replay = try await store.replay(timelineID: timelineID, clientTurnID: "turn")
            let bytes = try replay.updates.reduce(0) { $0 + (try JSONEncoder().encode($1).count) }
            #expect(bytes <= maxBytes, label)
            #expect(await store.retainedStateCounts.bytes == bytes, label)
            #expect(replay.compacted == isCut, label)
            #expect(replay.updates.last?.sequence == 1, label)
            let states = replay.updates.flatMap { $0.permissionStates + [$0.permissionState].compactMap { $0 } }
            #expect(states.map(\.correlationID) == (maxBytes == 256 ? [] : [correlation]), label)
            for state in states {
                #expect(state.permissionStatus == .pending && state.toolCallID == "tool", label)
                #expect(state.detail == nil && state.detailUnavailable == true, label)
                #expect((state.titleTruncated == true) == isCut, label)
            }
        }
        func append(to store: TurnUpdateStore) async throws {
            try await store.append(
                timelineID: timelineID, clientTurnID: "turn", kind: "permission_state",
                permissionState: .init(
                    correlationID: correlation, toolCallID: "tool", title: String(repeating: "t", count: 250),
                    status: "pending", detail: .init(kind: .command, text: "private-action")
                )
            )
        }
        let url = makeURL()
        let writer = TurnUpdateStore(maxBytes: maxBytes)
        try await writer.enableDurability(at: url)
        try await append(to: writer)
        try await check(writer, "live", isCut: true)
        let reader = TurnUpdateStore(maxBytes: maxBytes)
        try await reader.enableDurability(at: url)
        try await check(reader, "recovered from the update", isCut: maxBytes == 256)

        // A store with the default budget leaves a checkpoint with the whole update.
        let checkpointURL = makeURL()
        let larger = TurnUpdateStore(maxJournalBytes: 1)
        try await larger.enableDurability(at: checkpointURL)
        try await append(to: larger)
        for _ in 1...20 { try await larger.finish(timelineID: timelineID, clientTurnID: "turn") }
        #expect(try String(contentsOf: checkpointURL, encoding: .utf8).contains("checkpoint"))
        let restarted = TurnUpdateStore(maxBytes: maxBytes, maxJournalBytes: 0)
        try await restarted.enableDurability(at: checkpointURL)
        try await check(restarted, "recovered from a checkpoint", isCut: maxBytes == 256)
    }
}
