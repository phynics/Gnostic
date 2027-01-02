// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
@testable import GnosticACPRuntime
import GnosticClient
@_spi(RuntimeHost) import GnosticCore
import GnosticProtocol
import Testing

/// One Node configuration that can be stopped and started again on the same state.
/// Its Runtime is the deterministic ACP fixture.
@MainActor
final class TimelineTestNode {
    let scratch: URL
    let namespace = "timeline-history-\(UUID().uuidString.lowercased())"
    let timelineIDs: [UUID]
    var timelineID: UUID { timelineIDs[timelineIDs.count - 1] }
    /// Local Workspaces that the Node owns and advertises.
    let workspaceIDs: [UUID]
    /// The configured Project of every Timeline, read at each start.
    var projectDirectory: URL
    /// Extra environment of the fixture, read at each start.
    var fixtureEnvironment: [String: String] = [:]
    /// The Runtime backend of the running Node.
    private(set) var backend: ACPRuntimeBackend?
    private let withTurnLog: Bool
    private let runtimeID = UUID()
    private let nodeID = UUID()
    private var runtime: NodeRuntime?

    init(extraTimelines: Int = 0, withTurnLog: Bool = false, workspaces: Int = 0) throws {
        timelineIDs = (0...extraTimelines).map { _ in UUID() }.sorted { $0.uuidString < $1.uuidString }
        workspaceIDs = (0..<workspaces).map { _ in UUID() }.sorted { $0.uuidString < $1.uuidString }
        self.withTurnLog = withTurnLog
        scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("gnostic-timeline-history-\(UUID().uuidString)", isDirectory: true)
        projectDirectory = scratch
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    var broker: GnosticBrokerSettings { .test(namespace: namespace) }

    func start(withJournal: Bool = true) async throws {
        let fixture = try #require(ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"])
        var environment = ["GNOSTIC_ACP_FIXTURE_STATE": scratch.appendingPathComponent("agent-sessions.json").path]
        environment.merge(fixtureEnvironment) { _, new in new }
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
                .init(id: $0, title: "History", runtimeInstanceID: runtimeID, project: .local(projectDirectory.path))
            },
            workspaces: workspaceIDs.map {
                .init(id: $0, name: "Facts", uri: "workspace://facts-\($0.uuidString.lowercased())", kind: Workspace.kind)
            }
        )
        var adapters = NodeRuntimeAdapters.default
        adapters.runtimeInstances.registerBackend(
            kind: ACPRuntimeBackend.kind, settings: ACPRuntimeBackend.settingsSchema
        ) { [weak self] runtimeInstance, configuration, services, timelines in
            let backend = try ACPRuntimeBackend(
                runtimeInstance: runtimeInstance, configuration: configuration, services: services, timelines: timelines
            )
            self?.backend = backend
            return backend
        }
        adapters.workspaces.registerProduct(kind: Workspace.kind) { configuration in
            Workspace(reference: .init(id: configuration.id, uri: configuration.uri, status: .available, tools: [Workspace.tool]))
        }
        let runtime = try await NodeRuntime(
            plan: manifest.compileLaunchPlan(),
            adapters: adapters,
            turnLogURL: withTurnLog ? scratch.appendingPathComponent("turns.jsonl") : nil,
            timelineJournalDirectory: withJournal ? scratch.appendingPathComponent("timeline-journals") : nil
        )
        try await runtime.start()
        self.runtime = runtime
    }

    func stop() async {
        await runtime?.shutdown()
        runtime = nil
        backend = nil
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

    /// Starts `node`, runs `body`, and removes the Node and its state.
    static func run(_ node: TimelineTestNode, _ body: (TimelineTestNode) async throws -> Void) async throws {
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
    static func history(_ session: GnosticConsumerSession, _ timelineID: UUID) async throws -> [TimelineHistoryEntry] {
        let client = try session.timelineClient(timeout: .seconds(5))
        var page = try await client.history(timelineID: timelineID)
        var entries = page.entries
        while page.hasMore {
            page = try await client.history(timelineID: timelineID, from: .before(cursor: try #require(page.startCursor)))
            entries = page.entries + entries
        }
        return entries
    }

    private struct Workspace: LocalWorkspace {
        static let kind = "timeline-facts"
        static let tool = BackendWorkspaceTool(id: "search", name: "Search", description: "Search records")
        let reference: BackendWorkspaceReference

        func listTools() async throws -> [BackendWorkspaceTool] { [Self.tool] }
        func executeTool(id: String, parameters: [String: GnosticJSONValue]) async throws -> BackendWorkspaceResult {
            .success("found")
        }
    }
}
