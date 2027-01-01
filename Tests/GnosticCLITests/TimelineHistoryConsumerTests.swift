// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
@testable import GnosticACPRuntime
import GnosticClient
@_spi(RuntimeHost) import GnosticCore
import GnosticProtocol
import Testing

/// A consumer reads a Timeline's history from a real Node over the broker (#672),
/// and the text it reads equals the text it saw live (#707). The Runtime is the
/// deterministic ACP fixture.
@Suite("Timeline history over a consumer session", .serialized)
@MainActor
struct TimelineHistoryConsumerTests {
    /// One Node configuration that can be stopped and started again on the same state.
    @MainActor
    private final class Node {
        let scratch: URL
        let namespace = "timeline-history-\(UUID().uuidString.lowercased())"
        let timelineIDs: [UUID]
        var timelineID: UUID { timelineIDs[timelineIDs.count - 1] }
        private let runtimeID = UUID()
        private let nodeID = UUID()
        private var runtime: NodeRuntime?

        init(extraTimelines: Int = 0) throws {
            timelineIDs = (0...extraTimelines).map { _ in UUID() }.sorted { $0.uuidString < $1.uuidString }
            scratch = FileManager.default.temporaryDirectory
                .appendingPathComponent("gnostic-timeline-history-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        }

        var broker: GnosticBrokerSettings { .test(namespace: namespace) }

        func start(withJournal: Bool = true) async throws {
            let fixture = try #require(ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"])
            let environment = ["GNOSTIC_ACP_FIXTURE_STATE": scratch.appendingPathComponent("agent-sessions.json").path]
            let manifest = NodeManifest(
                broker: .test(namespace: namespace),
                node: .init(id: nodeID),
                runtimeInstances: [.init(
                    id: runtimeID, name: "History fixture", defaultTimelineID: timelineID,
                    backend: RuntimeBackendConfiguration(kind: ACPRuntimeBackend.kind, settings: [
                        "command": .string("node"),
                        "args": .string(String(decoding: try JSONEncoder().encode([fixture]), as: UTF8.self)),
                        "env": .string(String(decoding: try JSONEncoder().encode(environment), as: UTF8.self)),
                    ])
                )],
                timelines: timelineIDs.map {
                    .init(id: $0, title: "History", runtimeInstanceID: runtimeID, project: .local(scratch.path))
                }
            )
            var adapters = NodeRuntimeAdapters.default
            adapters.runtimeInstances.registerBackend(
                kind: ACPRuntimeBackend.kind, settings: ACPRuntimeBackend.settingsSchema
            ) { runtimeInstance, configuration, services, timelines in
                try ACPRuntimeBackend(
                    runtimeInstance: runtimeInstance, configuration: configuration, services: services, timelines: timelines
                )
            }
            let runtime = try await NodeRuntime(
                plan: manifest.compileLaunchPlan(),
                adapters: adapters,
                timelineJournalDirectory: withJournal ? scratch.appendingPathComponent("timeline-journals") : nil
            )
            try await runtime.start()
            self.runtime = runtime
        }

        func stop() async {
            await runtime?.shutdown()
            runtime = nil
        }

        func withSession<Result>(_ body: (GnosticConsumerSession) async throws -> Result) async throws -> Result {
            let session = try GnosticConsumerSession(broker: broker)
            do {
                try await session.start()
                try await session.discover()
                let result = try await body(session)
                await session.stop()
                return result
            } catch {
                await session.stop()
                throw error
            }
        }

        func tearDown() async {
            await stop()
            try? FileManager.default.removeItem(at: scratch)
        }
    }

    private static func withNode(extraTimelines: Int = 0, _ body: (Node) async throws -> Void) async throws {
        let node = try Node(extraTimelines: extraTimelines)
        do {
            try await node.start()
            try await body(node)
        } catch {
            await node.tearDown()
            throw error
        }
        await node.tearDown()
    }

    /// Every entry of the Timeline, read backwards as a chat view does.
    private static func history(_ session: GnosticConsumerSession, _ timelineID: UUID) async throws -> [TimelineHistoryEntry] {
        let client = try session.timelineClient(timeout: .seconds(5))
        var page = try await client.history(timelineID: timelineID)
        var entries = page.entries
        while page.hasMore {
            page = try await client.history(timelineID: timelineID, from: .before(cursor: try #require(page.startCursor)))
            entries = page.entries + entries
        }
        return entries
    }

    private static func text(
        _ entries: [TimelineHistoryEntry], of clientTurnID: String, _ kind: TimelineHistoryEntryKind
    ) -> String {
        entries.filter { $0.clientTurnID == clientTurnID && $0.entryKind == kind }.compactMap(\.text).joined()
    }

    /// The assistant text `turn.replay` holds for a Turn, drained page by page.
    private static func replayedText(_ client: GnosticTurnClient, _ timelineID: UUID, _ clientTurnID: String) async throws -> String {
        var text = ""
        var after: Int? = 0
        while let sequence = after {
            let replay = try await client.replay(timelineID: timelineID, clientTurnID: clientTurnID, afterSequence: sequence)
            text += replay.updates.filter(\.carriesAssistantText).compactMap(\.text).joined()
            after = replay.nextSequence
        }
        return text
    }

    @Test(
        "history equals what the consumer saw live, before and after the Node restarts",
        .timeLimit(.minutes(2)),
        .enabled(
            if: ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"] != nil,
            "GNOSTIC_ACP_AGENT_FIXTURE is not set"
        )
    )
    func historyMatchesLiveAcrossRestart() async throws {
        try await Self.withNode { node in
            let prompts = [
                ("short", "hello"),
                ("long", "[fixture:long-chunk:12000]"),
                ("whole-message", "[fixture:agent-message] again"),
                // Text that doubles in JSON, so a page crosses the broker at its size limit.
                ("escaped", String(repeating: "\"/\\", count: 250)),
                ("unspecified", "[fixture:idle-without-stop-reason]"),
            ]
            let before = try await node.withSession { session in
                let turns = try session.turnClient(timeout: .seconds(30))
                var live: [String: String] = [:]
                for (id, prompt) in prompts {
                    _ = try await turns.run(message: prompt, timelineID: node.timelineID, clientTurnID: id)
                    live[id] = try await Self.replayedText(turns, node.timelineID, id)
                }
                let entries = try await Self.history(session, node.timelineID)
                #expect(entries.filter { $0.entryKind == .outcome }.map(\.outcome)
                    == [.completed, .completed, .completed, .completed, .endedUnspecified])
                for (id, prompt) in prompts {
                    #expect(Self.text(entries, of: id, .prompt) == prompt)
                    let text = Self.text(entries, of: id, .assistantText)
                    #expect(!text.isEmpty)
                    #expect(text == live[id], "Turn \(id) reads differently from history.")
                }
                // A Node with a journal needs an identifier, so the client makes one.
                let unnamed = try await turns.run(message: "no identifier", timelineID: node.timelineID)
                #expect(UUID(uuidString: unnamed.clientTurnID ?? "") != nil)
                return try await Self.history(session, node.timelineID)
            }

            await node.stop()
            try await node.start()
            let after = try await node.withSession { try await Self.history($0, node.timelineID) }
            #expect(after == before, "The restart changed the history.")
        }
    }

    @Test(
        "a late client finds a waiting Turn beyond the first list page",
        .timeLimit(.minutes(2)),
        .enabled(if: ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"] != nil)
    )
    func listsPendingPermission() async throws {
        try await Self.withNode(extraTimelines: GnosticWirePayload.maximumListItems) { node in
            try await node.withSession { starter in
                let turns = try starter.turnClient(timeout: .seconds(10))
                let id = node.timelineID
                let provider = try #require(await starter.networkObjects().first { $0.objectID == id }?.providerID)
                let updates = try await turns.updates(for: "asking", timelineID: id, providerID: provider)
                let running = Task { @MainActor in
                    try await turns.run(
                        message: "[fixture:permission] [fixture:wait-after-permission]",
                        timelineID: id, clientTurnID: "asking"
                    )
                }
                for try await update in updates {
                    guard let permission = update.permissionState, permission.permissionStatus == .pending else { continue }
                    try await node.withSession { joiner in
                        let timelines = try joiner.timelineClient(timeout: .seconds(5))
                        let rows = try await timelines.list(providerID: provider)
                        #expect(rows.map(\.timelineID) == node.timelineIDs)
                        #expect(rows.last?.activity == .waiting)
                        #expect(rows.dropLast().allSatisfy { $0.activity == .idle })
                        #expect(try await timelines.status(timelineID: id).activity == nil)
                        try turns.respond(to: .init(
                            correlationID: permission.correlationID, timelineID: id, clientTurnID: "asking", approved: true
                        ), providerID: provider)
                        // A one-way answer is only confirmed by the resolution.
                        let deadline = ContinuousClock.now + .seconds(10)
                        var selected = false
                        repeat {
                            let replay = try await turns.replay(timelineID: id, clientTurnID: "asking")
                            selected = replay.updates.contains { $0.permissionState?.permissionStatus == .selected }
                            if !selected { try await Task.sleep(for: .milliseconds(50)) }
                        } while !selected && ContinuousClock.now < deadline
                        try #require(selected)
                        #expect(try await timelines.list(providerID: provider).last?.activity == .running)
                        #expect(try await turns.cancel(timelineID: id, clientTurnID: "asking"))
                        _ = await running.result
                        #expect(try await timelines.list(providerID: provider).last?.activity == .idle)
                    }
                    return
                }
                Issue.record("The fixture ended without requesting permission.")
            }
        }
    }

    @Test(
        "a consumer that joins during a Turn reads its prompt, cancels it by ID, and reads an end that survives a restart",
        .timeLimit(.minutes(2)),
        .enabled(
            if: ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"] != nil,
            "GNOSTIC_ACP_AGENT_FIXTURE is not set"
        )
    )
    func joinsRunningTurnAndCancels() async throws {
        try await Self.withNode { node in
            let before = try await node.withSession { starter in
                let running = Task { @MainActor in
                    try await starter.turnClient(timeout: .seconds(30))
                        .run(message: "[fixture:wait] cancel me", timelineID: node.timelineID, clientTurnID: "waiting")
                }
                return try await node.withSession { joiner in
                    let timelines = try joiner.timelineClient(timeout: .seconds(5))
                    var page = try await timelines.history(timelineID: node.timelineID)
                    let deadline = ContinuousClock.now + .seconds(20)
                    while page.entries.isEmpty, ContinuousClock.now < deadline {
                        try await Task.sleep(for: .milliseconds(50))
                        page = try await timelines.history(timelineID: node.timelineID)
                    }
                    let entry = try #require(page.entries.last)
                    #expect(entry.text == "[fixture:wait] cancel me")
                    #expect(entry.turnIsRunning)
                    #expect(try await timelines.list().first?.activity == .running)

                    let turns = try joiner.turnClient(timeout: .seconds(10))
                    #expect(try await turns.cancel(timelineID: node.timelineID, clientTurnID: entry.clientTurnID))
                    _ = await running.result

                    let end = try await timelines.history(
                        timelineID: node.timelineID, from: .after(cursor: try #require(page.endCursor))
                    )
                    #expect(end.entries.last?.outcome == .cancelled)
                    #expect(end.entries.allSatisfy { $0.clientTurnID == entry.clientTurnID })
                    return try await Self.history(joiner, node.timelineID)
                }
            }

            await node.stop()
            try await node.start()
            let after = try await node.withSession { session in
                #expect(try await session.timelineClient().list().first?.activity == .idle)
                return try await Self.history(session, node.timelineID)
            }
            #expect(after == before, "The restart changed a cancelled Turn's history.")
        }
    }

    @Test(
        "a Timeline the Node does not own, and a Node without a journal, answer with structured errors",
        .timeLimit(.minutes(1)),
        .enabled(
            if: ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"] != nil,
            "GNOSTIC_ACP_AGENT_FIXTURE is not set"
        )
    )
    func reportsStructuredErrors() async throws {
        try await Self.withNode { node in
            let unknown = UUID()
            try await node.withSession { session in
                let client = try session.timelineClient(timeout: .seconds(5))
                let provider = try #require(await session.networkObjects().first { $0.objectID == node.timelineID }?.providerID)
                await expectRefusal("missingTimeline", 404) { try await client.history(timelineID: unknown, providerID: provider) }
                await expectRefusal("historyCursorInvalid", 410) { try await client.history(timelineID: node.timelineID, from: .after(cursor: "stale")) }
            }
            let journals = node.scratch.appendingPathComponent("timeline-journals")
            let files = try #require(FileManager.default.enumerator(atPath: journals.path)).compactMap { $0 as? String }
            #expect(!files.contains { $0.contains(unknown.uuidString.lowercased()) }, "A rejected read created a journal.")

            await node.stop()
            try await node.start(withJournal: false)
            try await node.withSession { session in
                await expectRefusal("timelineHistoryUnavailable", 501) { try await session.timelineClient(timeout: .seconds(5)).history(timelineID: node.timelineID) }
            }
        }
    }
}
