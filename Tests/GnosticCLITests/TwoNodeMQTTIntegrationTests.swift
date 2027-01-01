// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticClient
import GnosticCore
import GnosticProtocol
import Testing

@testable import GnosticCLI

#if os(Linux)
import Glibc
#else
import Darwin
#endif

@Suite("Consumer to two owner process MQTT integration", .serialized, .timeLimit(.minutes(3)))
struct TwoNodeMQTTIntegrationTests {
    @Test("inspect reads every diagnostic Timeline across multiple wire pages")
    @MainActor
    func inspectLargeDiagnostics() async throws {
        let binary = try #require(ProcessInfo.processInfo.environment["GNOSTIC_SERVE_BINARY"])
        let fixture = try #require(ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"])
        let namespace = "diagnostics-\(UUID().uuidString.lowercased())"
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(namespace, isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let store = CLIConfigurationStore(baseDirectory: scratch.appendingPathComponent("owner"), environment: [:])
        try store.initializeManifest()
        try store.mutateManifest { $0.node.label = "studio" }
        let owner = try await launchNode(
            name: "owner", namespace: namespace, serveBinary: binary,
            agentFixture: fixture, scratch: scratch, additionalRuntimeCount: 1,
            diagnosticTimelineCounts: [17, 13]
        )

        do {
            let manifest = try store.loadManifest()
            let runtimeID = try #require(owner.runtimeID)

            let node = try await inspectDiagnostics(
                ["node"], as: NodeDiagnostics.self, binary: binary,
                config: store.path(), namespace: namespace, scratch: scratch
            )
            if let node {
                #expect(node.label == "studio")
                #expect(node.nodeID == manifest.node.id)
                #expect(node.timelines.map(\.id) == manifest.timelines.map(\.id).sorted { $0.uuidString < $1.uuidString })
            }

            let runtime = try await inspectDiagnostics(
                ["runtime-instance", runtimeID.uuidString], as: RuntimeInstanceDiagnostics.self,
                binary: binary, config: store.path(), namespace: namespace, scratch: scratch
            )
            let expected = manifest.timelines.filter { $0.operatingAscendantID == runtimeID }.map(\.id)
            if let runtime {
                #expect(runtime.timelines.map(\.id) == expected.sorted { $0.uuidString < $1.uuidString })
            }
        } catch {
            await owner.shutdown()
            throw error
        }
        await owner.shutdown()

        let unlabelled = try store.mutateManifest { $0.node.label = nil }
        let restarted = try await launchNode(
            name: "owner", namespace: namespace, serveBinary: binary,
            agentFixture: fixture, scratch: scratch, restarting: true
        )
        do {
            let node = try await inspectDiagnostics(
                ["node"], as: NodeDiagnostics.self, binary: binary,
                config: store.path(), namespace: namespace, scratch: scratch
            )
            #expect(node?.nodeID == unlabelled.node.id)
            #expect(node?.label == nil)
        } catch {
            await restarted.shutdown()
            throw error
        }
        await restarted.shutdown()
    }

    @MainActor
    private func inspectDiagnostics<Value: Decodable>(
        _ arguments: [String], as type: Value.Type, binary: String,
        config: URL, namespace: String, scratch: URL
    ) async throws -> Value? {
        let output = scratch.appendingPathComponent("inspect-\(UUID()).log")
        try Data().write(to: output)
        let handle = try FileHandle(forWritingTo: output)
        defer { try? handle.close() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = ["inspect"] + arguments + [
            "--config", config.path, "--format", "json",
        ] + TestBroker.arguments(namespace: namespace)
        process.standardOutput = handle
        process.standardError = handle
        try process.run()
        guard await waitForProcessExit(process, timeout: .seconds(20)) else {
            _ = kill(process.processIdentifier, SIGKILL)
            _ = await waitForProcessExit(process, timeout: .seconds(5))
            Issue.record("inspect did not exit")
            throw TwoNodeIntegrationError.nodeFailedToStart("gnostic inspect")
        }
        let data = try Data(contentsOf: output)
        guard process.terminationStatus == 0 else {
            Issue.record(Comment(rawValue: String(decoding: data, as: UTF8.self)))
            return nil
        }
        return try JSONDecoder().decode(type, from: data)
    }

    @Test(
        "Nodes rejoin after their broker restarts",
        .enabled(if: TestBroker.transport == .mqtt, "This test runs its own Mosquitto broker"),
        arguments: [false, true]
    )
    @MainActor
    func nodesRejoinAfterBrokerRestart(longOutage: Bool) async throws {
        let serveBinary = try #require(ProcessInfo.processInfo.environment["GNOSTIC_SERVE_BINARY"])
        let agentFixture = try #require(ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"])
        let namespace = "rejoin-\(UUID().uuidString.lowercased())"
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(namespace, isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let port = Int.random(in: 20000...45000)
        let config = scratch.appendingPathComponent("mosquitto.conf")
        try "listener \(port) 127.0.0.1\nallow_anonymous true\n".write(to: config, atomically: true, encoding: .utf8)
        func startBroker() throws -> Process {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = ["mosquitto", "-c", config.path]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            return process
        }
        var broker = try startBroker()
        defer { if broker.isRunning { _ = kill(broker.processIdentifier, SIGKILL) } }
        // Probe the broker with MQTT, rather than assuming process launch means ready.
        func awaitBroker() async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < deadline {
                let probe = Process()
                probe.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                probe.arguments = ["mosquitto_pub", "-h", "127.0.0.1", "-p", String(port), "-t", "ready", "-m", "ready"]
                probe.standardOutput = FileHandle.nullDevice
                probe.standardError = FileHandle.nullDevice
                try probe.run()
                guard await waitForProcessExit(probe, timeout: .seconds(1)) else {
                    if probe.isRunning { _ = kill(probe.processIdentifier, SIGKILL) }
                    try Task.checkCancellation()
                    continue
                }
                if probe.terminationStatus == 0 { return }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw TwoNodeIntegrationError.nodeFailedToStart("broker")
        }
        var runningNodes: [NodeProcess] = []
        var consumer: GnosticConsumerSession?
        do {
            try await awaitBroker()
            let workspaceID = UUID()
            let workspace = try await launchWorkspaceNode(namespace: namespace, scratch: scratch, workspaceID: workspaceID, workspaceURI: "workspace://rejoin-\(workspaceID.uuidString.lowercased())", serveBinary: serveBinary, agentFixture: agentFixture, mqttPort: port)
            runningNodes.append(workspace.process)
            let first = try await launchNode(name: "first", namespace: namespace, serveBinary: serveBinary, agentFixture: agentFixture, scratch: scratch, timelineID: UUID(), mqttPort: port)
            runningNodes.append(first)
            let promptStarted = scratch.appendingPathComponent("prompt-started")
            let second = try await launchNode(name: "second", namespace: namespace, serveBinary: serveBinary, agentFixture: agentFixture, scratch: scratch, fixtureEnvironment: ["GNOSTIC_ACP_FIXTURE_PROMPT_STARTED_FILE": promptStarted.path], mqttPort: port)
            runningNodes.append(second)
            let extra = longOutage ? try await launchNode(name: "shutdown", namespace: namespace, serveBinary: serveBinary, agentFixture: agentFixture, scratch: scratch, mqttPort: port) : nil
            if let extra { runningNodes.append(extra) }
            let session = try GnosticConsumerSession(broker: .init(host: "127.0.0.1", port: port, namespace: namespace, transport: .mqtt), connectTimeout: .seconds(3), discoverTimeout: .seconds(2))
            consumer = session
            try await session.start()
            try await session.discover(timeout: .seconds(2))
            let originalRouter = try #require(await providerID(for: first.timelineID, session: session))
            let originalOwner = try #require(await providerID(for: second.timelineID, session: session))
            let client = try session.turnClient(timeout: .seconds(3), promptTimeout: .seconds(30))
            let activeID = "outage-turn"
            var active: Task<Void, Never>?
            var observation: Task<Bool, Never>?
            if longOutage {
                let updates = try await client.updates(for: activeID, timelineID: second.timelineID, providerID: originalRouter)
                observation = Task {
                    do { for try await _ in updates {} ; return false } catch { return true }
                }
                active = Task { _ = try? await client.runRouted(message: "[fixture:wait]", timelineID: second.timelineID, clientTurnID: activeID, routerID: originalRouter) }
                try await waitForFile(promptStarted, timeout: .seconds(5))
            }
            _ = kill(broker.processIdentifier, SIGKILL)
            try #require(await waitForProcessExit(broker, timeout: .seconds(5)), "Broker did not exit")
            if longOutage {
                let logURL = scratch.appendingPathComponent("first/serve.log")
                // Count attempts that began, not attempts that failed. A refused
                // connection fails at once on Linux, but on macOS each attempt
                // runs to Axoloty's 10 s connection timeout, so an outage of
                // about 20 s only completes one failure there.
                let deadline = ContinuousClock.now + .seconds(60)
                var attempts = 0
                while ContinuousClock.now < deadline {
                    let output = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
                    attempts = output.components(separatedBy: "broker reconnect attempt started").count - 1
                    if attempts >= 3 { break }
                    try await Task.sleep(for: .milliseconds(100))
                }
                try #require(attempts >= 3, "Expected at least three reconnect attempts")
                try #require(await session.networkObjects().isEmpty, "Stale peer entries remained during outage")
                let journalDeadline = ContinuousClock.now + .seconds(30)
                var journaled = false
                while ContinuousClock.now < journalDeadline {
                    let root = scratch.appendingPathComponent("second/state")
                    if let paths = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) {
                        for case let file as URL in paths.allObjects where file.pathExtension == "jsonl" {
                            let contents = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
                            if contents.split(whereSeparator: \.isNewline).contains(where: { $0.contains("turnCompleted") && $0.contains(activeID) }) {
                                journaled = true
                                break
                            }
                        }
                    }
                    if journaled { break }
                    try await Task.sleep(for: .milliseconds(100))
                }
                try #require(journaled, "The owner did not journal completion during the outage")
                if let extra {
                    // The Node may be backing off or inside a connection attempt.
                    // Give its ten-second transport shutdown bound time to settle.
                    let exitedGracefully = await extra.shutdown(grace: .seconds(12))
                    runningNodes.removeLast()
                    #expect(exitedGracefully, "Node did not stop gracefully during the outage")
                }
            }
            broker = try startBroker()
            try await awaitBroker()
            // After a long outage an attempt may be mid-way through a 10 s
            // connection timeout on macOS, followed by up to 10 s of backoff.
            let deadline = ContinuousClock.now + .seconds(longOutage ? 45 : 20)
            var firstProvider: String?
            var secondProvider: String?
            while ContinuousClock.now < deadline {
                try await session.discover(timeout: .seconds(2))
                let objects = await session.networkObjects()
                firstProvider = objects.first { $0.objectType == GnosticObjectType.timeline && $0.objectID == first.timelineID }?.providerID
                secondProvider = objects.first { $0.objectType == GnosticObjectType.timeline && $0.objectID == second.timelineID }?.providerID
                if firstProvider != nil && secondProvider != nil && objects.contains(where: { $0.objectType == GnosticObjectType.workspace && $0.objectID == workspaceID }) { break }
            }
            let workspaceEntry = try #require(await session.networkObjects().first { $0.objectType == GnosticObjectType.workspace && $0.objectID == workspaceID }, "Workspace did not rejoin")
            _ = try #require(await session.workspaceDescriptor(id: workspaceID, providerID: workspaceEntry.providerID))
            let router = try #require(firstProvider, "First Node did not rejoin")
            _ = try #require(secondProvider, "Second Node did not rejoin")
            if longOutage {
                _ = await active?.value
                #expect(await observation?.value == true, "Lost routed observation must end with an error")
                let terminalDeadline = ContinuousClock.now + .seconds(25)
                var completed = false
                while ContinuousClock.now < terminalDeadline {
                    if let replay = try? await client.replay(timelineID: second.timelineID, clientTurnID: activeID, providerID: originalOwner), replay.updates.contains(where: { $0.terminal }) {
                        completed = true
                        break
                    }
                    try await Task.sleep(for: .milliseconds(100))
                }
                try #require(completed, "The owner did not journal the admitted Turn")
                let retry = try await client.run(message: "[fixture:wait]", timelineID: second.timelineID, clientTurnID: activeID, providerID: originalOwner)
                #expect(retry.replayed)
                let prompts = try String(contentsOf: promptStarted, encoding: .utf8).split(whereSeparator: \.isNewline)
                #expect(prompts.count == 1, "The admitted Turn was executed again")
            }
            let workspaceClient = try session.workspaceClient(timeout: .seconds(10))
            try await workspaceClient.attach(workspaceID: workspaceID, to: first.timelineID, providerID: router)
            let result = try await client.runRouted(message: "after restart", timelineID: second.timelineID, clientTurnID: UUID().uuidString, routerID: router)
            #expect(result.text == "fixture reply: after restart")
            let log = try String(contentsOf: scratch.appendingPathComponent("first/serve.log"), encoding: .utf8)
            #expect(log.contains("broker connection lost"))
            #expect(log.contains("broker connection regained"))
        } catch {
            await consumer?.stop()
            for node in runningNodes.reversed() { await node.shutdown() }
            throw error
        }
        await consumer?.stop()
        for node in runningNodes.reversed() { await node.shutdown() }
    }

    // Each ACP Runtime holds threads in blocking reads of its stdout and stderr
    // pipes. If those reads ran on the Swift cooperative pool, whose width is the
    // CPU count, these Runtimes would occupy all of it and the Node would hang
    // before it advertises (#694).
    @Test("a Node with more blocking ACP pipe readers than CPUs still comes online")
    @MainActor
    func nodeWithMoreRuntimePipeReadersThanCPUsComesOnline() async throws {
        let serveBinary = try #require(ProcessInfo.processInfo.environment["GNOSTIC_SERVE_BINARY"])
        let agentFixture = try #require(ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"])
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("gnostic-pipe-readers-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        let node = try await launchNode(
            name: "runtime-owner",
            namespace: "pipe-readers-\(UUID().uuidString.lowercased())",
            serveBinary: serveBinary,
            agentFixture: agentFixture,
            scratch: scratch,
            additionalRuntimeCount: ProcessInfo.processInfo.activeProcessorCount / 2 + 1
        )
        await node.shutdown()
    }
}
