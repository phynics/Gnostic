// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
@testable import GnosticACPRuntime
import GnosticACPWire
@_spi(RuntimeHost) import GnosticCore
@testable import GnosticCore
import GnosticProtocol
import Testing

/// Workspace tools that change after a Runtime Session started, on Runtimes that
/// list MCP tools only when they connect (#753).
extension ACPAscendantBackendTests {
    /// How the fixture treats MCP servers on `session/resume`.
    enum ListOnceRuntime: String, CaseIterable {
        /// Replaces them, as ACP v2 says.
        case replace
        /// Ignores them for an active Session, like `codex-acp`.
        case codex
    }

    struct SearchWorkspace: LocalWorkspace {
        static let tool = BackendWorkspaceTool(id: "search", name: "Search", description: "Search records")
        let reference: BackendWorkspaceReference

        func listTools() async throws -> [BackendWorkspaceTool] { [Self.tool] }
        func executeTool(id: String, parameters: [String: GnosticJSONValue]) async throws -> BackendWorkspaceResult {
            .success("found")
        }
    }

    @MainActor
    private struct ToolRefreshFixture {
        struct Offer: Decodable, Equatable {
            let sessionId: String
            let tools: [String]
        }

        let backend: ACPAscendantBackend
        let service: GatewayWorkspaceService
        let journals: TimelineJournalStore
        let timelineID: UUID
        let directory: URL

        var reference: BackendWorkspaceReference { service.workspaceReference }
        var toolName: String {
            "workspace_\(reference.id.uuidString.lowercased().replacingOccurrences(of: "-", with: ""))__search"
        }

        /// The tools the Runtime offered in each Turn.
        func offers() throws -> [Offer] { try lines("offers.jsonl").map { try JSONDecoder().decode(Offer.self, from: Data($0.utf8)) } }
        func resumeCount() throws -> Int { try lines("resumes.jsonl").count }

        private func lines(_ name: String) throws -> [String] {
            let url = directory.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: url.path) else { return [] }
            return try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map(String.init)
        }

        func turn(_ message: String = "hello") async throws {
            // The journal refuses a Turn without a client Turn ID.
            _ = try await backend.runTurn(
                .init(timelineID: timelineID, message: message, clientTurnID: UUID().uuidString), updates: RecordingUpdateSink()
            )
        }

        func setStatus(_ status: BackendWorkspaceStatus) {
            service.workspaceReference = BackendWorkspaceReference(
                id: reference.id, uri: reference.uri, status: status, tools: reference.tools
            )
        }
    }

    @MainActor
    private func withToolRefresh(
        _ runtime: ListOnceRuntime, attached: Bool = false, status: BackendWorkspaceStatus = .available,
        environment: [String: String] = [:], protocolTimeoutSeconds: TimeInterval = 30,
        _ body: (ToolRefreshFixture) async throws -> Void
    ) async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let service = GatewayWorkspaceService(workspaceReference: BackendWorkspaceReference(
            id: UUID(), uri: "workspace://refresh", status: status,
            tools: [BackendWorkspaceTool(id: "search", name: "Search", description: "Search records")]
        ))
        var settings = try fixtureSettings(stateHome: stateHome.url, mcpGateway: true)
        settings["env.GNOSTIC_ACP_FIXTURE_TOOLS_ONCE"] = .string(runtime.rawValue)
        settings["env.GNOSTIC_ACP_FIXTURE_OFFERED_TOOLS_FILE"] = .string(stateHome.url.appendingPathComponent("offers.jsonl").path)
        settings["env.GNOSTIC_ACP_FIXTURE_RESUME_REQUEST_FILE"] = .string(stateHome.url.appendingPathComponent("resumes.jsonl").path)
        for (name, value) in environment { settings["env.\(name)"] = .string(value) }
        let timelineID = UUID(), runtimeID = UUID()
        let journals = TimelineJournalStore(directoryURL: stateHome.url.appendingPathComponent("journals", isDirectory: true))
        try await journals.ensureTimelineCreated(
            timelineID: timelineID, title: "Refresh", runtimeInstanceID: runtimeID, attachments: []
        )
        let backend = try backend(
            settings: settings,
            timelines: [.init(
                id: timelineID, title: "Refresh", operatingAscendantID: runtimeID,
                attachments: attached ? [.local(service.workspaceReference.id)] : []
            )],
            ascendantID: runtimeID,
            workspace: service,
            optionalCapabilities: [TimelineJournalRecorder(journals: journals)],
            protocolTimeoutSeconds: protocolTimeoutSeconds
        )
        let fixture = ToolRefreshFixture(
            backend: backend, service: service, journals: journals, timelineID: timelineID, directory: stateHome.url
        )
        do {
            try await body(fixture)
        } catch {
            await backend.shutdown()
            throw error
        }
        await backend.shutdown()
    }

    @Test("a Runtime that lists tools once gets attached and detached Workspace tools on its next Turn", arguments: ListOnceRuntime.allCases)
    @MainActor
    func attachmentChangeReachesListOnceRuntime(_ runtime: ListOnceRuntime) async throws {
        try await withToolRefresh(runtime) { fixture in
            try await fixture.turn()
            try await fixture.backend.attachWorkspace(fixture.reference, to: fixture.timelineID)
            try await fixture.turn()
            try await fixture.turn()
            try await fixture.backend.detachWorkspace(fixture.reference.id, from: fixture.timelineID)
            try await fixture.turn()

            let offers = try fixture.offers()
            #expect(offers.map(\.tools) == [[], [fixture.toolName], [fixture.toolName], []])
            #expect(Set(offers.map(\.sessionId)).count == 1, "The Session changed, so its context was lost.")
            #expect(try fixture.resumeCount() == 2, "The backend refreshes once per change.")
            let projection = try #require(try await fixture.journals.timelineProjection(for: fixture.timelineID))
            #expect(projection.latestSession?.state == .live)
            #expect(!projection.hasLostSession)
        }
    }

    @Test("only the exact Runtime Session ID can change the active Turn’s choices", arguments: [false, true])
    @MainActor
    func configByteExactSessionRouting(matching: Bool) async throws {
        let home = try makeTemporaryStateHome()
        defer { home.cleanup() }
        let frames = home.url.appendingPathComponent("frames")
        let bound = "s-\u{e9}", source = matching ? bound : "s-e\u{301}"
        let frame = #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"\#(source)","update":"#
            + #"{"sessionUpdate":"config_option_update","configOptions":[]}}}"#
        try Data(frame.utf8).write(to: frames)
        try await withToolRefresh(.replace, environment: [
            "GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "1", "GNOSTIC_ACP_FIXTURE_RAW_FRAMES_FILE": frames.path,
        ]) { fixture in
            // Resume a known ID so the real stdio reader sees both spellings.
            let id = fixture.timelineID
            let state = fixture.directory.appendingPathComponent("agent-sessions.json")
            try JSONEncoder().encode([bound: ["cwd": fixture.directory.path, "title": "Bound"]]).write(to: state)
            try await TimelineJournalRecorder(journals: fixture.journals).appendSessionTransition(
                timelineID: id, sessionID: bound, runtimeInstanceID: fixture.backend.identity.id,
                state: .live, projectKind: .scratch, cwd: fixture.directory.path
            )
            _ = try await fixture.backend.operatedTimelines()
            let first = try await fixture.backend.sessionConfig(timelineID: id, change: nil, existingOnly: true)
            try #require(first.options?.isEmpty == false)
            try await fixture.turn("[fixture:raw-frames]")
            let live = try await fixture.backend.sessionConfig(timelineID: id, change: nil, existingOnly: true)
            #expect(live.options == (matching ? [] : first.options))
            let journal = try await fixture.journals.journal(for: id)
            let records = try await journal.replay()
            let recorded = records.contains { record in
                switch record.payload {
                case let .acpUpdate(_, update): update.receivedUpdate.frame == frame
                case let .rawACPUpdate(_, _, update): update.frame == frame
                default: false
                }
            }
            #expect(recorded == matching)
            let reopened = try TimelineJournal(fileURL: await journal.fileURL, timelineID: id)
            let session = try #require(await reopened.timelineProjection()?.latestSession)
            #expect(session.effectiveOptions?["model-choice"] == (matching ? nil : .string("compact")))
        }
    }

    @Test("an editor must refresh a configured unused Session before prompting its replacement")
    @MainActor
    func configRecoveryBeforeToolReplacement() async throws {
        try await withToolRefresh(.codex, environment: ["GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "1"]) { fixture in
            let id = fixture.timelineID
            let initial = try await fixture.backend.sessionConfig(timelineID: id, change: nil)
            let change = SessionConfigChange(configId: "model-choice", value: .string("deep"), generation: initial.generation)
            let selected = try await fixture.backend.sessionConfig(timelineID: id, change: change)
            try #require(selected.options != initial.options)
            try await fixture.backend.attachWorkspace(fixture.reference, to: id)
            do {
                try await fixture.turn()
                Issue.record("Prompt reached an unobserved replacement Session")
            } catch let AscendantBackendError.terminal(failure) {
                #expect(failure.code == "acpSessionRefreshRequired")
            }
            #expect(try fixture.offers().isEmpty)
            let replacement = try await fixture.backend.sessionConfig(timelineID: id, change: nil)
            #expect(replacement.generation != initial.generation)
            #expect(replacement.options == initial.options)
            try await fixture.turn()
            #expect(try fixture.offers().map(\.tools) == [[fixture.toolName]])
        }
    }

    @Test("an established Session keeps its raw updates during replacement", arguments: ["replace", "refuse"])
    @MainActor
    func configRecoveryPreviousFrames(_ action: String) async throws {
        try await withToolRefresh(.codex, environment: [
            "GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "1", "GNOSTIC_ACP_FIXTURE_REPLACING": action,
        ]) { fixture in
            let id = fixture.timelineID
            let initial = try await fixture.backend.sessionConfig(timelineID: id, change: nil)
            let oldID = try #require(fixture.backend.sessionBinding(for: id)?.sessionID)
            var notices: [UUID] = []
            fixture.backend.sessionConfigUpdated = { _, update in notices.append(update.generation) }
            try await fixture.backend.attachWorkspace(fixture.reference, to: id)
            do {
                let next = try await fixture.backend.sessionConfig(timelineID: id, change: nil)
                #expect(action == "replace")
                #expect(next.generation != initial.generation)
                #expect(!initial.isCurrent())
                #expect(next.isCurrent())
                #expect(notices.last == next.generation)
                #expect(next.options == initial.options)
            } catch SessionConfigError.openRefused {
                #expect(action == "refuse")
                let stillLive = try await fixture.backend.sessionConfig(timelineID: id, change: nil, existingOnly: true)
                #expect(initial.isCurrent())
                #expect(stillLive.generation == initial.generation)
                #expect(stillLive.options != initial.options)
            }
            let journal = try await fixture.journals.journal(for: id)
            let raw = try await journal.replay().filter {
                if case let .rawACPUpdate(source, _, update) = $0.payload,
                   source == oldID, case .configOptionUpdate? = update.update { return true }
                return false
            }
            #expect(raw.count == 1)
            let projection = try #require(await journal.timelineProjection()?.latestSession)
            #expect(projection.effectiveOptions?["model-choice"] == .string(action == "replace" ? "compact" : "deep"))
        }
    }

    @Test("a discarded update before replacement refusal invalidates choices across restart")
    @MainActor
    func configRecheckDiscardedBeforeRefusal() async throws {
        try await withToolRefresh(.codex, environment: [
            "GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "1", "GNOSTIC_ACP_FIXTURE_REPLACING": "discardAndRefuse",
        ]) { fixture in
            let id = fixture.timelineID
            let initial = try await fixture.backend.sessionConfig(timelineID: id, change: nil)
            try #require(initial.options != nil)
            try await fixture.backend.attachWorkspace(fixture.reference, to: id)
            do {
                _ = try await fixture.backend.sessionConfig(timelineID: id, change: nil)
                Issue.record("The Runtime refused replacement")
            } catch SessionConfigError.openRefused {}
            #expect(!initial.isCurrent())
            let journal = try await fixture.journals.journal(for: id)
            // Reconstruct every crash prefix, including the readable
            // frame that arrived before the discarded one.
            var fields = TimelineJournalFields()
            var draining = false
            for record in try await journal.replay() {
                fields.add(record)
                if record.payload == .sessionSetup(pending: .open) { draining = true }
                if draining, case .rawACPUpdate = record.payload {
                    let prefix = try #require(fields.projection(of: id))
                    #expect(prefix.pendingSessionSetup == .open)
                    #expect(prefix.latestSession?.effectiveOptions == nil)
                }
            }
            let reopened = try TimelineJournal(fileURL: await journal.fileURL, timelineID: id)
            let projection = try #require(await reopened.timelineProjection())
            #expect(projection.pendingSessionSetup == nil)
            let session = try #require(projection.latestSession)
            #expect(session.hasConfigurationEvidence)
            #expect(session.effectiveOptions == nil)
        }
    }

    @Test("a discarded frame during refusal clear fences the first readable journal prefix")
    @MainActor
    func configRecheckDuringRefusalClear() async throws {
        try await withToolRefresh(.codex, environment: [
            "GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "1", "GNOSTIC_ACP_FIXTURE_REPLACING": "refuse",
        ]) { fixture in
            let id = fixture.timelineID
            let initial = try await fixture.backend.sessionConfig(timelineID: id, change: nil)
            let prior = try #require(fixture.backend.sessionBinding(for: id)?.sessionID)
            try await fixture.backend.attachWorkspace(fixture.reference, to: id)
            var discarded = false
            var published = false
            let backend = fixture.backend
            backend.testDuringSetupClear = { [weak backend] in
                guard !discarded else { return }
                discarded = true
                try await backend?.testDiscardConfiguration(prior)
            }
            backend.sessionConfigUpdated = { _, update in published = published || update.isCurrent() }
            do {
                _ = try await backend.sessionConfig(timelineID: id, change: nil)
                Issue.record("The Runtime refused replacement")
            } catch SessionConfigError.openRefused {}
            #expect(discarded)
            #expect(!initial.isCurrent())
            #expect(!published)
            let journal = try await fixture.journals.journal(for: id)
            var fields = TimelineJournalFields()
            var held = false
            for record in try await journal.replay() {
                fields.add(record)
                if record.payload == .sessionSetup(pending: .open) { held = true }
                if held && record.payload == .sessionSetup(pending: nil) {
                    #expect(fields.projection(of: id)?.latestSession?.effectiveOptions == nil)
                }
            }
            #expect(await journal.timelineProjection()?.pendingSessionSetup == nil)
        }
    }

    @Test("an unconfirmed replacement cannot publish a reused ID’s provisional choices")
    @MainActor
    func configRecheckUnknownReplacement() async throws {
        try await withToolRefresh(.codex, environment: [
            "GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "1", "GNOSTIC_ACP_FIXTURE_REUSE_ID": "1",
            "GNOSTIC_ACP_FIXTURE_REPLACING": "unconfirmed",
        ]) { fixture in
            let id = fixture.timelineID
            // Keep the same validator as the provider's cached pages.
            let initial = try await fixture.backend.sessionConfig(timelineID: id, change: nil)
            let oldID = try #require(fixture.backend.sessionBinding(for: id)?.sessionID)
            var notices: [UUID] = []
            fixture.backend.sessionConfigUpdated = { _, update in
                if update.options != nil { notices.append(update.generation) }
            }
            try await fixture.backend.attachWorkspace(fixture.reference, to: id)
            await #expect(throws: (any Error).self) { try await fixture.backend.sessionConfig(timelineID: id, change: nil) }
            #expect(!initial.isCurrent())
            // A later frame is just as ambiguous as the queued one.
            let late = ReceivedACPUpdate(.configOptionUpdate(.init(configOptions: [])))
            try await fixture.backend.receiveSessionUpdate(sessionID: oldID, update: late, through: 0)
            #expect(notices.isEmpty)
            let journal = try await fixture.journals.journal(for: id)
            let reopened = try TimelineJournal(fileURL: await journal.fileURL, timelineID: id)
            let projection = try #require(await reopened.timelineProjection())
            #expect(projection.pendingSessionSetup == .open)
            #expect(projection.latestSession?.effectiveOptions?["model-choice"] != .string("deep"))
            let records = try await reopened.replay()
            let frames = records.filter {
                if case let .rawACPUpdate(source, _, update) = $0.payload,
                   source == oldID, case .configOptionUpdate? = update.update { return true }
                return false
            }
            #expect(frames.count == 2)
            #expect(frames.allSatisfy { $0.sessionOptions == .superseded })
        }
    }

    @Test("a replacement that reuses the ID without options cannot inherit the previous Session’s update")
    @MainActor
    func configRecheckReuseWithoutOptions() async throws {
        try await withToolRefresh(.codex, environment: [
            "GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "1", "GNOSTIC_ACP_FIXTURE_OMIT_OPEN_OPTIONS": "1",
            "GNOSTIC_ACP_FIXTURE_REUSE_ID": "1", "GNOSTIC_ACP_FIXTURE_REPLACING": "replace",
        ]) { fixture in
            let id = fixture.timelineID
            let initial = try await fixture.backend.sessionConfig(timelineID: id, change: nil)
            let oldID = try #require(fixture.backend.sessionBinding(for: id)?.sessionID)
            try await fixture.backend.attachWorkspace(fixture.reference, to: id)
            let next = try await fixture.backend.sessionConfig(timelineID: id, change: nil)
            #expect(fixture.backend.sessionBinding(for: id)?.sessionID == oldID)
            #expect(next.generation != initial.generation)
            #expect(next.options == nil)
            let journal = try await fixture.journals.journal(for: id)
            let projection = try #require(await journal.timelineProjection()?.latestSession)
            #expect(projection.effectiveOptions == nil)
            let records = try await journal.replay()
            #expect(records.contains {
                if case let .rawACPUpdate(source, _, update) = $0.payload,
                   source == oldID, case .configOptionUpdate? = update.update { return true }
                return false
            })
        }
    }

    @Test("a replaced Workspace Session retains its final frames without changing the new choices")
    @MainActor
    func configRecheckWorkspaceClose() async throws {
        try await withToolRefresh(.codex, environment: [
            "GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "1", "GNOSTIC_ACP_FIXTURE_CONFIG_ON_CLOSE": "1",
        ]) { fixture in
            let id = fixture.timelineID
            let initial = try await fixture.backend.sessionConfig(timelineID: id, change: nil)
            let oldID = try #require(fixture.backend.sessionBinding(for: id)?.sessionID)
            try await fixture.backend.attachWorkspace(fixture.reference, to: id)
            let next = try await fixture.backend.sessionConfig(timelineID: id, change: nil)
            #expect(fixture.backend.sessionBinding(for: id)?.sessionID != oldID)
            #expect(next.options == initial.options)
            #expect(next.isCurrent())
            let journal = try await fixture.journals.journal(for: id)
            let raw = try await journal.replay().filter {
                if case let .rawACPUpdate(source, _, update) = $0.payload,
                   source == oldID, case .configOptionUpdate? = update.update { return true }
                return false
            }
            #expect(raw.count == 1)
            let projection = try #require(await journal.timelineProjection()?.latestSession)
            #expect(projection.effectiveOptions?["model-choice"] == .string("compact"))
        }
    }

    @Test("an uncertain Workspace replacement after live choices cannot be repeated by editor recovery")
    @MainActor
    func configRecheckNativeToolReplacement() async throws {
        let state = try makeTemporaryStateHome()
        defer { state.cleanup() }
        let trigger = state.url.appendingPathComponent("update")
        let opened = state.url.appendingPathComponent("opens")
        try await withToolRefresh(.codex, environment: [
            "GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "1", "GNOSTIC_ACP_FIXTURE_OMIT_OPEN_OPTIONS": "1",
            "GNOSTIC_ACP_FIXTURE_CONFIG_TRIGGER": trigger.path, "GNOSTIC_ACP_FIXTURE_NEW_SESSION_FILE": opened.path,
            "GNOSTIC_ACP_FIXTURE_MALFORMED_OPEN": "replacement",
        ]) { fixture in
            let id = fixture.timelineID
            let initial = try await fixture.backend.sessionConfig(timelineID: id, change: nil)
            try #require(initial.options == nil)
            var live: SessionConfigObservation?
            fixture.backend.sessionConfigUpdated = { _, update in live = update }
            try Data().write(to: trigger)
            let deadline = ContinuousClock.now + .seconds(5)
            while live == nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            try #require(live?.options?.isEmpty == false)
            try FileManager.default.removeItem(at: trigger)
            try await fixture.backend.attachWorkspace(fixture.reference, to: id)
            await #expect(throws: (any Error).self) { try await fixture.turn() }
            let journal = try await fixture.journals.journal(for: id)
            let reopened = try TimelineJournal(fileURL: await journal.fileURL, timelineID: id)
            #expect(await reopened.timelineProjection()?.pendingSessionSetup == .open)
            do {
                _ = try await fixture.backend.sessionConfig(timelineID: id, change: nil)
                Issue.record("Editor recovery ignored an unconfirmed replacement")
            } catch SessionConfigError.outcomeUnknown {}
            catch { Issue.record("Expected a retained open hold, got \(error)") }
            #expect(try fixture.offers().isEmpty)
            #expect(wireEvents(opened).count == 2, "One initial open and only one replacement")
        }
    }

    @Test("choices first advertised live protect an unused Session before a Workspace refresh")
    @MainActor
    func configRecheckLiveChoices() async throws {
        let state = try makeTemporaryStateHome()
        defer { state.cleanup() }
        let trigger = state.url.appendingPathComponent("update")
        let opened = state.url.appendingPathComponent("opens")
        try await withToolRefresh(.codex, environment: [
            "GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "1", "GNOSTIC_ACP_FIXTURE_OMIT_OPEN_OPTIONS": "1",
            "GNOSTIC_ACP_FIXTURE_CONFIG_TRIGGER": trigger.path, "GNOSTIC_ACP_FIXTURE_NEW_SESSION_FILE": opened.path,
        ]) { fixture in
            let id = fixture.timelineID
            let initial = try await fixture.backend.sessionConfig(timelineID: id, change: nil)
            try #require(initial.options == nil)
            let oldID = try #require(fixture.backend.sessionBinding(for: id)?.sessionID)
            var live: SessionConfigObservation?
            fixture.backend.sessionConfigUpdated = { _, update in live = update }
            try Data().write(to: trigger)
            let deadline = ContinuousClock.now + .seconds(5)
            while live == nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            let choices = try #require(live)
            try #require(choices.options?.isEmpty == false)
            try FileManager.default.removeItem(at: trigger)
            try await fixture.backend.attachWorkspace(fixture.reference, to: id)
            var request = AscendantBackendTurnRequest(timelineID: id, message: "hello", clientTurnID: UUID().uuidString)
            request.expectedSessionGeneration = choices.generation
            do {
                _ = try await fixture.backend.runTurn(request, updates: RecordingUpdateSink())
                Issue.record("Prompt reached an unobserved replacement")
            } catch let AscendantBackendError.terminal(failure) {
                #expect(failure.code == "acpSessionRefreshRequired")
            }
            #expect(try fixture.offers().isEmpty)
            #expect(choices.isCurrent())
            #expect(fixture.backend.sessionBinding(for: id)?.sessionID == oldID)
            #expect(try String(contentsOf: opened, encoding: .utf8).split(separator: "\n").count == 1)
            let next = try await fixture.backend.sessionConfig(timelineID: id, change: nil)
            #expect(next.generation != choices.generation)
            #expect(try String(contentsOf: opened, encoding: .utf8).split(separator: "\n").count == 2)
        }
    }

    @MainActor
    private func withAdvertisedOptions(
        _ options: String, _ body: (ToolRefreshFixture, SessionConfigObservation, URL) async throws -> Void
    ) async throws {
        let home = try makeTemporaryStateHome()
        defer { home.cleanup() }
        let frames = home.url.appendingPathComponent("frames")
        let wire = home.url.appendingPathComponent("wire")
        let frame = #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"__SESSION__","update":"#
            + #"{"sessionUpdate":"config_option_update","configOptions":\#(options)}}}"#
        try Data(frame.utf8).write(to: frames)
        try await withToolRefresh(.replace, environment: [
            "GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "1", "GNOSTIC_ACP_FIXTURE_RAW_FRAMES_FILE": frames.path,
            "GNOSTIC_ACP_FIXTURE_WIRE_LOG_FILE": wire.path,
        ]) { fixture in
            try await fixture.turn("[fixture:raw-frames]")
            let live = try await fixture.backend.sessionConfig(timelineID: fixture.timelineID, change: nil)
            try await body(fixture, live, wire)
        }
    }

    @Test("group fields on a flat choice cannot authorize a nested value", arguments: ["deep", "compact"])
    @MainActor
    func configRecheckFlatChoice(_ value: String) async throws {
        let options = #"[{"configId":"model-choice","name":"Model","type":"select","currentValue":"deep","options":["#
            + #"{"name":"Deep","value":"deep","groupId":"extra","options":[{"value":"compact"}]}]}]"#
        try await withAdvertisedOptions(options) { fixture, live, wire in
            let change = SessionConfigChange(configId: "model-choice", value: .string(value), generation: live.generation)
            do {
                _ = try await fixture.backend.sessionConfig(timelineID: fixture.timelineID, change: change)
                #expect(value == "deep")
            } catch SessionConfigError.invalidOption {
                #expect(value == "compact")
            }
            let setters = wireEvents(wire).filter { $0 == "set_config_option" }
            #expect(setters.count == (value == "deep" ? 1 : 0))
        }
    }

    @Test("byte-distinct config IDs authorize separate choices even when canonically equivalent")
    @MainActor
    func configRecheckByteDistinctIDs() async throws {
        let composed = "\u{e9}", decomposed = "e\u{301}"
        func option(_ id: String, _ value: String) -> String {
            #"{"configId":"\#(id)","name":"Mode","type":"select","currentValue":"\#(value)","options":[{"name":"Mode","value":"\#(value)"}]}"#
        }
        let options = "[\(option(composed, "one")),\(option(decomposed, "two"))]"
        try await withAdvertisedOptions(options) { fixture, live, wire in
            let ids = live.options?.compactMap { option -> [UInt8]? in
                guard case let .dictionary(fields) = option, case let .string(id)? = fields["configId"] else { return nil }
                return Array(id.utf8)
            }
            try #require(ids == [Array(composed.utf8), Array(decomposed.utf8)])
            for (id, own, other) in [(composed, "one", "two"), (decomposed, "two", "one")] {
                let wrong = SessionConfigChange(configId: id, value: .string(other), generation: live.generation)
                do {
                    _ = try await fixture.backend.sessionConfig(timelineID: fixture.timelineID, change: wrong)
                    Issue.record("Accepted the other config ID’s choice")
                } catch SessionConfigError.invalidOption {}
                // The fixture only implements its built-in IDs. A Runtime refusal proves dispatch.
                let change = SessionConfigChange(configId: id, value: .string(own), generation: live.generation)
                do {
                    _ = try await fixture.backend.sessionConfig(timelineID: fixture.timelineID, change: change)
                    Issue.record("The fixture accepted an unknown ID")
                } catch let SessionConfigError.rejected(code) {
                    #expect(code == ACPv2Protocol.ErrorCode.invalidParams)
                }
            }
            #expect(wireEvents(wire).filter { $0 == "set_config_option" }.count == 2)
        }
    }

    @Test("a skipped configuration frame retires earlier choices without journaling the payload", arguments: [false, true])
    @MainActor
    func configRecheckSkippedUpdate(overdeep: Bool) async throws {
        let home = try makeTemporaryStateHome()
        defer { home.cleanup() }
        let frames = home.url.appendingPathComponent("frames")
        // Neither a nesting limit nor a number outside ACPValue's range may
        // hide the discriminator or the Session ID after the unreadable value.
        let payload = overdeep
            ? String(repeating: "[", count: 100_000) + String(repeating: "]", count: 100_000)
            : "[1e9999]"
        let frame = #"{"jsonrpc":"2.0","method":"session/update","params":{"update":{"configOptions":"#
            + payload + #","marker":"skipped-config-body","sessionUpdate":"config\u005foption_update"},"sessionId":"__SESSION__"}}"#
        try Data(frame.utf8).write(to: frames)
        try await withToolRefresh(.replace, environment: [
            "GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "1", "GNOSTIC_ACP_FIXTURE_RAW_FRAMES_FILE": frames.path,
        ]) { fixture in
            let id = fixture.timelineID
            let first = try await fixture.backend.sessionConfig(timelineID: id, change: nil)
            let journal = try await fixture.journals.journal(for: id)
            try #require(await journal.timelineProjection()?.latestSession?.effectiveOptions != nil)
            // The fixture sends idle after the raw line on the same pipe.
            try await fixture.turn("[fixture:raw-frames]")
            #expect(!first.isCurrent())
            let file = await journal.fileURL
            let text = try String(contentsOf: file, encoding: .utf8)
            #expect(!text.contains("skipped-config-body"))
            let checkpoint = home.url.appendingPathComponent("after-skip")
            try FileManager.default.copyItem(at: file, to: checkpoint)
            let reopened = try TimelineJournal(fileURL: checkpoint, timelineID: id)
            for reader in [journal, reopened] {
                let latest = try #require(await reader.timelineProjection()?.latestSession)
                #expect(latest.effectiveOptions == nil)
                #expect(!latest.isUnused)
            }
            let change = SessionConfigChange(configId: "model-choice", value: .string("deep"), generation: first.generation)
            do {
                _ = try await fixture.backend.sessionConfig(timelineID: id, change: change)
                Issue.record("The setter used choices from before the skipped update")
            } catch SessionConfigError.unavailable {}
        }
    }

    @Test("an unreadable configuration during a Turn retires the choices live and after recovery")
    @MainActor
    func configRecheckUnreadableUpdate() async throws {
        let home = try makeTemporaryStateHome()
        defer { home.cleanup() }
        let frames = home.url.appendingPathComponent("frames")
        let frame = #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"__SESSION__","update":"#
            + #"{"sessionUpdate":"config_option_update","configOptions":[],"_meta":[]}}}"#
        try Data(frame.utf8).write(to: frames)
        try await withToolRefresh(.replace, environment: [
            "GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "1", "GNOSTIC_ACP_FIXTURE_RAW_FRAMES_FILE": frames.path,
        ]) { fixture in
            let id = fixture.timelineID
            let first = try await fixture.backend.sessionConfig(timelineID: id, change: nil)
            let journal = try await fixture.journals.journal(for: id)
            try #require(await journal.timelineProjection()?.latestSession?.effectiveOptions != nil)
            try await fixture.turn("[fixture:raw-frames]")
            #expect(!first.isCurrent())
            let reopened = try TimelineJournal(fileURL: await journal.fileURL, timelineID: id)
            for reader in [journal, reopened] {
                let latest = try #require(await reader.timelineProjection()?.latestSession)
                #expect(latest.effectiveOptions == nil)
            }
        }
    }

#if DEBUG
    @Test("a pending configuration update fences dispatch before publication", arguments: [false, true], [false, true])
    @MainActor
    func configRecheckPendingPublication(prompt: Bool, malformed: Bool) async throws {
        let home = try makeTemporaryStateHome()
        defer { home.cleanup() }
        let trigger = home.url.appendingPathComponent("update")
        let wire = home.url.appendingPathComponent("wire")
        var environment = [
            "GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "1", "GNOSTIC_ACP_FIXTURE_CONFIG_TRIGGER": trigger.path,
            "GNOSTIC_ACP_FIXTURE_WIRE_LOG_FILE": wire.path,
        ]
        if malformed { environment["GNOSTIC_ACP_FIXTURE_BAD_CONFIG_META"] = "1" }
        else if prompt { environment["GNOSTIC_ACP_FIXTURE_LARGE_CONFIG_FILE"] = trigger.path }
        else { environment["GNOSTIC_ACP_FIXTURE_EMPTY_UPDATE"] = "1" }
        try await withToolRefresh(.replace, environment: environment) { fixture in
            let id = fixture.timelineID
            let first = try await fixture.backend.sessionConfig(timelineID: id, change: nil)
            @MainActor final class Barrier {
                var pending = false
                var released = false
                var published = false
            }
            let barrier = Barrier()
            fixture.backend.sessionConfigUpdated = { _, _ in barrier.published = true }
            fixture.backend.testBeforeConfigPublication = {
                barrier.pending = true
                let end = ContinuousClock.now + .seconds(8)
                while !barrier.released && !FileManager.default.fileExists(atPath: wire.path) && ContinuousClock.now < end {
                    try await Task.sleep(for: .milliseconds(10))
                }
            }
            defer { barrier.released = true }
            let triggerUpdate: @MainActor () async throws -> Void = {
                try Data().write(to: trigger)
                let end = ContinuousClock.now + .seconds(8)
                while !barrier.pending && ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(10)) }
                try #require(barrier.pending && !barrier.published)
            }
            if prompt {
                fixture.backend.testBeforePrompt = triggerUpdate
                var request = AscendantBackendTurnRequest(timelineID: id, message: "stale", clientTurnID: UUID().uuidString)
                request.expectedSessionGeneration = first.generation
                do {
                    _ = try await fixture.backend.runTurn(request, updates: RecordingUpdateSink())
                    Issue.record("Prompt dispatched during retirement")
                } catch let AscendantBackendError.terminal(failure) {
                    #expect(failure.code == "acpSessionRefreshRequired")
                }
            } else {
                fixture.backend.testBeforeConfigDispatch = triggerUpdate
                let change = SessionConfigChange(configId: "model-choice", value: .string("deep"), generation: first.generation)
                do {
                    _ = try await fixture.backend.sessionConfig(timelineID: id, change: change)
                    Issue.record("Choice dispatched during withdrawal")
                } catch SessionConfigError.unavailable {}
            }
            #expect(!barrier.published)
            #expect(!FileManager.default.fileExists(atPath: wire.path))
            barrier.released = true
            let end = ContinuousClock.now + .seconds(8)
            while !barrier.published && ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(10)) }
            #expect(barrier.published)
            #expect(first.isCurrent() == (!prompt && !malformed))
            if malformed {
                let journal = try await fixture.journals.journal(for: id)
                let latest = try #require(await journal.timelineProjection()?.latestSession)
                #expect(latest.effectiveOptions == nil)
            }
        }
    }

    @Test("the stdio queue refuses a retired generation or a withdrawn option", arguments: [false, true])
    @MainActor
    func configRecheckSetterDispatch(retire: Bool) async throws {
        let home = try makeTemporaryStateHome()
        defer { home.cleanup() }
        let trigger = home.url.appendingPathComponent("update")
        let wire = home.url.appendingPathComponent("wire")
        var environment = [
            "GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "1", "GNOSTIC_ACP_FIXTURE_CONFIG_TRIGGER": trigger.path,
            "GNOSTIC_ACP_FIXTURE_WIRE_LOG_FILE": wire.path,
        ]
        if retire { environment["GNOSTIC_ACP_FIXTURE_LARGE_CONFIG_FILE"] = trigger.path }
        else { environment["GNOSTIC_ACP_FIXTURE_EMPTY_UPDATE"] = "1" }
        try await withToolRefresh(.replace, environment: environment) { fixture in
            let id = fixture.timelineID
            let first = try await fixture.backend.sessionConfig(timelineID: id, change: nil)
            var received = false
            fixture.backend.sessionConfigUpdated = { _, _ in received = true }
            fixture.backend.testBeforeConfigDispatch = {
                try Data().write(to: trigger)
                let deadline = ContinuousClock.now + .seconds(8)
                while !received && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
                try #require(received)
                try #require(first.isCurrent() == !retire)
            }
            let change = SessionConfigChange(configId: "model-choice", value: .string("deep"), generation: first.generation)
            do {
                _ = try await fixture.backend.sessionConfig(timelineID: id, change: change)
                Issue.record("A withdrawn choice reached the Runtime")
            } catch SessionConfigError.unavailable where retire {
            } catch SessionConfigError.unsupported where !retire {
            } catch {
                Issue.record("Expected a local refusal, got \(error)")
            }
            #expect(!FileManager.default.fileExists(atPath: wire.path))
            #expect(first.isCurrent() == !retire)
        }
    }

    @Test("configuration retirement during first use prevents dispatch and restores the unused marker")
    @MainActor
    func configRecheckRetirementBeforeDispatch() async throws {
        let home = try makeTemporaryStateHome()
        defer { home.cleanup() }
        let trigger = home.url.appendingPathComponent("retire")
        let sent = home.url.appendingPathComponent("prompts")
        try await withToolRefresh(.replace, environment: [
            "GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "1", "GNOSTIC_ACP_FIXTURE_LARGE_CONFIG_FILE": trigger.path,
            "GNOSTIC_ACP_FIXTURE_CONFIG_TRIGGER": trigger.path, "GNOSTIC_ACP_FIXTURE_PROMPT_REQUEST_FILE": sent.path,
        ]) { fixture in
            let id = fixture.timelineID
            let first = try await fixture.backend.sessionConfig(timelineID: id, change: nil)
            let journal = try await fixture.journals.journal(for: id)
            fixture.backend.testBeforePrompt = {
                let marked = try #require(await journal.timelineProjection()?.latestSession)
                try #require(!marked.isUnused)
                try Data().write(to: trigger)
                let deadline = ContinuousClock.now + .seconds(8)
                while first.isCurrent() && ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(20))
                }
                try #require(!first.isCurrent())
            }
            var request = AscendantBackendTurnRequest(timelineID: id, message: "stale", clientTurnID: UUID().uuidString)
            request.expectedSessionGeneration = first.generation
            do {
                _ = try await fixture.backend.runTurn(request, updates: RecordingUpdateSink())
                Issue.record("Prompt dispatched after the configuration retired")
            } catch let AscendantBackendError.terminal(failure) {
                #expect(failure.code == "acpSessionRefreshRequired")
            }
            #expect(!FileManager.default.fileExists(atPath: sent.path))
            let restored = try #require(await journal.timelineProjection()?.latestSession)
            #expect(restored.isUnused)
            #expect(restored.effectiveOptions == nil)
            fixture.backend.testBeforePrompt = nil
            try FileManager.default.removeItem(at: trigger)
            let refreshed = try await fixture.backend.sessionConfig(timelineID: id, change: nil)
            request = .init(timelineID: id, message: "fresh", clientTurnID: UUID().uuidString)
            request.expectedSessionGeneration = refreshed.generation
            _ = try await fixture.backend.runTurn(request, updates: RecordingUpdateSink())
            #expect(try String(contentsOf: sent, encoding: .utf8).split(separator: "\n").count == 1)
        }
    }
#endif

    @Test("a discarded setter reply cannot erase the next confirmed update")
    @MainActor
    func configRecheckOverdeepReplyOrder() async throws {
        try await withToolRefresh(.replace, environment: [
            "GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "1", "GNOSTIC_ACP_FIXTURE_CONFIG_AFTER_REPLY": "overdeep",
        ], protocolTimeoutSeconds: 4) { fixture in
            let id = fixture.timelineID
            let first = try await fixture.backend.sessionConfig(timelineID: id, change: nil)
            let change = SessionConfigChange(configId: "model-choice", value: .string("deep"), generation: first.generation)
            var latest: SessionConfigObservation?
            fixture.backend.sessionConfigUpdated = { _, update in
                if update.meta?["origin"] == .string("after-reply") { latest = update }
            }
            do {
                _ = try await fixture.backend.sessionConfig(timelineID: id, change: change)
                Issue.record("An unreadable response confirmed the change")
            } catch SessionConfigError.outcomeUnknown {}
            let deadline = ContinuousClock.now + .seconds(5)
            while latest == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            let update = try #require(latest)
            #expect(update.isCurrent())
            #expect(update.generation != first.generation)
            let journal = try await fixture.journals.journal(for: id)
            let copy = fixture.directory.appendingPathComponent("after-reply")
            try FileManager.default.copyItem(at: await journal.fileURL, to: copy)
            let reopened = try TimelineJournal(fileURL: copy, timelineID: id)
            for reader in [journal, reopened] {
                let session = try #require(await reader.timelineProjection()?.latestSession)
                #expect(session.effectiveOptions?["effort-choice"] == .string("high"))
            }
            let live = try await fixture.backend.sessionConfig(timelineID: id, change: nil)
            #expect(live.revision == update.revision)
            #expect(live.meta?["origin"] == .string("after-reply"))
        }
    }

    @Test("an uncertain setter retires pages and prompt admission until a checked refresh",
          arguments: ["once", "null-entry", "both"])
    @MainActor
    func configRecheckUncertainSetter(_ malformed: String) async throws {
        let home = try makeTemporaryStateHome()
        defer { home.cleanup() }
        let wire = home.url.appendingPathComponent("wire")
        try await withToolRefresh(.replace, environment: [
            "GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "1", "GNOSTIC_ACP_FIXTURE_MALFORMED_CONFIG_RESPONSE": malformed,
            "GNOSTIC_ACP_FIXTURE_WIRE_LOG_FILE": wire.path,
        ]) { fixture in
            let id = fixture.timelineID
            let first = try await fixture.backend.sessionConfig(timelineID: id, change: nil)
            let journal = try await fixture.journals.journal(for: id)
            try #require(await journal.timelineProjection()?.latestSession?.effectiveOptions != nil)
            var notices: [SessionConfigObservation] = []
            fixture.backend.sessionConfigUpdated = { _, notice in notices.append(notice) }
            let change = SessionConfigChange(configId: "model-choice", value: .string("deep"), generation: first.generation)
            do {
                _ = try await fixture.backend.sessionConfig(timelineID: id, change: change)
                Issue.record("Malformed setter response confirmed the change")
            } catch SessionConfigError.outcomeUnknown {}
            // Reopen a copy so the active journal keeps its writer epoch.
            let checkpoint = home.url.appendingPathComponent("before-refresh")
            try FileManager.default.copyItem(at: await journal.fileURL, to: checkpoint)
            let reopened = try TimelineJournal(fileURL: checkpoint, timelineID: id)
            for reader in [journal, reopened] {
                let latest = try #require(await reader.timelineProjection()?.latestSession)
                #expect(latest.effectiveOptions == nil)
            }
            #expect(!first.isCurrent())
            #expect(notices.count == 1)
            #expect(notices.allSatisfy { $0.generation == first.generation && !$0.isCurrent() && $0.options == nil })
            var request = AscendantBackendTurnRequest(timelineID: id, message: "stale", clientTurnID: UUID().uuidString)
            request.expectedSessionGeneration = first.generation
            do {
                _ = try await fixture.backend.runTurn(request, updates: RecordingUpdateSink())
                Issue.record("A prompt ran under an unconfirmed model")
            } catch let AscendantBackendError.terminal(failure) {
                #expect(failure.code == "acpSessionRefreshRequired")
            }
            #expect(try String(contentsOf: wire, encoding: .utf8) == "set_config_option\n")
            let fresh = try await fixture.backend.sessionConfig(timelineID: id, change: nil)
            #expect(fresh.isCurrent() && !first.isCurrent())
            #expect(fresh.generation != first.generation)
            #expect(fresh.options != first.options)
            request = .init(timelineID: id, message: "fresh", clientTurnID: UUID().uuidString)
            request.expectedSessionGeneration = fresh.generation
            _ = try await fixture.backend.runTurn(request, updates: RecordingUpdateSink())
            let calls = try String(contentsOf: wire, encoding: .utf8).split(separator: "\n")
            #expect(calls.count == 2 && calls.first == "set_config_option" && calls.last?.hasPrefix("prompt ") == true)
        }
    }

    @Test("an oversized live update retires paged choices and refuses stale prompts until refresh", arguments: [false, true])
    @MainActor
    func configRecheckOversizedUpdate(duringSetter: Bool) async throws {
        let home = try makeTemporaryStateHome()
        defer { home.cleanup() }
        let trigger = home.url.appendingPathComponent("oversize")
        var environment = [
            "GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "1", "GNOSTIC_ACP_FIXTURE_LARGE_CONFIG_FILE": trigger.path,
        ]
        if duringSetter { environment["GNOSTIC_ACP_FIXTURE_MALFORMED_CONFIG_RESPONSE"] = "after-update" }
        else { environment["GNOSTIC_ACP_FIXTURE_CONFIG_TRIGGER"] = trigger.path }
        try await withToolRefresh(.replace, environment: environment) { fixture in
            let id = fixture.timelineID
            let first = try await fixture.backend.sessionConfig(timelineID: id, change: nil)
            try #require(try JSONEncoder().encode(first.options).count > SessionConfigPage.pageBytes)
            var notices: [SessionConfigObservation] = []
            fixture.backend.sessionConfigUpdated = { _, update in notices.append(update) }
            var received = false
            fixture.backend.testConfigUpdatePending = { received = true }
            try Data().write(to: trigger)
            if duringSetter {
                let change = SessionConfigChange(configId: "model-choice", value: .string("deep"), generation: first.generation)
                do {
                    _ = try await fixture.backend.sessionConfig(timelineID: id, change: change)
                    Issue.record("Malformed reply confirmed a selection")
                } catch SessionConfigError.outcomeUnknown {}
            }
            let deadline = ContinuousClock.now + .seconds(8)
            while !received && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            try #require(received)
            #expect(!first.isCurrent())
            #expect(notices.count == 1)
            #expect(notices.allSatisfy { $0.generation == first.generation && !$0.isCurrent() && $0.options == nil && $0.meta == nil })
            let journal = try await fixture.journals.journal(for: id)
            let latest = try #require(await journal.timelineProjection()?.latestSession)
            #expect(latest.effectiveOptions == nil)
            var request = AscendantBackendTurnRequest(timelineID: id, message: "stale", clientTurnID: UUID().uuidString)
            request.expectedSessionGeneration = first.generation
            do {
                _ = try await fixture.backend.runTurn(request, updates: RecordingUpdateSink())
                Issue.record("The Runtime received a prompt under stale choices")
            } catch let AscendantBackendError.terminal(failure) {
                #expect(failure.code == "acpSessionRefreshRequired")
            }
            #expect(try fixture.offers().isEmpty)
            try FileManager.default.removeItem(at: trigger)
            let fresh = try await fixture.backend.sessionConfig(timelineID: id, change: nil)
            #expect(fresh.generation != first.generation)
            #expect(!first.isCurrent())
            #expect(fresh.isCurrent())
            #expect(fresh.options != first.options)
            request = .init(timelineID: id, message: "fresh", clientTurnID: UUID().uuidString)
            request.expectedSessionGeneration = fresh.generation
            _ = try await fixture.backend.runTurn(request, updates: RecordingUpdateSink())
            #expect(try fixture.offers().count == 1)
        }
    }

    @Test("an oversized replacement retires the old configuration even without publishable options")
    @MainActor
    func configRecheckOversizedReplacement() async throws {
        let trigger = FileManager.default.temporaryDirectory.appendingPathComponent("oversize-\(UUID())")
        defer { try? FileManager.default.removeItem(at: trigger) }
        try await withToolRefresh(.codex, environment: [
            "GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "1", "GNOSTIC_ACP_FIXTURE_LARGE_CONFIG_FILE": trigger.path,
        ]) { fixture in
            let id = fixture.timelineID
            let initial = try await fixture.backend.sessionConfig(timelineID: id, change: nil)
            var notices: [SessionConfigObservation] = []
            fixture.backend.sessionConfigUpdated = { _, update in notices.append(update) }
            try Data().write(to: trigger)
            try await fixture.backend.attachWorkspace(fixture.reference, to: id)
            do {
                _ = try await fixture.backend.sessionConfig(timelineID: id, change: nil)
                Issue.record("Accepted oversized options")
            } catch SessionConfigError.tooLarge {}
            #expect(!initial.isCurrent())
            #expect(notices.contains { $0.generation == initial.generation && $0.options == nil && !$0.isCurrent() })
        }
    }

    @Test("a setter reply confirming a preceding update retains its metadata")
    @MainActor
    func configRecheckSetterMetadata() async throws {
        try await withToolRefresh(.replace, environment: [
            "GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "1", "GNOSTIC_ACP_FIXTURE_SET_META": "1",
        ]) { fixture in
            let id = fixture.timelineID
            let initial = try await fixture.backend.sessionConfig(timelineID: id, change: nil)
            var notice: SessionConfigObservation?
            fixture.backend.sessionConfigUpdated = { _, update in notice = update }
            let change = SessionConfigChange(configId: "model-choice", value: .string("deep"), generation: initial.generation)
            let reply = try await fixture.backend.sessionConfig(timelineID: id, change: change)
            let update = try #require(notice)
            try #require(update.meta?["origin"] == .string("setter"))
            #expect(reply.revision > update.revision)
            #expect(reply.options == update.options)
            #expect(reply.meta == update.meta)
        }
    }

    @Test("a resume confirming the same options preserves the early update metadata")
    @MainActor
    func configRecoveryMatchingResume() async throws {
        try await withToolRefresh(.replace, environment: [
            "GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "1", "GNOSTIC_ACP_FIXTURE_CONFIG_EARLY_RESUME": "match",
        ]) { fixture in
            try await fixture.turn()
            var notice: SessionConfigObservation?
            fixture.backend.sessionConfigUpdated = { _, update in notice = update }
            try await fixture.backend.attachWorkspace(fixture.reference, to: fixture.timelineID)
            try await fixture.turn()
            #expect(notice?.meta?["origin"] == .string("early"))
        }
    }

    @Test("a tool refresh cannot leave editors with superseded choices", arguments: ["confirm", "refuse"])
    @MainActor
    func configRecoveryToolRefresh(_ response: String) async throws {
        try await withToolRefresh(.replace, environment: [
            "GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "1",
            "GNOSTIC_ACP_FIXTURE_CONFIG_EARLY_RESUME": response,
        ]) { fixture in
            try await fixture.turn()
            let id = fixture.timelineID
            let initial = try await fixture.backend.sessionConfig(timelineID: id, change: nil)
            var notices: [SessionConfigObservation] = []
            fixture.backend.sessionConfigUpdated = { _, observation in notices.append(observation) }
            try await fixture.backend.attachWorkspace(fixture.reference, to: id)
            var checked = false
            fixture.backend.testAfterConfigResponse = {
                checked = true
                #expect(!initial.isCurrent())
            }
            try await fixture.turn()
            if response == "confirm" { #expect(checked) }
            if response == "refuse" { #expect(initial.isCurrent()) }
            try #require(try fixture.resumeCount() == 1)
            let live = try await fixture.backend.sessionConfig(timelineID: id, change: nil)
            let projection = try #require(try await fixture.journals.timelineProjection(for: id))
            #expect(notices.allSatisfy { $0.options == initial.options })
            if response == "refuse" { #expect(notices.isEmpty) }
            #expect(live.options == initial.options)
            #expect(projection.latestSession?.effectiveOptions?["model-choice"] == .string("compact"))
            let journal = try await fixture.journals.journal(for: id)
            let reopened = try TimelineJournal(fileURL: await journal.fileURL, timelineID: id)
            let recovered = await reopened.timelineProjection()?.latestSession
            #expect(recovered?.effectiveOptions == projection.latestSession?.effectiveOptions)
        }
    }

    @Test("a Workspace refresh that times out after changed choices retires the generation before prompting")
    @MainActor
    func configRecheckToolRefreshTimeout() async throws {
        let home = try makeTemporaryStateHome()
        defer { home.cleanup() }
        let wire = home.url.appendingPathComponent("wire")
        let trigger = home.url.appendingPathComponent("late-update")
        try await withToolRefresh(.replace, environment: [
            "GNOSTIC_ACP_FIXTURE_CONFIG_TRIGGER": trigger.path,
            "GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "1", "GNOSTIC_ACP_FIXTURE_CONFIG_EARLY_RESUME": "timeout",
            "GNOSTIC_ACP_FIXTURE_WIRE_LOG_FILE": wire.path,
        ], protocolTimeoutSeconds: 4) { fixture in
            let id = fixture.timelineID
            let initial = try await fixture.backend.sessionConfig(timelineID: id, change: nil)
            let journal = try await fixture.journals.journal(for: id)
            let session = try #require(await journal.timelineProjection()?.latestSession)
            try #require(session.effectiveOptions?["model-choice"] == .string("compact"))
            var notices: [SessionConfigObservation] = []
            fixture.backend.sessionConfigUpdated = { _, update in notices.append(update) }
            try await fixture.backend.attachWorkspace(fixture.reference, to: id)
            var request = AscendantBackendTurnRequest(timelineID: id, message: "stale", clientTurnID: UUID().uuidString)
            request.expectedSessionGeneration = initial.generation
            do {
                _ = try await fixture.backend.runTurn(request, updates: RecordingUpdateSink())
                Issue.record("A prompt ran under unconfirmed choices after a Workspace refresh")
            } catch let AscendantBackendError.terminal(failure) {
                #expect(failure.code == "acpSessionResumeUnknown")
            }
            #expect(try fixture.resumeCount() == 1)
            #expect(!FileManager.default.fileExists(atPath: wire.path))
            #expect(!initial.isCurrent())
            #expect(notices.count == 1)
            #expect(notices.allSatisfy { $0.generation == initial.generation && !$0.isCurrent() && $0.options == nil })
            let records = try await journal.replay()
            #expect(records.contains { record in
                guard case let .rawACPUpdate(source, nil, update) = record.payload, source == session.sessionID,
                      case let .configOptionUpdate(config)? = update.update else { return false }
                return TimelineJournalSessionProjection.values(in: config.configOptions)?["model-choice"] == .string("deep")
            })
            // A late notification cannot confirm the resume request.
            try Data().write(to: trigger)
            let deadline = ContinuousClock.now + .seconds(5)
            var observed = false
            while !observed, ContinuousClock.now < deadline {
                for record in try await journal.replay() {
                    guard case let .rawACPUpdate(source, nil, update) = record.payload, source == session.sessionID,
                          case let .configOptionUpdate(config)? = update.update,
                          config.meta?["origin"] == .string("idle") else { continue }
                    #expect(record.sessionOptions == .pendingResume)
                    observed = true
                }
                if !observed { try await Task.sleep(for: .milliseconds(20)) }
            }
            try #require(observed)
            #expect(notices.count == 1)
            let copy = fixture.directory.appendingPathComponent("timeout-reopened")
            try FileManager.default.copyItem(at: await journal.fileURL, to: copy)
            let reopened = try TimelineJournal(fileURL: copy, timelineID: id)
            for reader in [journal, reopened] {
                let timeline = try #require(await reader.timelineProjection())
                #expect(timeline.pendingSessionSetup == .resume)
                let latest = try #require(timeline.latestSession)
                #expect(latest.effectiveOptions == nil)
            }
            do {
                _ = try await fixture.backend.sessionConfig(timelineID: id, change: nil, existingOnly: true)
                Issue.record("Editor recovery repeated an uncertain Workspace resume")
            } catch SessionConfigError.outcomeUnknown {}
            do {
                try await fixture.turn()
                Issue.record("A native prompt bypassed the uncertain Workspace resume")
            } catch let AscendantBackendError.terminal(failure) {
                #expect(failure.code == "acpSessionResumeUnknown")
            }
            #expect(try fixture.resumeCount() == 1)
            #expect(!FileManager.default.fileExists(atPath: wire.path))
        }
    }

    @Test("a no-choice Workspace timeout permits old tools but cannot publish late choices", arguments: ["omit", "empty"])
    @MainActor
    func configRecheckNoOptionsTimeout(_ opening: String) async throws {
        let home = try makeTemporaryStateHome()
        defer { home.cleanup() }
        let trigger = home.url.appendingPathComponent("first-update")
        try await withToolRefresh(.replace, environment: [
            "GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "1", "GNOSTIC_ACP_FIXTURE_OPEN_OPTIONS": opening,
            "GNOSTIC_ACP_FIXTURE_CONFIG_TRIGGER": trigger.path,
            "GNOSTIC_ACP_FIXTURE_SLOW_REQUEST": "resume", "GNOSTIC_ACP_FIXTURE_SLOW_REQUEST_MS": "30000",
            "GNOSTIC_ACP_FIXTURE_SLOW_REQUEST_FILE": home.url.appendingPathComponent("slow").path,
        ], protocolTimeoutSeconds: 4) { fixture in
            let id = fixture.timelineID
            let initial = try await fixture.backend.sessionConfig(timelineID: id, change: nil)
            try #require(initial.options?.isEmpty != false)
            var notices: [SessionConfigObservation] = []
            fixture.backend.sessionConfigUpdated = { _, update in notices.append(update) }
            let journal = try await fixture.journals.journal(for: id)
            try await fixture.backend.attachWorkspace(fixture.reference, to: id)
            try await fixture.turn()
            try Data().write(to: trigger)
            let deadline = ContinuousClock.now + .seconds(5)
            var observed = false
            while !observed, ContinuousClock.now < deadline {
                for record in try await journal.replay() {
                    guard case let .rawACPUpdate(_, nil, update) = record.payload,
                          case let .configOptionUpdate(config)? = update.update,
                          config.meta?["origin"] == .string("idle") else { continue }
                    #expect(record.sessionOptions == .pendingResume)
                    observed = true
                }
                if !observed { try await Task.sleep(for: .milliseconds(20)) }
            }
            try #require(observed)
            let observation = try await fixture.backend.sessionConfig(timelineID: id, change: nil, existingOnly: true)
            #expect(observation.options == initial.options)
            #expect(notices.isEmpty)
            try await fixture.turn()
            #expect(try fixture.offers().map(\.tools) == [[], []])
            #expect(try fixture.resumeCount() == 1)
            let copy = fixture.directory.appendingPathComponent("late-reopened")
            try FileManager.default.copyItem(at: await journal.fileURL, to: copy)
            let reopened = try TimelineJournal(fileURL: copy, timelineID: id)
            for reader in [journal, reopened] {
                let projection = try #require(await reader.timelineProjection())
                #expect(projection.latestSession?.effectiveOptions?.isEmpty != false)
            }
        }
    }

    @Test("an uncertain tool refresh also retires options after closing a stored Session")
    @MainActor
    func configRecheckClosedToolRefreshTimeout() async throws {
        try await withToolRefresh(.codex, environment: [
            "GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "1", "GNOSTIC_ACP_FIXTURE_CONFIG_EARLY_RESUME": "timeout",
        ], protocolTimeoutSeconds: 4) { fixture in
            let id = fixture.timelineID
            try await fixture.turn()
            let initial = try await fixture.backend.sessionConfig(timelineID: id, change: nil)
            try #require(initial.isCurrent())
            try await fixture.backend.attachWorkspace(fixture.reference, to: id)
            do {
                try await fixture.turn()
                Issue.record("The Runtime stayed in use after an unconfirmed resume")
            } catch let AscendantBackendError.lifecycleUnusable(failure) {
                #expect(failure.code == "acpTransportUnusable")
            }
            #expect(!initial.isCurrent())
            let timeline = try #require(try await fixture.journals.timelineProjection(for: id))
            #expect(timeline.pendingSessionSetup == .resume)
            #expect(timeline.latestSession?.effectiveOptions == nil)
            do {
                _ = try await fixture.backend.sessionConfig(timelineID: id, change: nil, existingOnly: true)
                Issue.record("Recovery repeated the resume after close")
            } catch let AscendantBackendError.lifecycleUnusable(failure) {
                #expect(failure.code == "acpTransportUnusable")
            }
            #expect(try fixture.resumeCount() == 1)
            #expect(try fixture.offers().count == 1)
        }
    }

    @Test("a Workspace attached before the first Turn is offered in the first Turn", arguments: ListOnceRuntime.allCases)
    @MainActor
    func attachmentBeforeFirstTurnReachesListOnceRuntime(_ runtime: ListOnceRuntime) async throws {
        try await withToolRefresh(runtime) { fixture in
            _ = try await fixture.backend.operatedTimelines()
            #expect(fixture.backend.sessionBinding(for: fixture.timelineID) != nil)
            try await fixture.backend.attachWorkspace(fixture.reference, to: fixture.timelineID)
            try await fixture.turn()

            #expect(try fixture.offers().map(\.tools) == [[fixture.toolName]])
            let projection = try #require(try await fixture.journals.timelineProjection(for: fixture.timelineID))
            #expect(projection.latestSession?.state == .live)
            #expect(!projection.hasLostSession, "An unused Session has no context to lose.")
        }
    }

    @Test("a Workspace that becomes available after the attach is offered, and going offline changes nothing", arguments: ListOnceRuntime.allCases)
    @MainActor
    func availabilityChangeRefreshesOnlyForNewTools(_ runtime: ListOnceRuntime) async throws {
        try await withToolRefresh(runtime, attached: true, status: .unavailable) { fixture in
            try await fixture.turn()
            fixture.setStatus(.available)
            try await fixture.turn()
            fixture.setStatus(.unavailable)
            try await fixture.turn()
            fixture.setStatus(.available)
            try await fixture.turn()

            let tools = [fixture.toolName]
            #expect(try fixture.offers().map(\.tools) == [[], tools, tools, tools])
            #expect(try fixture.resumeCount() == 1)
        }
    }

    @Test("a Runtime that refuses the refresh keeps its Session and its old tools")
    @MainActor
    func refusedRefreshKeepsSession() async throws {
        try await withToolRefresh(.replace, environment: ["GNOSTIC_ACP_FIXTURE_INTERNAL_RESUME_ERROR": "1"]) { fixture in
            try await fixture.turn()
            try await fixture.backend.attachWorkspace(fixture.reference, to: fixture.timelineID)
            try await fixture.turn()
            try await fixture.turn()

            let offers = try fixture.offers()
            #expect(offers.map(\.tools) == [[], [], []])
            #expect(Set(offers.map(\.sessionId)).count == 1)
            #expect(try fixture.resumeCount() == 1, "The backend does not repeat a refused refresh.")
            let projection = try #require(try await fixture.journals.timelineProjection(for: fixture.timelineID))
            #expect(projection.latestSession?.state == .live)
        }
    }

    @Test("a Turn cancelled during the refresh leaves a usable Session with the new tools", arguments: [
        (ListOnceRuntime.replace, "resume"), (.codex, "close"), (.codex, "resume"),
    ])
    @MainActor
    func cancelledRefreshKeepsTimelineUsable(_ runtime: ListOnceRuntime, slowRequest: String) async throws {
        let requests = FileManager.default.temporaryDirectory.appendingPathComponent("gnostic-slow-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: requests) }
        try await withToolRefresh(runtime, environment: [
            "GNOSTIC_ACP_FIXTURE_SLOW_REQUEST": slowRequest,
            "GNOSTIC_ACP_FIXTURE_SLOW_REQUEST_FILE": requests.path,
        ]) { fixture in
            try await fixture.turn()
            try await fixture.backend.attachWorkspace(fixture.reference, to: fixture.timelineID)
            let cancelled = Task { try await fixture.turn() }
            for _ in 0 ..< 400 where !FileManager.default.fileExists(atPath: requests.path) {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(FileManager.default.fileExists(atPath: requests.path), "The refresh sent no \(slowRequest) request.")
            cancelled.cancel()
            await #expect(throws: AscendantBackendError.cancelled) { try await cancelled.value }
            try await fixture.turn()

            let offers = try fixture.offers()
            #expect(offers.map(\.tools) == [[], [fixture.toolName]], "The cancelled Turn sends no prompt.")
            #expect(Set(offers.map(\.sessionId)).count == 1)
            let projection = try #require(try await fixture.journals.timelineProjection(for: fixture.timelineID))
            #expect(projection.latestSession?.state == .live)
        }
    }

    @Test("a Codex close that fails still leads to a usable Session with the new tools")
    @MainActor
    func failedCloseStillResumes() async throws {
        try await withToolRefresh(.codex, environment: ["GNOSTIC_ACP_FIXTURE_CLOSE_ERROR": "1"]) { fixture in
            try await fixture.turn()
            try await fixture.backend.attachWorkspace(fixture.reference, to: fixture.timelineID)
            try await fixture.turn()

            let offers = try fixture.offers()
            #expect(offers.map(\.tools) == [[], [fixture.toolName]])
            #expect(Set(offers.map(\.sessionId)).count == 1)
        }
    }

    @Test("a Node accepts an attach and a detach on a Codex Session without a stored prompt", arguments: [nil, "/status"])
    @MainActor
    func nodeAttachesToUnstoredCodexSession(_ firstMessage: String?) async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let offersURL = stateHome.url.appendingPathComponent("offers.jsonl")
        let timelineID = UUID(), runtimeID = UUID(), workspaceID = UUID()
        var settings = try fixtureSettings(stateHome: stateHome.url, mcpGateway: true)
        settings["env.GNOSTIC_ACP_FIXTURE_TOOLS_ONCE"] = .string("codex")
        settings["env.GNOSTIC_ACP_FIXTURE_OFFERED_TOOLS_FILE"] = .string(offersURL.path)
        let manifest = NodeManifest(
            broker: .init(host: "127.0.0.1", port: 1883, namespace: "acp-refresh-\(UUID().uuidString.lowercased())"),
            node: .init(id: UUID()),
            ascendants: [.init(
                id: runtimeID, name: "Codex", defaultTimelineID: timelineID,
                backend: .init(kind: ACPAscendantBackend.kind, settings: settings)
            )],
            timelines: [.init(id: timelineID, title: "Early attach", operatingAscendantID: runtimeID)],
            workspaces: [.init(id: workspaceID, name: "Echo", uri: "workspace://echo", kind: "refresh-fixture")]
        )
        var adapters = NodeRuntimeAdapters.default
        adapters.ascendants.registerBackend(
            kind: ACPAscendantBackend.kind, settings: ACPAscendantBackend.settingsSchema
        ) { ascendant, configuration, services, timelines in
            try ACPAscendantBackend(
                ascendant: ascendant, configuration: configuration, services: services, timelines: timelines
            )
        }
        adapters.workspaces.registerProduct(kind: "refresh-fixture") { configuration in
            SearchWorkspace(reference: .init(
                id: configuration.id, uri: configuration.uri, status: .available, tools: [SearchWorkspace.tool]
            ))
        }
        let node = try await NodeRuntime(
            plan: manifest.compileLaunchPlan(), adapters: adapters,
            timelineJournalDirectory: stateHome.url.appendingPathComponent("journals", isDirectory: true)
        )
        do {
            try await node.start()
            let request = WorkspaceOpsRequest(workspaceID: workspaceID, timelineID: timelineID)
            var messages = ["one", "two"]
            if let firstMessage { messages.insert(firstMessage, at: 0) }
            if let firstMessage { _ = try await node.turn(.init(message: firstMessage, timelineID: timelineID, clientTurnID: "command")) }
            #expect(try await node.attachWorkspace(request))
            #expect(try await node.detachWorkspace(request))
            #expect(try await node.attachWorkspace(request))
            for message in messages.suffix(2) {
                _ = try await node.turn(.init(message: message, timelineID: timelineID, clientTurnID: message))
            }
            #expect(try await node.detachWorkspace(request))
            _ = try await node.turn(.init(message: "three", timelineID: timelineID, clientTurnID: "three"))
        } catch {
            await node.shutdown()
            throw error
        }
        await node.shutdown()

        let offered = try String(contentsOf: offersURL, encoding: .utf8).split(separator: "\n").map {
            try !JSONDecoder().decode(ToolRefreshFixture.Offer.self, from: Data($0.utf8)).tools.isEmpty
        }
        #expect(offered == (firstMessage == nil ? [true, true, false] : [false, false, true, false]))
    }

    @Test("an interrupted or refused Codex refresh leaves the journaled Session live", arguments: [
        "GNOSTIC_ACP_FIXTURE_EXIT_ON_CLOSE", "GNOSTIC_ACP_FIXTURE_EXIT_ON_RESUME", "GNOSTIC_ACP_FIXTURE_INTERNAL_RESUME_ERROR",
    ])
    @MainActor
    func interruptedCodexRefreshIsNotAmbiguous(_ fault: String) async throws {
        try await withToolRefresh(.codex, environment: [fault: "1"]) { fixture in
            try await fixture.turn()
            try await fixture.backend.attachWorkspace(fixture.reference, to: fixture.timelineID)
            await #expect(throws: (any Error).self) { try await fixture.turn() }

            let projection = try #require(try await fixture.journals.timelineProjection(for: fixture.timelineID))
            #expect(projection.latestSession?.state == .live)
        }
    }

    @Test("a Codex Session that saw only local commands keeps its old tools until Codex stores it")
    @MainActor
    func localCommandSessionWaitsForStoredSession() async throws {
        try await withToolRefresh(.codex) { fixture in
            try await fixture.turn("/status")
            try await fixture.backend.attachWorkspace(fixture.reference, to: fixture.timelineID)
            try await fixture.turn()
            try await fixture.turn()

            let offers = try fixture.offers()
            #expect(offers.map(\.tools) == [[], [], [fixture.toolName]])
            #expect(Set(offers.map(\.sessionId)).count == 1)
        }
    }

    @Test("a replacement Session that times out retires the Runtime")
    @MainActor
    func timedOutReplacementRetiresRuntime() async throws {
        let requests = FileManager.default.temporaryDirectory.appendingPathComponent("gnostic-slow-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: requests) }
        try await withToolRefresh(.codex, environment: [
            "GNOSTIC_ACP_FIXTURE_SLOW_REQUEST": "new",
            "GNOSTIC_ACP_FIXTURE_SLOW_REQUEST_FILE": requests.path,
            "GNOSTIC_ACP_FIXTURE_SLOW_REQUEST_MS": "30000",
        ], protocolTimeoutSeconds: 4) { fixture in
            _ = try await fixture.backend.operatedTimelines()
            try await fixture.backend.attachWorkspace(fixture.reference, to: fixture.timelineID)
            // The late Session could send updates that no Timeline owns.
            let error = await #expect(throws: AscendantBackendError.self) { try await fixture.turn() }
            guard case .lifecycleUnusable = error else {
                Issue.record("The Runtime stayed in use: \(String(describing: error))")
                return
            }
            #expect(try fixture.offers().isEmpty)
        }
    }

    @Test("a Codex Session whose first prompt was rejected counts as unused")
    @MainActor
    func rejectedFirstPromptKeepsSessionUnused() async throws {
        try await withToolRefresh(.codex, environment: ["GNOSTIC_ACP_FIXTURE_REJECT_FIRST_PROMPT": "1"]) { fixture in
            await #expect(throws: (any Error).self) { try await fixture.turn() }
            try await fixture.backend.attachWorkspace(fixture.reference, to: fixture.timelineID)
            try await fixture.turn()

            #expect(try fixture.offers().map(\.tools) == [[fixture.toolName]])
            #expect(try fixture.resumeCount() == 0, "Codex cannot resume an unused Session.")
        }
    }

    @Test("a tool whose definition changed is offered again")
    @MainActor
    func changedToolDefinitionRefreshes() async throws {
        try await withToolRefresh(.replace, attached: true) { fixture in
            try await fixture.turn()
            fixture.service.workspaceReference = BackendWorkspaceReference(
                id: fixture.reference.id, uri: fixture.reference.uri, status: .available,
                tools: [BackendWorkspaceTool(id: "search", name: "Search", description: "Search all records")]
            )
            try await fixture.turn()
            try await fixture.turn()
            #expect(try fixture.resumeCount() == 1)
        }
    }

    @Test("a refresh that times out keeps the Session and its old tools")
    @MainActor
    func timedOutRefreshKeepsSession() async throws {
        let requests = FileManager.default.temporaryDirectory.appendingPathComponent("gnostic-slow-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: requests) }
        try await withToolRefresh(.replace, environment: [
            "GNOSTIC_ACP_FIXTURE_SLOW_REQUEST": "resume",
            "GNOSTIC_ACP_FIXTURE_SLOW_REQUEST_FILE": requests.path,
            "GNOSTIC_ACP_FIXTURE_SLOW_REQUEST_MS": "30000",
        ], protocolTimeoutSeconds: 4) { fixture in
            try await fixture.turn()
            try await fixture.backend.attachWorkspace(fixture.reference, to: fixture.timelineID)
            try await fixture.turn()

            let offers = try fixture.offers()
            #expect(offers.map(\.tools) == [[], []])
            #expect(Set(offers.map(\.sessionId)).count == 1)
        }
    }
}
