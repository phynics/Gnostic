// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticClient
import GnosticCore
import GnosticProtocol
import Testing


#if os(Linux)
import Glibc
#else
import Darwin
#endif

extension TwoNodeMQTTIntegrationTests {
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
            } catch let error as GnosticClientError {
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
                guard case let .failure(error)? = outcome, let failure = error as? GnosticClientError else {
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
                } catch let error as GnosticClientError {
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
            } catch let error as GnosticClientError {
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
            } catch let error as GnosticClientError {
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
            #expect((missingCollector.observationError as? GnosticClientError)?.reasonCode == "missingTimeline")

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
            node: .init(id: UUID()), runtimeInstances: [], timelines: [], workspaces: []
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
            let failureReason = (runFailure as? GnosticClientError)?.reasonCode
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
                (collector.observationError as? GnosticClientError)?.reasonCode == "providerOffline",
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

@MainActor
private final class RoutedCallCompletion {
    var finished = false
    var failed = false
    var succeeded = false
}
