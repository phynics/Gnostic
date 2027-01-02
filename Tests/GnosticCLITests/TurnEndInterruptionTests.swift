// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
@testable import GnosticACPFrontend
@testable import GnosticACPRuntime
import GnosticClient
import GnosticCore
import GnosticProtocol
import Testing

/// Stops a Node between each two writes at the end of a Turn, starts it again, and
/// asks every reader how the Turn ended (#1039). Only the end record in the
/// Timeline journal ends a Turn: before it every reader says `insertionUnknown`,
/// and after it `completed`.
///
/// A stop is made by removing what follows it from the journal and the Turn event
/// log of a stopped Node. So in the first three cases the process that stopped
/// would never have answered its caller, and the original call and the live
/// observer have no end to compare. That is the limit of a test that edits files.
///
/// The Runtime sends no text after `idle` here and gets no cancel, so the
/// differences of #1071 do not occur.
@Suite("A stop at each step of the end of a Turn", .serialized)
@MainActor
struct TurnEndInterruptionTests {
    enum Stop: CaseIterable, Sendable {
        case afterIdle
        case afterEndRecord
        case afterOutcomeRecord
        case afterFinalUpdate
        case endRecordWriteFails

        var completes: Bool { self != .afterIdle && self != .endRecordWriteFails }

        /// The failed write needs a hook that only debug builds have.
        static var runnable: [Stop] {
#if DEBUG
            allCases
#else
            allCases.filter { $0 != .endRecordWriteFails }
#endif
        }
    }

    private static let turnID = "cut"
    /// An answer far above the bytes that the outcome record keeps.
    private static let prompt = "[fixture:long-chunk:12000]"
    private static let answer: String = {
        var text = String(repeating: "a", count: 798)
        while text.utf8.count < 12_000 { text += "\u{1F600}\u{00E9}\u{65E5}" }
        return text + "|end"
    }()
    /// The journal record of the Runtime's `idle`.
    private static let journaledIdle = #""terminalOutcome":"completed""#
    private static let endRecord = #""turnCompleted""#

    @Test(
        "every reader gives the same end after a stop at each step",
        .timeLimit(.minutes(2)),
        .enabled(
            if: ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"] != nil,
            "GNOSTIC_ACP_AGENT_FIXTURE is not set"
        ),
        arguments: Stop.runnable
    )
    func readersAgree(after stop: Stop) async throws {
        let node = try TimelineTestNode(withTurnLog: true)
        let promptRequests = node.scratch.appendingPathComponent("prompt-requests")
        node.fixtureEnvironment = ["GNOSTIC_ACP_FIXTURE_PROMPT_REQUEST_FILE": promptRequests.path]
        try await TimelineTestNode.run(node) { node in
            let journals = node.scratch.appendingPathComponent("timeline-journals")
            let name = TimelineJournalStore.fileURL(for: node.timelineID, in: journals).lastPathComponent
            let path = try #require(FileManager.default.enumerator(atPath: journals.path)?
                .compactMap { $0 as? String }.first { $0.hasSuffix(name) })
            let journal = journals.appendingPathComponent(path)

            try await runTurn(on: node, journal: journal, stop: stop)
            // The process that could not store the end still answers its readers.
            if stop == .endRecordWriteFails { try await expectReaders(of: node, completes: false) }

            await node.stop()
            try cut(stop, journal: journal, turnLog: node.scratch.appendingPathComponent("turns.jsonl"))
            try await node.start()
            try await expectReaders(of: node, completes: stop.completes)
            #expect(try Self.lines(promptRequests).count == 1)
        }
    }

    /// Runs the one Turn with a live observer, and checks what the original call
    /// and the observer got where they have an end to compare.
    private func runTurn(on node: TimelineTestNode, journal: URL, stop: Stop) async throws {
        let saved = node.scratch.appendingPathComponent("saved-journal")
#if DEBUG
        if stop == .endRecordWriteFails {
            try #require(node.backend).testAfterPromptResponse = {
                // With the `idle` journaled, the end record is the only write left.
                let deadline = ContinuousClock.now + .seconds(20)
                while try !String(contentsOf: journal, encoding: .utf8).contains(Self.journaledIdle) {
                    try #require(ContinuousClock.now < deadline, "The journal got no idle.")
                    try await Task.sleep(for: .milliseconds(10))
                }
                // A folder in the place of the file fails that write.
                try FileManager.default.moveItem(at: journal, to: saved)
                try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: false)
            }
        }
#endif
        try await node.withSession { session in
            let turns = try session.turnClient(timeout: .seconds(30))
            let provider = try #require(await session.networkObjects().first { $0.objectID == node.timelineID }?.providerID)
            let updates = try await turns.updates(for: Self.turnID, timelineID: node.timelineID, providerID: provider)
            let observer = Task { @MainActor () -> TurnUpdate? in
                for try await update in updates where update.terminal { return update }
                return nil
            }
            let watchdog = Task {
                try await Task.sleep(for: .seconds(40))
                observer.cancel()
            }
            defer {
                watchdog.cancel()
                observer.cancel()
            }
            func call() async throws -> TurnResult {
                try await turns.run(message: Self.prompt, timelineID: node.timelineID, clientTurnID: Self.turnID)
            }

            if stop == .endRecordWriteFails {
                await expectRefusal("insertionUnknown", 502) { try await call() }
                let end = try await observer.value
                #expect(end?.updateKind == .error)
                #expect(end?.reasonCode == "insertionUnknown")
            } else {
                #expect(try await call().text == Self.answer)
                guard stop == .afterFinalUpdate else { return }
                let end = try await observer.value
                #expect(end?.updateKind == .completion)
                #expect(end?.reasonCode == nil)
            }
        }
        if stop == .endRecordWriteFails {
            try FileManager.default.removeItem(at: journal)
            try FileManager.default.moveItem(at: saved, to: journal)
        }
    }

    /// Removes from the files of the stopped Node what it had not written at `stop`.
    private func cut(_ stop: Stop, journal: URL, turnLog: URL) throws {
        let records = try Self.lines(journal)
        guard stop != .endRecordWriteFails else {
            #expect(!records.contains { $0.contains(Self.endRecord) })
            return
        }
        let end = try #require(records.firstIndex { $0.contains(Self.endRecord) })
        #expect(records[..<end].contains { $0.contains(Self.journaledIdle) })
        let events = try Self.lines(turnLog)
        let outcome = try #require(events.firstIndex { $0.contains(#""event":{"outcome""#) })
        let final = try #require(events.firstIndex { $0.contains(#""terminal":true"#) })
        // This order makes the cuts of the Turn event log the stops they are named for.
        try #require(outcome < final)
        switch stop {
        case .afterIdle:
            try Self.keep(records.prefix(end), in: journal)
            try Self.keep(events.prefix(outcome), in: turnLog)
        case .afterEndRecord:
            try Self.keep(events.prefix(outcome), in: turnLog)
        case .afterOutcomeRecord:
            try Self.keep(events.prefix(through: outcome), in: turnLog)
        case .afterFinalUpdate, .endRecordWriteFails:
            break
        }
    }

    /// Asks `turn.replay`, the history, a retry with the same ID and `gnostic acp`
    /// how the Turn ended.
    private func expectReaders(of node: TimelineTestNode, completes: Bool) async throws {
        let reason = completes ? nil : "insertionUnknown"
        try await node.withSession { session in
            let turns = try session.turnClient(timeout: .seconds(30))
            var updates: [TurnUpdate] = []
            var after = 0
            var page: TurnReplay
            repeat {
                page = try await turns.replay(timelineID: node.timelineID, clientTurnID: Self.turnID, afterSequence: after)
                updates += page.updates
                if let next = page.nextSequence {
                    try #require(next > after)
                    after = next
                }
            } while page.nextSequence != nil
            #expect(page.replayState == .ended)
            #expect(page.terminal)
            #expect(updates.filter(\.terminal).map(\.updateKind) == [completes ? .completion : .error])
            #expect(updates.last?.terminal == true)
            #expect(updates.last?.reasonCode == reason)
            #expect(updates.filter(\.carriesAssistantText).compactMap(\.text).joined() == Self.answer)

            let entries = try await TimelineTestNode.history(session, node.timelineID)
            #expect(entries.filter { $0.entryKind == .outcome }.map(\.outcome)
                == [completes ? .completed : .insertionUnknown])
            #expect(entries.filter { $0.entryKind == .assistantText }.compactMap(\.text).joined() == Self.answer)

            func retry() async throws -> TurnResult {
                try await turns.run(message: Self.prompt, timelineID: node.timelineID, clientTurnID: Self.turnID)
            }
            if completes {
                let result = try await retry()
                #expect(result.replayed)
                #expect(result.text == Self.answer)
            } else {
                await expectRefusal("insertionUnknown", 502) { try await retry() }
            }
        }

        let editor = try await ACPFrontendHarness.attach(
            namespace: node.namespace, runtimeID: node.runtimeID, timelineID: node.timelineID
        )
        let request = await editor.prompt(Self.prompt, clientTurnID: Self.turnID)
        let response = await editor.wire.response(id: request, timeout: .seconds(30))
        let shown = Self.sessionUpdates(editor.wire.notificationSnapshot())
        await editor.tearDown()

        let answered = try #require(response, "gnostic acp did not answer the prompt.")
        let text = Self.shownText(shown)
        let states = shown.filter { $0["sessionUpdate"] as? String == "state_update" }
            .map { "\($0["state"] as? String ?? "-") \($0["stopReason"] as? String ?? "-")" }
        if completes {
            #expect(answered.error == nil)
            #expect(text == Self.answer)
            // One end, and nothing that says the Turn runs again after it.
            #expect(states.filter { $0 != "running -" } == ["idle end_turn"])
            #expect(states.last == "idle end_turn")
        } else {
            #expect(answered.error?.data == .dictionary(["gnosticCode": .string("insertionUnknown")]))
            #expect(text.isEmpty)
            #expect(states.isEmpty)
        }
    }

    private static func sessionUpdates(_ notifications: [String]) -> [[String: Any]] {
        notifications.compactMap { line in
            guard line.hasPrefix("session/update "),
                  let object = try? JSONSerialization.jsonObject(with: Data(line.dropFirst(15).utf8)) as? [String: Any]
            else { return nil }
            return object["update"] as? [String: Any]
        }
    }

    /// The assistant text that an editor shows. A chunk adds to its message, and
    /// an `agent_message` replaces it.
    private static func shownText(_ updates: [[String: Any]]) -> String {
        var order: [String] = []
        var messages: [String: String] = [:]
        for update in updates {
            guard let id = update["messageId"] as? String else { continue }
            switch update["sessionUpdate"] as? String {
            case "agent_message_chunk":
                messages[id, default: ""] += (update["content"] as? [String: Any])?["text"] as? String ?? ""
            case "agent_message":
                messages[id] = (update["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined()
            default: continue
            }
            if !order.contains(id) { order.append(id) }
        }
        return order.map { messages[$0] ?? "" }.joined()
    }

    private static func lines(_ url: URL) throws -> [String] {
        try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map(String.init)
    }

    /// Writes the records of a journal or a Turn event log that a stop left.
    private static func keep(_ lines: ArraySlice<String>, in url: URL) throws {
        try Data(lines.map { $0 + "\n" }.joined().utf8).write(to: url)
    }
}
