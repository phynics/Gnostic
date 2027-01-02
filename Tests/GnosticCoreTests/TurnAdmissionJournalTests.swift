// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticACPWire
@testable import GnosticCore
import GnosticProtocol
import Testing

/// ADR 0021 "Turn semantics": Gnostic records admission durably before it
/// dispatches the prompt, and it never dispatches an admitted Turn twice. These
/// tests drive the production coordinator and ledger over a Timeline journal.
@Suite("Turn admission journal")
struct TurnAdmissionJournalTests {
    private func makeDirectory(_ name: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent(name, isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    private func admissions(_ journals: TimelineJournalStore, _ timelineID: UUID) async throws
        -> [(clientTurnID: String, digest: String, sequence: Int, tag: String)] {
        try await journals.journal(for: timelineID).replay().compactMap { record in
            if case let .turnAdmitted(id, digest, sequence, tag, _, _) = record.payload {
                return (id, digest, sequence, tag)
            }
            return nil
        }
    }

    @Test("admission is journaled before the backend runs and a restart never runs it again")
    func admissionPrecedesDispatchAndSurvivesRestart() async throws {
        let directory = makeDirectory("turn-admission-restart-tests")
        let timelineID = UUID()
        let journals = TimelineJournalStore(directoryURL: directory)
        let coordinator = TurnCoordinator(ledger: TurnUpdateStore(timelineJournals: journals))
        let request = TurnRequest(message: "durable prompt", timelineID: timelineID, clientTurnID: "durable-turn")
        let sawAdmission = Flag()

        let result = try await coordinator.execute(request, runtimeInstanceID: UUID()) {
            let admitted = try await self.admissions(journals, timelineID)
            await sawAdmission.set(admitted.map(\.clientTurnID) == ["durable-turn"])
            return "answer"
        }
        #expect(result.text == "answer")
        #expect(await sawAdmission.value, "The backend ran before the admission reached the Timeline journal.")

        let admission = try #require(try await admissions(journals, timelineID).first)
        #expect(admission.tag == ACPv2Protocol.versionTag)
        #expect(admission.digest == (try TurnAdmissionDigest.hex(
            prompt: [.text(ACPTextContent(text: "durable prompt"))],
            acpVersionTag: ACPv2Protocol.versionTag
        )))

        // A restarted Node holds neither the in-flight task nor the result text.
        let restartedJournals = TimelineJournalStore(directoryURL: directory)
        let restarted = TurnCoordinator(ledger: TurnUpdateStore(timelineJournals: restartedJournals))
        let reran = Flag()
        do {
            _ = try await restarted.execute(request, runtimeInstanceID: UUID()) {
                await reran.set(true)
                return "duplicate"
            }
            Issue.record("The restarted Node answered an admitted Turn it cannot replay.")
        } catch let error as TurnError {
            #expect(error.reasonCode == "replayUnavailable")
        }
        #expect(await !reran.value, "A restart dispatched an admitted Turn a second time.")
    }

    @Test("a Turn admitted without a recorded outcome is insertionUnknown after a restart and never runs")
    func admittedTurnWithoutOutcomeIsInsertionUnknown() async throws {
        let directory = makeDirectory("turn-admission-unknown-tests")
        let timelineID = UUID()
        let writer = TurnUpdateStore(timelineJournals: TimelineJournalStore(directoryURL: directory))
        let writerID = try await writer.validatedClientTurnID("crashed-turn")
        #expect(try await writer.admit(timelineID: timelineID, clientTurnID: writerID, message: "lost") == .new)

        let restarted = TurnCoordinator(
            ledger: TurnUpdateStore(timelineJournals: TimelineJournalStore(directoryURL: directory))
        )
        let request = TurnRequest(message: "lost", timelineID: timelineID, clientTurnID: "crashed-turn")
        let reran = Flag()
        for attempt in 1...2 {
            do {
                _ = try await restarted.execute(request, runtimeInstanceID: UUID()) {
                    await reran.set(true)
                    return "duplicate"
                }
                Issue.record("Attempt \(attempt) returned a result for an unknown insertion.")
            } catch let error as TurnError {
                #expect(error.reasonCode == "insertionUnknown", "attempt \(attempt)")
                #expect(!error.retryable)
            }
        }
        #expect(await !reran.value, "An unknown insertion was dispatched again.")
    }

    @Test("a different prompt under an admitted clientTurnID is a conflict after a restart")
    func differentPromptConflictsAfterRestart() async throws {
        let directory = makeDirectory("turn-admission-conflict-tests")
        let timelineID = UUID()
        let writer = TurnUpdateStore(timelineJournals: TimelineJournalStore(directoryURL: directory))
        let writerID = try await writer.validatedClientTurnID("conflicting-turn")
        _ = try await writer.admit(timelineID: timelineID, clientTurnID: writerID, message: "first prompt")

        let reader = TurnUpdateStore(timelineJournals: TimelineJournalStore(directoryURL: directory))
        let readerID = try await reader.validatedClientTurnID("conflicting-turn")
        #expect(try await reader.admit(timelineID: timelineID, clientTurnID: readerID, message: "other prompt") == .conflict)
    }

    @Test("a quarantined Timeline journal admits nothing new and never dispatches")
    func quarantinedJournalAdmitsNothing() async throws {
        let directory = makeDirectory("turn-admission-quarantine-tests")
        let timelineID = UUID()
        let journals = TimelineJournalStore(directoryURL: directory)
        let coordinator = TurnCoordinator(ledger: TurnUpdateStore(timelineJournals: journals))
        _ = try await coordinator.execute(
            TurnRequest(message: "first", timelineID: timelineID, clientTurnID: "before-corruption"),
            runtimeInstanceID: UUID()
        ) { "first answer" }

        // A newline-terminated frame with a bad checksum is committed corruption.
        let url = TimelineJournalStore.fileURL(for: timelineID, in: directory)
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("0000000000000000 1700000000000 {\"invalid\":true}\n".utf8))
        try handle.close()
        let corrupt = try Data(contentsOf: url)

        let restarted = TurnCoordinator(
            ledger: TurnUpdateStore(timelineJournals: TimelineJournalStore(directoryURL: directory))
        )
        let dispatched = Flag()
        do {
            _ = try await restarted.execute(
                TurnRequest(message: "second", timelineID: timelineID, clientTurnID: "after-corruption"),
                runtimeInstanceID: UUID()
            ) {
                await dispatched.set(true)
                return "must not run"
            }
            Issue.record("A Timeline with a quarantined journal admitted a new Turn.")
        } catch let error as TimelineJournalError {
            guard case .quarantined = error else {
                Issue.record("Expected a quarantine error, observed \(error).")
                return
            }
        } catch {
            Issue.record("Expected a quarantine error, observed \(error).")
        }
        #expect(await !dispatched.value, "A quarantined Timeline dispatched a Turn.")
        #expect(try Data(contentsOf: url) == corrupt, "Quarantine rewrote the journal.")

        // The committed prefix is still readable: an admitted Turn is never rerun.
        do {
            _ = try await restarted.execute(
                TurnRequest(message: "first", timelineID: timelineID, clientTurnID: "before-corruption"),
                runtimeInstanceID: UUID()
            ) {
                await dispatched.set(true)
                return "must not run"
            }
            Issue.record("A recovered Turn produced a result.")
        } catch is TurnError {
        }
        #expect(await !dispatched.value, "A retry in a quarantined Timeline dispatched an admitted Turn.")
    }

    @Test("a Turn on a quarantined Timeline fails with a distinct non-retryable code that names no path, body, or secret")
    func quarantinedTimelineFailsWithTimelineQuarantined() async throws {
        let directory = makeDirectory("turn-admission-quarantine-public-tests")
        let timelineID = UUID()
        let journals = TimelineJournalStore(directoryURL: directory)
        let coordinator = TurnCoordinator(ledger: TurnUpdateStore(timelineJournals: journals))
        _ = try await coordinator.execute(
            TurnRequest(message: "first", timelineID: timelineID, clientTurnID: "before-corruption"),
            runtimeInstanceID: UUID()
        ) { "first answer" }
        let url = TimelineJournalStore.fileURL(for: timelineID, in: directory)
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("0000000000000000 1700000000000 {\"invalid\":true}\n".utf8))
        try handle.close()

        let restarted = TurnCoordinator(
            ledger: TurnUpdateStore(timelineJournals: TimelineJournalStore(directoryURL: directory))
        )
        let dispatched = Flag()
        let provider = TurnProvider(execute: { request in
            try await restarted.execute(request, runtimeInstanceID: UUID()) {
                await dispatched.set(true)
                return "must not run"
            }
        })
        let request = TurnRequest(
            message: "sentinel-turn-body", timelineID: timelineID, clientTurnID: "after-corruption"
        )
        let response = try await provider.handle(
            operation: TurnProvider.turnOperation,
            parameters: String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
        )

        guard case let .failure(code, message, _) = response else {
            Issue.record("A quarantined Timeline did not fail the Turn: \(response).")
            return
        }
        let failure = try JSONDecoder().decode(GnosticProtocolFailure.self, from: Data(message.utf8))
        #expect(failure.reasonCode == "timelineQuarantined")
        #expect(code == failure.statusCode)
        #expect(!failure.retryable)
        for leak in [directory.path, "timeline-", ".jsonl", "sentinel-turn-body", "after-corruption", "checksum"] {
            #expect(!message.contains(leak), "The public failure leaks \(leak).")
        }
        #expect(await !dispatched.value, "A quarantined Timeline dispatched a Turn.")
    }

    @Test("a crash that tears the admission frame leaves the Turn unadmitted, and the earlier Turn stays insertionUnknown")
    func tornAdmissionFrameIsNotAdmitted() async throws {
        let directory = makeDirectory("turn-admission-torn-tests")
        let timelineID = UUID()
        let writer = TurnUpdateStore(timelineJournals: TimelineJournalStore(directoryURL: directory))
        let committedID = try await writer.validatedClientTurnID("committed-turn")
        #expect(try await writer.admit(timelineID: timelineID, clientTurnID: committedID, message: "committed") == .new)
        let url = TimelineJournalStore.fileURL(for: timelineID, in: directory)
        let committedSize = try Data(contentsOf: url).count
        let tornID = try await writer.validatedClientTurnID("torn-turn")
        #expect(try await writer.admit(timelineID: timelineID, clientTurnID: tornID, message: "torn") == .new)

        // The crash happened inside the admission frame, before its newline.
        let full = try Data(contentsOf: url)
        try full.dropLast(40).write(to: url)
        #expect(try Data(contentsOf: url).count > committedSize)

        let restarted = TurnCoordinator(
            ledger: TurnUpdateStore(timelineJournals: TimelineJournalStore(directoryURL: directory))
        )
        let order = Order()
        do {
            _ = try await restarted.execute(
                TurnRequest(message: "committed", timelineID: timelineID, clientTurnID: "committed-turn"),
                runtimeInstanceID: UUID()
            ) {
                await order.add("committed")
                return "must not run"
            }
            Issue.record("A committed admission produced a result after the crash.")
        } catch let error as TurnError {
            #expect(error.reasonCode == "insertionUnknown")
        }
        // The torn admission was never committed, so no prompt can have been
        // dispatched for it. The same identity is admitted afresh and runs once.
        let retried = try await restarted.execute(
            TurnRequest(message: "torn", timelineID: timelineID, clientTurnID: "torn-turn"),
            runtimeInstanceID: UUID()
        ) {
            await order.add("torn")
            return "torn answer"
        }
        #expect(retried.text == "torn answer")
        #expect(await order.values == ["torn"])
        let admitted = try await admissions(TimelineJournalStore(directoryURL: directory), timelineID).map(\.clientTurnID)
        #expect(admitted == ["committed-turn", "torn-turn"])
    }

    enum RecordedEnding: CaseIterable, Sendable {
        case answer, cancelled, failed, noEndRecord, noOutcomeRecord
    }

    /// What a retry gets, so that two retries can be compared.
    private enum RetryAnswer: Equatable {
        case result(String, replayed: Bool)
        case error(TurnError)
    }

    /// Removes the last `count` records of a journal or Turn log, as writes that never happened.
    private func dropLastRecords(_ count: Int, at url: URL) throws {
        let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n")
        try Data(lines.dropLast(count).map { $0 + "\n" }.joined().utf8).write(to: url)
    }

    @Test("a retry after a restart gets the recorded end", arguments: RecordedEnding.allCases)
    func retryGetsTheRecordedEnd(_ ending: RecordedEnding) async throws {
        let directory = makeDirectory("turn-admission-recorded-end-tests")
        defer { try? FileManager.default.removeItem(at: directory) }
        let journalDirectory = directory.appendingPathComponent("journals")
        let eventLog = directory.appendingPathComponent("turn-events.jsonl")
        let timelineID = UUID()
        let journals = TimelineJournalStore(directoryURL: journalDirectory)
        let writer = TurnUpdateStore(timelineJournals: journals)
        try await writer.enableDurability(at: eventLog)
        let request = TurnRequest(message: "hello", timelineID: timelineID, clientTurnID: "recorded-1")
        // 12,000 bytes, far above the 800 that the outcome record keeps.
        let pieces = [String(repeating: "abc ", count: 1_500), String(repeating: "xyz ", count: 1_500)]
        let answer = pieces.joined()

        _ = try? await TurnCoordinator(ledger: writer).execute(request, runtimeInstanceID: UUID()) {
            let recorder = TimelineJournalRecorder(journals: journals)
            for (index, piece) in pieces.enumerated() {
                try await recorder.appendTurnUpdate(sessionID: "session", update: TurnSessionUpdate(
                    timelineID: timelineID, clientTurnID: "recorded-1", sequence: index + 1,
                    update: .agentMessageChunk(.init(messageId: "m1", content: .text(.init(text: piece))))
                ))
            }
            if ending == .cancelled { throw CancellationError() }
            if ending == .failed { throw BackendFailure() }
            return answer
        }

        let journalFile = TimelineJournalStore.fileURL(for: timelineID, in: journalDirectory)
        if ending == .noEndRecord { try dropLastRecords(1, at: journalFile) }
        if ending == .noEndRecord || ending == .noOutcomeRecord {
            // The Turn log gets its outcome record after the end record.
            let lines = try String(contentsOf: eventLog, encoding: .utf8).split(separator: "\n")
            let outcome = try #require(lines.firstIndex { $0.contains(#""event":{"outcome""#) })
            try dropLastRecords(lines.count - outcome, at: eventLog)
        }
        let journalBytes = try Data(contentsOf: journalFile)

        let expected: RetryAnswer = switch ending {
        case .answer, .noOutcomeRecord:
            .result(answer, replayed: true)
        case .cancelled:
            .error(.cancelled(timelineID: timelineID, clientTurnID: "recorded-1"))
        case .failed:
            .error(.failed(timelineID: timelineID, clientTurnID: "recorded-1", detail: "The Turn failed."))
        case .noEndRecord:
            .error(.insertionUnknown(timelineID: timelineID, clientTurnID: "recorded-1"))
        }

        func retry() async throws -> RetryAnswer {
            let reader = TurnUpdateStore(timelineJournals: TimelineJournalStore(directoryURL: journalDirectory))
            try await reader.enableDurability(at: eventLog)
            do {
                let result = try await TurnCoordinator(ledger: reader).execute(request, runtimeInstanceID: UUID()) {
                    Issue.record("A retry dispatched an admitted Turn.")
                    return "duplicate"
                }
                return .result(result.text, replayed: result.replayed)
            } catch let error as TurnError {
                return .error(error)
            }
        }

        // A replay ends as the retry does, whether the Turn log holds the Turn or not.
        let lastReason: String? = switch ending {
        case .answer, .noOutcomeRecord: nil
        case .cancelled: "turnCancelled"
        case .failed: "turnFailed"
        case .noEndRecord: "insertionUnknown"
        }
        func checkReplay(_ label: Comment) async throws {
            let reader = TurnUpdateStore(timelineJournals: TimelineJournalStore(directoryURL: journalDirectory))
            try await reader.enableDurability(at: eventLog)
            let replay = try await reader.replay(timelineID: timelineID, clientTurnID: "recorded-1", message: "hello")
            #expect(replay.terminal, label)
            #expect(!replay.conflict, label)
            #expect(replay.updates.filter(\.terminal).count == 1, label)
            #expect(replay.updates.last?.terminal == true, label)
            #expect(replay.updates.last?.reasonCode == lastReason, label)
            // The journal has the answer for every end, and a replay gives all of it.
            let text = replay.updates.filter(\.carriesAssistantText).compactMap(\.text).joined()
            #expect(text == answer, "\(label): \(text.utf8.count) bytes")
        }

        #expect(try await retry() == expected, "with the Turn log")
        try await checkReplay("with the Turn log")
        try FileManager.default.removeItem(at: eventLog)
        #expect(try await retry() == expected, "without the Turn log")
        try await checkReplay("without the Turn log")
        // The answer came from the journal, and reading it wrote nothing.
        #expect(try Data(contentsOf: journalFile) == journalBytes)
    }

    @Test("a replay takes the end from the journal when the Turn log names another", arguments: [false, true])
    func replayReplacesAnotherEnd(cancels: Bool) async throws {
        let directory = makeDirectory("turn-replay-other-end-tests")
        defer { try? FileManager.default.removeItem(at: directory) }
        let journalDirectory = directory.appendingPathComponent("journals")
        let eventLog = directory.appendingPathComponent("turn-events.jsonl")
        let timelineID = UUID()
        let writer = TurnUpdateStore(timelineJournals: TimelineJournalStore(directoryURL: journalDirectory))
        try await writer.enableDurability(at: eventLog)
        let request = TurnRequest(message: "hello", timelineID: timelineID, clientTurnID: "other-end")
        _ = try? await TurnCoordinator(ledger: writer).execute(request, runtimeInstanceID: UUID()) {
            _ = try await writer.append(
                timelineID: timelineID, clientTurnID: "other-end", kind: "assistant_text", text: "do"
            )
            if cancels { throw CancellationError() }
            return "done"
        }

        if cancels {
            // The log loses the last update. It rebuilds one without the reason of the failure.
            try dropLastRecords(1, at: eventLog)
        } else {
            // Up to 0.6.0 the completion was logged before the end record, and a stop can fall between them.
            try dropLastRecords(1, at: TimelineJournalStore.fileURL(for: timelineID, in: journalDirectory))
            let lines = try String(contentsOf: eventLog, encoding: .utf8).split(separator: "\n")
            try Data(lines.filter { !$0.contains(#""event":{"outcome""#) }.map { $0 + "\n" }.joined().utf8)
                .write(to: eventLog)
        }

        let reader = TurnUpdateStore(timelineJournals: TimelineJournalStore(directoryURL: journalDirectory))
        try await reader.enableDurability(at: eventLog)
        let replay = try await reader.replay(timelineID: timelineID, clientTurnID: "other-end")
        #expect(replay.replayState == .ended)
        #expect(replay.terminal)
        #expect(replay.updates.map(\.kind) == ["assistant_text", cancels ? "cancellation" : "error"])
        #expect(replay.updates.last?.reasonCode == (cancels ? "turnCancelled" : "insertionUnknown"))
    }

    /// Codes that an end record can hold, and codes that it cannot.
    @Test("the end record holds a reason code only in its allowed form", arguments: [
        ("runtimeError", true), ("acp.turn_stopped-2", true), (String(repeating: "a", count: 64), true),
        (String(repeating: "a", count: 65), false), ("two words", false), ("na\u{EF}ve", false), ("", false),
    ])
    func endRecordHoldsOnlyReasonCodes(code: String, isKept: Bool) async throws {
        let directory = makeDirectory("turn-end-reason-code-tests")
        defer { try? FileManager.default.removeItem(at: directory) }
        let timelineID = UUID()
        let journals = TimelineJournalStore(directoryURL: directory)
        let request = TurnRequest(message: "hello", timelineID: timelineID, clientTurnID: "coded")
        _ = try? await TurnCoordinator(ledger: TurnUpdateStore(timelineJournals: journals))
            .execute(request, runtimeInstanceID: UUID()) {
                throw TurnError.terminal(
                    timelineID: timelineID, clientTurnID: "coded", code: code, detail: "Runtime text", retryable: true
                )
            }

        let journal = try await journals.journal(for: timelineID)
        let recorded = try await journal.replay().compactMap { record -> String?? in
            guard case let .turnCompleted(_, _, _, reasonCode) = record.payload else { return nil }
            return .some(reasonCode)
        }
        #expect(recorded == [isKept ? code : nil])

        let reader = TurnUpdateStore(timelineJournals: TimelineJournalStore(directoryURL: directory))
        let expected: TurnError = isKept
            ? .terminal(timelineID: timelineID, clientTurnID: "coded", code: code, detail: "The Turn failed.", retryable: false)
            : .failed(timelineID: timelineID, clientTurnID: "coded", detail: "The Turn failed.")
        await #expect(throws: expected) {
            _ = try await TurnCoordinator(ledger: reader).execute(request, runtimeInstanceID: UUID()) {
                Issue.record("A retry dispatched an admitted Turn.")
                return "duplicate"
            }
        }

        if !isKept {
            await #expect(throws: TimelineJournalError.self) {
                try await journal.append(.turnCompleted(
                    clientTurnID: "coded", outcome: .failed, messageID: nil, reasonCode: code
                ))
            }
        }
    }

    @Test("a replay and a retry agree on the end of a Turn before and after a restart", arguments: [
        (RuntimeBackendUpdate(kind: .completion, terminal: true, reasonCode: "maxTokens"), "maxTokens", "done"),
        (RuntimeBackendUpdate(kind: .error, terminal: true, reasonCode: "acpTurnStopped", statusCode: 503), "acpTurnStopped", "acpTurnStopped"),
        (RuntimeBackendUpdate(kind: .cancellation, terminal: true, reasonCode: "cancelled"), "cancelled", "turnCancelled"),
    ])
    func replayKeepsThePublishedReasonCode(published: RuntimeBackendUpdate, reasonCode: String, retried: String) async throws {
        let directory = makeDirectory("turn-replay-reason-code-tests")
        defer { try? FileManager.default.removeItem(at: directory) }
        let journalDirectory = directory.appendingPathComponent("journals")
        let eventLog = directory.appendingPathComponent("turn-events.jsonl")
        let timelineID = UUID()
        let journals = TimelineJournalStore(directoryURL: journalDirectory)
        let writer = TurnUpdateStore(timelineJournals: journals)
        try await writer.enableDurability(at: eventLog)
        let request = TurnRequest(message: "hello", timelineID: timelineID, clientTurnID: "published")
        /// The text of the answer, or the reason code of the failure.
        func answer(_ coordinator: TurnCoordinator, _ operation: @escaping @Sendable () async throws -> String) async -> String {
            do {
                return try await coordinator.execute(request, runtimeInstanceID: UUID(), operation: operation).text
            } catch {
                return (error as? TurnError)?.reasonCode ?? String(describing: error)
            }
        }
        let live = TurnCoordinator(ledger: writer)
        let original = await answer(live) {
            let validated = try await writer.validatedClientTurnID("published")
            await writer.holdFinalUpdate(timelineID: timelineID, clientTurnID: validated, published)
            switch published.kind {
            case .cancellation: throw CancellationError()
            case .error:
                throw TurnError.lifecycleUnusable(timelineID: timelineID, clientTurnID: "published", detail: "gone")
            default:
                try await TimelineJournalRecorder(journals: journals).appendTurnUpdate(
                    sessionID: "session", update: TurnSessionUpdate(
                        timelineID: timelineID, clientTurnID: "published", sequence: 1,
                        update: .agentMessageChunk(.init(messageId: "m1", content: .text(.init(text: "done"))))
                    )
                )
                return "done"
            }
        }
        // The call that ran the Turn keeps the error of its backend.
        #expect(original == (published.kind == .error ? "backendLifecycleUnusable" : retried))
        func retry(_ coordinator: TurnCoordinator, _ label: Comment) async {
            let code = await answer(coordinator) {
                Issue.record("A retry must not dispatch the Turn.")
                return "dispatched again"
            }
            #expect(code == retried, label)
        }
        await retry(live, "while the entry is live")
        func check(_ label: Comment) async throws {
            let reader = TurnUpdateStore(timelineJournals: TimelineJournalStore(directoryURL: journalDirectory))
            try await reader.enableDurability(at: eventLog)
            let replay = try await reader.replay(timelineID: timelineID, clientTurnID: "published")
            #expect(replay.updates.last?.updateKind == published.kind, label)
            #expect(replay.updates.last?.reasonCode == reasonCode, label)
            await retry(TurnCoordinator(ledger: reader), label)
        }
        try await check("with the Turn log")
        // The log loses the last update and rebuilds one, which does not name the code.
        try dropLastRecords(1, at: eventLog)
        try await check("with a rebuilt last update")
        try FileManager.default.removeItem(at: eventLog)
        try await check("without the Turn log")
    }

    @Test("an answer too long for one replay page is cut and marked")
    func replayCutsALongAnswerToOnePage() async throws {
        let directory = makeDirectory("turn-replay-long-answer-tests")
        defer { try? FileManager.default.removeItem(at: directory) }
        let timelineID = UUID()
        let journals = TimelineJournalStore(directoryURL: directory)
        // A quote takes two bytes in JSON, so the text has to be cut more than once.
        let piece = String(repeating: "\"", count: 10_000)
        let writer = TurnCoordinator(ledger: TurnUpdateStore(timelineJournals: journals))
        _ = try await writer.execute(
            TurnRequest(message: "hello", timelineID: timelineID, clientTurnID: "long-answer"),
            runtimeInstanceID: UUID()
        ) {
            let recorder = TimelineJournalRecorder(journals: journals)
            for index in 1...4 {
                try await recorder.appendTurnUpdate(sessionID: "session", update: TurnSessionUpdate(
                    timelineID: timelineID, clientTurnID: "long-answer", sequence: index,
                    update: .agentMessageChunk(.init(messageId: "m1", content: .text(.init(text: piece))))
                ))
            }
            return "unused"
        }

        let reader = TurnUpdateStore(timelineJournals: TimelineJournalStore(directoryURL: directory))
        let replay = try await reader.replay(timelineID: timelineID, clientTurnID: "long-answer")
        #expect(replay.nextSequence == nil)
        #expect(replay.updates.map(\.kind) == ["assistant_text_snapshot", "completion"])
        let text = try #require(replay.updates.first?.text)
        #expect(text.hasSuffix(TurnUpdate.truncationMarker))
        #expect(text.dropLast(TurnUpdate.truncationMarker.count).allSatisfy { $0 == "\"" })
        let sizes = try replay.updates.map { try JSONEncoder().encode($0).count }
        #expect(sizes.reduce(1, +) <= GnosticWirePayload.maximumReplayPageBytes)
        #expect(sizes.reduce(1, +) > GnosticWirePayload.maximumReplayPageBytes - 16)
    }

    @Test("a retry of a Turn whose journal cannot be read fails and dispatches nothing", arguments: [false, true])
    func unreadableJournalFailsTheRetry(keepsTurnLog: Bool) async throws {
        let directory = makeDirectory("turn-admission-unreadable-tests")
        defer { try? FileManager.default.removeItem(at: directory) }
        let journalDirectory = directory.appendingPathComponent("journals")
        let eventLog = directory.appendingPathComponent("turn-events.jsonl")
        let timelineID = UUID()
        let writer = TurnUpdateStore(timelineJournals: TimelineJournalStore(directoryURL: journalDirectory))
        try await writer.enableDurability(at: eventLog)
        let request = TurnRequest(message: "hello", timelineID: timelineID, clientTurnID: "unreadable-1")
        _ = try await TurnCoordinator(ledger: writer).execute(request, runtimeInstanceID: UUID()) { "answer" }

        let journals = TimelineJournalStore(directoryURL: journalDirectory)
        let reader = TurnUpdateStore(timelineJournals: journals)
        if keepsTurnLog { try await reader.enableDurability(at: eventLog) }
        // The open journal still names the records that the file no longer has.
        _ = try await journals.journal(for: timelineID)
        try Data().write(to: TimelineJournalStore.fileURL(for: timelineID, in: journalDirectory))

        await #expect(throws: TimelineJournalError.self) {
            _ = try await TurnCoordinator(ledger: reader).execute(request, runtimeInstanceID: UUID()) {
                Issue.record("A retry dispatched an admitted Turn.")
                return "duplicate"
            }
        }
    }

    @Test("the lookup of a recorded Turn creates no journal file and writes nothing")
    func lookupNeverWrites() async throws {
        let directory = makeDirectory("turn-admission-lookup-tests")
        defer { try? FileManager.default.removeItem(at: directory) }
        let timelineID = UUID()
        let file = TimelineJournalStore.fileURL(for: timelineID, in: directory)
        func restarted() -> TimelineJournalStore { TimelineJournalStore(directoryURL: directory) }

        #expect(try await restarted().recordedTurn("looked-up", of: timelineID) == nil)
        #expect(!FileManager.default.fileExists(atPath: directory.path))

        let journals = TimelineJournalStore(directoryURL: directory)
        let writer = TurnUpdateStore(timelineJournals: journals)
        let writerID = try await writer.validatedClientTurnID("looked-up")
        #expect(try await writer.admit(timelineID: timelineID, clientTurnID: writerID, message: "hello") == .new)
        #expect(try await journals.recordedTurn("looked-up", of: timelineID)?.end == .running)
        let bytes = try Data(contentsOf: file)

        // No process has the journal open after a restart, so nothing runs the Turn.
        let recorded = try #require(try await restarted().recordedTurn("looked-up", of: timelineID))
        #expect(recorded.end == .interrupted)
        #expect(recorded.assistantText == nil)
        #expect(try await restarted().recordedTurn("unknown", of: timelineID) == nil)
        #expect(try Data(contentsOf: file) == bytes)

        // A Turn with an update and no text has an empty answer, not a missing one.
        try await TimelineJournalRecorder(journals: journals).appendTurnUpdate(
            sessionID: "session", update: TurnSessionUpdate(
                timelineID: timelineID, clientTurnID: "looked-up", sequence: 1,
                update: .stateUpdate(.idle(stopReason: .endTurn, meta: nil)), terminal: true,
                terminalOutcome: .completed
            )
        )
        #expect(try await restarted().recordedTurn("looked-up", of: timelineID)?.assistantText == "")

        // A quarantined journal interrupts its running Turn.
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("0000000000000000 1700000000000 {\"invalid\":true}\n".utf8))
        try handle.close()
        let quarantined = restarted()
        #expect(try await quarantined.recordedTurn("looked-up", of: timelineID)?.end == .interrupted)
        _ = try await quarantined.journal(for: timelineID)
        #expect(try await quarantined.recordedTurn("looked-up", of: timelineID)?.end == .interrupted)

        // Something that cannot be read is an error and not a missing Turn.
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        await #expect(throws: TimelineJournalError.self) {
            _ = try await restarted().recordedTurn("looked-up", of: timelineID)
        }
    }

    @Test("concurrent admissions of one identity give one new Turn")
    func concurrentAdmissionsGiveOneNewTurn() async throws {
        let directory = makeDirectory("turn-admission-concurrent-tests")
        defer { try? FileManager.default.removeItem(at: directory) }
        let timelineID = UUID()
        let store = TurnUpdateStore(timelineJournals: TimelineJournalStore(directoryURL: directory))
        let clientTurnID = try await store.validatedClientTurnID("contended")

        let answers = try await withThrowingTaskGroup(of: TurnLedgerAdmission.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    try await store.admit(timelineID: timelineID, clientTurnID: clientTurnID, message: "hello")
                }
            }
            var answers: [TurnLedgerAdmission] = []
            for try await answer in group { answers.append(answer) }
            return answers
        }

        #expect(answers.filter { $0 == .new }.count == 1)
        #expect(answers.allSatisfy { $0 == .new || $0 == .busy || $0 == .inFlight })
        let admitted = try await admissions(TimelineJournalStore(directoryURL: directory), timelineID)
        #expect(admitted.map(\.clientTurnID) == ["contended"])
    }

    @Test("the Turn log answers for a Turn that the journal does not have")
    func turnLogAnswersWhenTheJournalHasNoTurn() async throws {
        let directory = makeDirectory("turn-admission-log-only-tests")
        defer { try? FileManager.default.removeItem(at: directory) }
        let eventLog = directory.appendingPathComponent("turn-events.jsonl")
        let journalDirectory = directory.appendingPathComponent("journals")
        let timelineID = UUID()
        let writer = TurnUpdateStore(timelineJournals: TimelineJournalStore(directoryURL: journalDirectory))
        try await writer.enableDurability(at: eventLog)
        let request = TurnRequest(message: "hello", timelineID: timelineID, clientTurnID: "logged-1")
        _ = try await TurnCoordinator(ledger: writer).execute(request, runtimeInstanceID: UUID()) { "answer" }
        try FileManager.default.removeItem(at: journalDirectory)

        let reader = TurnUpdateStore(timelineJournals: TimelineJournalStore(directoryURL: journalDirectory))
        try await reader.enableDurability(at: eventLog)
        let retried = try await TurnCoordinator(ledger: reader).execute(request, runtimeInstanceID: UUID()) {
            Issue.record("A retry dispatched an admitted Turn.")
            return "duplicate"
        }
        #expect(retried.text == "answer")
        #expect(!FileManager.default.fileExists(atPath: journalDirectory.path))
    }

    @Test("a retry keeps what the Turn log recovered while it reads the journal")
    func retryKeepsRecoveredEvidenceDuringTheLookup() async throws {
        let directory = makeDirectory("turn-admission-eviction-tests")
        defer { try? FileManager.default.removeItem(at: directory) }
        let eventLog = directory.appendingPathComponent("turn-events.jsonl")
        let timelineID = UUID()
        let dispatches = Order()
        let writer = TurnUpdateStore(timelineJournals: TimelineJournalStore(
            directoryURL: directory.appendingPathComponent("written")
        ))
        try await writer.enableDurability(at: eventLog)
        let request = TurnRequest(message: "hello", timelineID: timelineID, clientTurnID: "evicted-1")
        _ = try await TurnCoordinator(ledger: writer).execute(request, runtimeInstanceID: UUID()) {
            await dispatches.add("hello")
            return "answer"
        }

        // The journal of the restarted Node does not have the Turn.
        let journals = TimelineJournalStore(directoryURL: directory.appendingPathComponent("lost"))
        let reader = TurnUpdateStore(maxEntries: 1, identityCapacity: 1, timelineJournals: journals)
        try await reader.enableDurability(at: eventLog)
        let coordinator = TurnCoordinator(ledger: reader)
        let reached = Gate(), resume = Gate(), first = Gate()
        await journals.pauseLookups { lookedUp in
            guard lookedUp == timelineID, await first.claim() else { return }
            await reached.release()
            await resume.wait()
        }
        let retry = Task {
            try await coordinator.execute(request, runtimeInstanceID: UUID()) {
                await dispatches.add("hello")
                return "duplicate"
            }
        }
        await reached.wait()
        // Another Turn takes the one entry, and needs room for its identity.
        _ = try await coordinator.execute(
            TurnRequest(message: "other", timelineID: UUID(), clientTurnID: "other-1"), runtimeInstanceID: UUID()
        ) { "other answer" }
        await resume.release()

        #expect(try await retry.value.text == "answer")
        // The identity stays, so a later retry does not run either.
        _ = try? await coordinator.execute(request, runtimeInstanceID: UUID()) {
            await dispatches.add("hello")
            return "duplicate"
        }
        #expect(await dispatches.values == ["hello"])
    }

    @Test("a retry takes the end of the Turn as history has it", arguments: [false, true])
    func retryAgreesWithHistory(endedBeforeTheLateCompletion: Bool) async throws {
        let directory = makeDirectory("turn-admission-late-completion-tests")
        defer { try? FileManager.default.removeItem(at: directory) }
        let timelineID = UUID()
        let journals = TimelineJournalStore(directoryURL: directory)
        let writer = TurnUpdateStore(timelineJournals: journals)
        let writerID = try await writer.validatedClientTurnID("late-1")
        #expect(try await writer.admit(timelineID: timelineID, clientTurnID: writerID, message: "hello") == .new)
        try await TimelineJournalRecorder(journals: journals).appendTurnUpdate(
            sessionID: "session", update: TurnSessionUpdate(
                timelineID: timelineID, clientTurnID: "late-1", sequence: 1,
                update: .agentMessageChunk(.init(messageId: "m1", content: .text(.init(text: "partial"))))
            )
        )
        if endedBeforeTheLateCompletion {
            try await journals.journal(for: timelineID).append(.turnCompleted(
                clientTurnID: "late-1", outcome: .cancelled, messageID: nil
            ))
        }

        // A completion after a restart, and one that follows another, end nothing.
        let restarted = TimelineJournalStore(directoryURL: directory)
        try await restarted.journal(for: timelineID).append(.turnCompleted(
            clientTurnID: "late-1", outcome: .completed, messageID: nil
        ))
        let history = try await restarted.history(.init(timelineID: timelineID, anchor: .newest, limit: 10))
        let recorded: TurnTerminalOutcome = endedBeforeTheLateCompletion ? .cancelled : .insertionUnknown
        #expect(history.entries.last?.outcome == recorded)

        let expected = endedBeforeTheLateCompletion
            ? TurnError.cancelled(timelineID: timelineID, clientTurnID: "late-1")
            : TurnError.insertionUnknown(timelineID: timelineID, clientTurnID: "late-1")
        await #expect(throws: expected) {
            _ = try await TurnCoordinator(ledger: TurnUpdateStore(timelineJournals: restarted))
                .execute(TurnRequest(message: "hello", timelineID: timelineID, clientTurnID: "late-1"), runtimeInstanceID: UUID()) {
                    Issue.record("A retry dispatched an admitted Turn.")
                    return "duplicate"
                }
        }
    }

    /// A Turn log in which another prompt has the identity, beside a journal that has the Turn.
    @Test("a recovered entry with another digest does not answer for the journal", arguments: [false, true])
    func journalAnswersOverAForeignLogEntry(journalHasText: Bool) async throws {
        let directory = makeDirectory("turn-admission-foreign-log-tests")
        defer { try? FileManager.default.removeItem(at: directory) }
        let eventLog = directory.appendingPathComponent("turn-events.jsonl")
        let journalDirectory = directory.appendingPathComponent("journals")
        let timelineID = UUID()
        let other = TurnUpdateStore(timelineJournals: TimelineJournalStore(
            directoryURL: directory.appendingPathComponent("other-journals")
        ))
        try await other.enableDurability(at: eventLog)
        _ = try await TurnCoordinator(ledger: other).execute(
            TurnRequest(message: "other prompt", timelineID: timelineID, clientTurnID: "foreign-1"),
            runtimeInstanceID: UUID()
        ) { "other answer" }
        let journals = TimelineJournalStore(directoryURL: journalDirectory)
        try await complete("foreign-1", of: timelineID, in: journals, text: journalHasText ? "answer" : nil)

        let reader = TurnUpdateStore(timelineJournals: TimelineJournalStore(directoryURL: journalDirectory))
        try await reader.enableDurability(at: eventLog)
        let readerID = try await reader.validatedClientTurnID("foreign-1")
        let admission = try await reader.admit(timelineID: timelineID, clientTurnID: readerID, message: "hello")
        // The log has no text for this prompt, so none of it is borrowed.
        #expect(admission == (journalHasText ? .replay(.succeeded(text: "answer")) : .unavailable))
        #expect(try await reader.admit(timelineID: timelineID, clientTurnID: readerID, message: "other prompt") == .conflict)
    }

    @Test("a recovered entry without its start record does not answer for the journal")
    func journalAnswersOverALogEntryWithoutItsStart() async throws {
        let directory = makeDirectory("turn-admission-startless-tests")
        defer { try? FileManager.default.removeItem(at: directory) }
        let eventLog = directory.appendingPathComponent("turn-events.jsonl")
        let journalDirectory = directory.appendingPathComponent("journals")
        let timelineID = UUID()
        let journals = TimelineJournalStore(directoryURL: journalDirectory)
        let writer = TurnUpdateStore(timelineJournals: journals)
        try await writer.enableDurability(at: eventLog)
        let request = TurnRequest(message: "hello", timelineID: timelineID, clientTurnID: "startless-1")
        _ = try await TurnCoordinator(ledger: writer).execute(request, runtimeInstanceID: UUID()) {
            try await TimelineJournalRecorder(journals: journals).appendTurnUpdate(
                sessionID: "session", update: TurnSessionUpdate(
                    timelineID: timelineID, clientTurnID: "startless-1", sequence: 1,
                    update: .agentMessageChunk(.init(messageId: "m1", content: .text(.init(text: "answer"))))
                )
            )
            return "answer"
        }
        let lines = try String(contentsOf: eventLog, encoding: .utf8).split(separator: "\n")
        try Data(lines.dropFirst().map { $0 + "\n" }.joined().utf8).write(to: eventLog)

        let reader = TurnUpdateStore(timelineJournals: TimelineJournalStore(directoryURL: journalDirectory))
        try await reader.enableDurability(at: eventLog)
        let readerID = try await reader.validatedClientTurnID("startless-1")
        #expect(try await reader.admit(timelineID: timelineID, clientTurnID: readerID, message: "other") == .conflict)
        #expect(try await reader.admit(timelineID: timelineID, clientTurnID: readerID, message: "hello")
            == .replay(.succeeded(text: "answer")))

        // With no Turn in the journal the entry still fails closed.
        try FileManager.default.removeItem(at: journalDirectory)
        let lost = TurnUpdateStore(timelineJournals: TimelineJournalStore(directoryURL: journalDirectory))
        try await lost.enableDurability(at: eventLog)
        #expect(try await lost.admit(timelineID: timelineID, clientTurnID: readerID, message: "hello") == .unavailable)
        #expect(!FileManager.default.fileExists(atPath: journalDirectory.path))
    }

    @Test("a lookup that a writer overtakes reads the writer's journal")
    func lookupReadsTheJournalOfAWriterThatOpenedIt() async throws {
        let directory = makeDirectory("turn-admission-overtaken-tests")
        defer { try? FileManager.default.removeItem(at: directory) }
        let timelineID = UUID()
        try await complete("earlier", of: timelineID, in: TimelineJournalStore(directoryURL: directory), text: nil)

        let journals = TimelineJournalStore(directoryURL: directory)
        let first = Gate()
        await journals.pauseLookups { _ in
            guard await first.claim() else { return }
            // A writer opens the journal and admits a Turn before the lookup reads the file.
            _ = try? await journals.journal(for: timelineID).append(Self.admission(of: "running-1", sequence: 2))
        }

        #expect(try await journals.recordedTurn("running-1", of: timelineID)?.end == .running)
    }

    private static func admission(of clientTurnID: String, sequence: Int) throws -> TimelineJournalPayload {
        let prompt: [ACPContentBlock] = [.text(ACPTextContent(text: "hello"))]
        return .turnAdmitted(
            clientTurnID: clientTurnID,
            admissionDigest: try TurnAdmissionDigest.hex(prompt: prompt, acpVersionTag: ACPv2Protocol.versionTag),
            turnSequence: sequence, acpVersionTag: ACPv2Protocol.versionTag, prompt: prompt
        )
    }

    /// A completed Turn with the prompt "hello", written straight to its journal.
    private func complete(
        _ clientTurnID: String, of timelineID: UUID, in journals: TimelineJournalStore, text: String?
    ) async throws {
        let journal = try await journals.journal(for: timelineID)
        try await journal.append(Self.admission(of: clientTurnID, sequence: 1))
        if let text {
            try await TimelineJournalRecorder(journals: journals).appendTurnUpdate(
                sessionID: "session", update: TurnSessionUpdate(
                    timelineID: timelineID, clientTurnID: clientTurnID, sequence: 1,
                    update: .agentMessageChunk(.init(messageId: "m1", content: .text(.init(text: text))))
                )
            )
        }
        try await journal.append(.turnCompleted(clientTurnID: clientTurnID, outcome: .completed, messageID: nil))
    }

    @Test("the Timeline journal rejects an admission whose digest is not the RFC 8785 SHA-256")
    func journalRejectsAForeignDigest() async throws {
        let directory = makeDirectory("turn-admission-foreign-digest-tests")
        let timelineID = UUID()
        let journal = try await TimelineJournalStore(directoryURL: directory).journal(for: timelineID)
        let prompt: [ACPContentBlock] = [.text(ACPTextContent(text: "hello"))]
        await #expect(throws: (any Error).self) {
            try await journal.append(.turnAdmitted(
                clientTurnID: "foreign-digest",
                admissionDigest: "0000000000000000",
                turnSequence: 1,
                acpVersionTag: ACPv2Protocol.versionTag,
                prompt: prompt
            ))
        }
    }

    @Test("the protocol major is 3, which breaks pre-0.5 contracts")
    func protocolMajorIsThree() {
        #expect(GnosticProtocol.currentMajor == 3)
        #expect(GnosticProtocol.isCompatible(3))
        #expect(!GnosticProtocol.isCompatible(2))
        #expect(!GnosticProtocol.isCompatible(1))
    }
}

private struct BackendFailure: Error {}

private actor Order {
    private(set) var values: [String] = []

    func add(_ value: String) { values.append(value) }
}

private actor Gate {
    private var isOpen = false
    private var isClaimed = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    /// Whether this is the first call.
    func claim() -> Bool {
        defer { isClaimed = true }
        return !isClaimed
    }

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}

private actor Flag {
    private(set) var value = false

    func set(_ newValue: Bool) { value = newValue }
}
