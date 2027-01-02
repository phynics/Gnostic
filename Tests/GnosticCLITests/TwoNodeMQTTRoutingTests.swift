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

    @Test("a Turn for a Timeline of another Node is refused")
    @MainActor
    func turnForATimelineOfAnotherNodeIsRefused() async throws {
        let serveBinary = try #require(ProcessInfo.processInfo.environment["GNOSTIC_SERVE_BINARY"])
        let agentFixture = try #require(ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"])
        let namespace = "other-node-turn-\(UUID().uuidString.lowercased())"
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(namespace, isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let prompts = scratch.appendingPathComponent("owner-prompts")
        let promptStarted = scratch.appendingPathComponent("owner-prompt-started")

        let first = try await launchNode(
            name: "first", namespace: namespace, serveBinary: serveBinary,
            agentFixture: agentFixture, scratch: scratch
        )
        let second: NodeProcess
        do {
            second = try await launchNode(
                name: "second", namespace: namespace, serveBinary: serveBinary,
                agentFixture: agentFixture, scratch: scratch,
                fixtureEnvironment: [
                    "GNOSTIC_ACP_FIXTURE_PROMPT_REQUEST_FILE": prompts.path,
                    "GNOSTIC_ACP_FIXTURE_PROMPT_STARTED_FILE": promptStarted.path,
                ]
            )
        } catch {
            await first.shutdown()
            throw error
        }

        let session = try GnosticConsumerSession(
            broker: .test(namespace: namespace),
            connectTimeout: .seconds(3), discoverTimeout: .seconds(3)
        )
        // A 0.7.0 client calls only the owner, so the peer sends the wire operations.
        let peer = try TestBroker.makeManager(name: "raw-peer", namespace: namespace)
        do {
            try await session.start()
            try await session.discover(timeout: .seconds(3))
            try await peer.startAndWaitUntilReady()
            let firstProvider = try #require(await providerID(for: first.timelineID, session: session))
            let secondProvider = try #require(await providerID(for: second.timelineID, session: session))
            func send<Request: Encodable>(_ operation: String, _ request: Request) async throws -> String {
                try await peer.call(
                    operation: operation,
                    parameters: String(decoding: JSONEncoder().encode(request), as: UTF8.self),
                    context: .provider(firstProvider), answeredBy: firstProvider, timeout: .seconds(20)
                ).result
            }

            do {
                _ = try await send(TurnProvider.turnOperation, TurnRequest(
                    message: "hello other node", timelineID: second.timelineID, clientTurnID: "refused-turn"
                ))
                Issue.record("A Node ran a Turn for a Timeline of another Node.")
            } catch let failure as RemoteCallFailure {
                let error = try JSONDecoder().decode(GnosticProtocolFailure.self, from: Data(failure.message.utf8))
                #expect(error.reasonCode == "missingTimeline")
                #expect(error.statusCode == 404)
            }
            #expect(!FileManager.default.fileExists(atPath: prompts.path), "The owner started a Turn.")

            // A cancel does not reach the other Node either.
            let client = try session.turnClient(timeout: .seconds(3), promptTimeout: .seconds(25))
            let active = Task { @MainActor in
                try await client.run(
                    message: "[fixture:wait]", timelineID: second.timelineID,
                    clientTurnID: "owner-turn", providerID: secondProvider
                )
            }
            defer { active.cancel() }
            try await waitForFile(promptStarted, timeout: .seconds(10))
            let answer = try await send(TurnProvider.cancelOperation, TurnCancellationRequest(
                timelineID: second.timelineID, clientTurnID: "owner-turn"
            ))
            #expect(try JSONDecoder().decode(TurnCancellationResult.self, from: Data(answer.utf8)).cancelled == false)
            #expect(try await client.cancel(
                timelineID: second.timelineID, clientTurnID: "owner-turn", providerID: secondProvider
            ), "The owner's Turn was no longer active.")
            _ = await active.result
        } catch {
            peer.stop()
            await session.stop()
            await second.shutdown()
            await first.shutdown()
            throw error
        }
        peer.stop()
        await session.stop()
        await second.shutdown()
        await first.shutdown()
    }

    @Test("a direct Turn keeps its identity across retries, a busy rejection and a cancel")
    @MainActor
    func directTurnKeepsItsIdentity() async throws {
        let serveBinary = try #require(ProcessInfo.processInfo.environment["GNOSTIC_SERVE_BINARY"])
        let agentFixture = try #require(ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"])
        let namespace = "direct-identity-\(UUID().uuidString.lowercased())"
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(namespace, isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        let promptStarted = scratch.appendingPathComponent("prompt-started")
        let owner = try await launchNode(
            name: "owner", namespace: namespace, serveBinary: serveBinary,
            agentFixture: agentFixture, scratch: scratch,
            fixtureEnvironment: ["GNOSTIC_ACP_FIXTURE_PROMPT_STARTED_FILE": promptStarted.path]
        )
        let session = try GnosticConsumerSession(
            broker: .test(namespace: namespace),
            connectTimeout: .seconds(3),
            discoverTimeout: .seconds(3)
        )
        do {
            try await session.start()
            try await session.discover(timeout: .seconds(3))
            let ownerProvider = try #require(
                await providerID(for: owner.timelineID, session: session),
                "The owner Node did not advertise its Timeline."
            )
            let client = try session.turnClient(timeout: .seconds(3), promptTimeout: .seconds(25))

            let completedID = "direct-completed"
            let completed = try await client.run(
                message: "hello direct", timelineID: owner.timelineID,
                clientTurnID: completedID, providerID: ownerProvider
            )
            #expect(completed.text == "fixture reply: hello direct")
            let completedRetry = try await client.run(
                message: "hello direct", timelineID: owner.timelineID,
                clientTurnID: completedID, providerID: ownerProvider
            )
            #expect(completedRetry.replayed)
            #expect(completedRetry.text == completed.text)

            let activeID = "direct-active"
            let activeUpdates = try await client.updates(
                for: activeID, timelineID: owner.timelineID, providerID: ownerProvider
            )
            let collector = PeerLossUpdateCollector()
            let activeObservation = Task { @MainActor in
                do { for try await update in activeUpdates { collector.received.append(update) } } catch {}
            }
            defer { activeObservation.cancel() }
            func runActive() async throws -> TurnResult {
                try await client.run(
                    message: "[fixture:wait]", timelineID: owner.timelineID,
                    clientTurnID: activeID, providerID: ownerProvider
                )
            }
            let active = Task { @MainActor in try await runActive() }
            try await waitForFile(promptStarted, timeout: .seconds(5))
            let retry = Task { @MainActor in try await runActive() }
            do {
                _ = try await client.run(
                    message: "conflicting prompt", timelineID: owner.timelineID,
                    clientTurnID: activeID, providerID: ownerProvider
                )
                Issue.record("A conflicting retry succeeded.")
            } catch let error as GnosticClientError {
                #expect(error.reasonCode == "turnConflict")
            }
            // ADR 0021: a distinct Turn on the owner's busy Timeline is rejected before
            // `session/prompt`. It is not queued, and the owner publishes no update
            // for a Turn that was never admitted.
            let busyID = "direct-busy"
            let busyUpdates = try await client.updates(
                for: busyID, timelineID: owner.timelineID, providerID: ownerProvider
            )
            let busyCollector = PeerLossUpdateCollector()
            let busyObservation = Task { @MainActor in
                do { for try await update in busyUpdates { busyCollector.received.append(update) } } catch {}
            }
            defer { busyObservation.cancel() }
            let busy = await rejectionWithin(.seconds(6)) {
                try await client.run(
                    message: "busy direct", timelineID: owner.timelineID,
                    clientTurnID: busyID, providerID: ownerProvider
                )
            }
            if case let .failure(error)? = busy, let failure = error as? GnosticClientError,
               case let .callFailed(reasonCode, statusCode, retryable, _) = failure {
                #expect(reasonCode == "timelineBusy" && statusCode == 409 && retryable)
            } else {
                Issue.record("The distinct Turn was not rejected as busy: \(String(describing: busy)).")
            }
            try await Task.sleep(for: .milliseconds(300))
            #expect(busyCollector.received.isEmpty, "A busy rejection published updates for a Turn that was not admitted.")
            #expect(!collector.received.contains { $0.terminal }, "A rejected retry terminated the active Turn.")

            #expect(try await client.cancel(
                timelineID: owner.timelineID, clientTurnID: activeID, providerID: ownerProvider
            ))
            let cancellationStarted = ContinuousClock.now
            for task in [active, retry] {
                do {
                    _ = try await task.value
                    Issue.record("A cancelled Turn completed successfully.")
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
            #expect(Set(sequences).count == sequences.count, "Identical retries duplicated updates.")

            let cancelledReplay = try await client.replay(
                timelineID: owner.timelineID, clientTurnID: activeID, providerID: ownerProvider
            )
            let cancelledTerminal = try #require(cancelledReplay.updates.last { $0.terminal })
            #expect(cancelledTerminal == collector.received.last)
            do {
                _ = try await runActive()
                Issue.record("A completed cancelled retry succeeded.")
            } catch let error as GnosticClientError {
                #expect(error.reasonCode == "turnCancelled")
            }
        } catch {
            await session.stop()
            await owner.shutdown()
            throw error
        }
        await session.stop()
        await owner.shutdown()
    }

    @Test("abrupt owner loss ends a Turn without authority transfer")
    @MainActor
    func abruptOwnerLossEndsTurnWithoutAuthorityTransfer() async throws {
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
            // The MQTT broker reports a lost Node at once. On Zenoh, Axoloty does
            // it after about 3 seconds. The lease alone would take 35 seconds or more.
            let detection: Duration = TestBroker.transport == .zenoh ? .seconds(20) : .seconds(8)
            let client = try session.turnClient(timeout: .seconds(3), promptTimeout: detection + .seconds(12))
            let clientTurnID = "peer-loss-turn"
            let updates = try await client.updates(
                for: clientTurnID,
                timelineID: owner.timelineID,
                providerID: ownerProvider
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
                try await client.run(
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
