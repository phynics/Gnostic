// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
@testable import GnosticACPFrontend
@testable import GnosticCore
import GnosticProtocol
import Synchronization
import Testing
@testable import GnosticCLI

@Suite("ACP client Project selection", .serialized)
@MainActor
struct ACPClientProjectTests {
    @Test func clientFolderRequiresOptIn() throws {
        #expect(try !ACPCommand.parse([]).useClientCWD)
        #expect(try ACPCommand.parse(["--use-client-cwd"]).useClientCWD)
    }

    @Test(.timeLimit(.minutes(2)), .enabled(if: ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"] != nil))
    func projectChoiceSurvivesRestart() async throws {
        let scratch = FileManager.default.temporaryDirectory
        let prompts = scratch.appendingPathComponent("prompts-\(UUID()).txt")
        let resumes = scratch.appendingPathComponent("resumes-\(UUID()).jsonl")
        defer {
            try? FileManager.default.removeItem(at: prompts)
            try? FileManager.default.removeItem(at: resumes)
        }
        let harness = try #require(await ACPFrontendHarness.start(environment: [
            "GNOSTIC_ACP_FIXTURE_PROMPT_REQUEST_FILE": prompts.path,
            "GNOSTIC_ACP_FIXTURE_RESUME_REQUEST_FILE": resumes.path,
        ], allowClientProject: true))
        do {
            // An allowed cwd by itself does not request a local Project.
            let response = await harness.wire.response(id: 2, timeout: .seconds(2))
            let metadata = dictionary(dictionary(response?.result)["_meta"])
            #expect(metadata["gnosticCWD"] == .string(harness.scratch.path))
            #expect(metadata["gnosticProjectKind"] == .string("scratch"))
            #expect(metadata["gnosticProjectPath"] == nil)

            let root = harness.scratch
            let repo = root.appendingPathComponent("repo")
            let link = root.appendingPathComponent("checkout")
            try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: false)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: repo)
            let local = try await harness.openSecondConnection(useClientCWD: true)
            let id = await local.send("session/new", #"{"cwd":"\#(link.path)","mcpServers":[]}"#)
            let created = try #require(await local.wire.response(id: id, timeout: .seconds(20)))
            let result = dictionary(created.result)
            let applied = dictionary(result["_meta"])
            let canonical = try canonicalPath(repo.path)
            #expect(applied["gnosticCWD"] == .string(link.path))
            #expect(applied["gnosticProjectKind"] == .string("local"))
            #expect(applied["gnosticProjectPath"] == .string(canonical))
            #expect(applied["gnosticWorkspaceAttachmentState"] == .string("none"))
            guard case let .string(sessionID)? = result["sessionId"] else {
                throw JSONRPCMethodError.invalidState("No ACP session ID")
            }
            let prompt = #"{"sessionId":"\#(sessionID)","prompt":[{"type":"text","text":"test"}]}"#
            let first = await local.send("session/prompt", prompt)
            let answer = try #require(await local.wire.response(id: first, timeout: .seconds(20)))
            #expect(answer.error == nil)
            let sessions = try runtimeSessions(at: canonical, root: root)
            #expect(sessions.count == 1)

            try await harness.restartNode()
            // A fresh frontend without the flag must keep the selected Project.
            let restarted = try await harness.openSecondConnection(restarted: true)
            let changed = await restarted.send("session/resume", #"{"sessionId":"\#(sessionID)","cwd":"\#(root.path)"}"#)
            let denied = await restarted.wire.response(id: changed, timeout: .seconds(10))
            #expect(denied?.error?.code == -32602)
            let resume = await restarted.send("session/resume", #"{"sessionId":"\#(sessionID)","cwd":"\#(link.path)"}"#)
            let resumed = try #require(await restarted.wire.response(id: resume, timeout: .seconds(20)))
            #expect(resumed.error == nil)
            #expect(dictionary(dictionary(resumed.result)["_meta"])["gnosticProjectKind"] == nil)
            let again = await restarted.send("session/prompt", prompt)
            let next = try #require(await restarted.wire.response(id: again, timeout: .seconds(20)))
            #expect(next.error == nil)
            let original = try #require(sessions.first)
            let received = try String(contentsOf: prompts, encoding: .utf8).split(whereSeparator: \.isNewline)
            #expect(received.map(String.init) == [original, original])
            let resumeData = try Data(contentsOf: resumes)
            let request = try #require(try JSONSerialization.jsonObject(with: resumeData) as? [String: Any])
            #expect(request["sessionId"] as? String == original)
            #expect(request["cwd"] as? String == canonical)
        } catch {
            await harness.tearDown()
            throw error
        }
        await harness.tearDown()
    }

    @Test(.timeLimit(.minutes(2)), .enabled(if: ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"] != nil))
    func refusedProjectNeverCreatesScratch() async throws {
        let harness = try #require(await ACPFrontendHarness.start(allowClientProject: true))
        do {
            let local = try await harness.openSecondConnection(useClientCWD: true)
            let root = harness.scratch
            let before = await harness.timelineCount()
            let escape = root.appendingPathComponent("escape")
            try FileManager.default.createSymbolicLink(at: escape, withDestinationURL: root.deletingLastPathComponent())
            for (cwd, reason) in [
                ("relative", "projectInvalid"), (root.path + "/../" + root.lastPathComponent, "projectInvalid"),
                (root.path + "/\0", "projectInvalid"), (root.path + String(repeating: "x", count: 1001), "projectInvalid"),
                (root.path + "-other", "projectNotAllowed"), (escape.path, "projectNotAllowed"),
                (root.path + "/missing", "projectUnavailable"),
            ] {
                let params = String(decoding: try JSONEncoder().encode(["cwd": cwd]), as: UTF8.self)
                let id = await local.send("session/new", params)
                let response = try #require(await local.wire.response(id: id, timeout: .seconds(10)))
                #expect(response.result == nil)
                #expect(response.error?.code == -32602)
                #expect(dictionary(response.error?.data)["gnosticCode"] == .string(reason))
            }
            #expect(await harness.timelineCount() == before)
            let list = await local.send("session/list", "{}")
            let listed = try #require(await local.wire.response(id: list, timeout: .seconds(20)))
            let sessions = dictionary(listed.result)["sessions"]
            guard case let .array(entries) = sessions else { throw JSONRPCMethodError.invalidState("No Session list") }
            #expect(entries.count == 1)
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("missing").path))
        } catch {
            await harness.tearDown()
            throw error
        }
        await harness.tearDown()
    }

    @Test(.timeLimit(.minutes(2)), .enabled(if: ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"] != nil))
    func escapedFolderFitsWithGeneratedTitle() async throws {
        let harness = try #require(await ACPFrontendHarness.start(allowClientProject: true))
        do {
            // 840 JSON bytes leave room for the temporary directory prefix.
            // Sending that basename twice would overflow the create request.
            let folder = harness.scratch.appendingPathComponent(String(repeating: "\u{01}", count: 140))
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let canonical = try canonicalPath(folder.path)
            let local = try await harness.openSecondConnection(useClientCWD: true)
            let params = String(decoding: try JSONEncoder().encode(["cwd": folder.path]), as: UTF8.self)
            let id = await local.send("session/new", params)
            let reply = try #require(await local.wire.response(id: id, timeout: .seconds(20)))
            #expect(reply.error == nil)
            #expect(dictionary(dictionary(reply.result)["_meta"])["gnosticProjectPath"] == .string(canonical))
        } catch {
            await harness.tearDown()
            throw error
        }
        await harness.tearDown()
    }

    enum MissingReply: CaseIterable, Sendable {
        case projectRoots, localCreate, scratchCreate
    }

    @Test(
        .timeLimit(.minutes(2)),
        .enabled(if: ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"] != nil),
        arguments: MissingReply.allCases, [false, true]
    )
    func sessionCreationWithoutReply(missing: MissingReply, providerLeaves: Bool) async throws {
        let namespace = "acp-create-\(UUID().uuidString.lowercased())"
        let runtimeID = UUID.makeVersion4()
        let node = try TestBroker.makeManager(name: "provider", namespace: namespace)
        defer { node.stop() }
        // A pre-D40 Node handles create but has no project-roots operation.
        let roots: CallHandlerRegistration?
        let (received, receive) = AsyncStream<Void>.makeStream()
        if missing == .localCreate || (missing == .projectRoots && providerLeaves) {
            roots = try await node.registerCallHandler(
                operation: TimelineManagementProvider.projectRootsOperation, context: node.identity
            ) { _ in
                if missing == .projectRoots {
                    receive.finish()
                    try await Task.sleep(for: .seconds(30))
                }
                return try .encoded(TimelineProjectRootsResult(roots: ["/work"]), context: "roots")
            }
        } else {
            roots = nil
        }
        defer { roots?.cancel() }
        let creates = Mutex(0)
        let handler = try await node.registerCallHandler(
            operation: TimelineManagementProvider.createOperation, context: node.identity
        ) { _ in
            let count = creates.withLock { $0 += 1; return $0 }
            if missing != .projectRoots, providerLeaves, count == 1 {
                // The Node has the request, and its reply never arrives.
                receive.finish()
                try await Task.sleep(for: .seconds(30))
            }
            if missing != .projectRoots {
                // Simulate the client failure for a missing reply after dispatch.
                return .failure(code: 504, reasonCode: "callTimedOut", message: "Timeout", retryable: true)
            }
            return try .encoded(TimelineStatus(
                timelineID: UUID.makeVersion4(), title: "Scratch", attachedWorkspaceIDs: [], runtimeInstanceID: runtimeID
            ), context: "legacy create")
        }
        defer { handler.cancel() }
        node.publishAdvertise(GnosticRuntimeInstanceObject(
            id: runtimeID, name: "Provider", kind: "fixture", nodeID: UUID.makeVersion4(),
            rawCapabilities: ["session": .dictionary([:])]
        ))
        try await node.startAndWaitUntilReady()
        let client = try RemoteTurnClient(
            host: "127.0.0.1", port: TestBroker.port, namespace: namespace, transport: TestBroker.transport
        )
        try await client.connect()
        do {
            let registryURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(namespace).json")
            defer { try? FileManager.default.removeItem(at: registryURL) }
            let wire = ACPWireCapture()
            let dispatcher = ACPDispatcher(
                client: client, registry: ACPSessionRegistry(url: registryURL),
                requestedRuntimeID: runtimeID, useClientCWD: missing != .scratchCreate,
                publish: { method, params in wire.record(notification: method, params: params) },
                requestPermission: { _ in throw CancellationError() }
            )
            let connection = JSONRPCSession(
                handler: { request in try await dispatcher.handle(request) },
                output: { data in wire.record(frame: data) },
                initialize: { try await dispatcher.initialize() }
            )
            await connection.receive(Data((
                #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":2}}"# + "\n"
                    + #"{"jsonrpc":"2.0","id":2,"method":"session/new","params":{"cwd":"/work"}}"# + "\n"
            ).utf8))
            if providerLeaves {
                let provider = try await client.selectRuntime().providerID
                for await _ in received {}
                client.apply(.providerEvicted(provider))
            }
            let reply = await wire.response(id: 2, timeout: .seconds(80))
            let error = try #require(reply?.error)
            #expect(error.code == JSONRPCErrorCode.invalidState.rawValue)
            if providerLeaves {
                #expect(error.data == .dictionary(["gnosticCode": .string("providerOffline")]))
                #expect(error.message.contains("The Timeline may already exist. Check before retrying.") == (missing != .projectRoots))
                // Nothing is sent again until the person asks. The next request finds the provider.
                try await Task.sleep(for: .milliseconds(500))
                let sent = missing == .projectRoots ? 0 : 1
                #expect(creates.withLock { $0 } == sent)
                if missing != .projectRoots {
                    await connection.receive(Data((
                        #"{"jsonrpc":"2.0","id":3,"method":"session/new","params":{"cwd":"/work"}}"# + "\n"
                    ).utf8))
                    #expect(await wire.response(id: 3, timeout: .seconds(30)) != nil)
                    #expect(creates.withLock { $0 } == 2)
                }
                await connection.finish()
                await client.stop()
                return
            }
            await connection.finish()
            if missing == .projectRoots {
                #expect(error.message == "Could not confirm Project selection support. No Timeline create request was sent.")
                #expect(creates.withLock { $0 } == 0)
                _ = try await client.createTimeline(title: "Scratch", runtimeID: runtimeID)
            } else {
                #expect(error.message == "Timeline creation timed out. The Timeline may already exist. Check before retrying.")
            }
            #expect(creates.withLock { $0 } == 1)
        } catch {
            await client.stop()
            throw error
        }
        await client.stop()
    }

    @Test("A Node that refuses the Project probe gets no create request", .timeLimit(.minutes(1)))
    func refusedProjectProbeSendsNoCreate() async throws {
        let namespace = "acp-refused-probe-\(UUID().uuidString.lowercased())"
        let runtimeID = UUID.makeVersion4()
        let node = try TestBroker.makeManager(name: "provider", namespace: namespace)
        defer { node.stop() }
        let roots = try await node.registerCallHandler(
            operation: TimelineManagementProvider.projectRootsOperation, context: node.identity
        ) { _ in .failure(code: 501, reasonCode: "unsupportedOperation", message: "Unsupported", retryable: false) }
        defer { roots.cancel() }
        let creates = Mutex(0)
        let create = try await node.registerCallHandler(
            operation: TimelineManagementProvider.createOperation, context: node.identity
        ) { _ in
            creates.withLock { $0 += 1 }
            return .failure(code: 500, reasonCode: "unexpected", message: "No create was expected.", retryable: false)
        }
        defer { create.cancel() }
        node.publishAdvertise(GnosticRuntimeInstanceObject(id: runtimeID, name: "Provider", kind: "fixture"))
        try await node.startAndWaitUntilReady()
        let client = try RemoteTurnClient(
            host: "127.0.0.1", port: TestBroker.port, namespace: namespace, transport: TestBroker.transport
        )
        try await client.connect()
        let refusal = await #expect(throws: JSONRPCMethodError.self) {
            let provider = try await client.selectRuntime(id: runtimeID).providerID
            _ = try await client.createTimeline(
                title: "Local", runtimeID: runtimeID, project: .local("/work"), providerID: provider
            )
        }
        if case let .invalidState(message)? = refusal {
            #expect(message == "Could not confirm Project selection support. No Timeline create request was sent.")
        } else {
            Issue.record("Unexpected refusal: \(String(describing: refusal))")
        }
        #expect(creates.withLock { $0 } == 0)
        await client.stop()
    }

    private func canonicalPath(_ path: String) throws -> String {
        let resolved = try #require(realpath(path, nil))
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private func runtimeSessions(at path: String, root: URL) throws -> [String] {
        struct Session: Decodable { let cwd: String }
        let data = try Data(contentsOf: root.appendingPathComponent("agent-sessions.json"))
        let sessions = try JSONDecoder().decode([String: Session].self, from: data)
        return sessions.compactMap { id, session in session.cwd == path ? id : nil }
    }

    private func dictionary(_ value: GnosticJSONValue?) -> [String: GnosticJSONValue] {
        guard case let .dictionary(fields)? = value else { return [:] }
        return fields
    }
}
