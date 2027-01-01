// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticClient
import GnosticCore
import GnosticProtocol
import Testing

@testable import GnosticACPFrontend

#if os(Linux)
import Glibc
#else
import Darwin
#endif

extension TwoNodeMQTTIntegrationTests {
    @Test("the first ACP prompt after a same-Node restart reaches the new provider exactly once")
    @MainActor
    func firstPromptAfterNodeRestart() async throws {
        let binary = try #require(ProcessInfo.processInfo.environment["GNOSTIC_SERVE_BINARY"])
        let fixture = try #require(ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"])
        let namespace = "acp-restart-\(UUID().uuidString.lowercased())"
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(namespace, isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let received = scratch.appendingPathComponent("prompts")
        let environment = ["GNOSTIC_ACP_FIXTURE_PROMPT_REQUEST_FILE": received.path]
        var owner = try await launchNode(
            name: "owner", namespace: namespace, serveBinary: binary,
            agentFixture: fixture, scratch: scratch, fixtureEnvironment: environment
        )
        var client: ACPClientProcess?
        do {
            let acp = try ACPClientProcess.launch(
                binary: binary, namespace: namespace, runtimeID: try #require(owner.runtimeID), scratch: scratch
            )
            client = acp
            let session = try await acp.openSession(cwd: scratch.path)
            for turn in ["before", "after"] {
                if turn == "after" {
                    await owner.shutdown()
                    owner = try await launchNode(
                        name: "owner", namespace: namespace, serveBinary: binary, agentFixture: fixture,
                        scratch: scratch, fixtureEnvironment: environment, restarting: true
                    )
                }
                let id = acp.sendPrompt(sessionID: session, text: turn, clientTurnID: turn)
                let response = await acp.wire.response(id: id, timeout: .seconds(30))
                try #require(response?.result != nil, Comment(rawValue: "ACP \(turn): \(String(describing: response))"))
            }
            let prompts = try String(contentsOf: received, encoding: .utf8)
            #expect(prompts.split(whereSeparator: \.isNewline).count == 2)
        } catch {
            await client?.stop()
            await owner.shutdown()
            throw error
        }
        await client?.stop()
        await owner.shutdown()
    }

    @Test("gnostic acp fails a Turn as providerOffline when its owner is killed mid-Turn and never re-sends it")
    @MainActor
    func acpReportsVanishedOwnerAndRetryNeverResendsPrompt() async throws {
        let serveBinary = try #require(ProcessInfo.processInfo.environment["GNOSTIC_SERVE_BINARY"])
        let agentFixture = try #require(ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"])
        let namespace = "acp-owner-loss-\(UUID().uuidString.lowercased())"
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("gnostic-acp-owner-loss-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        let promptsReceived = scratch.appendingPathComponent("owner-prompts-received")
        let ownerEnvironment = ["GNOSTIC_ACP_FIXTURE_PROMPT_STARTED_FILE": promptsReceived.path]
        let survivor = try await launchNode(
            name: "survivor", namespace: namespace, serveBinary: serveBinary,
            agentFixture: agentFixture, scratch: scratch
        )
        var owner: NodeProcess
        do {
            owner = try await launchNode(
                name: "owner", namespace: namespace, serveBinary: serveBinary,
                agentFixture: agentFixture, scratch: scratch, fixtureEnvironment: ownerEnvironment
            )
        } catch {
            await survivor.shutdown()
            throw error
        }
        let consumer = try GnosticConsumerSession(
            broker: .test(namespace: namespace),
            connectTimeout: .seconds(3),
            discoverTimeout: .seconds(3)
        )
        let acp: ACPClientProcess
        do {
            try await consumer.start()
            acp = try ACPClientProcess.launch(
                binary: serveBinary,
                namespace: namespace,
                runtimeID: try #require(owner.runtimeID),
                scratch: scratch
            )
        } catch {
            await consumer.stop()
            await owner.shutdown()
            await survivor.shutdown()
            throw error
        }

        do {
            let clientTurnID = "acp-owner-loss-turn"
            let sessionID = try await acp.openSession(cwd: scratch.path)
            let promptID = acp.sendPrompt(sessionID: sessionID, text: "[fixture:wait]", clientTurnID: clientTurnID)

            try await waitForFile(promptsReceived, timeout: .seconds(10))
            let clock = ContinuousClock()
            let started = clock.now
            _ = kill(owner.process.processIdentifier, SIGKILL)
            // The wait follows discovery's eviction of the owner, not the 300 s
            // prompt timeout. The cap here only keeps a regression from
            // holding the suite. It is timed apart from the cleanup below.
            // On Zenoh, `gnostic acp` can know the owner only from an answer to its
            // discovery. It then keeps the owner for up to 45 seconds.
            let limit: Duration = TestBroker.transport == .zenoh ? .seconds(55) : .seconds(10)
            let wire = acp.wire
            let answer = Task { @MainActor in
                let response = await wire.response(id: promptID, timeout: limit + .seconds(20))
                return (response, clock.now - started)
            }
            try #require(await waitForProcessExit(owner.process, timeout: .seconds(5)), "Owner did not exit")
            if let fixturePIDURL = owner.fixturePIDURL {
                await stopFixtureProcess(at: fixturePIDURL)
            }
            let (failure, elapsed) = await answer.value
            #expect(failure?.error != nil, "The prompt did not fail after its owner was killed (waited \(elapsed)).")
            #expect(elapsed < limit, "The prompt waited \(elapsed) for a dead owner.")
            #expect(
                ACPClientProcess.gnosticCode(of: failure) == "providerOffline",
                Comment(rawValue: "Unexpected failure: \(String(describing: failure?.error))")
            )
            #expect(failure?.error?.message.contains("went offline") == true)

            try await consumer.discover(timeout: .seconds(2))
            // `session/new` created this Timeline, so check it and the manifest's own.
            let lostTimelines = [owner.timelineID, try #require(acp.openedTimelineID)]
            let remaining = await consumer.networkObjects().filter { lostTimelines.contains($0.objectID) }
            #expect(remaining.isEmpty, "A surviving peer took authority for the lost Timeline.")

            // The same owner returns. A retry of the same clientTurnID keeps
            // the recorded state and the Runtime never sees a second prompt.
            let promptCount = try String(contentsOf: promptsReceived, encoding: .utf8)
                .split(whereSeparator: \.isNewline).count
            #expect(promptCount == 1)
            await owner.shutdown()
            owner = try await launchNode(
                name: "owner", namespace: namespace, serveBinary: serveBinary,
                agentFixture: agentFixture, scratch: scratch, fixtureEnvironment: ownerEnvironment,
                restarting: true
            )
            let retryID = acp.sendPrompt(sessionID: sessionID, text: "[fixture:wait]", clientTurnID: clientTurnID)
            let retry = await acp.wire.response(id: retryID, timeout: .seconds(30))
            #expect(
                ACPClientProcess.gnosticCode(of: retry) == "insertionUnknown",
                Comment(rawValue: "Unexpected retry outcome: \(String(describing: retry))")
            )
            let promptCountAfterRetry = try String(contentsOf: promptsReceived, encoding: .utf8)
                .split(whereSeparator: \.isNewline).count
            #expect(promptCountAfterRetry == 1, "The Runtime received the prompt again after the retry.")
        } catch {
            await acp.stop()
            await consumer.stop()
            await owner.shutdown()
            await survivor.shutdown()
            throw error
        }
        await acp.stop()
        await consumer.stop()
        await owner.shutdown()
        await survivor.shutdown()
    }

    @Test("gnostic acp stops at once while the client has not answered a permission request")
    @MainActor
    func pendingPermissionDoesNotHoldUpTheStop() async throws {
        let serveBinary = try #require(ProcessInfo.processInfo.environment["GNOSTIC_SERVE_BINARY"])
        let agentFixture = try #require(ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"])
        let namespace = "acp-stop-\(UUID().uuidString.lowercased())"
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("gnostic-acp-stop-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let node = try await launchNode(
            name: "node", namespace: namespace, serveBinary: serveBinary, agentFixture: agentFixture, scratch: scratch
        )
        var acp: ACPClientProcess?
        do {
            let client = try ACPClientProcess.launch(
                binary: serveBinary, namespace: namespace, runtimeID: try #require(node.runtimeID), scratch: scratch
            )
            acp = client
            let sessionID = try await client.openSession(cwd: scratch.path)
            client.sendPrompt(sessionID: sessionID, text: "[fixture:permission]", clientTurnID: "asking")
            var asked = false
            for _ in 0..<50 where !asked {
                asked = await client.wire.notificationsAfterBoundary().contains { $0.contains("request_permission") }
            }
            #expect(asked, "The client was never asked.")

            client.send("exit", "{}")
            #expect(await client.exits(within: .seconds(10)), "The unanswered request held up the stop.")
        } catch {
            await acp?.stop()
            await node.shutdown()
            throw error
        }
        await acp?.stop()
        await node.shutdown()
    }
}

/// A real `gnostic acp` process driven over stdio, as an ACP client would.
@MainActor
private final class ACPClientProcess {
    let wire = ACPWireCapture()
    private let process: Process
    private let input: Pipe
    private let output: Pipe
    private let log: FileHandle
    private let lines = ACPLineBuffer()
    private var nextRequestID = 1

    private init(process: Process, input: Pipe, output: Pipe, log: FileHandle) {
        self.process = process
        self.input = input
        self.output = output
        self.log = log
    }

    static func launch(binary: String, namespace: String, runtimeID: UUID, scratch: URL) throws -> ACPClientProcess {
        let logURL = scratch.appendingPathComponent("acp.log")
        _ = FileManager.default.createFile(atPath: logURL.path, contents: nil)
        let log = try FileHandle(forWritingTo: logURL)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = [
            "acp", "--runtime", runtimeID.uuidString.lowercased(),
        ] + TestBroker.arguments(namespace: namespace)
        var environment = ProcessInfo.processInfo.environment
        environment["GNOSTIC_STATE_HOME"] = scratch.appendingPathComponent("acp-state", isDirectory: true).path
        process.environment = environment
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = log
        let client = ACPClientProcess(process: process, input: input, output: output, log: log)
        let wire = client.wire
        let lines = client.lines
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            for line in lines.append(data) { wire.record(frame: line) }
        }
        try process.run()
        return client
    }

    /// Initializes the connection and opens a Session, returning its ID.
    /// The Timeline the last `session/new` created.
    private(set) var openedTimelineID: UUID?

    func openSession(cwd: String) async throws -> String {
        let initialize = send("initialize", #"{"protocolVersion":2}"#)
        _ = await wire.response(id: initialize, timeout: .seconds(20))
        let created = send("session/new", #"{"cwd":"\#(cwd)","mcpServers":[]}"#)
        let response = await wire.response(id: created, timeout: .seconds(20))
        guard case let .dictionary(result)? = response?.result,
              case let .string(sessionID)? = result["sessionId"] else {
            Issue.record("session/new did not return a session: \(String(describing: response))")
            throw TwoNodeIntegrationError.nodeFailedToStart("gnostic acp")
        }
        if case let .dictionary(meta)? = result["_meta"],
           case let .string(timelineID)? = meta["gnosticTimelineID"] {
            openedTimelineID = UUID(uuidString: timelineID)
        }
        return sessionID
    }

    @discardableResult
    func sendPrompt(sessionID: String, text: String, clientTurnID: String) -> Int {
        send(
            "session/prompt",
            #"{"sessionId":"\#(sessionID)","prompt":[{"type":"text","text":"\#(text)"}],"_meta":{"\#(ACPProtocol.turnIDMetadataKey)":"\#(clientTurnID)"}}"#
        )
    }

    func exits(within timeout: Duration) async -> Bool { await waitForProcessExit(process, timeout: timeout) }

    @discardableResult
    func send(_ method: String, _ params: String) -> Int {
        let id = nextRequestID
        nextRequestID += 1
        input.fileHandleForWriting.write(Data(
            #"{"jsonrpc":"2.0","id":\#(id),"method":"\#(method)","params":\#(params)}"#.utf8 + [0x0A]
        ))
        return id
    }

    static func gnosticCode(of response: JSONRPCResponse?) -> String? {
        guard case let .dictionary(data)? = response?.error?.data,
              case let .string(code)? = data["gnosticCode"] else { return nil }
        return code
    }

    func stop() async {
        output.fileHandleForReading.readabilityHandler = nil
        try? input.fileHandleForWriting.close()
        if process.isRunning {
            process.terminate()
            for _ in 0..<50 where process.isRunning {
                try? await Task.sleep(for: .milliseconds(100))
            }
            if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
        }
        #expect(await waitForProcessExit(process, timeout: .seconds(5)), "ACP client did not exit")
        try? log.close()
    }
}

/// Splits a byte stream into complete newline-terminated frames.
private final class ACPLineBuffer: @unchecked Sendable { // SAFETY: `lock` guards `pending`.
    private let lock = NSLock()
    private var pending = Data()

    func append(_ data: Data) -> [Data] {
        lock.lock()
        defer { lock.unlock() }
        pending.append(data)
        var frames: [Data] = []
        while let newline = pending.firstIndex(of: 0x0A) {
            frames.append(Data(pending[pending.startIndex..<newline]))
            pending.removeSubrange(pending.startIndex...newline)
        }
        return frames
    }
}
