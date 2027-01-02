// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import Foundation
import GnosticClient
import GnosticProtocol
import Testing

@testable import GnosticCLI
@testable import GnosticCore

extension TwoNodeMQTTIntegrationTests {
    @Test("Node A ACP Runtime reaches Node B Workspace through the gateway and honors owner revocation")
    @MainActor
    func runtimeInvokesRemoteWorkspaceAndOwnerRevocationBlocksNextCall() async throws {
        let serveBinary = try #require(ProcessInfo.processInfo.environment["GNOSTIC_SERVE_BINARY"])
        let agentFixture = try #require(ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"])
        let namespace = "peer-workspace-\(UUID().uuidString.lowercased())"
        let workspaceID = UUID()
        let workspaceURI = "workspace://peer-workspace-\(workspaceID.uuidString.lowercased())"
        let timelineID = UUID()
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("gnostic-peer-workspace-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let trace = WorkspaceScenarioTrace()
        trace.record("setup.begin", [
            "timelineID": timelineID.uuidString.lowercased(),
            "workspaceID": workspaceID.uuidString.lowercased(),
            "brokerNamespace": namespace,
        ])
        var completed = false
        defer {
            if completed {
                try? FileManager.default.removeItem(at: scratch)
            } else {
                if let artifact = try? trace.persist(from: scratch) {
                    print("Two-Node Workspace diagnostics saved under \(artifact.path)")
                } else {
                    print("Two-Node Workspace diagnostics could not be copied; temporary path retained at \(scratch.path)")
                }
            }
        }

        trace.record("workspace-owner.starting")
        let workspaceNode: WorkspaceNodeProcess
        do {
            workspaceNode = try await launchWorkspaceNode(
                namespace: namespace,
                scratch: scratch,
                workspaceID: workspaceID,
                workspaceURI: workspaceURI,
                serveBinary: serveBinary,
                agentFixture: agentFixture
            )
            trace.record("workspace-owner.started", [
                "pid": String(workspaceNode.process.process.processIdentifier),
            ])
        } catch {
            trace.recordFailure(error)
            throw error
        }
        let session = try GnosticConsumerSession(
            broker: .test(namespace: namespace),
            connectTimeout: .seconds(3),
            discoverTimeout: .seconds(3)
        )
        do {
            trace.record("consumer.construct")
            try await session.start()
            trace.record("consumer.discover.workspace-owner-before-runtime-owner")
            try await session.discover(timeout: .seconds(3))
            let cachedWorkspace = await session.networkObjects().first {
                $0.objectType == GnosticObjectType.workspace && $0.objectID == workspaceID
            }
            trace.record("consumer.workspace-cached-before-runtime-owner", [
                "providerID": cachedWorkspace?.providerID ?? "missing",
            ])
            try #require(cachedWorkspace != nil)
        } catch {
            trace.recordFailure(error)
            await session.stop()
            await workspaceNode.process.shutdown()
            throw error
        }
        let owner: NodeProcess
        do {
            trace.record("runtime-owner.starting")
            owner = try await launchNode(
                name: "runtime-owner",
                namespace: namespace,
                serveBinary: serveBinary,
                agentFixture: agentFixture,
                scratch: scratch,
                timelineID: timelineID
            )
            trace.record("runtime-owner.started", ["pid": String(owner.process.processIdentifier)])
        } catch {
            trace.recordFailure(error)
            await session.stop()
            await workspaceNode.process.shutdown()
            throw error
        }
        do {
            try await runGatewayRevocationScenario(
                namespace: namespace,
                timelineID: timelineID,
                workspaceID: workspaceID,
                workspaceNode: workspaceNode,
                session: session,
                trace: trace
            )
        } catch {
            trace.recordFailure(error)
            await session.stop()
            await owner.shutdown()
            await workspaceNode.process.shutdown()
            throw error
        }

        await owner.shutdown()
        await workspaceNode.process.shutdown()
        completed = true
    }

    /// How the Workspace Node stands when Node A comes back with the session's journal.
    enum RecoveryScenario: CustomStringConvertible, Sendable {
        case workspaceNodeStaysUp
        case workspaceNodeReturnsLater
        case ownerRevokedWhileNodeADown

        var description: String {
            switch self {
            case .workspaceNodeStaysUp: "Workspace Node stays up"
            case .workspaceNodeReturnsLater: "Workspace Node returns later"
            case .ownerRevokedWhileNodeADown: "owner revoked the Workspace while Node A was down"
            }
        }
    }

    // #739: attachment intent survived a restart, but the resumed Session had no
    // Workspace tools until the Workspace was attached again.
    @Test("a resumed session keeps its attached Workspace tools after Node A restarts", arguments: [
        RecoveryScenario.workspaceNodeStaysUp,
        .workspaceNodeReturnsLater,
        .ownerRevokedWhileNodeADown,
    ])
    @MainActor
    func resumedSessionKeepsAttachedWorkspaceTools(scenario: RecoveryScenario) async throws {
        let serveBinary = try #require(ProcessInfo.processInfo.environment["GNOSTIC_SERVE_BINARY"])
        let agentFixture = try #require(ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"])
        let namespace = "recovered-workspace-\(UUID().uuidString.lowercased())"
        let workspaceID = UUID()
        let workspaceURI = "workspace://recovered-workspace-\(workspaceID.uuidString.lowercased())"
        let timelineID = UUID()
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("gnostic-recovered-workspace-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        var workspaceNode: WorkspaceNodeProcess? = try await launchWorkspaceNode(
            namespace: namespace, scratch: scratch, workspaceID: workspaceID, workspaceURI: workspaceURI,
            serveBinary: serveBinary, agentFixture: agentFixture
        )
        var owner: NodeProcess?
        var session: GnosticConsumerSession?
        func stopAll() async {
            await session?.stop()
            await owner?.shutdown()
            await workspaceNode?.process.shutdown()
        }
        do {
            owner = try await launchNode(
                name: "runtime-owner", namespace: namespace, serveBinary: serveBinary,
                agentFixture: agentFixture, scratch: scratch, timelineID: timelineID
            )
            let consumer = try GnosticConsumerSession(
                broker: .test(namespace: namespace),
                connectTimeout: .seconds(3),
                discoverTimeout: .seconds(3)
            )
            session = consumer
            try await consumer.start()
            var providerID = try await timelineProviderID(timelineID, in: consumer)
            let client = try consumer.turnClient(timeout: .seconds(3), promptTimeout: .seconds(8))
            try await consumer.workspaceClient(timeout: .seconds(5)).attach(
                workspaceID: workspaceID, to: timelineID, providerID: providerID
            )

            // Before the restart the attached tool works.
            let baseline = await attemptWorkspaceToolTurn(
                client: client, timelineID: timelineID, providerID: providerID, clientTurnID: "recovered-baseline"
            )
            #expect(try baseline.get().contains("remote workspace result: fixture"))
            #expect(try workspaceNode?.invocationCount() == 1)

            // Node A restarts. Its journal keeps the attachment; Node B may stay up,
            // be gone, or have revoked the Workspace in the meantime.
            await owner?.shutdown()
            owner = nil
            switch scenario {
            case .workspaceNodeStaysUp: break
            case .workspaceNodeReturnsLater:
                await workspaceNode?.process.shutdown()
                workspaceNode = nil
            case .ownerRevokedWhileNodeADown: try workspaceNode?.revoke()
            }
            owner = try await launchNode(
                name: "runtime-owner", namespace: namespace, serveBinary: serveBinary,
                agentFixture: agentFixture, scratch: scratch, timelineID: timelineID, restarting: true
            )
            providerID = try await timelineProviderID(timelineID, in: consumer)

            switch scenario {
            case .workspaceNodeStaysUp:
                // No second attach: the resumed Session reaches the tool once
                // Node A has resolved the recovered Workspace.
                let attempts = try await pollForWorkspaceToolResult(
                    client: client, timelineID: timelineID, providerID: providerID, label: "up"
                )
                print("Recovered Workspace tool answered on attempt \(attempts) (\(scenario)).")
                #expect(try workspaceNode?.invocationCount() == 2)

            case .workspaceNodeReturnsLater:
                // Node A resumed the Session before Node B was discoverable. The
                // Runtime sees no tool, and the Turn fails instead of hanging.
                let early = await attemptWorkspaceToolTurn(
                    client: client, timelineID: timelineID, providerID: providerID, clientTurnID: "recovered-early"
                )
                #expect(throws: (any Error).self) { try early.get() }
                workspaceNode = try await launchWorkspaceNode(
                    namespace: namespace, scratch: scratch, workspaceID: workspaceID, workspaceURI: workspaceURI,
                    serveBinary: serveBinary, agentFixture: agentFixture, restarting: true
                )
                // The same live Session, with no new attach, reaches the tool once it resolves.
                let attempts = try await pollForWorkspaceToolResult(
                    client: client, timelineID: timelineID, providerID: providerID, label: "late"
                )
                print("Recovered Workspace tool answered on attempt \(attempts) (\(scenario)).")
                #expect(try workspaceNode?.invocationCount() == 2)

            case .ownerRevokedWhileNodeADown:
                // A revoked Workspace stays unavailable after recovery. Node B
                // latches a revocation in its registry, so it does not return.
                let clock = ContinuousClock()
                let until = clock.now + .seconds(8)
                var attempt = 0
                while clock.now < until {
                    attempt += 1
                    let outcome = await attemptWorkspaceToolTurn(
                        client: client, timelineID: timelineID, providerID: providerID,
                        clientTurnID: "recovered-revoked-\(attempt)"
                    )
                    #expect(throws: (any Error).self) { try outcome.get() }
                }
                #expect(try workspaceNode?.invocationCount() == 1)
            }
        } catch {
            await stopAll()
            throw error
        }
        await stopAll()
    }

    /// Waits, within a bound, until discovery shows Node A's Timeline, and returns its provider.
    @MainActor
    private func timelineProviderID(_ timelineID: UUID, in session: GnosticConsumerSession) async throws -> String {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(30)
        while clock.now < deadline {
            try await session.discover(timeout: .milliseconds(500))
            if let providerID = await session.networkObjects().first(where: {
                $0.objectType == GnosticObjectType.timeline && $0.objectID == timelineID
            })?.providerID { return providerID }
        }
        throw TwoNodeIntegrationError.nodeFailedToStart("timeline \(timelineID.uuidString.lowercased())")
    }

    /// Runs one Turn that calls the attached Workspace tool and approves its permission request.
    @MainActor
    private func attemptWorkspaceToolTurn(
        client: GnosticTurnClient,
        timelineID: UUID,
        providerID: String,
        clientTurnID: String
    ) async -> Result<String, any Error> {
        do {
            let updates = try await client.updates(for: clientTurnID, timelineID: timelineID, providerID: providerID)
            let responder = Task { @MainActor in
                do {
                    for try await update in updates {
                        guard let permission = update.permissionState, permission.status == "pending" else { continue }
                        try client.respond(
                            to: TurnPermissionResponse(
                                correlationID: permission.correlationID,
                                timelineID: timelineID,
                                clientTurnID: clientTurnID,
                                approved: true
                            ),
                            providerID: providerID
                        )
                    }
                } catch {
                    // The Turn's own result reports a lost stream.
                }
            }
            defer { responder.cancel() }
            let result = try await client.run(
                message: "[fixture:workspace-tool]",
                timelineID: timelineID,
                clientTurnID: clientTurnID,
                providerID: providerID
            )
            return .success(result.text)
        } catch {
            return .failure(error)
        }
    }

    /// Repeats the Workspace tool Turn until it succeeds or 40 seconds pass.
    /// Returns the number of attempts.
    @MainActor
    private func pollForWorkspaceToolResult(
        client: GnosticTurnClient,
        timelineID: UUID,
        providerID: String,
        label: String
    ) async throws -> Int {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(40)
        var attempts = 0
        var last: Result<String, any Error>?
        while clock.now < deadline {
            attempts += 1
            let outcome = await attemptWorkspaceToolTurn(
                client: client, timelineID: timelineID, providerID: providerID,
                clientTurnID: "recovered-\(label)-\(attempts)"
            )
            last = outcome
            if case let .success(text) = outcome, text.contains("remote workspace result: fixture") { return attempts }
            try await Task.sleep(for: .milliseconds(250))
        }
        Issue.record(Comment(rawValue: "The attached Workspace tool never answered after \(attempts) attempts. Last outcome: \(String(describing: last))"))
        throw TwoNodeIntegrationError.nodeFailedToStart("resolved Workspace tool")
    }

    // `GNOSTIC_SERVE_BINARY` may name a release build. The `filesystem` kind is
    // the only Workspace kind a release build registers, so this scenario also
    // runs there, unlike the debug fixture above.
    @Test("Node A ACP Runtime reads a filesystem Workspace on Node B through the gateway")
    @MainActor
    func runtimeReadsPeerFilesystemWorkspace() async throws {
        let serveBinary = try #require(ProcessInfo.processInfo.environment["GNOSTIC_SERVE_BINARY"])
        let agentFixture = try #require(ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"])
        let namespace = "peer-filesystem-\(UUID().uuidString.lowercased())"
        let workspaceID = UUID()
        let timelineID = UUID()
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("gnostic-peer-filesystem-\(UUID().uuidString)", isDirectory: true)
        let root = scratch.appendingPathComponent("workspace-root", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        // Close to the largest result. JSON escapes the quotes, so its encoded
        // form is above 65,536 bytes (#1007).
        let content = String(repeating: "\"peer\" ", count: 9_000) + "last words"
        try content.write(to: root.appendingPathComponent("note.txt"), atomically: true, encoding: .utf8)

        let workspaceNode = try await launchWorkspaceNode(
            namespace: namespace,
            scratch: scratch,
            workspaceID: workspaceID,
            workspaceURI: root.path,
            workspaceKind: "filesystem",
            serveBinary: serveBinary,
            agentFixture: agentFixture
        )
        let owner: NodeProcess
        do {
            owner = try await launchNode(
                name: "runtime-owner",
                namespace: namespace,
                serveBinary: serveBinary,
                agentFixture: agentFixture,
                scratch: scratch,
                timelineID: timelineID,
                fixtureEnvironment: [
                    "GNOSTIC_ACP_FIXTURE_EXPECTED_WORKSPACE_TOOL_COUNT": "2",
                    "GNOSTIC_ACP_FIXTURE_WORKSPACE_TOOL_SUFFIX": "__read_file",
                    "GNOSTIC_ACP_FIXTURE_WORKSPACE_TOOL_ARGUMENTS": #"{"path":"note.txt"}"#,
                ]
            )
        } catch {
            await workspaceNode.process.shutdown()
            throw error
        }
        let session: GnosticConsumerSession
        do {
            session = try GnosticConsumerSession(
                broker: .test(namespace: namespace),
                connectTimeout: .seconds(3),
                discoverTimeout: .seconds(3)
            )
            try await session.start()
        } catch {
            await owner.shutdown()
            await workspaceNode.process.shutdown()
            throw error
        }
        do {
            var providerID: String?
            for _ in 1...12 where providerID == nil {
                try await session.discover(timeout: .milliseconds(250))
                let objects = await session.networkObjects()
                if objects.contains(where: { $0.objectType == GnosticObjectType.workspace && $0.objectID == workspaceID }) {
                    providerID = objects.first {
                        $0.objectType == GnosticObjectType.timeline && $0.objectID == timelineID
                    }?.providerID
                }
            }
            let timelineProviderID = try #require(providerID)
            let workspaceClient = try session.workspaceClient(timeout: .seconds(5))
            try await workspaceClient.attach(
                workspaceID: workspaceID,
                to: timelineID,
                providerID: timelineProviderID
            )
            try #require(await workspaceClient.effectiveStatus(workspaceID: workspaceID) == .available)

            let client = try session.turnClient(timeout: .seconds(3), promptTimeout: .seconds(8))
            let result = try await runWorkspaceTurn(
                client: client,
                timelineID: timelineID,
                clientTurnID: "peer-filesystem-read",
                providerID: timelineProviderID,
                message: "[fixture:workspace-tool]",
                trace: WorkspaceScenarioTrace(),
                stagePrefix: "filesystem.read"
            )
            #expect(result.text.contains(content), Comment(rawValue: result.text))
        } catch {
            await session.stop()
            await owner.shutdown()
            await workspaceNode.process.shutdown()
            throw error
        }
        await session.stop()
        await owner.shutdown()
        await workspaceNode.process.shutdown()
    }

    /// Node A attached the Workspace with its first folder. Node B starts again
    /// with another folder under the same Workspace ID. A detach and a new
    /// attach reach that folder while Node A keeps running (#1046).
    @Test("only a new attachment reaches a Workspace's new folder")
    @MainActor
    func newAttachmentAllowsTheNewFolder() async throws {
        let serveBinary = try #require(ProcessInfo.processInfo.environment["GNOSTIC_SERVE_BINARY"])
        let agentFixture = try #require(ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"])
        let namespace = "changed-folder-\(UUID().uuidString.lowercased())"
        let workspaceID = UUID()
        let timelineID = UUID()
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("gnostic-changed-folder-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let first = scratch.appendingPathComponent("first-folder", isDirectory: true)
        let second = scratch.appendingPathComponent("second-folder", isDirectory: true)
        for (folder, content) in [(first, "first folder words"), (second, "second folder words")] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try content.write(to: folder.appendingPathComponent("note.txt"), atomically: true, encoding: .utf8)
        }

        func launchOwner(of folder: URL, restarting: Bool) async throws -> WorkspaceNodeProcess {
            try await launchWorkspaceNode(
                namespace: namespace,
                scratch: scratch,
                workspaceID: workspaceID,
                workspaceURI: folder.path,
                workspaceKind: "filesystem",
                serveBinary: serveBinary,
                agentFixture: agentFixture,
                restarting: restarting
            )
        }
        var workspaceNode = try await launchOwner(of: first, restarting: false)
        let owner: NodeProcess
        do {
            owner = try await launchNode(
                name: "runtime-owner",
                namespace: namespace,
                serveBinary: serveBinary,
                agentFixture: agentFixture,
                scratch: scratch,
                timelineID: timelineID,
                fixtureEnvironment: [
                    "GNOSTIC_ACP_FIXTURE_EXPECTED_WORKSPACE_TOOL_COUNT": "2",
                    "GNOSTIC_ACP_FIXTURE_WORKSPACE_TOOL_SUFFIX": "__read_file",
                    "GNOSTIC_ACP_FIXTURE_WORKSPACE_TOOL_ARGUMENTS": #"{"path":"note.txt"}"#,
                ]
            )
        } catch {
            await workspaceNode.process.shutdown()
            throw error
        }
        var session: GnosticConsumerSession?
        do {
            let consumer = try GnosticConsumerSession(
                broker: .test(namespace: namespace),
                connectTimeout: .seconds(3),
                discoverTimeout: .seconds(3)
            )
            session = consumer
            try await consumer.start()
            var providerID: String?
            for _ in 1...12 where providerID == nil {
                try await consumer.discover(timeout: .milliseconds(250))
                let objects = await consumer.networkObjects()
                if objects.contains(where: { $0.objectType == GnosticObjectType.workspace && $0.objectID == workspaceID }) {
                    providerID = objects.first {
                        $0.objectType == GnosticObjectType.timeline && $0.objectID == timelineID
                    }?.providerID
                }
            }
            let timelineProviderID = try #require(providerID)
            let workspaceClient = try consumer.workspaceClient(timeout: .seconds(5))
            try await workspaceClient.attach(workspaceID: workspaceID, to: timelineID, providerID: timelineProviderID)

            let client = try consumer.turnClient(timeout: .seconds(3), promptTimeout: .seconds(8))
            let before = try await runWorkspaceTurn(
                client: client,
                timelineID: timelineID,
                clientTurnID: "first-folder-read",
                providerID: timelineProviderID,
                message: "[fixture:workspace-tool]",
                trace: WorkspaceScenarioTrace(),
                stagePrefix: "folder.first"
            )
            #expect(before.text.contains("first folder words"), Comment(rawValue: before.text))

            await workspaceNode.process.shutdown()
            workspaceNode = try await launchOwner(of: second, restarting: true)

            // Node A learns the new advertisement some time after Node B is
            // online. Until then the Turn makes no call or gets no answer.
            let diagnostics = scratch.appendingPathComponent("runtime-owner/mcp-diagnostics.jsonl")
            let callsBefore = try Self.toolCalls(in: diagnostics).count
            var decided: [String: Any]?
            for attempt in 1...12 where decided == nil {
                try await consumer.discover(timeout: .milliseconds(250))
                let turn = try? await runWorkspaceTurn(
                    client: client,
                    timelineID: timelineID,
                    clientTurnID: "second-folder-read-\(attempt)",
                    providerID: timelineProviderID,
                    message: "[fixture:workspace-tool]",
                    trace: WorkspaceScenarioTrace(),
                    stagePrefix: "folder.second"
                )
                let text = turn?.text ?? ""
                #expect(!text.contains("second folder words"), Comment(rawValue: text))
                decided = try Self.toolCalls(in: diagnostics).dropFirst(callsBefore).first {
                    $0["outcome"] as? String == "success"
                        || $0["errorCategory"] as? String == "gateway-workspace-binding-changed"
                }
            }
            #expect(decided?["errorCategory"] as? String == "gateway-workspace-binding-changed", "\(String(describing: decided))")

            try await workspaceClient.detach(workspaceID: workspaceID, from: timelineID, providerID: timelineProviderID)
            try await workspaceClient.attach(workspaceID: workspaceID, to: timelineID, providerID: timelineProviderID)
            let after = try await runWorkspaceTurn(
                client: client,
                timelineID: timelineID,
                clientTurnID: "new-attachment-read",
                providerID: timelineProviderID,
                message: "[fixture:workspace-tool]",
                trace: WorkspaceScenarioTrace(),
                stagePrefix: "folder.attached-again"
            )
            #expect(after.text.contains("second folder words"), Comment(rawValue: after.text))
        } catch {
            await session?.stop()
            await owner.shutdown()
            await workspaceNode.process.shutdown()
            throw error
        }
        await session?.stop()
        await owner.shutdown()
        await workspaceNode.process.shutdown()
    }

    /// Node A attached its own Workspace. Its configuration no longer has that
    /// Workspace, and Node B advertises the same ID with another folder (#1046).
    @Test("a local attachment does not become a call to another Node")
    @MainActor
    func removedLocalWorkspaceIsNotCalledElsewhere() async throws {
        let serveBinary = try #require(ProcessInfo.processInfo.environment["GNOSTIC_SERVE_BINARY"])
        let agentFixture = try #require(ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"])
        let namespace = "removed-local-\(UUID().uuidString.lowercased())"
        let workspaceID = UUID()
        let timelineID = UUID()
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("gnostic-removed-local-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let own = scratch.appendingPathComponent("own-folder", isDirectory: true)
        let other = scratch.appendingPathComponent("other-folder", isDirectory: true)
        for (folder, content) in [(own, "own folder words"), (other, "other folder words")] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try content.write(to: folder.appendingPathComponent("note.txt"), atomically: true, encoding: .utf8)
        }
        let ownerDirectory = scratch.appendingPathComponent("runtime-owner", isDirectory: true)
        try FileManager.default.createDirectory(at: ownerDirectory, withIntermediateDirectories: true)
        let ownerStore = CLIConfigurationStore(baseDirectory: ownerDirectory, environment: [:])
        _ = try ownerStore.initializeManifest()
        try ownerStore.mutateManifest {
            $0.workspaces = [.init(id: workspaceID, name: "Own", uri: own.path, kind: "filesystem")]
        }
        func launchOwner(restarting: Bool) async throws -> NodeProcess {
            try await launchNode(
                name: "runtime-owner",
                namespace: namespace,
                serveBinary: serveBinary,
                agentFixture: agentFixture,
                scratch: scratch,
                timelineID: timelineID,
                fixtureEnvironment: [
                    "GNOSTIC_ACP_FIXTURE_EXPECTED_WORKSPACE_TOOL_COUNT": "2",
                    "GNOSTIC_ACP_FIXTURE_WORKSPACE_TOOL_SUFFIX": "__read_file",
                    "GNOSTIC_ACP_FIXTURE_WORKSPACE_TOOL_ARGUMENTS": #"{"path":"note.txt"}"#,
                ],
                restarting: restarting
            )
        }
        var owner = try await launchOwner(restarting: false)
        var workspaceNode: WorkspaceNodeProcess?
        var session: GnosticConsumerSession?
        func stop() async {
            await session?.stop()
            await owner.shutdown()
            await workspaceNode?.process.shutdown()
        }
        do {
            let consumer = try GnosticConsumerSession(
                broker: .test(namespace: namespace), connectTimeout: .seconds(3), discoverTimeout: .seconds(3)
            )
            session = consumer
            try await consumer.start()
            // The provider of the Timeline, once the catalogue also has the Workspace.
            func timelineProvider(otherThan previous: String?) async throws -> String {
                var providerID: String?
                for _ in 1...24 where providerID == nil {
                    try await consumer.discover(timeout: .milliseconds(250))
                    let objects = await consumer.networkObjects()
                    if objects.contains(where: { $0.objectType == GnosticObjectType.workspace && $0.objectID == workspaceID }) {
                        providerID = objects.first {
                            $0.objectType == GnosticObjectType.timeline && $0.objectID == timelineID
                                && $0.providerID != previous
                        }?.providerID
                    }
                }
                return try #require(providerID)
            }
            let first = try await timelineProvider(otherThan: nil)
            try await consumer.workspaceClient(timeout: .seconds(5))
                .attach(workspaceID: workspaceID, to: timelineID, providerID: first)
            let client = try consumer.turnClient(timeout: .seconds(3), promptTimeout: .seconds(8))
            let before = try await runWorkspaceTurn(
                client: client, timelineID: timelineID, clientTurnID: "own-folder-read", providerID: first,
                message: "[fixture:workspace-tool]", trace: WorkspaceScenarioTrace(), stagePrefix: "local.own"
            )
            #expect(before.text.contains("own folder words"), Comment(rawValue: before.text))

            await owner.shutdown()
            try ownerStore.mutateManifest { $0.workspaces = [] }
            owner = try await launchOwner(restarting: true)
            // Node B starts after Node A, so Node A receives its advertisement.
            workspaceNode = try await launchWorkspaceNode(
                namespace: namespace, scratch: scratch, workspaceID: workspaceID, workspaceURI: other.path,
                workspaceKind: "filesystem", serveBinary: serveBinary, agentFixture: agentFixture
            )
            let second = try await timelineProvider(otherThan: first)

            // Until Node A has the advertisement of Node B, the Turn makes no call.
            let diagnostics = ownerDirectory.appendingPathComponent("mcp-diagnostics.jsonl")
            let callsBefore = try Self.toolCalls(in: diagnostics).count
            var made: [String: Any]?
            for attempt in 1...12 where made == nil {
                try await consumer.discover(timeout: .milliseconds(250))
                let turn = try? await runWorkspaceTurn(
                    client: client, timelineID: timelineID, clientTurnID: "other-folder-read-\(attempt)",
                    providerID: second, message: "[fixture:workspace-tool]", trace: WorkspaceScenarioTrace(),
                    stagePrefix: "local.other"
                )
                let text = turn?.text ?? ""
                #expect(!text.contains("other folder words"), Comment(rawValue: text))
                made = try Self.toolCalls(in: diagnostics).dropFirst(callsBefore).first
            }
            #expect(made?["errorCategory"] as? String == "gateway-workspace-unknown", "\(String(describing: made))")
        } catch {
            await stop()
            throw error
        }
        await stop()
    }

    /// The Workspace tool calls that the ACP fixture made, in order.
    private static func toolCalls(in diagnostics: URL) throws -> [[String: Any]] {
        try String(contentsOf: diagnostics, encoding: .utf8).split(separator: "\n").compactMap {
            let record = try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
            return record?["method"] as? String == "tools/call" ? record : nil
        }
    }

    @MainActor
    private func runGatewayRevocationScenario(
        namespace: String,
        timelineID: UUID,
        workspaceID: UUID,
        workspaceNode: WorkspaceNodeProcess,
        session: GnosticConsumerSession,
        trace: WorkspaceScenarioTrace
    ) async throws {
        do {
            trace.record("consumer.discover")
            try await session.discover(timeout: .seconds(3))
            trace.record("consumer.resolve-timeline")
            let timeline = await session.networkObjects().first {
                $0.objectType == GnosticObjectType.timeline
                    && $0.objectID == timelineID
            }
            let providerID = try #require(timeline?.providerID)
            trace.record("consumer.resolve-workspace")
            let networkObjects = await session.networkObjects()
            let workspaceProviderID = try #require(networkObjects.first {
                $0.objectType == GnosticObjectType.workspace && $0.objectID == workspaceID
            }?.providerID)
            trace.record("consumer.targets-resolved", [
                "timelineProviderID": providerID,
                "workspaceProviderID": workspaceProviderID,
            ])
            let client = try session.turnClient(timeout: .seconds(3), promptTimeout: .seconds(8))
            let workspaceClient = try session.workspaceClient(timeout: .seconds(5))
            trace.record("workspace.attach.request", [
                "timelineProviderID": providerID,
                "workspaceProviderID": workspaceProviderID,
                "operation": WorkspaceOpsProvider.attachOperation,
            ])
            try await workspaceClient.attach(
                workspaceID: workspaceID,
                to: timelineID,
                providerID: providerID
            )
            trace.record("workspace.attach.returned")
            var attachmentAdvertisementReady = false
            for attempt in 1...12 {
                try await session.discover(timeout: .milliseconds(250))
                let timelineAdvertisement = await session.networkObjects().first {
                    $0.objectType == GnosticObjectType.timeline
                        && $0.objectID == timelineID
                        && $0.providerID == providerID
                }
                let attachedWorkspaceIDs: Set<UUID>
                if case let .array(values)? = timelineAdvertisement?.knownProperties["attachedWorkspaceIDs"] {
                    attachedWorkspaceIDs = Set(values.compactMap { value in
                        guard case let .string(id) = value else { return nil }
                        return UUID(uuidString: id)
                    })
                } else {
                    attachedWorkspaceIDs = []
                }
                attachmentAdvertisementReady = attachedWorkspaceIDs.contains(workspaceID)
                trace.record("workspace.attach.advertisement-poll", [
                    "attempt": String(attempt),
                    "timelineProviderID": timelineAdvertisement?.providerID ?? "missing",
                    "workspaceAdvertised": String(attachmentAdvertisementReady),
                ])
                if attachmentAdvertisementReady { break }
            }
            trace.record("workspace.attach.advertisement-ready", [
                "ready": String(attachmentAdvertisementReady),
                "meaning": "consumer-visible-catalog-only",
            ])
            try #require(attachmentAdvertisementReady)

            let beforeStatus = await workspaceClient.effectiveStatus(workspaceID: workspaceID)
            trace.record("workspace.owner-status.before-revocation.returned", [
                "effectiveStatus": beforeStatus.rawValue,
                "source": "owner-advertisement",
            ])
            try #require(beforeStatus == .available)

            let first = try await runWorkspaceTurn(
                client: client,
                timelineID: timelineID,
                clientTurnID: "peer-workspace-first",
                providerID: providerID,
                message: "[fixture:workspace-tool]",
                trace: trace,
                stagePrefix: "gateway.first"
            )
            let firstResultMatched = first.text.contains("remote workspace result: fixture")
            trace.record("gateway.first.result-checked", ["expectedFixtureResult": String(firstResultMatched)])
            try #require(firstResultMatched)
            let firstInvocationCount = try workspaceNode.invocationCount()
            trace.record("gateway.first.asserted", ["providerInvocationCount": String(firstInvocationCount)])
            try #require(firstInvocationCount == 1)

            try await assertThirdPeerCannotForgeWorkspaceApproval(
                namespace: namespace,
                timelineID: timelineID,
                workspaceID: workspaceID,
                providerID: workspaceProviderID,
                workspaceNode: workspaceNode,
                trace: trace
            )

            trace.record("workspace.owner-health-revocation.request")
            try workspaceNode.revoke()
            trace.record("workspace.owner-health-revocation.written")
            let rejected = try await runWorkspaceTurn(
                client: client,
                timelineID: timelineID,
                clientTurnID: "peer-workspace-revocation-transition",
                providerID: providerID,
                message: "[fixture:workspace-tool-rejected]",
                trace: trace,
                stagePrefix: "gateway.revocation-transition"
            )
            let transitionRejected = rejected.text.contains("workspace call rejected (-32003)")
            trace.record("gateway.revocation-transition.result-checked", ["rejected": String(transitionRejected)])
            try #require(transitionRejected)
            let afterTransitionInvocationCount = try workspaceNode.invocationCount()
            trace.record("gateway.revocation-transition.asserted", [
                "providerInvocationCount": String(afterTransitionInvocationCount),
            ])
            try #require(afterTransitionInvocationCount == 1)
            trace.record("workspace.owner-registry-status.rediscovery.request")
            try await session.discover(timeout: .seconds(3))
            let afterStatus = await workspaceClient.effectiveStatus(workspaceID: workspaceID)
            trace.record("workspace.owner-registry-status.rediscovery.returned", [
                "effectiveStatus": afterStatus.rawValue,
                "source": "Node B authoritative registry projection",
            ])
            try #require(afterStatus == .unavailable)
            trace.record("workspace.owner-registry-status.unavailable.asserted")

            // Node A learned of the revocation, so its Runtime gets no Workspace tools.
            trace.record("gateway.revoked-status.run.request")
            _ = try await client.run(
                message: "[fixture:workspace-tool][fixture:workspace-tool-empty]",
                timelineID: timelineID,
                clientTurnID: "peer-workspace-revoked-status",
                providerID: providerID
            )
            let afterStatusInvocationCount = try workspaceNode.invocationCount()
            trace.record("gateway.revoked-status.asserted", [
                "providerInvocationCount": String(afterStatusInvocationCount),
            ])
            try #require(afterStatusInvocationCount == 1)
            trace.record("consumer.stop")
            await session.stop()
        } catch {
            trace.recordFailure(error)
            await session.stop()
            throw error
        }
    }

    @MainActor
    private func assertThirdPeerCannotForgeWorkspaceApproval(
        namespace: String,
        timelineID: UUID,
        workspaceID: UUID,
        providerID: String,
        workspaceNode: WorkspaceNodeProcess,
        trace: WorkspaceScenarioTrace
    ) async throws {
        // The public client has no call for this, so the peer sends the wire operation.
        trace.record("third-peer.construct")
        let peer = try TestBroker.makeManager(name: "third-peer", namespace: namespace)
        do {
            trace.record("third-peer.start")
            try await peer.startAndWaitUntilReady()
            trace.record("third-peer.forged-invocation.request", [
                "providerID": providerID,
                "timelineID": timelineID.uuidString.lowercased(),
                "workspaceID": workspaceID.uuidString.lowercased(),
                "operation": GnosticWorkspaceProtocol.invocationOperation,
            ])
            let invocation = WorkspaceInvocation(
                timelineID: timelineID,
                permissionApproved: true,
                workspaceID: workspaceID,
                providerID: providerID,
                toolID: "search",
                arguments: ["query": .string("forged")]
            )
            do {
                _ = try await peer.call(
                    operation: GnosticWorkspaceProtocol.invocationOperation,
                    parameters: String(decoding: JSONEncoder().encode(invocation), as: UTF8.self),
                    context: .provider(providerID),
                    timeout: .seconds(5)
                )
                trace.record("third-peer.forged-invocation.unexpectedly-returned")
                Issue.record("a third caller must not authorize itself with a Timeline ID and approval flag")
                throw TwoNodeIntegrationError.thirdPeerInvocationSucceeded
            } catch let failure as RemoteCallFailure {
                let error = try JSONDecoder().decode(GnosticProtocolFailure.self, from: Data(failure.message.utf8))
                trace.record("third-peer.forged-invocation.owner-handler-rejected", ["reasonCode": error.reasonCode])
                try #require(error.reasonCode == "workspaceNotAttached")
                try #require(error.statusCode == 403)
            }
            let invocationCount = try workspaceNode.invocationCount()
            trace.record("third-peer.provider-count.asserted", ["providerInvocationCount": String(invocationCount)])
            try #require(invocationCount == 1)
            trace.record("third-peer.stop")
            peer.stop()
        } catch {
            trace.recordFailure(error)
            peer.stop()
            throw error
        }
    }

    @MainActor
    private func runWorkspaceTurn(
        client: GnosticTurnClient,
        timelineID: UUID,
        clientTurnID: String,
        providerID: String,
        message: String,
        trace: WorkspaceScenarioTrace,
        stagePrefix: String
    ) async throws -> TurnResult {
        trace.record("\(stagePrefix).updates.subscribe", [
            "timelineProviderID": providerID,
            "clientTurnID": clientTurnID,
        ])
        let updates = try await client.updates(for: clientTurnID, timelineID: timelineID, providerID: providerID)
        trace.record("\(stagePrefix).updates.subscribed")
        let permissionRequests = Task { () async throws -> Int in
            var requests = 0
            for try await update in updates {
                trace.record("\(stagePrefix).update.received", [
                    "clientTurnID": clientTurnID,
                    "sequence": String(update.sequence),
                    "kind": update.kind,
                    "terminal": String(update.terminal),
                    "permissionStatus": update.permissionState?.status ?? "",
                    "reasonCode": update.reasonCode ?? "",
                    "statusCode": update.statusCode.map { String($0) } ?? "",
                ])
                if update.permissionState != nil { requests += 1 }
            }
            // A cancelled stream ends as a finished one does.
            try Task.checkCancellation()
            trace.record("\(stagePrefix).updates.finished")
            return requests
        }
        let deadline = Task {
            try await Task.sleep(for: .seconds(30))
            permissionRequests.cancel()
        }
        defer {
            deadline.cancel()
            permissionRequests.cancel()
        }
        trace.record("\(stagePrefix).run.request", [
            "timelineProviderID": providerID,
            "clientTurnID": clientTurnID,
        ])
        let result = try await client.run(
            message: message,
            timelineID: timelineID,
            clientTurnID: clientTurnID,
            providerID: providerID
        )
        trace.record("\(stagePrefix).run.returned", ["clientTurnID": clientTurnID])
        // Gnostic asks no question of its own for a Workspace call (#1018).
        try #require(try await permissionRequests.value == 0)
        trace.record("\(stagePrefix).no-permission-request.asserted")
        trace.record("\(stagePrefix).completed")
        return result
    }
}

@MainActor
private final class WorkspaceScenarioTrace {
    private struct Event: Encodable {
        let elapsedMilliseconds: Int
        let stage: String
        let fields: [String: String]
    }

    private struct Context: Encodable {
        let failureType: String
        let events: [Event]
        let copiedFiles: [String]
        let unavailableFiles: [String]
    }

    private let startedAt = Date()
    private var events: [Event] = []
    private var failureType = "unknown"

    func record(_ stage: String, _ fields: [String: String] = [:]) {
        events.append(Event(
            elapsedMilliseconds: Int(Date().timeIntervalSince(startedAt) * 1_000),
            stage: stage,
            fields: fields
        ))
    }

    func recordFailure(_ error: Error) {
        failureType = String(reflecting: type(of: error))
        record("scenario.failed", ["errorType": failureType])
    }

    func persist(from scratch: URL) throws -> URL {
        let artifact = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            .appendingPathComponent(".testing", isDirectory: true)
            .appendingPathComponent("two-node-workspace", isDirectory: true)
            .appendingPathComponent(UUID().uuidString.lowercased(), isDirectory: true)
        try FileManager.default.createDirectory(at: artifact, withIntermediateDirectories: true)

        let allowlistedFiles: [(source: String, destination: String)] = [
            ("runtime-owner/serve.log", "runtime-owner-serve.log"),
            ("runtime-owner/mcp-diagnostics.jsonl", "runtime-owner-mcp-diagnostics.jsonl"),
            ("workspace-owner/serve.log", "workspace-owner-serve.log"),
            ("workspace-owner/workspace-invocations.txt", "workspace-invocations.txt"),
            ("workspace-owner/workspace-health.txt", "workspace-health.txt"),
        ]
        var copiedFiles: [String] = []
        var unavailableFiles: [String] = []
        for file in allowlistedFiles {
            let source = scratch.appendingPathComponent(file.source)
            let destination = artifact.appendingPathComponent(file.destination)
            guard FileManager.default.fileExists(atPath: source.path) else {
                unavailableFiles.append(file.source)
                continue
            }
            do {
                try FileManager.default.copyItem(at: source, to: destination)
                copiedFiles.append(file.destination)
            } catch {
                unavailableFiles.append(file.source)
            }
        }

        let context = Context(
            failureType: failureType,
            events: events,
            copiedFiles: copiedFiles,
            unavailableFiles: unavailableFiles
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(context)
        try data.write(to: artifact.appendingPathComponent("context.json"), options: .atomic)
        return artifact
    }
}

// The rule of #1046: Node B asks the caller, once for each call, whether its
// Timeline has the Workspace now. A raw peer stands for the caller here.
extension TwoNodeMQTTIntegrationTests {
    @Test("an old advertisement does not allow a Workspace call")
    @MainActor
    func staleAdvertisementDoesNotAllowAWorkspaceCall() async throws {
        let workspaceID = UUID()
        let timelineID = UUID()
        try await withTimelineOwnerPeer(workspaceID: workspaceID, timelineID: timelineID) { owner in
            await owner.answers.set(Self.statusAnswer(timelineID: timelineID, attached: [workspaceID]))
            try await owner.start()
            let invocation = WorkspaceInvocation(
                timelineID: timelineID, permissionApproved: true, workspaceID: workspaceID,
                providerID: owner.workspaceProviderID, toolID: "search", arguments: ["query": .string("owner")]
            )

            try await owner.invoke(invocation)
            #expect(try owner.workspaceNode.invocationCount() == 1)
            #expect(await owner.answers.questions.count == 1)

            // The Timeline no longer has the Workspace. The advertisement still says that it does.
            await owner.answers.set(Self.statusAnswer(timelineID: timelineID, attached: []))
            let refused = try await owner.refusal(of: invocation)

            #expect(refused?.reasonCode == "workspaceNotAttached")
            #expect(refused?.statusCode == 403)
            #expect(refused?.retryable == false)
            #expect(try owner.workspaceNode.invocationCount() == 1)
            // The Node asked again, so the early check did not refuse.
            #expect(await owner.answers.questions.count == 2)
        }
    }

    /// The caller can hold an old advertisement, so the Workspace's Node checks the folder itself.
    @Test("a right owner answer does not let another folder's call run")
    @MainActor
    func anotherFolderIsRefusedAfterTheOwnerAnswer() async throws {
        let workspaceID = UUID()
        let timelineID = UUID()
        try await withTimelineOwnerPeer(workspaceID: workspaceID, timelineID: timelineID) { owner in
            await owner.answers.set(Self.statusAnswer(timelineID: timelineID, attached: [workspaceID]))
            try await owner.start()

            let refused = try await owner.refusal(of: WorkspaceInvocation(
                timelineID: timelineID, permissionApproved: true, workspaceID: workspaceID,
                providerID: owner.workspaceProviderID, toolID: "search", arguments: ["query": .string("folder")],
                folderDigest: WorkspaceInvocation.folderDigest(of: "workspace://another-folder")
            ))

            #expect(refused?.reasonCode == "workspaceBindingChanged")
            #expect(refused?.statusCode == 409)
            #expect(refused?.retryable == false)
            #expect(await owner.answers.questions.count == 1)
            #expect(try owner.workspaceNode.invocationCount() == 0)
        }
    }

    @Test("an answer of the Timeline owner that does not decode refuses the call")
    @MainActor
    func undecodableOwnerAnswerRefusesTheCall() async throws {
        let workspaceID = UUID()
        let timelineID = UUID()
        try await withTimelineOwnerPeer(workspaceID: workspaceID, timelineID: timelineID) { owner in
            await owner.answers.set(#"{"protocolMajor":3}"#)
            try await owner.start()

            let refused = try await owner.refusal(of: WorkspaceInvocation(
                timelineID: timelineID, permissionApproved: true, workspaceID: workspaceID,
                providerID: owner.workspaceProviderID, toolID: "search", arguments: ["query": .string("garbled")]
            ))

            #expect(refused?.reasonCode == "workspaceNotAttached")
            #expect(refused?.statusCode == 403)
            #expect(try owner.workspaceNode.invocationCount() == 0)
            #expect(await owner.answers.questions.count == 1)
        }
    }

    @Test("a Timeline owner that does not answer is reported and the call does not run")
    @MainActor
    func silentTimelineOwnerIsReported() async throws {
        let workspaceID = UUID()
        let timelineID = UUID()
        try await withTimelineOwnerPeer(workspaceID: workspaceID, timelineID: timelineID) { owner in
            // No `timeline.status` handler.
            try await owner.start(answersStatus: false)

            let refused = try await owner.refusal(of: WorkspaceInvocation(
                timelineID: timelineID, permissionApproved: true, workspaceID: workspaceID,
                providerID: owner.workspaceProviderID, toolID: "search", arguments: ["query": .string("silent")]
            ))

            #expect(refused?.reasonCode == "timelineOwnerNotAnswering")
            #expect(refused?.statusCode == 503)
            #expect(refused?.retryable == true)
            #expect(try owner.workspaceNode.invocationCount() == 0)
        }
    }

    @Test("a 0.6.0 caller that owns the Timeline can call a Workspace")
    @MainActor
    func release060CallerAndOwnerAreAdmitted() async throws {
        func recorded(_ file: String) throws -> Data {
            try Data(contentsOf: WireCompatibilityTests.directory.appendingPathComponent(file))
        }
        func object(_ data: Data) throws -> [String: Any] {
            try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
        var invocation = try object(recorded("workspace.invoke.request.json"))
        let workspaceID = try #require((invocation["workspaceID"] as? String).flatMap(UUID.init(uuidString:)))
        let timelineID = try #require((invocation["timelineID"] as? String).flatMap(UUID.init(uuidString:)))
        let status = String(decoding: try recorded("timeline.status.response.json"), as: UTF8.self)
        let question = try object(recorded("timeline.status.request.json"))

        try await withTimelineOwnerPeer(workspaceID: workspaceID, timelineID: timelineID) { owner in
            await owner.answers.set(status)
            try await owner.start()
            // The recorded bytes, with this Node and a tool that it has.
            invocation["providerID"] = owner.workspaceProviderID
            invocation["toolID"] = "search"

            try await owner.invoke(parameters: String(
                decoding: try JSONSerialization.data(withJSONObject: invocation), as: UTF8.self
            ))

            #expect(try owner.workspaceNode.invocationCount() == 1)
            // A 0.6.0 owner reads the question that this Node sends.
            let asked = await owner.answers.questions
            #expect(!asked.isEmpty)
            for parameters in asked {
                let sent = try object(Data(parameters.utf8))
                #expect(NSDictionary(dictionary: sent) == NSDictionary(dictionary: question))
            }
        }
    }

    private static func statusAnswer(timelineID: UUID, attached: [UUID]) -> String {
        let status = TimelineStatus(timelineID: timelineID, title: "Peer", attachedWorkspaceIDs: attached)
        return String(decoding: (try? JSONEncoder().encode(status)) ?? Data(), as: UTF8.self)
    }

    /// Starts a Workspace Node and gives `body` a raw peer that has a Timeline
    /// and advertises it with the Workspace attached.
    @MainActor
    private func withTimelineOwnerPeer(
        workspaceID: UUID,
        timelineID: UUID,
        body: (TimelineOwnerPeer) async throws -> Void
    ) async throws {
        let serveBinary = try #require(ProcessInfo.processInfo.environment["GNOSTIC_SERVE_BINARY"])
        let agentFixture = try #require(ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"])
        let namespace = "timeline-owner-\(UUID().uuidString.lowercased())"
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(namespace, isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let workspaceNode = try await launchWorkspaceNode(
            namespace: namespace,
            scratch: scratch,
            workspaceID: workspaceID,
            workspaceURI: "workspace://timeline-owner-\(workspaceID.uuidString.lowercased())",
            serveBinary: serveBinary,
            agentFixture: agentFixture
        )
        var session: GnosticConsumerSession?
        var peer: CommunicationManager?
        var registration: CallHandlerRegistration?
        func stop() async {
            registration?.cancel()
            peer?.stop()
            await session?.stop()
            await workspaceNode.process.shutdown()
        }
        do {
            let consumer = try GnosticConsumerSession(
                broker: .test(namespace: namespace), connectTimeout: .seconds(3), discoverTimeout: .seconds(3)
            )
            session = consumer
            try await consumer.start()
            var providerID: String?
            for _ in 1...12 where providerID == nil {
                try await consumer.discover(timeout: .milliseconds(250))
                providerID = await consumer.networkObjects().first {
                    $0.objectType == GnosticObjectType.workspace && $0.objectID == workspaceID
                }?.providerID
            }
            let manager = try TestBroker.makeManager(name: "timeline-owner", namespace: namespace)
            peer = manager
            let answers = TimelineOwnerAnswers()
            let workspaceProviderID = try #require(providerID)
            try await body(TimelineOwnerPeer(
                manager: manager,
                answers: answers,
                workspaceNode: workspaceNode,
                workspaceProviderID: workspaceProviderID,
                start: { answersStatus in
                    if answersStatus {
                        registration = try await manager.registerCallHandler(
                            operation: TimelineStatusProvider.statusOperation, context: manager.identity
                        ) { request in
                            .success(result: await answers.answer(to: request.parameters))
                        }
                    }
                    try await manager.startAndWaitUntilReady()
                    manager.publishAdvertise(GnosticTimelineObject(
                        id: timelineID, title: "Peer", attachedWorkspaceIDs: [workspaceID],
                        createdAt: Date(), updatedAt: Date(), nodeID: UUID()
                    ))
                    try await waitForAdvertisement(
                        namespace: namespace, timelineID: timelineID, workspaceID: workspaceID,
                        providerID: workspaceProviderID
                    )
                }
            ))
        } catch {
            await stop()
            throw error
        }
        await stop()
    }
}

/// Waits until the Workspace Node has the advertisement of the Timeline. Only
/// then does it refuse another peer at once. Before, it asks that peer, which
/// has no `timeline.status` handler.
@MainActor
private func waitForAdvertisement(
    namespace: String, timelineID: UUID, workspaceID: UUID, providerID: String
) async throws {
    let other = try TestBroker.makeManager(name: "other-peer", namespace: namespace)
    defer { other.stop() }
    try await other.startAndWaitUntilReady()
    let parameters = String(decoding: try JSONEncoder().encode(WorkspaceInvocation(
        timelineID: timelineID, permissionApproved: true, workspaceID: workspaceID,
        providerID: providerID, toolID: "search", arguments: [:]
    )), as: UTF8.self)
    let deadline = ContinuousClock.now + .seconds(15)
    var reasonCode: String?
    while reasonCode != "workspaceNotAttached", ContinuousClock.now < deadline {
        do {
            _ = try await other.call(
                operation: GnosticWorkspaceProtocol.invocationOperation, parameters: parameters,
                context: .provider(providerID), answeredBy: providerID, timeout: .seconds(5)
            )
            Issue.record("A peer that does not own the Timeline ran a Workspace call.")
            return
        } catch let failure as RemoteCallFailure {
            reasonCode = try JSONDecoder().decode(GnosticProtocolFailure.self, from: Data(failure.message.utf8)).reasonCode
        }
    }
    try #require(reasonCode == "workspaceNotAttached", "The Workspace Node did not get the advertisement.")
}

/// What a raw peer answers to `timeline.status`, and what it was asked.
private actor TimelineOwnerAnswers {
    private var current = ""
    private(set) var questions: [String] = []

    func set(_ answer: String) { current = answer }

    func answer(to parameters: String?) -> String {
        questions.append(parameters ?? "")
        return current
    }
}

@MainActor
private struct TimelineOwnerPeer {
    let manager: CommunicationManager
    let answers: TimelineOwnerAnswers
    let workspaceNode: WorkspaceNodeProcess
    let workspaceProviderID: String
    let start: (_ answersStatus: Bool) async throws -> Void

    func start(answersStatus: Bool = true) async throws {
        try await start(answersStatus)
    }

    func invoke(_ invocation: WorkspaceInvocation) async throws {
        try await invoke(parameters: String(decoding: JSONEncoder().encode(invocation), as: UTF8.self))
    }

    func invoke(parameters: String) async throws {
        _ = try await manager.call(
            operation: GnosticWorkspaceProtocol.invocationOperation, parameters: parameters,
            context: .provider(workspaceProviderID), answeredBy: workspaceProviderID, timeout: .seconds(5)
        )
    }

    /// The failure that the Workspace Node answers, or `nil` when it ran the call.
    func refusal(of invocation: WorkspaceInvocation) async throws -> GnosticProtocolFailure? {
        do {
            try await invoke(invocation)
            return nil
        } catch let failure as RemoteCallFailure {
            return try JSONDecoder().decode(GnosticProtocolFailure.self, from: Data(failure.message.utf8))
        }
    }
}
