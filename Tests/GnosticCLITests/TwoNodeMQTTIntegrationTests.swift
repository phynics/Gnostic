// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import Foundation
import GnosticClient
import GnosticCore
import GnosticProtocol
import Testing

@testable import GnosticACPFrontend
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
            try await workspaceClient.attach(workspaceID: workspaceID, to: first.timelineID, approved: true, providerID: router)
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

    @Test("consumer runs Turns against two live Timeline owner processes")
    @MainActor
    func consumerRunsTurnsAgainstTwoLiveTimelineOwners() async throws {
        let serveBinary = try #require(ProcessInfo.processInfo.environment["GNOSTIC_SERVE_BINARY"])
        let agentFixture = try #require(ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"])
        let namespace = "two-node-\(UUID().uuidString.lowercased())"
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("gnostic-two-node-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        let first = try await launchNode(
            name: "first",
            namespace: namespace,
            serveBinary: serveBinary,
            agentFixture: agentFixture,
            scratch: scratch
        )
        let second: NodeProcess
        do {
            second = try await launchNode(
                name: "second",
                namespace: namespace,
                serveBinary: serveBinary,
                agentFixture: agentFixture,
                scratch: scratch
            )
        } catch {
            await first.shutdown()
            throw error
        }

        do {
            try await runConsumer(namespace: namespace, nodes: [first, second])
        } catch {
            await second.shutdown()
            await first.shutdown()
            throw error
        }

        await second.shutdown()
        await first.shutdown()
    }

    @Test("a Node routes a remote Turn to the owner and relays observation")
    @MainActor
    func nodeRoutesRemoteTurnAndRelaysObservation() async throws {
        let serveBinary = try #require(ProcessInfo.processInfo.environment["GNOSTIC_SERVE_BINARY"])
        let agentFixture = try #require(ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"])
        let namespace = "routed-turn-\(UUID().uuidString.lowercased())"
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("gnostic-routed-turn-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        let router = try await launchNode(
            name: "router",
            namespace: namespace,
            serveBinary: serveBinary,
            agentFixture: agentFixture,
            scratch: scratch
        )
        let promptStarted = scratch.appendingPathComponent("routed-prompt-started")
        let owner: NodeProcess
        do {
            owner = try await launchNode(
                name: "owner",
                namespace: namespace,
                serveBinary: serveBinary,
                agentFixture: agentFixture,
                scratch: scratch,
                fixtureEnvironment: ["GNOSTIC_ACP_FIXTURE_PROMPT_STARTED_FILE": promptStarted.path]
            )
        } catch {
            await router.shutdown()
            throw error
        }

        let session = try GnosticConsumerSession(
            broker: .test(namespace: namespace),
            connectTimeout: .seconds(3),
            discoverTimeout: .seconds(3)
        )
        do {
            try await session.start()
            try await session.discover(timeout: .seconds(3))
            let routerProvider = try #require(
                await providerID(for: router.timelineID, session: session),
                "The router Node did not advertise its Timeline."
            )
            let ownerProvider = try #require(
                await providerID(for: owner.timelineID, session: session),
                "The owner Node did not advertise its Timeline."
            )
            #expect(routerProvider != ownerProvider)

            let client = try session.turnClient(timeout: .seconds(3), promptTimeout: .seconds(25))
            let clientTurnID = "routed-\(UUID().uuidString.lowercased())"
            let message = "hello routed"
            let updates = try await client.updates(
                for: clientTurnID,
                timelineID: owner.timelineID,
                providerID: routerProvider
            )
            let observation = Task {
                var received: [TurnUpdate] = []
                do {
                    for try await update in updates {
                        received.append(update)
                        if update.terminal { break }
                    }
                } catch {
                    // A lost observation leaves `received` without its terminal
                    // update, which the assertions below report.
                }
                return received
            }

            let result: TurnResult
            do {
                result = try await client.runRouted(
                    message: message,
                    timelineID: owner.timelineID,
                    clientTurnID: clientTurnID,
                    routerID: routerProvider
                )
            } catch {
                observation.cancel()
                await session.stop()
                await owner.shutdown()
                await router.shutdown()
                throw error
            }

            let received = await observation.value
            #expect(result.text == "fixture reply: \(message)")
            #expect(received.map(\.text).compactMap { $0 }.joined() == "fixture reply: \(message)")
            #expect(received.last?.kind == TurnUpdateKind.completion.rawValue)
            #expect(received.last?.terminal == true)

            // A completed retry must retain the owner's event identity.
            let ownerReplay = try await client.replay(
                timelineID: owner.timelineID, clientTurnID: clientTurnID, providerID: ownerProvider
            )
            let ownerTerminal = try #require(ownerReplay.updates.last { $0.terminal })
            let retryUpdates = try await client.updates(
                for: clientTurnID, timelineID: owner.timelineID, providerID: routerProvider
            )
            let completedRetryCollector = PeerLossUpdateCollector()
            let completedRetryObservation = Task { @MainActor in
                do { for try await update in retryUpdates { completedRetryCollector.received.append(update) } } catch {}
            }
            defer { completedRetryObservation.cancel() }
            let completedRetry = try await client.runRouted(
                message: message, timelineID: owner.timelineID,
                clientTurnID: clientTurnID, routerID: routerProvider
            )
            #expect(completedRetry.replayed)
            let retryDeadline = ContinuousClock.now + .seconds(3)
            while completedRetryCollector.received.last?.terminal != true && ContinuousClock.now < retryDeadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(
                completedRetryCollector.received.last == ownerTerminal,
                "Received \(completedRetryCollector.received), the owner has \(ownerTerminal)."
            )

            let attributedOwners = await session.networkObjects().filter {
                $0.objectType == GnosticObjectType.timeline && $0.objectID == owner.timelineID
            }.map(\.providerID)
            #expect(attributedOwners == [ownerProvider])

            let activeID = "routed-active"
            let activeUpdates = try await client.updates(
                for: activeID, timelineID: owner.timelineID, providerID: routerProvider
            )
            let collector = PeerLossUpdateCollector()
            let activeObservation = Task { @MainActor in
                do { for try await update in activeUpdates { collector.received.append(update) } } catch {}
            }
            defer { activeObservation.cancel() }
            let active = Task { @MainActor in
                try await client.runRouted(
                    message: "[fixture:wait]", timelineID: owner.timelineID,
                    clientTurnID: activeID, routerID: routerProvider
                )
            }
            try await waitForFile(promptStarted, timeout: .seconds(5))
            let retry = Task { @MainActor in
                try await client.runRouted(
                    message: "[fixture:wait]", timelineID: owner.timelineID,
                    clientTurnID: activeID, routerID: routerProvider
                )
            }
            do {
                _ = try await client.runRouted(
                    message: "conflicting prompt", timelineID: owner.timelineID,
                    clientTurnID: activeID, routerID: routerProvider
                )
                Issue.record("A conflicting routed retry succeeded.")
            } catch let error as GnosticTurnClientError {
                #expect(error.reasonCode == "turnConflict")
            }
            // ADR 0021: a distinct Turn on the owner's busy Timeline is rejected before
            // `session/prompt`, with the same structured failure whether it arrives
            // through the router or directly. Neither rejection is queued, and the
            // router publishes no terminal update for a Turn that was never admitted.
            let busyID = "routed-busy"
            let busyUpdates = try await client.updates(
                for: busyID, timelineID: owner.timelineID, providerID: routerProvider
            )
            let busyCollector = PeerLossUpdateCollector()
            let busyObservation = Task { @MainActor in
                do { for try await update in busyUpdates { busyCollector.received.append(update) } } catch {}
            }
            defer { busyObservation.cancel() }
            let routedBusy = await rejectionWithin(.seconds(6)) {
                try await client.runRouted(
                    message: "busy routed", timelineID: owner.timelineID,
                    clientTurnID: busyID, routerID: routerProvider
                )
            }
            let directBusy = await rejectionWithin(.seconds(6)) {
                try await client.run(
                    message: "busy direct", timelineID: owner.timelineID,
                    clientTurnID: "direct-busy", providerID: ownerProvider
                )
            }
            for (label, outcome) in [("routed", routedBusy), ("direct", directBusy)] {
                guard case let .failure(error)? = outcome, let failure = error as? GnosticTurnClientError else {
                    Issue.record("The \(label) distinct Turn was queued instead of rejected: \(String(describing: outcome)).")
                    continue
                }
                guard case let .callFailed(reasonCode, statusCode, retryable, _) = failure else {
                    Issue.record("The \(label) distinct Turn failed in another way: \(failure)")
                    continue
                }
                #expect(reasonCode == "timelineBusy" && statusCode == 409 && retryable, "\(label)")
            }
            try await Task.sleep(for: .milliseconds(300))
            #expect(busyCollector.received.isEmpty, "A busy rejection published updates for a Turn that was not admitted.")

            // Wait past the old relay's one-second fallback terminal deadline.
            try await Task.sleep(for: .milliseconds(1200))
            #expect(!collector.received.contains { $0.terminal }, "A rejected retry terminated the active Turn.")
            #expect(try await client.cancelRouted(
                timelineID: owner.timelineID, clientTurnID: activeID, routerID: routerProvider
            ))
            let cancellationStarted = ContinuousClock.now
            for task in [active, retry] {
                do {
                    _ = try await task.value
                    Issue.record("A cancelled routed Turn completed successfully.")
                } catch let error as GnosticTurnClientError {
                    #expect(error.reasonCode == "turnCancelled")
                }
            }
            #expect(ContinuousClock.now - cancellationStarted < .seconds(5))
            let terminalDeadline = ContinuousClock.now + .seconds(3)
            while collector.received.last?.terminal != true && ContinuousClock.now < terminalDeadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(collector.received.last?.terminal == true)
            #expect(collector.received.last?.reasonCode != "turnConflict")
            let sequences = collector.received.map(\.sequence)
            #expect(Set(sequences).count == sequences.count, "Identical retries duplicated relayed updates.")

            let cancelledReplay = try await client.replay(
                timelineID: owner.timelineID, clientTurnID: activeID, providerID: ownerProvider
            )
            let cancelledTerminal = try #require(cancelledReplay.updates.last { $0.terminal })
            let failedRetryUpdates = try await client.updates(
                for: activeID, timelineID: owner.timelineID, providerID: routerProvider
            )
            let failedRetryCollector = PeerLossUpdateCollector()
            let failedRetryObservation = Task { @MainActor in
                do { for try await update in failedRetryUpdates { failedRetryCollector.received.append(update) } } catch {}
            }
            defer { failedRetryObservation.cancel() }
            do {
                _ = try await client.runRouted(
                    message: "[fixture:wait]", timelineID: owner.timelineID,
                    clientTurnID: activeID, routerID: routerProvider
                )
                Issue.record("A completed cancelled retry succeeded.")
            } catch let error as GnosticTurnClientError {
                #expect(error.reasonCode == "turnCancelled")
            }
            let failedRetryDeadline = ContinuousClock.now + .seconds(3)
            while failedRetryCollector.received.last?.terminal != true && ContinuousClock.now < failedRetryDeadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(failedRetryCollector.received.last == cancelledTerminal)

            let missingTimeline = UUID()
            let missingID = "missing-\(UUID().uuidString.lowercased())"
            let missingUpdates = try await client.updates(
                for: missingID, timelineID: missingTimeline, providerID: routerProvider
            )
            let missingCollector = PeerLossUpdateCollector()
            let missingObservation = Task { @MainActor in
                do {
                    for try await update in missingUpdates { missingCollector.received.append(update) }
                } catch {
                    missingCollector.observationError = error
                }
                missingCollector.streamEnded = true
            }
            defer { missingObservation.cancel() }
            do {
                _ = try await client.runRouted(
                    message: "hello nowhere",
                    timelineID: missingTimeline,
                    clientTurnID: missingID,
                    routerID: routerProvider
                )
                Issue.record("The router accepted a Turn for an owner-less Timeline.")
            } catch let error as GnosticTurnClientError {
                guard case let .callFailed(reasonCode, statusCode, _, _) = error else {
                    Issue.record("Unexpected routed failure: \(error)")
                    await session.stop()
                    await owner.shutdown()
                    await router.shutdown()
                    return
                }
                #expect(reasonCode == "missingTimeline")
                #expect(statusCode == 404)
            }

            let missingDeadline = ContinuousClock.now + .seconds(2)
            while !missingCollector.streamEnded && ContinuousClock.now < missingDeadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            // A router that never reached an owner reports a lost observation, not an update.
            #expect(missingCollector.received.isEmpty)
            #expect((missingCollector.observationError as? GnosticTurnClientError)?.reasonCode == "missingTimeline")

            await session.stop()
        } catch {
            await session.stop()
            await owner.shutdown()
            await router.shutdown()
            throw error
        }

        await owner.shutdown()
        await router.shutdown()
    }

    @Test("router shutdown settles its public remote call without cancelling the owner's Turn")
    @MainActor
    func routerShutdownSettlesRemoteCall() async throws {
        let serveBinary = try #require(ProcessInfo.processInfo.environment["GNOSTIC_SERVE_BINARY"])
        let agentFixture = try #require(ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"])
        let namespace = "router-shutdown-\(UUID().uuidString.lowercased())"
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(namespace, isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let promptStarted = scratch.appendingPathComponent("prompt-started")
        let owner = try await launchNode(
            name: "owner", namespace: namespace, serveBinary: serveBinary,
            agentFixture: agentFixture, scratch: scratch,
            fixtureEnvironment: ["GNOSTIC_ACP_FIXTURE_PROMPT_STARTED_FILE": promptStarted.path]
        )
        let manifest = NodeManifest(
            broker: .test(namespace: namespace),
            node: .init(id: UUID()), ascendants: [], timelines: [], workspaces: []
        )
        let router = try await NodeRuntime(plan: manifest.compileLaunchPlan())
        let session = try GnosticConsumerSession(
            broker: .test(namespace: namespace),
            connectTimeout: .seconds(3), discoverTimeout: .seconds(3)
        )
        do {
            try await router.start()
            try await session.start()
            try await session.discover(timeout: .seconds(3))
            let ownerProvider = try #require(await providerID(for: owner.timelineID, session: session))
            let client = try session.turnClient(timeout: .seconds(3), promptTimeout: .seconds(25))
            let completion = RoutedCallCompletion()
            let request = TurnRequest(
                message: "[fixture:wait]", timelineID: owner.timelineID, clientTurnID: "shutdown-turn"
            )
            let pending = Task { @MainActor in
                do {
                    _ = try await router.turn(request)
                    completion.succeeded = true
                } catch { completion.failed = true }
                completion.finished = true
            }
            defer { pending.cancel() }
            try await waitForFile(promptStarted, timeout: .seconds(8))
            let started = ContinuousClock.now
            await router.shutdown()
            let deadline = ContinuousClock.now + .seconds(2)
            while !completion.finished && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(ContinuousClock.now - started < .seconds(5))
            #expect(completion.finished, "Shutdown left a public routed call pending.")
            #expect(completion.failed)
            #expect(!completion.succeeded)
            let replay = try await client.replay(
                timelineID: owner.timelineID, clientTurnID: "shutdown-turn", providerID: ownerProvider
            )
            #expect(!replay.terminal, "Router shutdown cancelled the owner's admitted Turn.")
            #expect(try await client.cancel(
                timelineID: owner.timelineID, clientTurnID: "shutdown-turn", providerID: ownerProvider
            ))
            pending.cancel()
            await pending.value
        } catch {
            await router.shutdown()
            await session.stop()
            await owner.shutdown()
            throw error
        }
        await session.stop()
        await owner.shutdown()
    }

    @MainActor
    private func providerID(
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

    @Test("abrupt owner loss ends direct and routed Turns without authority transfer", arguments: [false, true])
    @MainActor
    func abruptOwnerLossEndsTurnWithoutAuthorityTransfer(routed: Bool) async throws {
        let serveBinary = try #require(ProcessInfo.processInfo.environment["GNOSTIC_SERVE_BINARY"])
        let agentFixture = try #require(ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"])
        let namespace = "peer-loss-\(UUID().uuidString.lowercased())"
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("gnostic-peer-loss-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        let session = try GnosticConsumerSession(
            broker: .test(namespace: namespace),
            connectTimeout: .seconds(3),
            discoverTimeout: .seconds(3)
        )
        do {
            try await session.start()
        } catch {
            await session.stop()
            throw error
        }

        let survivor = try await launchNode(
            name: "survivor",
            namespace: namespace,
            serveBinary: serveBinary,
            agentFixture: agentFixture,
            scratch: scratch
        )
        let promptStarted = scratch.appendingPathComponent("owner-prompt-started")
        let owner: NodeProcess
        do {
            owner = try await launchNode(
                name: "owner",
                namespace: namespace,
                serveBinary: serveBinary,
                agentFixture: agentFixture,
                scratch: scratch,
                fixtureEnvironment: ["GNOSTIC_ACP_FIXTURE_PROMPT_STARTED_FILE": promptStarted.path]
            )
        } catch {
            await session.stop()
            await survivor.shutdown()
            throw error
        }

        do {
            let advertisementClock = ContinuousClock()
            let advertisementDeadline = advertisementClock.now + .seconds(5)
            var advertised: NetworkCatalogEntry?
            while advertisementClock.now < advertisementDeadline {
                advertised = await session.networkObjects().first {
                    $0.objectType == GnosticObjectType.timeline && $0.objectID == owner.timelineID
                }
                if advertised != nil { break }
                try? await Task.sleep(for: .milliseconds(100))
            }
            let ownerProvider = try #require(advertised?.providerID)
            let routerProvider = try #require(await providerID(for: survivor.timelineID, session: session))
            let observedProvider = routed ? routerProvider : ownerProvider
            // The MQTT broker reports a lost Node at once. On Zenoh, Axoloty does
            // it after about 3 seconds. The lease alone would take 35 seconds or more.
            let detection: Duration = TestBroker.transport == .zenoh ? .seconds(20) : .seconds(8)
            let client = try session.turnClient(timeout: .seconds(3), promptTimeout: detection + .seconds(12))
            let clientTurnID = "peer-loss-turn"
            let updates = try await client.updates(
                for: clientTurnID,
                timelineID: owner.timelineID,
                providerID: observedProvider
            )
            let collector = PeerLossUpdateCollector()
            let observation = Task { @MainActor in
                do {
                    for try await update in updates {
                        collector.received.append(update)
                        if update.terminal { break }
                    }
                } catch {
                    collector.observationError = error
                }
                collector.streamEnded = true
            }
            defer { observation.cancel() }
            let run = Task { @MainActor in
                if routed {
                    return try await client.runRouted(
                        message: "[fixture:wait]", timelineID: owner.timelineID,
                        clientTurnID: clientTurnID, routerID: routerProvider
                    )
                }
                return try await client.run(
                    message: "[fixture:wait]",
                    timelineID: owner.timelineID,
                    clientTurnID: clientTurnID,
                    providerID: ownerProvider
                )
            }

            try await waitForFile(promptStarted, timeout: .seconds(10))
            let clock = ContinuousClock()
            let started = clock.now
            _ = kill(owner.process.processIdentifier, SIGKILL)
            try #require(await waitForProcessExit(owner.process, timeout: .seconds(5)), "Owner did not exit")
            if let fixturePIDURL = owner.fixturePIDURL {
                await stopFixtureProcess(at: fixturePIDURL)
            }

            var runFailure: (any Error)?
            do {
                _ = try await run.value
                Issue.record("The Turn succeeded after its owner was killed.")
            } catch {
                runFailure = error
            }
            let elapsed = clock.now - started
            #expect(elapsed < detection, "The Turn waited \(elapsed) for a dead owner.")
            let failureReason = (runFailure as? GnosticTurnClientError)?.reasonCode
            #expect(
                failureReason == "providerOffline" || failureReason == "transportFailure",
                Comment(rawValue: "Unexpected failure: \(String(describing: runFailure))")
            )

            let observationClock = ContinuousClock()
            let observationDeadline = observationClock.now + .seconds(10)
            while observationClock.now < observationDeadline, !collector.streamEnded {
                try? await Task.sleep(for: .milliseconds(100))
            }
            // Losing the owner is a lost observation, not a Turn end: the stream
            // throws, and it yields no terminal update with a fabricated sequence.
            #expect(collector.streamEnded)
            #expect(collector.received.allSatisfy { !$0.terminal })
            #expect(
                (collector.observationError as? GnosticTurnClientError)?.reasonCode == "providerOffline",
                Comment(rawValue: "Unexpected observation end: \(String(describing: collector.observationError))")
            )

            try await session.discover(timeout: .seconds(2))
            let remaining = await session.networkObjects().filter { $0.objectID == owner.timelineID }
            #expect(remaining.isEmpty, "A surviving peer took authority for the lost Timeline.")
            let survivorTimeline = await session.networkObjects().contains {
                $0.objectType == GnosticObjectType.timeline && $0.objectID == survivor.timelineID
            }
            #expect(survivorTimeline)
        } catch {
            await session.stop()
            await owner.shutdown()
            await survivor.shutdown()
            throw error
        }
        await session.stop()
        await owner.shutdown()
        await survivor.shutdown()
    }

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
                workspaceID: workspaceID, to: timelineID, approved: true, providerID: providerID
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
                approved: true,
                providerID: timelineProviderID
            )
            try #require(await workspaceClient.effectiveStatus(workspaceID: workspaceID) == .available)

            let client = try session.turnClient(timeout: .seconds(3), promptTimeout: .seconds(8))
            let result = try await runTurnApprovingWorkspacePermission(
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
                approved: true,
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

            let first = try await runTurnApprovingWorkspacePermission(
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
            let rejected = try await runTurnApprovingWorkspacePermission(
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
    private func runTurnApprovingWorkspacePermission(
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
        let permissionResponder = Task { () async throws -> Bool in
            var receivedAndAnsweredPermission = false
            for try await update in updates {
                trace.record("\(stagePrefix).update.received", [
                    "clientTurnID": clientTurnID,
                    "sequence": String(update.sequence),
                    "kind": update.kind,
                    "terminal": String(update.terminal),
                    "hasPermissionState": String(update.permissionState != nil),
                    "permissionStatus": update.permissionState?.status ?? "",
                    "reasonCode": update.reasonCode ?? "",
                    "statusCode": update.statusCode.map { String($0) } ?? "",
                ])
                guard let permission = update.permissionState, permission.status == "pending" else { continue }
                trace.record("\(stagePrefix).permission.pending", [
                    "clientTurnID": clientTurnID,
                    "correlationPresent": String(!permission.correlationID.isEmpty),
                ])
                do {
                    try client.respond(
                        to: TurnPermissionResponse(
                            correlationID: permission.correlationID,
                            timelineID: timelineID,
                            clientTurnID: clientTurnID,
                            approved: true
                        ),
                        providerID: providerID
                    )
                } catch {
                    trace.recordFailure(error)
                    throw error
                }
                trace.record("\(stagePrefix).permission.response-published", ["clientTurnID": clientTurnID])
                receivedAndAnsweredPermission = true
            }
            trace.record("\(stagePrefix).updates.finished")
            return receivedAndAnsweredPermission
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
        trace.record("\(stagePrefix).permission-responder.join")
        try #require(try await permissionResponder.value)
        trace.record("\(stagePrefix).permission.required-event-asserted")
        trace.record("\(stagePrefix).completed")
        return result
    }

    @MainActor
    private func runConsumer(namespace: String, nodes: [NodeProcess]) async throws {
        let session = try GnosticConsumerSession(
            broker: .test(namespace: namespace),
            connectTimeout: .seconds(3),
            discoverTimeout: .seconds(3)
        )
        do {
            try await session.start()
            let client = try session.turnClient(timeout: .seconds(3), promptTimeout: .seconds(8))

            for node in nodes {
                let message = "hello \(node.name)"
                let clientTurnID = "turn-\(node.name)"
                let updates = try await client.updates(for: clientTurnID, timelineID: node.timelineID)
                let observation = Task {
                    var received: [TurnUpdate] = []
                    do {
                        for try await update in updates {
                            received.append(update)
                            if update.terminal { break }
                        }
                    } catch {
                        // A lost observation leaves `received` without its terminal
                        // update, which the assertions below report.
                    }
                    return received
                }

                do {
                    let result = try await client.run(
                        message: message,
                        timelineID: node.timelineID,
                        clientTurnID: clientTurnID
                    )
                    let received = await withTaskCancellationHandler {
                        await observation.value
                    } onCancel: {
                        observation.cancel()
                    }

                    #expect(result.text == "fixture reply: \(message)")
                    #expect(received.map(\.text).compactMap { $0 }.joined() == "fixture reply: \(message)")
                    #expect(received.last?.kind == TurnUpdateKind.completion.rawValue)
                    #expect(received.last?.terminal == true)
                } catch {
                    observation.cancel()
                    await session.stop()
                    _ = await observation.value
                    throw error
                }
            }
            await session.stop()
        } catch {
            await session.stop()
            throw error
        }
    }

    @MainActor
    private func launchNode(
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
            manifest.ascendants[0].backend.settings["command"] = .string("node")
            manifest.ascendants[0].backend.settings["args"] = .string(try jsonString([agentFixture]))
            manifest.ascendants[0].backend.settings["env"] = .string(try jsonString(fixtureEnvironment))
            if let requestedTimelineID {
                manifest.timelines[0].id = requestedTimelineID
                manifest.ascendants[0].defaultTimelineID = requestedTimelineID
            }
            for index in 0..<additionalRuntimeCount {
                let runtimeID = UUID()
                let additionalTimelineID = UUID()
                let state = configDirectory.appendingPathComponent("fixture-sessions-\(index).json")
                let backend = AscendantBackendConfiguration(
                    kind: manifest.ascendants[0].backend.kind,
                    settings: [
                        "command": .string("node"),
                        "args": .string(try jsonString([agentFixture])),
                        "env": .string(try jsonString(["GNOSTIC_ACP_FIXTURE_STATE": state.path])),
                    ]
                )
                manifest.ascendants.append(.init(
                    id: runtimeID,
                    name: "Additional Runtime \(index)",
                    defaultTimelineID: additionalTimelineID,
                    kind: manifest.ascendants[0].kind,
                    backend: backend
                ))
                manifest.timelines.append(.init(
                    id: additionalTimelineID,
                    title: "Additional Timeline \(index)",
                    operatingAscendantID: runtimeID
                ))
            }
            for (runtime, count) in zip(manifest.ascendants, diagnosticTimelineCounts) {
                for index in 1..<count {
                    manifest.timelines.append(.init(
                        id: UUID(),
                        title: String(repeating: #"escaped "title" "#, count: 6) + "\(index)",
                        operatingAscendantID: runtime.id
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
            runtimeID: manifest.ascendants[0].id,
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
    private func launchWorkspaceNode(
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
            manifest.ascendants[0].backend.settings["command"] = .string("node")
            manifest.ascendants[0].backend.settings["args"] = .string(try jsonString([agentFixture]))
            manifest.ascendants[0].backend.settings["env"] = .string(try jsonString(fixtureEnvironment))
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
private func waitForProcessExit(_ process: Process, timeout: Duration) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while process.isRunning, ContinuousClock.now < deadline, !Task.isCancelled {
        try? await Task.sleep(for: .milliseconds(20))
    }
    return !process.isRunning
}

@MainActor
private struct NodeProcess {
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
private struct WorkspaceNodeProcess {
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

@MainActor
private final class PeerLossUpdateCollector {
    var received: [TurnUpdate] = []
    /// The error that ended the stream, when observation was lost.
    var observationError: (any Error)?
    var streamEnded = false
}

/// Runs `operation` and reports its result, or `nil` when it has not settled
/// within `timeout`. A regression that queues the Turn then fails fast instead
/// of waiting for the call's own multi-second deadline.
@MainActor
private func rejectionWithin(
    _ timeout: Duration,
    _ operation: @escaping @MainActor () async throws -> TurnResult
) async -> Result<TurnResult, any Error>? {
    let box = RejectionOutcomeBox()
    let task = Task { @MainActor in
        do { box.outcome = .success(try await operation()) } catch { box.outcome = .failure(error) }
    }
    let deadline = ContinuousClock.now + timeout
    while box.outcome == nil && ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(20))
    }
    if box.outcome == nil { task.cancel() }
    return box.outcome
}

@MainActor
private final class RejectionOutcomeBox {
    var outcome: Result<TurnResult, any Error>?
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

private func waitForFile(_ url: URL, timeout: Duration) async throws {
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
private func stopFixtureProcess(at pidURL: URL) async {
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

private enum TwoNodeIntegrationError: Error {
    case nodeFailedToStart(String)
    case thirdPeerInvocationSucceeded
}

@MainActor
private final class RoutedCallCompletion {
    var finished = false
    var failed = false
    var succeeded = false
}
