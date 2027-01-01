// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
@testable import GnosticACPFrontend
import GnosticProtocol
import Testing

/// What an ACP client sees through `gnostic acp` when it prompts a Timeline
/// that already has an active Turn (ADR 0021 "Turn semantics").
@Suite("gnostic acp busy Timeline", .serialized)
struct ACPPromptBusyTests {
    private func promptCount(_ file: URL) -> Int {
        ((try? String(contentsOf: file, encoding: .utf8)) ?? "").split(whereSeparator: \.isNewline).count
    }

    @Test(
        "the session guard rejects a second prompt on the same session without reaching the Node or the Runtime",
        .timeLimit(.minutes(2)),
        .enabled(
            if: ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"] != nil,
            "GNOSTIC_ACP_AGENT_FIXTURE is not set"
        )
    )
    @MainActor
    func secondPromptIsRejectedAsBusy() async throws {
        let promptStarted = FileManager.default.temporaryDirectory
            .appendingPathComponent("gnostic-acp-busy-started-\(UUID().uuidString)")
        let promptRequests = FileManager.default.temporaryDirectory
            .appendingPathComponent("gnostic-acp-busy-prompts-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: promptStarted)
            try? FileManager.default.removeItem(at: promptRequests)
        }
        guard let harness = try await ACPFrontendHarness.start(
            environment: [
                "GNOSTIC_ACP_FIXTURE_PROMPT_STARTED_FILE": promptStarted.path,
                "GNOSTIC_ACP_FIXTURE_PROMPT_REQUEST_FILE": promptRequests.path,
            ]
        ) else { return }
        let wire = harness.wire

        let activeID = await harness.prompt("[fixture:wait]")
        for _ in 0..<500 where !FileManager.default.fileExists(atPath: promptStarted.path) {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(FileManager.default.fileExists(atPath: promptStarted.path), "The first prompt never reached the Runtime.")
        await wire.markBoundary()

        let rejectedID = await harness.prompt("second distinct prompt", clientTurnID: "second")
        let rejected = await wire.response(id: rejectedID, timeout: .seconds(8))
        if let error = rejected?.error {
            #expect(error.code == -32001)
            #expect(error.message == "Timeline is busy")
            #expect(error.data == .dictionary(["code": .string("timelineBusy"), "retryable": .boolean(true)]))
        } else {
            Issue.record("The second prompt was queued instead of rejected: \(String(describing: rejected)).")
        }
        // The rejected prompt is not part of the Timeline: no message, state, or
        // error update may mention it.
        let afterBoundary = await wire.notificationsAfterBoundary()
        #expect(
            !afterBoundary.contains { $0.contains("second distinct prompt") },
            "A rejected prompt was published as a session update."
        )
        #expect(
            !afterBoundary.contains { $0.contains(#""state":"idle""#) },
            "A rejected prompt ended the active Turn's visible state."
        )

        // This rejection came from the dispatcher's per-session guard. Only the
        // active Turn's prompt reached the Runtime.
        #expect(promptCount(promptRequests) == 1, "The rejected prompt reached the Runtime.")

        await harness.send("session/cancel", #"{"sessionId":"\#(harness.sessionID)"}"#)
        let cancelled = await wire.response(id: activeID, timeout: .seconds(20))
        #expect(cancelled?.result != nil, "The cancelled prompt must answer.")

        // The frontend can answer before the Node releases the Timeline.
        // Retry only an explicit refusal, keeping the same Turn identity.
        let deadline = ContinuousClock.now + .seconds(20)
        while true {
            let retriedID = await harness.prompt("second distinct prompt", clientTurnID: "second")
            let retried = await wire.response(id: retriedID, timeout: ContinuousClock.now.duration(to: deadline))
            if let error = retried?.error, error.code == -32001,
               error.data == .dictionary(["code": .string("timelineBusy"), "retryable": .boolean(true)]),
               error.message == "Timeline is busy" {
                try await Task.sleep(for: .milliseconds(100))
                if ContinuousClock.now < deadline { continue }
            }
            #expect(retried?.result != nil, "Expected admission after cancellation, got \(String(describing: retried)).")
            break
        }
        #expect(promptCount(promptRequests) == 2, "The Runtime must receive each prompt exactly once.")
        await harness.tearDown()
    }

    enum Ending: CaseIterable { case close, cancelNotification }

    @Test(
        "closing a session, or a cancel right before the end, cancels the running Turn at the Runtime",
        .timeLimit(.minutes(2)),
        .enabled(
            if: ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"] != nil,
            "GNOSTIC_ACP_AGENT_FIXTURE is not set"
        ),
        arguments: Ending.allCases
    )
    @MainActor
    func endingASessionCancelsItsTurn(_ ending: Ending) async throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("gnostic-acp-close-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let started = scratch.appendingPathComponent("started"), cancelled = scratch.appendingPathComponent("cancelled")
        guard let harness = try await ACPFrontendHarness.start(environment: [
            "GNOSTIC_ACP_FIXTURE_PROMPT_STARTED_FILE": started.path,
            "GNOSTIC_ACP_FIXTURE_CANCEL_FILE": cancelled.path,
        ]) else { return }
        _ = await harness.prompt("[fixture:wait]")
        for _ in 0..<500 where !FileManager.default.fileExists(atPath: started.path) {
            try await Task.sleep(for: .milliseconds(20))
        }
        let params = #"{"sessionId":"\#(harness.sessionID)"}"#
        switch ending {
        case .close:
            let closeID = await harness.send("session/close", params)
            let closed = try #require(await harness.wire.response(id: closeID, timeout: .seconds(20)))
            #expect(closed.error == nil)
        case .cancelNotification:
            await harness.notify("session/cancel", params)
        }
        // A client can end `gnostic acp` as soon as it has the answer.
        await harness.stopClient()
        for _ in 0..<500 where promptCount(cancelled) == 0 {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(promptCount(cancelled) == 1, "The Runtime never got the cancel.")
        await harness.tearDown()
    }

    @Test(
        "a cancel or a close right after a prompt keeps the prompt from the Runtime",
        .timeLimit(.minutes(2)),
        .enabled(
            if: ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"] != nil,
            "GNOSTIC_ACP_AGENT_FIXTURE is not set"
        ),
        arguments: ["session/cancel", "session/close"]
    )
    @MainActor
    func earlyCancelStopsThePrompt(_ method: String) async throws {
        let prompts = FileManager.default.temporaryDirectory.appendingPathComponent("gnostic-acp-early-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: prompts) }
        guard let harness = try await ACPFrontendHarness.start(
            environment: ["GNOSTIC_ACP_FIXTURE_PROMPT_REQUEST_FILE": prompts.path]
        ) else { return }
        // A prompt with its own Turn ID first asks the Node for that Turn, so the
        // other request arrives before the prompt starts a Turn.
        // The end of an identical retry must not clear the cancellation.
        let promptIDs = [
            await harness.prompt("[fixture:wait]", clientTurnID: "early"),
            await harness.prompt("[fixture:wait]", clientTurnID: "early"),
        ]
        let endID = await harness.send(method, #"{"sessionId":"\#(harness.sessionID)"}"#)
        #expect(await harness.wire.response(id: endID, timeout: .seconds(10))?.error == nil)
        for promptID in promptIDs {
            #expect(await harness.wire.response(id: promptID, timeout: .seconds(10)) != nil, "The prompt must end.")
        }
        #expect(promptCount(prompts) == 0, "The Runtime got a prompt that was cancelled before.")
        await harness.tearDown()
    }

    @Test(
        "ending either identical request leaves the running Turn reachable by session cancel or close",
        .timeLimit(.minutes(2)),
        .enabled(
            if: ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"] != nil,
            "GNOSTIC_ACP_AGENT_FIXTURE is not set"
        ),
        arguments: ["session/cancel", "session/close"], [false, true]
    )
    @MainActor
    func retryCancellation(_ method: String, cancelOriginal: Bool) async throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("gnostic-acp-retry-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let prompts = scratch.appendingPathComponent("prompts"), cancelled = scratch.appendingPathComponent("cancelled")
        guard let harness = try await ACPFrontendHarness.start(environment: [
            "GNOSTIC_ACP_FIXTURE_PROMPT_REQUEST_FILE": prompts.path,
            "GNOSTIC_ACP_FIXTURE_CANCEL_FILE": cancelled.path,
            "GNOSTIC_ACP_FIXTURE_PROMPT_PROGRESS_INTERVAL_MS": "100",
        ]) else { return }
        let wire = harness.wire
        // Each request announces running once, on its first update. Wait for
        // the original before sending the retry so the retry registers last.
        func waitForUpdates(_ fragment: String, count: Int = 1) async {
            for _ in 0..<20 {
                let updates = await wire.notificationsAfterBoundary()
                if updates.filter({ $0.contains(fragment) }).count >= count { return }
            }
            Issue.record("Expected \(count) updates containing \(fragment).")
        }
        let original = await harness.prompt("[fixture:wait]", clientTurnID: "retry")
        await waitForUpdates(#""state":"running""#)
        let retry = await harness.prompt("[fixture:wait]", clientTurnID: "retry")
        await waitForUpdates(#""state":"running""#, count: 2)

        let (ended, remaining) = cancelOriginal ? (original, retry) : (retry, original)
        await harness.notify("$/cancel_request", #"{"requestId":\#(ended)}"#)
        #expect(await wire.response(id: ended, timeout: .seconds(5))?.error?.code == -32800)
        // The JSON-RPC reply precedes handler cleanup. Observe further progress
        // on the surviving request before ending the session.
        await wire.markBoundary()
        await waitForUpdates("agent_message_chunk")
        #expect(promptCount(cancelled) == 0)
        #expect(await wire.response(id: remaining, timeout: .zero) == nil)
        #expect(try await !harness.turnEnded("retry"))

        let end = await harness.send(method, #"{"sessionId":"\#(harness.sessionID)"}"#)
        #expect(await wire.response(id: end, timeout: .seconds(5))?.result != nil)
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if try await harness.turnEnded("retry"), promptCount(cancelled) > 0 { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(try await harness.turnEnded("retry"), "The Turn is still running at the Node.")
        #expect(promptCount(cancelled) == 1, "The Runtime must receive one cancellation.")
        #expect(promptCount(prompts) == 1, "An identical retry must not resubmit the prompt.")
        // The close error can take a full discovery window to check for a lost Timeline.
        #expect(await wire.response(id: remaining, timeout: .seconds(20)) != nil)
        await harness.tearDown()
    }

    @Test(
        "the Node rejects a prompt that reaches a busy Timeline through a second connection, and the Runtime sees one prompt",
        .timeLimit(.minutes(2)),
        .enabled(
            if: ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"] != nil,
            "GNOSTIC_ACP_AGENT_FIXTURE is not set"
        )
    )
    @MainActor
    func nodeRejectsAPromptFromASecondConnection() async throws {
        let promptStarted = FileManager.default.temporaryDirectory
            .appendingPathComponent("gnostic-acp-busy-node-started-\(UUID().uuidString)")
        let promptRequests = FileManager.default.temporaryDirectory
            .appendingPathComponent("gnostic-acp-busy-node-prompts-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: promptStarted)
            try? FileManager.default.removeItem(at: promptRequests)
        }
        guard let harness = try await ACPFrontendHarness.start(
            environment: [
                "GNOSTIC_ACP_FIXTURE_PROMPT_STARTED_FILE": promptStarted.path,
                "GNOSTIC_ACP_FIXTURE_PROMPT_REQUEST_FILE": promptRequests.path,
            ]
        ) else { return }
        let second = try await harness.openSecondConnection()

        let activeID = await harness.prompt("[fixture:wait]")
        for _ in 0..<500 where !FileManager.default.fileExists(atPath: promptStarted.path) {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(FileManager.default.fileExists(atPath: promptStarted.path), "The first prompt never reached the Runtime.")
        await second.wire.markBoundary()

        // The second connection holds no reservation for the session, so only
        // the Node's coordinator can reject this prompt.
        let rejectedID = await second.prompt("second connection prompt")
        let rejected = await second.wire.response(id: rejectedID, timeout: .seconds(8))
        if let error = rejected?.error {
            #expect(error.code == -32001)
            #expect(error.message == "Timeline is busy")
            #expect(error.data == .dictionary(["code": .string("timelineBusy"), "retryable": .boolean(true)]))
        } else {
            Issue.record("The Node queued the second connection's prompt: \(String(describing: rejected)).")
        }
        let afterBoundary = await second.wire.notificationsAfterBoundary()
        #expect(
            !afterBoundary.contains { $0.contains("second connection prompt") },
            "A prompt the Node rejected was published as a session update."
        )
        #expect(promptCount(promptRequests) == 1, "The rejected prompt reached the Runtime.")

        await harness.send("session/cancel", #"{"sessionId":"\#(harness.sessionID)"}"#)
        _ = await harness.wire.response(id: activeID, timeout: .seconds(20))
        await harness.tearDown()
    }

    /// ACP v2 names the request `requestId`. Gnostic read `id` up to 0.6.0-rc.5.
    @Test("a cancel request ends the request it names", arguments: ["requestId", "id"], [JSONRPCIdentifier.number(2), .string("two")])
    func cancelRequestNamesARequest(key: String, id: JSONRPCIdentifier) async throws {
        let wire = ACPWireCapture()
        let session = JSONRPCSession(
            handler: { _ in
                try await Task.sleep(for: .seconds(30))
                return .dictionary([:])
            },
            output: { data in wire.record(frame: data) },
            initialize: { .dictionary([:]) }
        )
        let requestID = String(decoding: try JSONEncoder().encode(id), as: UTF8.self)
        let frames = [
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":2}}"#,
            #"{"jsonrpc":"2.0","id":\#(requestID),"method":"session/prompt","params":{}}"#,
            #"{"jsonrpc":"2.0","method":"$/cancel_request","params":{"\#(key)":\#(requestID)}}"#,
        ]
        for frame in frames { await session.receive(Data(frame.utf8 + [0x0A])) }
        #expect(await wire.response(id: id, timeout: .seconds(3))?.error?.code == -32800)
        await session.finish()
    }
}
