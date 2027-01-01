// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import Foundation
import GnosticClient
import GnosticCore
import GnosticProtocol
import Testing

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
            trace.record("\(stagePrefix).updates.finished")
            return requests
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
