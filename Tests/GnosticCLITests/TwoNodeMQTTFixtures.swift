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

extension TwoNodeMQTTIntegrationTests {
    @MainActor
    func providerID(
        for timelineID: UUID,
        session: GnosticConsumerSession
    ) async -> String? {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        while clock.now < deadline {
            if let entry = await session.networkObjects().first(where: {
                $0.objectType == GnosticObjectType.timeline && $0.objectID == timelineID
            }) {
                return entry.providerID
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return nil
    }

    @MainActor
    func launchNode(
        name: String,
        namespace: String,
        serveBinary: String,
        agentFixture: String,
        scratch: URL,
        timelineID requestedTimelineID: UUID? = nil,
        fixtureEnvironment extraFixtureEnvironment: [String: String] = [:],
        additionalRuntimeCount: Int = 0,
        diagnosticTimelineCounts: [Int] = [],
        restarting: Bool = false,
        mqttPort: Int? = nil
    ) async throws -> NodeProcess {
        let configDirectory = scratch.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: configDirectory, withIntermediateDirectories: true)
        let store = CLIConfigurationStore(baseDirectory: configDirectory, environment: [:])
        // A Node started again under the same name keeps its manifest, so it
        // returns as the same Node with the same Timelines.
        if !FileManager.default.fileExists(atPath: store.path().path) {
            _ = try store.initializeManifest()
        }
        let manifest = try store.loadManifest()
        let timelineID: UUID
        if let requestedTimelineID {
            timelineID = requestedTimelineID
        } else {
            timelineID = try #require(manifest.timelines.first?.id)
        }
        let fixtureState = configDirectory.appendingPathComponent("fixture-sessions.json")
        try store.mutateManifest { manifest in
            let fixturePID = configDirectory.appendingPathComponent("fixture-process.pid")
            var fixtureEnvironment = [
                "GNOSTIC_ACP_FIXTURE_STATE": fixtureState.path,
                "GNOSTIC_ACP_FIXTURE_PROCESS_PID_FILE": fixturePID.path,
                "GNOSTIC_ACP_FIXTURE_MCP_DIAGNOSTICS_FILE": requestedTimelineID == nil
                    ? ""
                    : configDirectory.appendingPathComponent("mcp-diagnostics.jsonl").path,
                "GNOSTIC_ACP_FIXTURE_EXPECTED_WORKSPACE_TOOL_COUNT": requestedTimelineID == nil ? "1" : "17",
                "GNOSTIC_ACP_FIXTURE_MCP": requestedTimelineID == nil ? "0" : "1",
                "GNOSTIC_ACP_FIXTURE_WORKSPACE_TOOL_SUFFIX": requestedTimelineID == nil ? "" : "__search",
            ]
            fixtureEnvironment.merge(extraFixtureEnvironment) { _, new in new }
            manifest.runtimeInstances[0].backend.settings["command"] = .string("node")
            manifest.runtimeInstances[0].backend.settings["args"] = .string(try jsonString([agentFixture]))
            manifest.runtimeInstances[0].backend.settings["env"] = .string(try jsonString(fixtureEnvironment))
            if let requestedTimelineID {
                manifest.timelines[0].id = requestedTimelineID
                manifest.runtimeInstances[0].defaultTimelineID = requestedTimelineID
            }
            for index in 0..<additionalRuntimeCount {
                let runtimeID = UUID()
                let additionalTimelineID = UUID()
                let state = configDirectory.appendingPathComponent("fixture-sessions-\(index).json")
                let backend = RuntimeBackendConfiguration(
                    kind: manifest.runtimeInstances[0].backend.kind,
                    settings: [
                        "command": .string("node"),
                        "args": .string(try jsonString([agentFixture])),
                        "env": .string(try jsonString(["GNOSTIC_ACP_FIXTURE_STATE": state.path])),
                    ]
                )
                manifest.runtimeInstances.append(.init(
                    id: runtimeID,
                    name: "Additional Runtime \(index)",
                    defaultTimelineID: additionalTimelineID,
                    kind: manifest.runtimeInstances[0].kind,
                    backend: backend
                ))
                manifest.timelines.append(.init(
                    id: additionalTimelineID,
                    title: "Additional Timeline \(index)",
                    runtimeInstanceID: runtimeID
                ))
            }
            for (runtime, count) in zip(manifest.runtimeInstances, diagnosticTimelineCounts) {
                for index in 1..<count {
                    manifest.timelines.append(.init(
                        id: UUID(),
                        title: String(repeating: #"escaped "title" "#, count: 6) + "\(index)",
                        runtimeInstanceID: runtime.id
                    ))
                }
            }
        }
        // `gnostic serve` logs one Timeline of its Node.
        let advertisedTimelineIDs = try store.loadManifest().timelines.map(\.id)

        let logURL = configDirectory.appendingPathComponent("serve.log")
        #expect(FileManager.default.createFile(atPath: logURL.path, contents: nil))
        let log = try FileHandle(forWritingTo: logURL)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: serveBinary)
        process.arguments = [
            "serve", "--config", store.path().path,
        ] + TestBroker.arguments(namespace: namespace, mqttPort: mqttPort)
        var environment = ProcessInfo.processInfo.environment
        environment["GNOSTIC_STATE_HOME"] = configDirectory.appendingPathComponent("state", isDirectory: true).path
        environment["GNOSTIC_TEST_WORKSPACE_FIXTURE"] = nil
        environment["GNOSTIC_TEST_WORKSPACE_HEALTH_FILE"] = nil
        environment["GNOSTIC_TEST_WORKSPACE_INVOCATIONS_FILE"] = nil
        process.environment = environment
        process.standardOutput = log
        process.standardError = log
        do {
            try process.run()
        } catch {
            try? log.close()
            throw error
        }

        let node = NodeProcess(
            name: name,
            timelineID: timelineID,
            runtimeID: manifest.runtimeInstances[0].id,
            process: process,
            log: log,
            fixturePIDURL: configDirectory.appendingPathComponent("fixture-process.pid")
        )
        do {
            var online = false
            // Allow one more second for each additional Runtime to start.
            for _ in 0..<(100 + 10 * additionalRuntimeCount) {
                try log.synchronize()
                let output = try String(contentsOf: logURL, encoding: .utf8)
                // A restarted Node can log a Timeline a Session created, which the manifest doesn't list.
                if output.contains("advertised objects"),
                   restarting || advertisedTimelineIDs.contains(where: { output.contains("timeline=\($0.uuidString.lowercased())") }) {
                    online = true
                    break
                }
                if !process.isRunning { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            let output = try String(contentsOf: logURL, encoding: .utf8)
            #expect(online, Comment(rawValue: output))
            guard online else { throw TwoNodeIntegrationError.nodeFailedToStart(name) }
            return node
        } catch {
            await node.shutdown()
            throw error
        }
    }

    @MainActor
    func launchWorkspaceNode(
        namespace: String,
        scratch: URL,
        workspaceID: UUID,
        workspaceURI: String,
        workspaceKind: String = "test-revocable-peer",
        serveBinary: String,
        agentFixture: String,
        mqttPort: Int? = nil,
        restarting: Bool = false
    ) async throws -> WorkspaceNodeProcess {
        let configDirectory = scratch.appendingPathComponent("workspace-owner", isDirectory: true)
        try FileManager.default.createDirectory(at: configDirectory, withIntermediateDirectories: true)
        let store = CLIConfigurationStore(baseDirectory: configDirectory, environment: [:])
        // A Workspace Node started again keeps its manifest, health, and invocation count.
        if !restarting { _ = try store.initializeManifest() }
        try store.mutateManifest { manifest in
            let fixtureState = configDirectory.appendingPathComponent("fixture-sessions.json")
            let fixturePID = configDirectory.appendingPathComponent("fixture-process.pid")
            let fixtureEnvironment = [
                "GNOSTIC_ACP_FIXTURE_STATE": fixtureState.path,
                "GNOSTIC_ACP_FIXTURE_PROCESS_PID_FILE": fixturePID.path,
            ]
            manifest.runtimeInstances[0].backend.settings["command"] = .string("node")
            manifest.runtimeInstances[0].backend.settings["args"] = .string(try jsonString([agentFixture]))
            manifest.runtimeInstances[0].backend.settings["env"] = .string(try jsonString(fixtureEnvironment))
            manifest.workspaces = [NodeManifest.Workspace(
                id: workspaceID,
                name: "Remote revocation fixture",
                uri: workspaceURI,
                kind: workspaceKind
            )]
        }

        let healthURL = configDirectory.appendingPathComponent("workspace-health.txt")
        let invocationURL = configDirectory.appendingPathComponent("workspace-invocations.txt")
        if !restarting {
            try "available".write(to: healthURL, atomically: true, encoding: .utf8)
            try "0".write(to: invocationURL, atomically: true, encoding: .utf8)
        }
        let logURL = configDirectory.appendingPathComponent("serve.log")
        #expect(FileManager.default.createFile(atPath: logURL.path, contents: nil))
        let log = try FileHandle(forWritingTo: logURL)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: serveBinary)
        process.arguments = [
            "serve", "--config", store.path().path,
        ] + TestBroker.arguments(namespace: namespace, mqttPort: mqttPort)
        var environment = ProcessInfo.processInfo.environment
        environment["GNOSTIC_STATE_HOME"] = configDirectory.appendingPathComponent("state", isDirectory: true).path
        environment["GNOSTIC_TEST_WORKSPACE_FIXTURE"] = "revocable-peer"
        environment["GNOSTIC_TEST_WORKSPACE_HEALTH_FILE"] = healthURL.path
        environment["GNOSTIC_TEST_WORKSPACE_INVOCATIONS_FILE"] = invocationURL.path
        process.environment = environment
        process.standardOutput = log
        process.standardError = log
        do {
            try process.run()
        } catch {
            try? log.close()
            throw error
        }

        let node = NodeProcess(
            name: "workspace-owner",
            timelineID: UUID(),
            runtimeID: nil,
            process: process,
            log: log,
            fixturePIDURL: configDirectory.appendingPathComponent("fixture-process.pid")
        )
        do {
            var online = false
            for _ in 0..<100 {
                try log.synchronize()
                let output = try String(contentsOf: logURL, encoding: .utf8)
                if output.contains("advertised objects") {
                    online = true
                    break
                }
                if !process.isRunning { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            let output = try String(contentsOf: logURL, encoding: .utf8)
            #expect(online, Comment(rawValue: output))
            guard online else { throw TwoNodeIntegrationError.nodeFailedToStart("workspace-owner") }
            return WorkspaceNodeProcess(process: node, healthURL: healthURL, invocationURL: invocationURL)
        } catch {
            await node.shutdown()
            throw error
        }
    }

    private func jsonString<T: Encodable>(_ value: T) throws -> String {
        let data = try JSONEncoder().encode(value)
        return try #require(String(data: data, encoding: .utf8))
    }
}

@MainActor
func waitForProcessExit(_ process: Process, timeout: Duration) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while process.isRunning, ContinuousClock.now < deadline, !Task.isCancelled {
        try? await Task.sleep(for: .milliseconds(20))
    }
    return !process.isRunning
}

@MainActor
struct NodeProcess {
    let name: String
    let timelineID: UUID
    let runtimeID: UUID?
    let process: Process
    let log: FileHandle

    let fixturePIDURL: URL?

    @discardableResult
    func shutdown(grace: Duration = .seconds(5)) async -> Bool {
        var forced = false
        if process.isRunning {
            process.terminate()
            if !(await waitForProcessExit(process, timeout: grace)), process.isRunning {
                forced = true
                _ = kill(process.processIdentifier, SIGKILL)
            }
        }
        let exited = await waitForProcessExit(process, timeout: .seconds(5))
        #expect(exited, "Node \(name) did not exit")
        if let fixturePIDURL { await stopFixtureProcess(at: fixturePIDURL) }
        try? log.close()
        return !forced && exited && process.terminationReason == .exit && process.terminationStatus == 0
    }
}

@MainActor
struct WorkspaceNodeProcess {
    let process: NodeProcess
    let healthURL: URL
    let invocationURL: URL

    func revoke() throws {
        try "revoked".write(to: healthURL, atomically: true, encoding: .utf8)
    }

    func invocationCount() throws -> Int {
        Int(try String(contentsOf: invocationURL, encoding: .utf8)) ?? -1
    }
}

func waitForFile(_ url: URL, timeout: Duration) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now + timeout
    while clock.now < deadline {
        if FileManager.default.fileExists(atPath: url.path) { return }
        try await Task.sleep(for: .milliseconds(20))
    }
    Issue.record("Timed out waiting for \(url.path).")
    throw TwoNodeIntegrationError.nodeFailedToStart("fixture prompt start")
}

@MainActor
func stopFixtureProcess(at pidURL: URL) async {
    guard FileManager.default.fileExists(atPath: pidURL.path) else { return }
    guard let rawPID = try? String(contentsOf: pidURL, encoding: .utf8)
        .split(whereSeparator: \.isNewline).first,
          let pid = Int32(String(rawPID)) else {
        Issue.record("ACP fixture PID file is present but invalid: \(pidURL.path)")
        return
    }
    guard fixtureProcessIsRunning(pid: pid) else { return }

    _ = kill(pid, SIGTERM)
    for _ in 0..<50 {
        guard fixtureProcessIsRunning(pid: pid) else { return }
        if Task.isCancelled { break }
        try? await Task.sleep(for: .milliseconds(10))
    }
    _ = kill(pid, SIGKILL)
    let stopped = await Task.detached {
        for _ in 0..<50 {
            guard fixtureProcessIsRunning(pid: pid) else { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return !fixtureProcessIsRunning(pid: pid)
    }.value
    if !stopped {
        Issue.record("ACP fixture process \(pid) remained alive after forced cleanup.")
    }
}

private func fixtureProcessIsRunning(pid: Int32) -> Bool {
    kill(pid, 0) == 0 || errno != ESRCH
}

enum TwoNodeIntegrationError: Error {
    case nodeFailedToStart(String)
    case thirdPeerInvocationSucceeded
}
