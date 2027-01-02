// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
@testable import GnosticACPRuntime
import GnosticACPWire
@_spi(RuntimeHost) import GnosticCore
@testable import GnosticCore
import GnosticProtocol
import Testing

extension ACPRuntimeBackendTests {
    private actor JournalFailingPermissionService: RuntimeBackendPermissionService {
        let journal: TimelineJournal
        private(set) var injectedFailure = false

        init(journal: TimelineJournal) { self.journal = journal }

        func requestApproval(for request: BackendPermissionRequest) async -> PermissionDecision {
            do {
                let url = await journal.fileURL
                try FileManager.default.removeItem(at: url)
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
                do { try await journal.append(.timelineRenamed(title: "write fault")) }
                catch { injectedFailure = true }
            } catch { return .unavailable(reason: "faultInjectionFailed") }
            return .approved
        }
    }

    private actor DelayedPermissionService: RuntimeBackendPermissionService {
        private var decisionContinuation: CheckedContinuation<PermissionDecision, Never>?
        private var receivedRequest: BackendPermissionRequest?
        private(set) var cancellationCount = 0

        func requestApproval(for request: BackendPermissionRequest) async -> PermissionDecision {
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    receivedRequest = request
                    decisionContinuation = continuation
                }
            } onCancel: {
                Task { await self.recordCancellation() }
            }
        }

        func waitForRequest(timeout: Duration = .seconds(5)) async -> BackendPermissionRequest? {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: timeout)
            while clock.now < deadline {
                if let receivedRequest { return receivedRequest }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return receivedRequest
        }

        func resolve(_ decision: PermissionDecision) {
            decisionContinuation?.resume(returning: decision)
            decisionContinuation = nil
        }

        private func recordCancellation() { cancellationCount += 1 }
    }

    @Test("A pending permission shows the command live and omits it from durable replay")
    @MainActor
    func commandPermissionDetail() async throws {
        let home = try makeTemporaryStateHome()
        defer { home.cleanup() }
        let timelineID = UUID(), turn = "command-permission"
        let log = home.url.appendingPathComponent("turn-events-v1.jsonl")
        let journals = TimelineJournalStore(directoryURL: home.url.appendingPathComponent("journals"))
        let updates = TurnUpdateStore()
        try await updates.enableDurability(at: log)
        let coordinator = PermissionCoordinator(updates: updates, unansweredBound: .seconds(10))
        let instance = try backend(
            settings: fixtureSettings(stateHome: home.url),
            timelines: [.init(id: timelineID, title: "Command")],
            permission: coordinator,
            optionalCapabilities: [TimelineJournalRecorder(journals: journals)]
        )
        let events = await updates.events()
        let reader = Task { () -> TurnPermissionState? in
            for await event in events {
                guard let state = event.update.permissionState, state.permissionStatus == .pending else { continue }
                _ = await coordinator.respond(
                    correlationID: state.correlationID, timelineID: timelineID, clientTurnID: turn, approved: true
                )
                return state
            }
            return nil
        }
        defer { reader.cancel() }
        _ = try await instance.runTurn(
            .init(timelineID: timelineID, message: "[fixture:permission-command]", clientTurnID: turn),
            updates: RecordingUpdateSink()
        )
        await instance.shutdown()
        await updates.finish()
        let state = try #require(await reader.value)
        #expect(state.toolCallID == "fixture-command-id")
        #expect(state.title.utf8.count <= 256)
        #expect(state.titleTruncated == true)
        #expect(state.detail == TurnPermissionDetail(
            kind: .command, text: "echo fixture-private-command", cwd: "/fixture/private-directory"
        ))
        let journal = try await journals.journal(for: timelineID)
        for file in [log, await journal.fileURL] {
            let contents = try String(contentsOf: file, encoding: .utf8)
            #expect(!contents.contains("fixture-private-command"))
            #expect(!contents.contains("private-directory"))
        }
        let restored = TurnUpdateStore()
        try await restored.enableDurability(at: log)
        let replay = try await restored.replay(timelineID: timelineID, clientTurnID: turn)
        let pending = try #require(replay.updates.compactMap(\.permissionState).first { $0.permissionStatus == .pending })
        #expect(pending.detailUnavailable == true)
        #expect(pending.detail == nil)
    }

    @Test("fixture permission requests are mediated and approved using the advertised allow-once option", arguments: [true, false])
    @MainActor
    func fixturePermissionRequestCanBeApproved(hasInput: Bool) async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let store = TimelineJournalStore(directoryURL: stateHome.url.appendingPathComponent("journals"))
        let permission = RecordingPermissionService(decision: .approved)
        let backend = try backend(
            settings: fixtureSettings(stateHome: stateHome.url, permissionPrompt: true),
            timelines: [.init(id: timelineID, title: "Configured")],
            permission: permission,
            optionalCapabilities: [TimelineJournalRecorder(journals: store)]
        )

        let prompt = hasInput ? "approve permission" : "[fixture:permission-no-input]"
        let response = try await backend.runTurn(
            .init(timelineID: timelineID, message: prompt, clientTurnID: "approve-once"),
            updates: RecordingUpdateSink()
        )

        #expect(response == "fixture reply: \(prompt)")
        let requests = await permission.requests
        #expect(requests.count == 1)
        #expect(requests.first?.timelineID == timelineID)
        #expect(requests.first?.clientTurnID == "approve-once")
        #expect(requests.first?.toolCallID == "fixture-permission-tool")
        #expect(requests.first?.title == "Inspect fixture input")
        let expectedInput = TurnPermissionDetail(kind: .toolInput, text: #"{"path":"fixture-private-tool-path"}"#)
        #expect(requests.first?.detail == (hasInput ? expectedInput : nil))
        let journal = try await store.journal(for: timelineID)
        let records = try await journal.replay()
        let decisionIndex = records.firstIndex { record in
            if case let .permissionDecision(_, clientTurnID, decision, approved, _, _, _) = record.payload {
                return clientTurnID == "approve-once" && decision == "approved" && approved
            }
            return false
        }
        #expect(decisionIndex != nil)
        let persisted = try String(contentsOf: await journal.fileURL, encoding: .utf8)
        #expect(!persisted.contains("fixture-private-tool-path"))
        await backend.shutdown()
    }

    @Test("ACP cancels approval when its Timeline journal becomes unwritable")
    @MainActor
    func permissionFailsClosedWhenJournalQuarantines() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let store = TimelineJournalStore(directoryURL: stateHome.url.appendingPathComponent("journals"))
        let journal = try await store.journal(for: timelineID)
        let permission = JournalFailingPermissionService(journal: journal)
        let resultFile = stateHome.url.appendingPathComponent("permission-result.json")
        let instance = try backend(
            settings: fixtureSettings(
                stateHome: stateHome.url, permissionPrompt: true, permissionOutcome: "cancelled",
                permissionResultFile: resultFile
            ),
            timelines: [.init(id: timelineID, title: "Permission")], permission: permission,
            optionalCapabilities: [TimelineJournalRecorder(journals: store)]
        )
        do {
            _ = try await instance.runTurn(
                .init(timelineID: timelineID, message: "fail closed", clientTurnID: "fail-closed"), updates: RecordingUpdateSink()
            )
        } catch { /* The quarantined journal also rejects subsequent ACP updates. */ }
        #expect(await permission.injectedFailure)
        let outcome = try String(contentsOf: resultFile, encoding: .utf8)
        #expect(outcome == #"{"outcome":"cancelled"}"#)
        await instance.shutdown()
    }

    @Test("fixture permission denial maps to the advertised reject-once option")
    @MainActor
    func fixturePermissionRequestCanBeDenied() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let permission = RecordingPermissionService(decision: .denied)
        let backend = try backend(
            settings: fixtureSettings(
                stateHome: stateHome.url,
                permissionPrompt: true,
                permissionOutcome: "selected:reject-once"
            ),
            timelines: [.init(id: timelineID, title: "Configured")],
            permission: permission
        )

        let response = try await backend.runTurn(
            .init(timelineID: timelineID, message: "deny permission", clientTurnID: "deny-once"),
            updates: RecordingUpdateSink()
        )

        #expect(response == "fixture reply: deny permission")
        #expect(await permission.requests.count == 1)
        await backend.shutdown()
    }

    @Test("Claude Agent approval selects its narrow allow option, not allow_always")
    @MainActor
    func claudePermissionApprovalSelectsAllow() async throws {
        try await assertClaudePermission(
            decision: .approved,
            permissionOutcome: "selected:allow"
        )
    }

    @Test("Claude Agent denial selects its reject option")
    @MainActor
    func claudePermissionDenialSelectsReject() async throws {
        try await assertClaudePermission(
            decision: .denied,
            permissionOutcome: "selected:reject"
        )
    }

    @MainActor
    private func assertClaudePermission(
        decision: PermissionDecision,
        permissionOutcome: String
    ) async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let permission = RecordingPermissionService(decision: decision)
        let backend = try backend(
            settings: fixtureSettings(
                stateHome: stateHome.url,
                permissionPrompt: true,
                permissionOutcome: permissionOutcome,
                claudePermissionOptions: true
            ),
            timelines: [.init(id: timelineID, title: "Configured")],
            permission: permission,
            promptTimeoutSeconds: 5
        )

        let response = try await backend.runTurn(
            .init(timelineID: timelineID, message: "handle Claude permission", clientTurnID: "claude-permission"),
            updates: RecordingUpdateSink()
        )

        #expect(response == "fixture reply: handle Claude permission")
        let requests = await permission.requests
        #expect(requests.count == 1)
        #expect(requests.first?.timelineID == timelineID)
        #expect(requests.first?.clientTurnID == "claude-permission")
        await backend.shutdown()
    }

    @Test("a request with persistent options too reaches the user and gets a one-time answer", arguments: [
        (PermissionDecision.approved, "selected:allow-once"), (.denied, "selected:reject-once"),
    ])
    @MainActor
    func fourOptionRequestGetsAOneTimeAnswer(_ decision: PermissionDecision, _ outcome: String) async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let permission = RecordingPermissionService(decision: decision)
        let backend = try backend(
            settings: fixtureSettings(stateHome: stateHome.url, permissionPrompt: true, permissionOutcome: outcome),
            timelines: [.init(id: timelineID, title: "Configured")],
            permission: permission
        )
        let text = "[fixture:permission-four] go"
        let response = try await backend.runTurn(
            .init(timelineID: timelineID, message: text, clientTurnID: "four"), updates: RecordingUpdateSink()
        )
        #expect(response == "fixture reply: \(text)")
        #expect(await permission.requests.count == 1)
        await backend.shutdown()
    }

    @Test("the option that the client chose reaches the Runtime")
    @MainActor
    func chosenOptionReachesTheRuntime() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let permission = RecordingPermissionService(decision: .selected(optionID: "allow-always"))
        let backend = try backend(
            settings: fixtureSettings(
                stateHome: stateHome.url, permissionPrompt: true, permissionOutcome: "selected:allow-always"
            ),
            timelines: [.init(id: timelineID, title: "Configured")],
            permission: permission
        )
        let text = "[fixture:permission-four] go"
        let response = try await backend.runTurn(
            .init(timelineID: timelineID, message: text, clientTurnID: "chosen"), updates: RecordingUpdateSink()
        )
        #expect(response == "fixture reply: \(text)")
        let request = try #require(await permission.requests.first)
        #expect(request.options.map(\.optionID) == ["allow-always", "allow-once", "reject-always", "reject-once"])
        await backend.shutdown()
    }

    /// Answers slowly, so that a second request would overlap the first one.
    private actor OverlapProbePermissionService: RuntimeBackendPermissionService {
        private(set) var toolCallIDs: [String?] = []
        private(set) var mostOpen = 0
        private var open = 0

        func requestApproval(for request: BackendPermissionRequest) async -> PermissionDecision {
            toolCallIDs.append(request.toolCallID)
            open += 1
            mostOpen = max(mostOpen, open)
            try? await Task.sleep(for: .milliseconds(500))
            open -= 1
            return .approved
        }
    }

    @Test("two requests of one Turn reach the client one at a time")
    @MainActor
    func requestsOfOneTurnDoNotOverlap() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let permission = OverlapProbePermissionService()
        let backend = try backend(
            settings: fixtureSettings(stateHome: stateHome.url),
            timelines: [.init(id: timelineID, title: "Two requests")], permission: permission
        )
        let text = "[fixture:permission-two] go"
        let reply = try await backend.runTurn(
            .init(timelineID: timelineID, message: text, clientTurnID: "two"), updates: RecordingUpdateSink()
        )
        #expect(reply == "fixture reply: \(text)")
        #expect(Set(await permission.toolCallIDs) == ["fixture-permission-tool", "fixture-permission-second"])
        #expect(await permission.mostOpen == 1)
        await backend.shutdown()
    }

    @Test("a cancelled Turn answers its open request and the one that waits")
    @MainActor
    func cancelAnswersTheWaitingRequestToo() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let results = stateHome.url.appendingPathComponent("permission-result.json")
        let second = stateHome.url.appendingPathComponent("permission-result.json.second")
        let permission = DelayedPermissionService()
        let backend = try backend(
            settings: fixtureSettings(
                stateHome: stateHome.url, permissionPrompt: true, permissionOutcome: "cancelled",
                permissionResultFile: results
            ),
            timelines: [.init(id: timelineID, title: "Two requests")], permission: permission
        )
        let turn = Task {
            try await backend.runTurn(
                .init(timelineID: timelineID, message: "[fixture:permission-two] [fixture:wait-after-permission]", clientTurnID: "two"),
                updates: RecordingUpdateSink()
            )
        }
        #expect(await permission.waitForRequest() != nil)
        // The other request has time to arrive and to wait behind this one.
        try await Task.sleep(for: .milliseconds(300))
        await backend.cancelTurn(timelineID: timelineID, clientTurnID: "two")
        await #expect(throws: RuntimeBackendError.cancelled) { _ = try await turn.value }
        for file in [results, second] {
            for _ in 0..<300 where !FileManager.default.fileExists(atPath: file.path) {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(try String(contentsOf: file, encoding: .utf8) == #"{"outcome":"cancelled"}"#)
        }
        await backend.shutdown()
    }

    @Test("a Turn on another Timeline ends while a permission request is open")
    @MainActor
    func openPermissionDoesNotBlockTheConnection() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let asking = UUID(), other = UUID()
        let permission = DelayedPermissionService()
        let backend = try backend(
            settings: fixtureSettings(stateHome: stateHome.url),
            timelines: [.init(id: asking, title: "Asking"), .init(id: other, title: "Other")],
            permission: permission,
            promptTimeoutSeconds: 10
        )
        let open = Task {
            try await backend.runTurn(
                .init(timelineID: asking, message: "[fixture:permission] ask", clientTurnID: "asking"),
                updates: RecordingUpdateSink()
            )
        }
        #expect(await permission.waitForRequest() != nil)
        let reply = try await backend.runTurn(
            .init(timelineID: other, message: "hello", clientTurnID: "other"), updates: RecordingUpdateSink()
        )
        #expect(reply == "fixture reply: hello")
        await permission.resolve(.approved)
        #expect(try await open.value == "fixture reply: [fixture:permission] ask")
        await backend.shutdown()
    }

    @Test("two Runtimes that count their requests alike get different correlation IDs")
    @MainActor
    func correlationIDsAreUniqueAcrossRuntimes() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let permission = RecordingPermissionService(decision: .approved)
        for name in ["one", "two"] {
            let timelineID = UUID()
            let state = stateHome.url.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
            let backend = try backend(
                settings: fixtureSettings(stateHome: state, permissionPrompt: true),
                timelines: [.init(id: timelineID, title: name)],
                permission: permission
            )
            _ = try await backend.runTurn(
                .init(timelineID: timelineID, message: name, clientTurnID: name), updates: RecordingUpdateSink()
            )
            await backend.shutdown()
        }
        let identifiers = await permission.requests.map(\.correlationID)
        #expect(identifiers.count == 2)
        #expect(Set(identifiers).count == 2)
    }

    @Test("unavailable permission mediation cancels the ACP request instead of approving it")
    @MainActor
    func fixturePermissionRequestUnavailableFailsClosed() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let store = TimelineJournalStore(directoryURL: stateHome.url.appendingPathComponent("journals"))
        let permission = RecordingPermissionService(decision: .unavailable(reason: "hostUnavailable"))
        let backend = try backend(
            settings: fixtureSettings(stateHome: stateHome.url, permissionPrompt: true, permissionOutcome: "cancelled"),
            timelines: [.init(id: timelineID, title: "Configured")],
            permission: permission,
            optionalCapabilities: [TimelineJournalRecorder(journals: store)]
        )

        // The fixture asserts the `cancelled` outcome on the wire. The completed
        // reply proves that the unanswered request did not end the Turn.
        let response = try await backend.runTurn(
            .init(timelineID: timelineID, message: "handle unavailable permission", clientTurnID: "unavailable-once"),
            updates: RecordingUpdateSink()
        )

        #expect(response == "fixture reply: handle unavailable permission")
        #expect(await permission.requests.count == 1)
        let records = try await store.journal(for: timelineID).replay()
        let decisions = records.compactMap { record -> (String, Bool)? in
            if case let .permissionDecision(_, clientTurnID, decision, approved, _, _, _) = record.payload,
               clientTurnID == "unavailable-once" {
                return (decision, approved)
            }
            return nil
        }
        #expect(decisions.count == 1)
        #expect(decisions.first?.0 == "unavailable")
        #expect(decisions.first?.1 == false)
        await backend.shutdown()
    }

    @Test("a permission request nobody answers reaches the agent as cancelled, keeps the Turn, and is journaled unavailable")
    @MainActor
    func unansweredPermissionKeepsTheTurn() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let store = TimelineJournalStore(directoryURL: stateHome.url.appendingPathComponent("journals"))
        // No client ever responds to this coordinator. Only its bound can end the request.
        let permission = PermissionCoordinator(updates: TurnUpdateStore(), unansweredBound: .milliseconds(100))
        let backend = try backend(
            settings: fixtureSettings(stateHome: stateHome.url, permissionPrompt: true, permissionOutcome: "cancelled"),
            timelines: [.init(id: timelineID, title: "Configured")],
            permission: permission,
            optionalCapabilities: [TimelineJournalRecorder(journals: store)]
        )

        let response = try await backend.runTurn(
            .init(timelineID: timelineID, message: "nobody answers", clientTurnID: "unanswered-once"),
            updates: RecordingUpdateSink()
        )

        #expect(response == "fixture reply: nobody answers")
        let records = try await store.journal(for: timelineID).replay()
        let decisions = records.compactMap { record -> String? in
            if case let .permissionDecision(_, clientTurnID, decision, approved, _, _, _) = record.payload,
               clientTurnID == "unanswered-once", !approved {
                return decision
            }
            return nil
        }
        #expect(decisions == ["unavailable"])
        await backend.shutdown()
    }

    @Test("missing permission mediation service cancels the ACP request")
    @MainActor
    func missingPermissionServiceFailsClosed() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let backend = try backend(
            settings: fixtureSettings(stateHome: stateHome.url, permissionPrompt: true, permissionOutcome: "cancelled"),
            timelines: [.init(id: timelineID, title: "Configured")]
        )

        let response = try await backend.runTurn(
            .init(timelineID: timelineID, message: "handle missing permission service"),
            updates: RecordingUpdateSink()
        )

        #expect(response == "fixture reply: handle missing permission service")
        await backend.shutdown()
    }

    @Test("options that no client can choose from fail closed and the Turn shows it", arguments: ["duplicate", "empty"])
    @MainActor
    func unsupportedPermissionOptionsFailClosed(_ fault: String) async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let permission = RecordingPermissionService(decision: .approved)
        let backend = try backend(
            settings: fixtureSettings(stateHome: stateHome.url, permissionPrompt: true, permissionOutcome: "cancelled"),
            timelines: [.init(id: timelineID, title: "Configured")],
            permission: permission
        )
        let sink = RecordingUpdateSink()

        let text = "[fixture:permission-\(fault)] go"
        let response = try await backend.runTurn(
            .init(timelineID: timelineID, message: text, clientTurnID: "unusable"), updates: sink
        )

        #expect(response == "fixture reply: \(text)")
        #expect(await permission.requests.isEmpty)
        let states = await sink.updates.compactMap(\.permissionState)
        #expect(states.map(\.permissionStatus) == [.unavailable])
        #expect(states.map(\.toolCallID) == ["fixture-permission-tool"])
        await backend.shutdown()
    }

    @Test("an option of a kind Gnostic does not know reaches the host, and only its ID selects it", arguments: [
        (PermissionDecision.selected(optionID: "authorize"), "selected:authorize"),
        (.approved, "cancelled"),
    ])
    @MainActor
    func unknownOptionKindReachesTheHost(_ decision: PermissionDecision, _ outcome: String) async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let permission = RecordingPermissionService(decision: decision)
        let backend = try backend(
            settings: fixtureSettings(
                stateHome: stateHome.url,
                permissionPrompt: true,
                permissionOutcome: outcome,
                unsupportedPermissionOptions: true
            ),
            timelines: [.init(id: timelineID, title: "Configured")],
            permission: permission
        )

        let response = try await backend.runTurn(
            .init(timelineID: timelineID, message: "offer unknown options"),
            updates: RecordingUpdateSink()
        )

        #expect(response == "fixture reply: offer unknown options")
        #expect(await permission.requests.map { $0.options.map(\.kind) } == [["authorize", "reject_once"]])
        await backend.shutdown()
    }

    @Test("a yes or no never selects a lasting option", arguments: [PermissionDecision.approved, .denied])
    @MainActor
    func yesOrNoNeverSelectsALastingOption(_ decision: PermissionDecision) async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let journals = TimelineJournalStore(directoryURL: stateHome.url.appendingPathComponent("journals"))
        let permission = RecordingPermissionService(decision: decision)
        let backend = try backend(
            settings: fixtureSettings(stateHome: stateHome.url, permissionPrompt: true, permissionOutcome: "cancelled"),
            timelines: [.init(id: timelineID, title: "Configured")],
            permission: permission,
            optionalCapabilities: [TimelineJournalRecorder(journals: journals)]
        )

        let text = "[fixture:permission-lasting] go"
        let response = try await backend.runTurn(
            .init(timelineID: timelineID, message: text, clientTurnID: "lasting"), updates: RecordingUpdateSink()
        )

        #expect(response == "fixture reply: \(text)")
        let request = try #require(await permission.requests.first)
        let records = try await journals.journal(for: timelineID).replay()
        #expect(records.map(\.payload).filter(Self.isPermissionDecision) == [.permissionDecision(
            correlationID: request.correlationID, clientTurnID: "lasting", decision: "unavailable", approved: false,
            toolCallID: "fixture-permission-tool"
        )])
        await backend.shutdown()
    }

    private nonisolated static func isPermissionDecision(_ payload: TimelineJournalPayload) -> Bool {
        if case .permissionDecision = payload { true } else { false }
    }

    @Test("the coordinator and the backend commit one record with the chosen option")
    @MainActor
    func chosenOptionIsJournaledOnce() async throws {
        let home = try makeTemporaryStateHome()
        defer { home.cleanup() }
        let timelineID = UUID(), turn = "chosen-journaled"
        let journals = TimelineJournalStore(directoryURL: home.url.appendingPathComponent("journals"))
        let updates = TurnUpdateStore(timelineJournals: journals)
        let coordinator = PermissionCoordinator(updates: updates, unansweredBound: .seconds(10))
        let instance = try backend(
            settings: fixtureSettings(
                stateHome: home.url, permissionPrompt: true, permissionOutcome: "selected:allow-always"
            ),
            timelines: [.init(id: timelineID, title: "Chosen")],
            permission: coordinator,
            optionalCapabilities: [TimelineJournalRecorder(journals: journals)]
        )
        let events = await updates.events()
        let answer = Task { () -> TurnPermissionState? in
            for await event in events {
                guard let state = event.update.permissionState, state.permissionStatus == .pending,
                      let option = state.options?.first(where: { $0.optionKind == .allowAlways }) else { continue }
                _ = await coordinator.respond(TurnPermissionResponse(
                    permission: state, option: option, timelineID: timelineID, clientTurnID: turn
                ))
                return state
            }
            return nil
        }
        defer { answer.cancel() }
        let text = "[fixture:permission-four] go"

        let response = try await instance.runTurn(
            .init(timelineID: timelineID, message: text, clientTurnID: turn), updates: RecordingUpdateSink()
        )

        // The fixture asserts that it got `allow-always`. A second writer with
        // another payload would have turned it into `cancelled`.
        #expect(response == "fixture reply: \(text)")
        await instance.shutdown()
        await updates.finish()
        let state = try #require(await answer.value)
        let records = try await journals.journal(for: timelineID).replay()
        #expect(records.map(\.payload).filter(Self.isPermissionDecision) == [.permissionDecision(
            correlationID: state.correlationID, clientTurnID: turn, decision: "approved", approved: true,
            toolCallID: "fixture-permission-tool", optionID: "allow-always", optionKind: "allow_always"
        )])
    }

    @Test("a request without a tool call gets a display ID, and its record holds no tool call ID")
    @MainActor
    func requestWithoutAToolCallJournalsNone() async throws {
        let home = try makeTemporaryStateHome()
        defer { home.cleanup() }
        let timelineID = UUID(), turn = "no-tool-call"
        let journals = TimelineJournalStore(directoryURL: home.url.appendingPathComponent("journals"))
        let updates = TurnUpdateStore(timelineJournals: journals)
        let coordinator = PermissionCoordinator(updates: updates, unansweredBound: .seconds(10))
        let instance = try backend(
            settings: fixtureSettings(
                stateHome: home.url, permissionPrompt: true, permissionOutcome: "selected:allow-once"
            ),
            timelines: [.init(id: timelineID, title: "No tool call")],
            permission: coordinator,
            optionalCapabilities: [TimelineJournalRecorder(journals: journals)]
        )
        let events = await updates.events()
        let answer = Task { () -> TurnPermissionState? in
            for await event in events {
                guard let state = event.update.permissionState, state.permissionStatus == .pending else { continue }
                _ = await coordinator.respond(
                    correlationID: state.correlationID, timelineID: timelineID, clientTurnID: turn, approved: true
                )
                return state
            }
            return nil
        }
        defer { answer.cancel() }
        let text = "[fixture:permission-no-subject] go"

        let response = try await instance.runTurn(
            .init(timelineID: timelineID, message: text, clientTurnID: turn), updates: RecordingUpdateSink()
        )

        #expect(response == "fixture reply: \(text)")
        await instance.shutdown()
        await updates.finish()
        let state = try #require(await answer.value)
        #expect(state.toolCallID.hasPrefix("acp-"))
        let records = try await journals.journal(for: timelineID).replay()
        #expect(records.map(\.payload).filter(Self.isPermissionDecision) == [.permissionDecision(
            correlationID: state.correlationID, clientTurnID: turn, decision: "approved", approved: true,
            toolCallID: nil, optionID: "allow-once", optionKind: "allow_once"
        )])
    }

    @Test("a backend-wide cancel resolves an in-flight permission request and surfaces cancellation")
    @MainActor
    func cancelledTurnCancelsPermissionRequest() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let permission = DelayedPermissionService()
        let backend = try backend(
            settings: fixtureSettings(stateHome: stateHome.url, permissionPrompt: true, permissionOutcome: "cancelled"),
            timelines: [.init(id: timelineID, title: "Configured")],
            permission: permission
        )
        let turn = Task {
            try await backend.runTurn(
                .init(timelineID: timelineID, message: "[fixture:wait-after-permission]"),
                updates: RecordingUpdateSink()
            )
        }

        guard await permission.waitForRequest() != nil else {
            Issue.record("The fixture did not issue its permission request before the deadline.")
            await backend.shutdown()
            return
        }
        // Cancelling the backend resumes the in-flight permission request so the
        // agent is not stranded, and the Turn surfaces as cancelled.
        await backend.cancel()
        await permission.resolve(.approved)
        do {
            _ = try await turn.value
            Issue.record("A backend-wide cancel left the in-flight Turn uncancelled.")
        } catch let error as RuntimeBackendError {
            #expect(error == .cancelled)
        }
        await backend.shutdown()
    }

    @Test("scoped cancellation settles while host permission remains unresolved")
    @MainActor
    func scopedCancellationUnblocksPendingPermission() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let cancelFile = stateHome.url.appendingPathComponent("cancelled-sessions.txt")
        let permission = DelayedPermissionService()
        let backend = try backend(
            settings: fixtureSettings(
                stateHome: stateHome.url,
                permissionPrompt: true,
                permissionOutcome: "cancelled",
                cancellationFile: cancelFile
            ),
            timelines: [.init(id: timelineID, title: "Pending permission")],
            permission: permission
        )
        let turn = Task {
            try await backend.runTurn(
                .init(timelineID: timelineID, message: "[fixture:wait-after-permission]", clientTurnID: "permission-turn"),
                updates: RecordingUpdateSink()
            )
        }

        guard await permission.waitForRequest() != nil else {
            Issue.record("The fixture did not issue its permission request before the deadline.")
            await backend.shutdown()
            return
        }
        await backend.cancelTurn(timelineID: timelineID, clientTurnID: "permission-turn")
        for _ in 0..<100 where await permission.cancellationCount == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await permission.cancellationCount == 1)

        do {
            _ = try await turn.value
            Issue.record("The Turn with an unresolved permission request unexpectedly succeeded.")
        } catch let error as RuntimeBackendError {
            guard case .cancelled = error else {
                Issue.record("Expected cancellation, received \(error).")
                await backend.shutdown()
                return
            }
        }
        // The Runtime records `session/cancel` as it processes it, after the
        // Turn ended, so wait for the record instead of racing it.
        for _ in 0..<200 where wireEvents(cancelFile).isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(wireEvents(cancelFile).count == 1)
        await backend.shutdown()
    }
}
