// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
@testable import GnosticACPRuntime
@testable import GnosticCore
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

        func turn() async throws {
            // The journal refuses a Turn without a client Turn ID.
            _ = try await backend.runTurn(
                .init(timelineID: timelineID, message: "hello", clientTurnID: UUID().uuidString), updates: RecordingUpdateSink()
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
        environment: [String: String] = [:], _ body: (ToolRefreshFixture) async throws -> Void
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
            optionalCapabilities: [TimelineJournalRecorder(journals: journals)]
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

    @Test("a Turn cancelled while the Session closes leaves the refresh to the next Turn")
    @MainActor
    func cancelledRefreshRunsAgain() async throws {
        let closes = FileManager.default.temporaryDirectory.appendingPathComponent("gnostic-closes-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: closes) }
        try await withToolRefresh(.codex, environment: ["GNOSTIC_ACP_FIXTURE_SLOW_CLOSE_FILE": closes.path]) { fixture in
            try await fixture.turn()
            try await fixture.backend.attachWorkspace(fixture.reference, to: fixture.timelineID)
            let cancelled = Task { try await fixture.turn() }
            for _ in 0 ..< 400 where !FileManager.default.fileExists(atPath: closes.path) {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(FileManager.default.fileExists(atPath: closes.path), "The refresh did not close the Session.")
            cancelled.cancel()
            await #expect(throws: (any Error).self) { try await cancelled.value }
            try await fixture.turn()

            let offers = try fixture.offers()
            #expect(offers.map(\.tools) == [[], [fixture.toolName]])
            #expect(Set(offers.map(\.sessionId)).count == 1)
        }
    }
}
