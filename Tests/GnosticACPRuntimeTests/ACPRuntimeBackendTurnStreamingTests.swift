// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
@testable import GnosticACPRuntime
@testable import GnosticCore
import GnosticProtocol
import Testing

extension ACPRuntimeBackendTests {
    @Test("same-Timeline concurrent Turns do not replace active cancellation state")
    @MainActor
    func concurrentTurnsOnOneTimelineAreRejectedWithoutReplacingActiveTurn() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let promptStarted = stateHome.url.appendingPathComponent("prompt-started")
        let backend = try backend(
            settings: fixtureSettings(
                stateHome: stateHome.url,
                promptDelayMilliseconds: 1_000,
                promptStartedFile: promptStarted
            ),
            timelines: [.init(id: timelineID, title: "Single active Turn")]
        )
        let first = Task {
            try await backend.runTurn(
                .init(timelineID: timelineID, message: "first"),
                updates: RecordingUpdateSink()
            )
        }
        for _ in 0..<200 where !FileManager.default.fileExists(atPath: promptStarted.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(FileManager.default.fileExists(atPath: promptStarted.path))

        do {
            _ = try await backend.runTurn(
                .init(timelineID: timelineID, message: "second"),
                updates: RecordingUpdateSink()
            )
            Issue.record("A second same-Timeline Turn unexpectedly replaced the active Turn.")
        } catch let RuntimeBackendError.terminal(failure) {
            #expect(failure.code == "acpTurnAlreadyActive")
        }
        #expect(try await first.value == "fixture reply: first")
        await backend.shutdown()
    }

    @Test("scoped cancellation reaches one ACP session and preserves another Timeline Turn")
    @MainActor
    func scopedCancellationStopsOnlyTheAddressedTimeline() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let firstTimelineID = UUID()
        let secondTimelineID = UUID()
        let cancelFile = stateHome.url.appendingPathComponent("cancelled-sessions.txt")
        let promptStarted = stateHome.url.appendingPathComponent("prompt-started")
        let backend = try backend(
            settings: fixtureSettings(
                stateHome: stateHome.url,
                promptStartedFile: promptStarted,
                cancellationFile: cancelFile
            ),
            timelines: [
                .init(id: firstTimelineID, title: "Cancel target"),
                .init(id: secondTimelineID, title: "Concurrent survivor"),
            ]
        )
        let cancelledUpdates = RecordingUpdateSink()
        let first = Task {
            try await backend.runTurn(
                .init(timelineID: firstTimelineID, message: "[fixture:wait]", clientTurnID: "turn-a"),
                updates: cancelledUpdates
            )
        }
        let second = Task {
            try await backend.runTurn(
                .init(timelineID: secondTimelineID, message: "survive", clientTurnID: "turn-b"),
                updates: RecordingUpdateSink()
            )
        }
        for _ in 0..<200 where !FileManager.default.fileExists(atPath: promptStarted.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(FileManager.default.fileExists(atPath: promptStarted.path))

        await backend.cancelTurn(timelineID: firstTimelineID, clientTurnID: " turn-a ")

        do {
            _ = try await first.value
            Issue.record("The addressed ACP Turn unexpectedly completed successfully.")
        } catch let error as RuntimeBackendError {
            guard case .cancelled = error else {
                Issue.record("Expected ACP cancellation, received \(error).")
                await backend.shutdown()
                return
            }
        }
        do {
            #expect(try await second.value == "fixture reply: survive")
        } catch {
            Issue.record("The unrelated Timeline Turn failed after scoped cancellation: \(error).")
        }
        // The Runtime records `session/cancel` as it processes it, after the
        // Turn ended, so wait for the record instead of racing it.
        for _ in 0..<200 where wireEvents(cancelFile).isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        let cancellationIDs = wireEvents(cancelFile)
        let sessionsData = try Data(contentsOf: stateHome.url.appendingPathComponent("\(backend.identity.id.uuidString).json"))
        let sessions = try #require(JSONSerialization.jsonObject(with: sessionsData) as? [String: [String: Any]])
        let targetSessionID = try #require(sessions[firstTimelineID.uuidString]?["sessionID"] as? String)
        #expect(cancellationIDs == [targetSessionID])
        #expect(await cancelledUpdates.updates.allSatisfy { $0.text != "late update" })
        await backend.shutdown()
    }

    @Test("runTurn streams assistant and tool updates before a terminal completion")
    @MainActor
    func runTurnStreamsFixtureEvents() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let backend = try fixtureBackend(timelines: [.init(id: timelineID, title: "Configured")], stateHome: stateHome.url)
        let sink = RecordingUpdateSink()

        let result = try await backend.runTurn(
            .init(timelineID: timelineID, message: "hello"),
            updates: sink
        )

        #expect(result == "fixture reply: hello")
        let updates = await sink.updates
        #expect(updates.map(\.kind) == [
            .assistantText,
            .assistantText,
            .toolCall,
            .toolState,
            .completion,
        ])
        #expect(updates.map(\.text).compactMap { $0 }.joined() == "fixture reply: hello")
        #expect(updates[2].toolState?.toolStatus == .pending)
        #expect(updates[3].toolState?.toolStatus == .completed)
        #expect(updates.last?.terminal == true)

        let limitedSink = RecordingUpdateSink()
        let limited = try await backend.runTurn(
            .init(timelineID: timelineID, message: "[fixture:max-tokens]"),
            updates: limitedSink
        )
        #expect(limited == "fixture reply: [fixture:max-tokens]")
        #expect(await limitedSink.updates.last?.kind == TurnUpdateKind.completion)
        #expect(await limitedSink.updates.last?.reasonCode == "maxTokens")

        let refusedSink = RecordingUpdateSink()
        do {
            _ = try await backend.runTurn(
                .init(timelineID: timelineID, message: "[fixture:refusal]"),
                updates: refusedSink
            )
            Issue.record("Expected the fixture's refusal stop reason to be terminal.")
        } catch let RuntimeBackendError.terminal(failure) {
            #expect(failure.code == "refusal")
        }
        #expect(await refusedSink.updates.last?.kind == TurnUpdateKind.error)
        await backend.shutdown()
    }

    @Test("a patch without a status keeps the tool completed")
    @MainActor
    func patchWithoutStatusKeepsTheToolCompleted() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let backend = try fixtureBackend(timelines: [.init(id: timelineID, title: "Configured")], stateHome: stateHome.url)
        let sink = RecordingUpdateSink()

        _ = try await backend.runTurn(.init(timelineID: timelineID, message: "[fixture:tool-patch]"), updates: sink)

        let states = await sink.updates.compactMap(\.toolState)
        #expect(states.map(\.status) == ["pending", "completed", "completed"])
        #expect(states.last?.title == "Edited fixture file")
        #expect(states.last?.kind == "edit")
        #expect(states.last?.locations == [TurnToolLocation(path: "/fixture/notes.txt", line: 3)])

        // A later Turn can use the same tool call ID. It starts from nothing.
        let second = RecordingUpdateSink()
        _ = try await backend.runTurn(.init(timelineID: timelineID, message: "[fixture:tool-patch]"), updates: second)
        let first = await second.updates.first { $0.toolState != nil }
        #expect(first?.kind == .toolCall)
        #expect(first?.toolState?.status == "pending")
        #expect(first?.toolState?.locations == [])
        await backend.shutdown()
    }

    @Test("a Turn ends when the agent reports an idle without a stop reason")
    @MainActor
    func idleWithoutStopReasonEndsTheTurn() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let backend = try fixtureBackend(timelines: [.init(id: timelineID, title: "Configured")], stateHome: stateHome.url)
        let sink = RecordingUpdateSink()

        // An omitted stop reason ends the Turn with an unspecified reason,
        // which is neither success nor failure (ADR 0019 §2).
        let result = try await backend.runTurn(
            .init(timelineID: timelineID, message: "[fixture:idle-without-stop-reason]"),
            updates: sink
        )

        #expect(result == "fixture reply: [fixture:idle-without-stop-reason]")
        #expect(await sink.updates.last?.kind == .completion)
        await backend.shutdown()
    }

    @Test("a whole agent message upsert replaces the accumulated assistant text")
    @MainActor
    func wholeAgentMessageUpsertBecomesTheAssistantText() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let backend = try fixtureBackend(timelines: [.init(id: timelineID, title: "Configured")], stateHome: stateHome.url)
        let sink = RecordingUpdateSink()

        let result = try await backend.runTurn(
            .init(timelineID: timelineID, message: "[fixture:agent-message]"),
            updates: sink
        )

        #expect(result == "upserted reply: [fixture:agent-message]")
        let texts = await sink.updates.map(\.text).compactMap { $0 }
        #expect(texts == ["upserted reply: [fixture:agent-message]"])
        await backend.shutdown()
    }

    @Test("a whole-message update replaces only its own message in the Turn result")
    @MainActor
    func wholeAgentMessageKeepsOtherMessages() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let backend = try fixtureBackend(timelines: [.init(id: timelineID, title: "Configured")], stateHome: stateHome.url)
        let sink = RecordingUpdateSink()

        let result = try await backend.runTurn(
            .init(timelineID: timelineID, message: "[fixture:replace-first-message]"),
            updates: sink
        )

        #expect(result == "final second")
        // The live stream only appends, so it holds the draft too (D43 on #551).
        #expect(await sink.updates.compactMap(\.text) == ["draft", " second", "final"])
        await backend.shutdown()
    }

    @Test("prompt deadline exceeds the shorter protocol default")
    @MainActor
    func promptDeadlineIsSeparateFromProtocolDefault() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let backend = try backend(
            settings: fixtureSettings(
                stateHome: stateHome.url,
                promptProgressDurationMilliseconds: 2_500,
                promptProgressIntervalMilliseconds: 250
            ),
            timelines: [.init(id: timelineID, title: "Long Turn")],
            // Also bounds `initialize`, which starts the Node.js fixture.
            protocolTimeoutSeconds: 2,
            promptTimeoutSeconds: 10
        )
        let sink = RecordingUpdateSink()

        let response = try await backend.runTurn(
            .init(timelineID: timelineID, message: "do long work"),
            updates: sink
        )

        #expect(response.contains("fixture reply: do long work"))
        #expect(await sink.updates.filter { $0.kind == TurnUpdateKind.assistantText }.count >= 6)
        #expect(try await backend.operatedTimelines().map(\.id) == [timelineID])
        await backend.shutdown()
    }

    @Test("agent terminal failures are terminal and leave the backend usable")
    @MainActor
    func agentFailureIsTerminal() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        var settings = try fixtureSettings(stateHome: stateHome.url)
        settings["env.ORDINARY_TEXT"] = .string("fixture")
        let backend = try backend(
            settings: settings,
            secrets: ["env-secret.API_TOKEN": .string("terminal")],
            timelines: [.init(id: timelineID, title: "Configured")]
        )
        do {
            _ = try await backend.runTurn(
                .init(timelineID: timelineID, message: "[fixture:terminal-error]"),
                updates: RecordingUpdateSink()
            )
            Issue.record("Expected the fixture's terminal error.")
        } catch let RuntimeBackendError.terminal(failure) {
            #expect(failure.message.contains("fixture [REDACTED] error"))
            #expect(!failure.message.contains("terminal"))
        }
        #expect(try await backend.operatedTimelines().map(\.id) == [timelineID])
        await backend.shutdown()
    }
}
