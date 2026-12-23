// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
@testable import GnosticACPRuntime
@_spi(RuntimeHost) import GnosticCore
@testable import GnosticCore
import GnosticProtocol
import Testing

/// Sessions that Gnostic stored and the Runtime does not list (#845).
extension ACPAscendantBackendTests {
    /// A Node with one Runtime and two Timelines. The Runtime stops at the next
    /// prompt when ``armCrash()`` removed the marker.
    @MainActor
    private struct UnlistedSessionNode {
        let directory: URL
        let first = UUID(), second = UUID(), workspaceID = UUID()
        let manifest: NodeManifest
        let adapters: NodeRuntimeAdapters
        private var crashMarker: URL { directory.appendingPathComponent("crashed-once") }
        private var agentState: URL { directory.appendingPathComponent("agent-sessions.json") }

        init(directory: URL, settings: [String: ManifestJSONValue]) throws {
            self.directory = directory
            let runtimeID = UUID()
            var settings = settings
            settings["env.GNOSTIC_ACP_FIXTURE_CRASH_ONCE_FILE"] = .string(directory.appendingPathComponent("crashed-once").path)
            manifest = NodeManifest(
                broker: .init(host: "127.0.0.1", port: 1883, namespace: "acp-unlisted-\(UUID().uuidString.lowercased())"),
                node: .init(id: UUID()),
                ascendants: [.init(
                    id: runtimeID, name: "Runtime", defaultTimelineID: first,
                    backend: .init(kind: ACPAscendantBackend.kind, settings: settings)
                )],
                timelines: [
                    .init(id: first, title: "First", operatingAscendantID: runtimeID),
                    .init(id: second, title: "Second", operatingAscendantID: runtimeID),
                ],
                workspaces: [.init(id: workspaceID, name: "Search", uri: "workspace://search", kind: "unlisted-fixture")]
            )
            var adapters = NodeRuntimeAdapters.default
            adapters.ascendants.registerBackend(
                kind: ACPAscendantBackend.kind, settings: ACPAscendantBackend.settingsSchema
            ) { ascendant, configuration, services, timelines in
                try ACPAscendantBackend(
                    ascendant: ascendant, configuration: configuration, services: services, timelines: timelines
                )
            }
            adapters.workspaces.registerProduct(kind: "unlisted-fixture") { configuration in
                SearchWorkspace(reference: .init(
                    id: configuration.id, uri: configuration.uri, status: .available, tools: [SearchWorkspace.tool]
                ))
            }
            self.adapters = adapters
            try Data("ready".utf8).write(to: crashMarker)
        }

        func run(_ body: (NodeRuntime) async throws -> Void) async throws {
            let node = try await NodeRuntime(
                plan: manifest.compileLaunchPlan(), adapters: adapters,
                timelineJournalDirectory: directory.appendingPathComponent("journals", isDirectory: true)
            )
            do {
                try await node.start()
                try await body(node)
            } catch {
                await node.shutdown()
                throw error
            }
            await node.shutdown()
        }

        func turn(_ message: String, on timelineID: UUID, _ node: NodeRuntime) async throws -> String {
            try await node.turn(.init(message: message, timelineID: timelineID, clientTurnID: UUID().uuidString)).text
        }

        /// Stops the Runtime in a Turn on the first Timeline.
        func crash(_ node: NodeRuntime) async throws {
            try FileManager.default.removeItem(at: crashMarker)
            await #expect(throws: TurnError.self) { _ = try await turn("crash", on: first, node) }
        }

        /// Makes the Runtime forget the Session of one Timeline.
        func forgetSession(of timelineID: UUID) async throws {
            let store = TimelineJournalStore(directoryURL: directory.appendingPathComponent("journals", isDirectory: true)
                .appendingPathComponent(manifest.node.id.uuidString.lowercased(), isDirectory: true))
            let sessionID = try #require(try await store.timelineProjection(for: timelineID)?.latestSession?.sessionID)
            let data = try Data(contentsOf: agentState)
            var sessions = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(sessions.removeValue(forKey: sessionID) != nil)
            try JSONSerialization.data(withJSONObject: sessions).write(to: agentState)
        }
    }

    @MainActor
    private func unlistedSessionNode(
        in stateHome: URL, codex: Bool, extra: [String: ManifestJSONValue] = [:]
    ) throws -> UnlistedSessionNode {
        var settings = try fixtureSettings(stateHome: stateHome, mcpGateway: true).merging(extra) { $1 }
        if codex { settings["env.GNOSTIC_ACP_FIXTURE_TOOLS_ONCE"] = .string("codex") }
        return try UnlistedSessionNode(directory: stateHome, settings: settings)
    }

    @Test("a Session that the Runtime lost blocks only its own Timeline after a rebuild")
    @MainActor
    func lostSessionDoesNotBlockRebuild() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let fixture = try unlistedSessionNode(in: stateHome.url, codex: false)
        try await fixture.run { (node: NodeRuntime) async throws in
            _ = try await fixture.turn("one", on: fixture.first, node)
            _ = try await fixture.turn("two", on: fixture.second, node)
            try await fixture.forgetSession(of: fixture.second)
            try await fixture.crash(node)

            #expect(try await fixture.turn("again", on: fixture.first, node) == "fixture reply: again")
            await #expect(throws: TurnError.self) { _ = try await fixture.turn("lost", on: fixture.second, node) }
            let lost = try await node.diagnosticsTimelineSnapshot(fixture.second)
            #expect(lost.sessionRecovery?.state == .ambiguous)
            #expect(try await fixture.turn("still", on: fixture.first, node) == "fixture reply: still")
        }
    }

    @Test("a Codex Session that was never prompted works after a rebuild")
    @MainActor
    func unusedSessionSurvivesRebuild() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let fixture = try unlistedSessionNode(in: stateHome.url, codex: true)
        try await fixture.run { (node: NodeRuntime) async throws in
            _ = try await fixture.turn("one", on: fixture.first, node)
            try await fixture.crash(node)

            // The unused Timeline triggers the rebuild.
            #expect(try await fixture.turn("hello", on: fixture.second, node) == "fixture reply: hello")
            let recovery = try await node.diagnosticsTimelineSnapshot(fixture.second).sessionRecovery
            #expect(recovery?.state == .live)
            #expect(recovery?.contextWasLost == false, "An unused Session has no context to lose.")
            #expect(try await fixture.turn("again", on: fixture.first, node) == "fixture reply: again")
        }
    }

    @Test("a Codex Session that was never prompted accepts an attach and a Turn after a Node restart")
    @MainActor
    func unusedSessionSurvivesNodeRestart() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let fixture = try unlistedSessionNode(in: stateHome.url, codex: true)
        try await fixture.run { (node: NodeRuntime) async throws in _ = try await fixture.turn("one", on: fixture.first, node) }
        try await fixture.run { (node: NodeRuntime) async throws in
            let request = WorkspaceOpsRequest(workspaceID: fixture.workspaceID, timelineID: fixture.second)
            #expect(try await node.attachWorkspace(request))
            #expect(try await node.detachWorkspace(request))
            #expect(try await node.attachWorkspace(request))
            #expect(try await fixture.turn("hello", on: fixture.second, node) == "fixture reply: hello")
            #expect(try await node.diagnosticsTimelineSnapshot(fixture.second).sessionRecovery?.contextWasLost == false)
        }
    }

    @Test("a Codex Session whose prompt was sent counts as used after a Node restart", arguments: ["one", "/status"])
    @MainActor
    func usedSessionIsNotReplaced(_ message: String) async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let fixture = try unlistedSessionNode(in: stateHome.url, codex: true)
        try await fixture.run { (node: NodeRuntime) async throws in _ = try await fixture.turn(message, on: fixture.second, node) }
        if message == "one" { try await fixture.forgetSession(of: fixture.second) }
        try await fixture.run { (node: NodeRuntime) async throws in
            await #expect(throws: TurnError.self) { _ = try await fixture.turn("next", on: fixture.second, node) }
            #expect(try await node.diagnosticsTimelineSnapshot(fixture.second).sessionRecovery?.state == .ambiguous)
        }
    }

    @Test("a Codex Session whose first prompt was refused still counts as unused after a Node restart")
    @MainActor
    func refusedFirstPromptKeepsSessionUnused() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        // Each start of the fixture refuses its first prompt.
        let fixture = try unlistedSessionNode(
            in: stateHome.url, codex: true, extra: ["env.GNOSTIC_ACP_FIXTURE_REJECT_FIRST_PROMPT": .string("1")]
        )
        for _ in 1...2 {
            try await fixture.run { (node: NodeRuntime) async throws in
                await #expect(throws: TurnError.self) { _ = try await fixture.turn("refused", on: fixture.second, node) }
            }
        }
        try await fixture.run { (node: NodeRuntime) async throws in
            await #expect(throws: TurnError.self) { _ = try await fixture.turn("refused", on: fixture.second, node) }
            #expect(try await fixture.turn("hello", on: fixture.second, node) == "fixture reply: hello")
            #expect(try await node.diagnosticsTimelineSnapshot(fixture.second).sessionRecovery?.contextWasLost == false)
        }
    }

    @Test("a Runtime that refuses to list its Sessions keeps its Timelines")
    @MainActor
    func refusedSessionListKeepsTimelines() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let backend = try backend(
            settings: fixtureSettings(stateHome: stateHome.url, paginatedListMode: "error"),
            timelines: [.init(id: timelineID, title: "Configured")]
        )
        #expect(try await backend.operatedTimelines().map(\.id) == [timelineID])
        await backend.shutdown()
    }
}
