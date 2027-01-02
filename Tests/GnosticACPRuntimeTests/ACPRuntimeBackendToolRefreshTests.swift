// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import GnosticACPRuntime
import GnosticACPWire
@_spi(RuntimeHost) import GnosticCore
@testable import GnosticCore
import GnosticProtocol
import Testing

/// Workspace tools that change after a Runtime Session started, on Runtimes that
/// list MCP tools only when they connect (#753).
extension ACPRuntimeBackendTests {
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

        let backend: ACPRuntimeBackend
        let service: GatewayWorkspaceService
        let journals: TimelineJournalStore
        let timelineID: UUID
        let directory: URL
        /// Creates a backend on the same Timeline, as a Node does after its Runtime ended.
        let reopen: () throws -> ACPRuntimeBackend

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

        func turn(
            _ message: String = "hello", expecting options: [String: GnosticJSONValue]? = nil, on other: ACPRuntimeBackend? = nil
        ) async throws {
            // The journal refuses a Turn without a client Turn ID.
            var request = RuntimeBackendTurnRequest(timelineID: timelineID, message: message, clientTurnID: UUID().uuidString)
            request.expectedOptions = options
            _ = try await (other ?? backend).runTurn(request, updates: RecordingUpdateSink())
        }

        func chooseDeepModel() async throws {
            let change = SessionConfigChange(configId: "model-choice", value: .string("deep"))
            #expect(try await backend.sessionConfig(timelineID: timelineID, change: change).values["model-choice"] == .string("deep"))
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
        settings["env.GNOSTIC_ACP_FIXTURE_RESUME_FAULT_FILE"] = .string(stateHome.url.appendingPathComponent("resume-fault").path)
        for (name, value) in environment { settings["env.\(name)"] = .string(value) }
        let timelineID = UUID(), runtimeID = UUID()
        let journals = TimelineJournalStore(directoryURL: stateHome.url.appendingPathComponent("journals", isDirectory: true))
        try await journals.ensureTimelineCreated(
            timelineID: timelineID, title: "Refresh", runtimeInstanceID: runtimeID, attachments: []
        )
        let makeBackend = { [settings] in
            try self.backend(
                settings: settings,
                timelines: [.init(
                    id: timelineID, title: "Refresh", runtimeInstanceID: runtimeID,
                    attachments: attached ? [.local(service.workspaceReference.id)] : []
                )],
                runtimeInstanceID: runtimeID,
                workspace: service,
                optionalCapabilities: [TimelineJournalRecorder(journals: journals)],
                protocolTimeoutSeconds: protocolTimeoutSeconds
            )
        }
        let backend = try makeBackend()
        let fixture = ToolRefreshFixture(
            backend: backend, service: service, journals: journals, timelineID: timelineID, directory: stateHome.url,
            reopen: makeBackend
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
            await #expect(throws: RuntimeBackendError.cancelled) { try await cancelled.value }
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
            runtimeInstances: [.init(
                id: runtimeID, name: "Codex", defaultTimelineID: timelineID,
                backend: .init(kind: ACPRuntimeBackend.kind, settings: settings)
            )],
            timelines: [.init(id: timelineID, title: "Early attach", runtimeInstanceID: runtimeID)],
            workspaces: [.init(id: workspaceID, name: "Echo", uri: "workspace://echo", kind: "refresh-fixture")]
        )
        var adapters = NodeRuntimeAdapters.default
        adapters.runtimeInstances.registerBackend(
            kind: ACPRuntimeBackend.kind, settings: ACPRuntimeBackend.settingsSchema
        ) { runtimeInstance, configuration, services, timelines in
            try ACPRuntimeBackend(
                runtimeInstance: runtimeInstance, configuration: configuration, services: services, timelines: timelines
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
            if fault == "GNOSTIC_ACP_FIXTURE_INTERNAL_RESUME_ERROR" {
                // The close cleared the active flag, but the gateway predates this setup.
                let data = try Data(contentsOf: fixture.directory.appendingPathComponent("resumes.jsonl"))
                let resume = try JSONDecoder().decode(ACPResumeSessionRequest.self, from: data)
                guard case let .http(_, endpoint, headers, _)? = resume.mcpServers?.first,
                      let url = URL(string: endpoint),
                      let token = headers?.first(where: { $0.name == "Authorization" })?.value else {
                    Issue.record("The refresh did not offer the existing gateway.")
                    return
                }
                let reply = try await mcpRequest(url: url, authorization: token, method: "ping", params: [:])
                #expect(reply.response.statusCode == 200)
            }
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
            let error = await #expect(throws: RuntimeBackendError.self) { try await fixture.turn() }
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

    @Test("a Workspace attached before the first prompt refuses a lost choice once and no other prompt", arguments: [true, false])
    @MainActor
    func earlyAttachmentAndOptions(_ hasChoice: Bool) async throws {
        try await withToolRefresh(.codex, environment: ["GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "1"]) { fixture in
            if hasChoice { try await fixture.chooseDeepModel() } else { _ = try await fixture.backend.operatedTimelines() }
            // Codex gets a new Session with the tools and the default options.
            try await fixture.backend.attachWorkspace(fixture.reference, to: fixture.timelineID)
            if hasChoice {
                let refusal = await #expect(throws: RuntimeBackendError.self) {
                    try await fixture.turn(expecting: ["model-choice": .string("deep")])
                }
                #expect(refusal?.reasonCode == "sessionOptionsChanged")
                #expect(try fixture.offers().isEmpty, "The refused prompt reached the Runtime.")
            }
            try await fixture.turn()
            #expect(try fixture.offers().map(\.tools) == [[fixture.toolName]])
        }
    }

    @Test("a Runtime that ends during a tool refresh leaves the Timeline and its options usable")
    @MainActor
    func runtimeEndsDuringRefresh() async throws {
        try await withToolRefresh(.codex, environment: [
            "GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "1", "GNOSTIC_ACP_FIXTURE_EXIT_ON_CLOSE": "1",
        ]) { fixture in
            try await fixture.turn()
            try await fixture.chooseDeepModel()
            try await fixture.backend.attachWorkspace(fixture.reference, to: fixture.timelineID)
            await #expect(throws: (any Error).self) { try await fixture.turn() }
            await fixture.backend.shutdown()

            let next = try fixture.reopen()
            _ = try await next.operatedTimelines() // Restores the Session from the journal, as at a Node start.
            let snapshot = try await next.sessionConfig(timelineID: fixture.timelineID, change: nil)
            #expect(snapshot.values["model-choice"] == .string("deep"))
            try await fixture.turn(expecting: ["model-choice": .string("deep")], on: next)
            #expect(try fixture.offers().count == 2)
            await next.shutdown()
        }
    }

    @Test("a change that times out is sent once, and the next expectation or read resumes the Session once")
    @MainActor
    func timedOutChange() async throws {
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("gnostic-slow-set-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: log) }
        try await withToolRefresh(.replace, environment: [
            "GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "1",
            "GNOSTIC_ACP_FIXTURE_SLOW_REQUEST": "set",
            "GNOSTIC_ACP_FIXTURE_SLOW_REQUEST_FILE": log.path,
            "GNOSTIC_ACP_FIXTURE_SLOW_REQUEST_MS": "30000",
        ], protocolTimeoutSeconds: 4) { fixture in
            try await fixture.turn()
            await #expect(throws: SessionConfigError.self) { try await fixture.chooseDeepModel() }
            try await fixture.turn()
            #expect(try fixture.resumeCount() == 0, "A prompt without expectations reads nothing.")
            // The Runtime applied the change, so the read before this prompt finds it.
            try await fixture.turn(expecting: ["model-choice": .string("deep")])
            #expect(try fixture.resumeCount() == 1)
            for _ in 0..<2 {
                let snapshot = try await fixture.backend.sessionConfig(timelineID: fixture.timelineID, change: nil)
                #expect(snapshot.values["model-choice"] == .string("deep"))
            }
            #expect(try fixture.resumeCount() == 1)
            #expect(try String(contentsOf: log, encoding: .utf8).split(separator: "\n").count == 1)
        }
    }

    @Test("of two prompts that depend on unknown options, one reads them and starts", .timeLimit(.minutes(1)))
    @MainActor
    func concurrentPromptsAfterAnUnconfirmedChange() async throws {
        try await withToolRefresh(.replace, environment: [
            "GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "1", "GNOSTIC_ACP_FIXTURE_MALFORMED_CONFIG_RESPONSE": "1",
        ]) { fixture in
            try await fixture.turn()
            await #expect(throws: SessionConfigError.self) { try await fixture.chooseDeepModel() }
            // Holds the Turn that starts until the other one was refused.
            let (gate, release) = AsyncStream<Void>.makeStream()
            fixture.backend.testBeforePrompt = { for await _ in gate {} }
            @MainActor func refusal() async -> String? {
                do {
                    try await fixture.turn(expecting: ["model-choice": .string("deep")])
                    return nil
                } catch {
                    release.finish()
                    return (error as? RuntimeBackendError)?.reasonCode ?? "\(error)"
                }
            }
            async let first = refusal()
            async let second = refusal()
            let refusals = await [first, second]
            #expect(refusals.compactMap { $0 } == ["acpTurnAlreadyActive"])
            #expect(try fixture.resumeCount() == 1)
        }
    }

    @Test("a tool refresh is the one read of unknown options before a prompt", arguments: [false, true])
    @MainActor
    func toolRefreshReadsTheOptions(readFails: Bool) async throws {
        try await withToolRefresh(.replace, environment: [
            "GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "1", "GNOSTIC_ACP_FIXTURE_MALFORMED_CONFIG_RESPONSE": "1",
        ]) { fixture in
            try await fixture.turn()
            await #expect(throws: SessionConfigError.self) { try await fixture.chooseDeepModel() }
            try await fixture.backend.attachWorkspace(fixture.reference, to: fixture.timelineID)
            if readFails {
                try Data("refuse".utf8).write(to: fixture.directory.appendingPathComponent("resume-fault"))
                let refusal = await #expect(throws: RuntimeBackendError.self) {
                    try await fixture.turn(expecting: ["model-choice": .string("deep")])
                }
                #expect(refusal?.reasonCode == "sessionOptionsUnknown")
            } else {
                try await fixture.turn(expecting: ["model-choice": .string("deep")])
            }
            #expect(try fixture.resumeCount() == 1)
            #expect(try fixture.offers().count == (readFails ? 1 : 2))
        }
    }

    @Test("a resume that fails while the options are read does not block the next prompt", arguments: ["refuse", "hang"])
    @MainActor
    func failedOptionReadKeepsSession(_ fault: String) async throws {
        try await withToolRefresh(.replace, protocolTimeoutSeconds: 4) { fixture in
            try await fixture.turn()
            await fixture.backend.shutdown()
            let next = try fixture.reopen()
            _ = try await next.operatedTimelines()
            let file = fixture.directory.appendingPathComponent("resume-fault")
            try Data(fault.utf8).write(to: file)
            await #expect(throws: RuntimeBackendError.self) {
                try await next.sessionConfig(timelineID: fixture.timelineID, change: nil)
            }
            try FileManager.default.removeItem(at: file)
            try await fixture.turn(on: next)
            #expect(Set(try fixture.offers().map(\.sessionId)).count == 1, "The Session changed, so its context was lost.")
            await next.shutdown()
        }
    }
}
