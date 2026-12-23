// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
@testable import GnosticACPRuntime
import GnosticClient
@_spi(RuntimeHost) import GnosticCore
import GnosticProtocol
import Testing

/// A consumer chooses a Project when it creates a Timeline on a real Node over
/// the broker (#673). The Runtime is the deterministic ACP fixture, whose state
/// file shows the folder each Session started in.
@Suite("Project choice over a consumer session", .serialized)
@MainActor
struct ClientProjectChoiceTests {
    @MainActor
    private final class Node {
        let base: String
        let runtimeID = UUID()
        let configuredTimelineID = UUID()
        private let nodeID = UUID()
        private let namespace = "project-choice-\(UUID().uuidString.lowercased())"
        private(set) var runtime: NodeRuntime?

        init() throws {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("gnostic-project-choice-\(UUID().uuidString.lowercased())", isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            let resolved = try #require(realpath(url.path, nil))
            defer { free(resolved) }
            base = String(cString: resolved)
        }

        var defaultFolder: String { base + "/scratch/" + ProjectFolderPolicy.defaultFolderName }

        func start(
            allowing roots: [String]? = nil,
            withJournal: Bool = true,
            configuredProject: Project? = nil,
            environment: [String: String] = [:]
        ) async throws {
            let fixture = try #require(ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"])
            func json(_ value: some Encodable) throws -> ManifestJSONValue {
                .string(String(decoding: try JSONEncoder().encode(value), as: UTF8.self))
            }
            var settings: [String: ManifestJSONValue] = [
                "command": .string("node"),
                "args": try json([fixture]),
                "env": try json(environment.merging(
                    ["GNOSTIC_ACP_FIXTURE_STATE": base + "/agent-sessions.json"], uniquingKeysWith: { $1 }
                )),
                "scratchRoot": .string(base + "/scratch"),
            ]
            if let roots { settings["projectRoots"] = try json(roots) }
            let manifest = NodeManifest(
                broker: .init(host: "127.0.0.1", port: 1883, namespace: namespace),
                node: .init(id: nodeID),
                ascendants: [.init(
                    id: runtimeID, name: "Project fixture", defaultTimelineID: configuredTimelineID,
                    backend: AscendantBackendConfiguration(kind: ACPAscendantBackend.kind, settings: settings)
                )],
                timelines: [.init(
                    id: configuredTimelineID, title: "Configured", operatingAscendantID: runtimeID, project: configuredProject
                )]
            )
            var adapters = NodeRuntimeAdapters.default
            adapters.ascendants.registerBackend(
                kind: ACPAscendantBackend.kind, settings: ACPAscendantBackend.settingsSchema
            ) { ascendant, configuration, services, timelines in
                try ACPAscendantBackend(
                    ascendant: ascendant, configuration: configuration, services: services, timelines: timelines
                )
            }
            let runtime = try await NodeRuntime(
                plan: manifest.compileLaunchPlan(),
                adapters: adapters,
                timelineJournalDirectory: withJournal ? URL(fileURLWithPath: base + "/timeline-journals") : nil
            )
            try await runtime.start()
            self.runtime = runtime
        }

        func stop() async {
            await runtime?.shutdown()
            runtime = nil
        }

        func withSession(_ body: (GnosticConsumerSession) async throws -> Void) async throws {
            let session = try GnosticConsumerSession(broker: .init(host: "127.0.0.1", port: 1883, namespace: namespace))
            do {
                try await session.start()
                try await session.discover()
                try await body(session)
            } catch {
                await session.stop()
                throw error
            }
            await session.stop()
        }

        func makeFolder(_ path: String) throws {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        }

        /// How many Runtime Sessions started in `folder`, whichever way its path
        /// is spelled. On macOS a manifest folder loses its `/private` prefix.
        func sessions(in folder: String) throws -> Int {
            struct Session: Decodable { let cwd: String }
            func canonical(_ path: String) -> String? {
                guard let resolved = realpath(path, nil) else { return nil }
                defer { free(resolved) }
                return String(cString: resolved)
            }
            let state = try Data(contentsOf: URL(fileURLWithPath: base + "/agent-sessions.json"))
            let expected = try #require(canonical(folder))
            return try JSONDecoder().decode([String: Session].self, from: state).values
                .filter { canonical($0.cwd) == expected }.count
        }

        func tearDown() async {
            await stop()
            try? FileManager.default.removeItem(atPath: base)
        }
    }

    private static func withNode(_ body: (Node) async throws -> Void) async throws {
        let node = try Node()
        do {
            try await body(node)
        } catch {
            await node.tearDown()
            throw error
        }
        await node.tearDown()
    }

    private static func refusal(_ code: String, _ status: Int) -> GnosticTimelineClientError {
        .callFailed(reasonCode: code, statusCode: status, retryable: false)
    }

    private static func prompt(_ session: GnosticConsumerSession, _ timelineID: UUID, _ id: String) async throws -> TurnResult {
        try await session.turnClient(timeout: .seconds(30)).run(message: "hello", timelineID: timelineID, clientTurnID: id)
    }

    private nonisolated static let hasFixture = ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"] != nil

    @Test(
        "without an operator list a client uses Gnostic's projects folder, and a restart keeps the choice",
        .timeLimit(.minutes(2)), .enabled(if: hasFixture, "GNOSTIC_ACP_AGENT_FIXTURE is not set")
    )
    func usesDefaultFolder() async throws {
        try await Self.withNode { node in
            try await node.start()
            let folder = node.defaultFolder + "/app"
            var timelineID = UUID()
            try await node.withSession { session in
                let client = try session.timelineClient(timeout: .seconds(5))
                #expect(try await client.projectRoots(runtimeInstanceID: node.runtimeID) == [node.defaultFolder])
                let created = try await client.create(title: "App", runtimeInstanceID: node.runtimeID, project: .local(folder))
                #expect(created.project == .local(folder))
                timelineID = created.timelineID
                _ = try await Self.prompt(session, timelineID, "first")
                #expect(try node.sessions(in: folder) == 1)

                let plain = try await client.create(title: "Plain", runtimeInstanceID: node.runtimeID)
                #expect(plain.project == nil)
                let scratch = try await client.create(title: "Scratch", runtimeInstanceID: node.runtimeID, project: .scratch)
                #expect(scratch.project == .scratch)

                let before = await node.runtime?.snapshot().timelineIDs.count
                await #expect(throws: Self.refusal("projectNotAllowed", 403)) {
                    try await client.create(title: "Outside", runtimeInstanceID: node.runtimeID, project: .local(node.base))
                }
                await #expect(throws: Self.refusal("projectInvalid", 400)) {
                    try await client.create(title: "Bad", runtimeInstanceID: node.runtimeID, project: .local(folder + "/../x"))
                }
                #expect(await node.runtime?.snapshot().timelineIDs.count == before, "A refused create left a Timeline.")
            }

            await node.stop()
            try await node.start()
            try await node.withSession { session in
                _ = try await Self.prompt(session, timelineID, "second")
                #expect(try node.sessions(in: folder) == 1, "The restart opened a second Session.")
            }
        }
    }

    @Test(
        "an operator list replaces the default folder, and an empty list allows only scratch",
        .timeLimit(.minutes(2)), .enabled(if: hasFixture, "GNOSTIC_ACP_AGENT_FIXTURE is not set")
    )
    func honorsOperatorList() async throws {
        try await Self.withNode { node in
            let work = node.base + "/work"
            try node.makeFolder(work + "/app")
            try await node.start(allowing: [work])
            try await node.withSession { session in
                let client = try session.timelineClient(timeout: .seconds(5))
                #expect(try await client.projectRoots(runtimeInstanceID: node.runtimeID) == [work])
                let created = try await client.create(title: "App", runtimeInstanceID: node.runtimeID, project: .local(work + "/app"))
                #expect(created.project == .local(work + "/app"))
                await #expect(throws: Self.refusal("projectUnavailable", 409)) {
                    try await client.create(title: "Missing", runtimeInstanceID: node.runtimeID, project: .local(work + "/missing"))
                }
                await #expect(throws: Self.refusal("projectNotAllowed", 403)) {
                    try await client.create(title: "Default", runtimeInstanceID: node.runtimeID, project: .local(node.defaultFolder + "/app"))
                }
            }
            await node.stop()
            try await node.start(allowing: [])
            try await node.withSession { session in
                let client = try session.timelineClient(timeout: .seconds(5))
                #expect(try await client.projectRoots(runtimeInstanceID: node.runtimeID).isEmpty)
                await #expect(throws: Self.refusal("projectNotAllowed", 403)) {
                    try await client.create(title: "App", runtimeInstanceID: node.runtimeID, project: .local(work + "/app"))
                }
            }
        }
    }

    @Test(
        "after a restart, a folder that is gone or no longer allowed blocks only its own Timeline",
        .timeLimit(.minutes(2)), .enabled(if: hasFixture, "GNOSTIC_ACP_AGENT_FIXTURE is not set"),
        arguments: ["deleted", "revoked"]
    )
    func blocksOnlyItsTimeline(_ change: String) async throws {
        try await Self.withNode { node in
            let work = node.base + "/work"
            let folder = work + "/app"
            try node.makeFolder(folder)
            try await node.start(allowing: [work])
            var used = UUID(), unused = UUID()
            try await node.withSession { session in
                let client = try session.timelineClient(timeout: .seconds(5))
                used = try await client.create(title: "Used", runtimeInstanceID: node.runtimeID, project: .local(folder)).timelineID
                unused = try await client.create(title: "Unused", runtimeInstanceID: node.runtimeID, project: .local(folder)).timelineID
                _ = try await Self.prompt(session, used, "first")
            }
            await node.stop()

            if change == "deleted" { try FileManager.default.removeItem(atPath: folder) }
            try await node.start(allowing: change == "deleted" ? [work] : [])
            let code = change == "deleted" ? "projectUnavailable" : "projectNotAllowed"
            try await node.withSession { session in
                _ = try await Self.prompt(session, node.configuredTimelineID, "configured")
                for timelineID in [used, unused] {
                    let error = await #expect(throws: GnosticTurnClientError.self) {
                        try await Self.prompt(session, timelineID, "blocked")
                    }
                    #expect(error?.reasonCode == code)
                }
            }
            await node.stop()

            // Restoring the folder or the list unblocks both.
            try node.makeFolder(folder)
            try await node.start(allowing: [work])
            try await node.withSession { session in
                for timelineID in [used, unused] { _ = try await Self.prompt(session, timelineID, "restored") }
            }
        }
    }

    @Test(
        "a folder in which the Runtime cannot open a Session blocks only its own Timeline",
        .timeLimit(.minutes(2)), .enabled(if: hasFixture, "GNOSTIC_ACP_AGENT_FIXTURE is not set"),
        arguments: ["REFUSE", "CRASH"]
    )
    func unopenableFolderBlocksOnlyItsTimeline(_ failure: String) async throws {
        try await Self.withNode { node in
            let work = node.base + "/work"
            try node.makeFolder(work + "/bad")
            try node.makeFolder(work + "/good")
            let environment = ["GNOSTIC_ACP_FIXTURE_\(failure)_CWD": work + "/bad"]
            try await node.start(allowing: [work], environment: environment)
            var bad = UUID(), good = UUID()
            try await node.withSession { session in
                let client = try session.timelineClient(timeout: .seconds(5))
                bad = try await client.create(title: "Bad", runtimeInstanceID: node.runtimeID, project: .local(work + "/bad")).timelineID
                good = try await client.create(title: "Good", runtimeInstanceID: node.runtimeID, project: .local(work + "/good")).timelineID
                await #expect(throws: GnosticTurnClientError.self) { try await Self.prompt(session, bad, "bad") }
                // After a crash this Turn also needs the Runtime to be rebuilt.
                _ = try await Self.prompt(session, good, "good")
            }
            await node.stop()

            try await node.start(allowing: [work], environment: environment)
            try await node.withSession { session in
                _ = try await Self.prompt(session, node.configuredTimelineID, "configured")
                _ = try await Self.prompt(session, good, "good-again")
                await #expect(throws: GnosticTurnClientError.self) { try await Self.prompt(session, bad, "bad-again") }
            }
            await node.stop()

            // The Timeline works again once the Runtime accepts the folder.
            try await node.start(allowing: [work])
            try await node.withSession { session in _ = try await Self.prompt(session, bad, "accepted") }
        }
    }

    @Test(
        "a Runtime that is rebuilt after a crash keeps the client's Project and the manifest's",
        .timeLimit(.minutes(2)), .enabled(if: hasFixture, "GNOSTIC_ACP_AGENT_FIXTURE is not set"),
        arguments: [true, false]
    )
    func rebuiltRuntimeKeepsProject(_ withJournal: Bool) async throws {
        try await Self.withNode { node in
            let operatorFolder = node.base + "/operator"
            try node.makeFolder(operatorFolder)
            // No Session exists before the crash, so none can supply the folder.
            try await node.start(withJournal: withJournal, configuredProject: .local(operatorFolder), environment: [
                "GNOSTIC_ACP_FIXTURE_NO_LIST": "1",
                "GNOSTIC_ACP_FIXTURE_CRASH_ONCE_FILE": node.base + "/crashed",
            ])
            let folder = node.defaultFolder + "/app"
            try await node.withSession { session in
                let client = try session.timelineClient(timeout: .seconds(5))
                let chosen = try await client.create(title: "App", runtimeInstanceID: node.runtimeID, project: .local(folder))
                let other = try await client.create(title: "Other", runtimeInstanceID: node.runtimeID)
                await #expect(throws: GnosticTurnClientError.self) {
                    try await Self.prompt(session, other.timelineID, "crash")
                }
                _ = try await Self.prompt(session, chosen.timelineID, "after-crash")
                #expect(try node.sessions(in: folder) == 1)
                _ = try await Self.prompt(session, node.configuredTimelineID, "after-crash")
                #expect(try node.sessions(in: operatorFolder) == 1)
            }
        }
    }
}
