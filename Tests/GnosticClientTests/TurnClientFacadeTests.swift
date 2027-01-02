// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticClient
import GnosticCore
import Testing

// Consumer-facing tests for the public turn client. This file must compile
// against the public GnosticCore API alone: it deliberately avoids testable
// imports, so passing here proves that an external consumer can run a Turn,
// stream its updates, replay it, and answer a real mediated permission request
// over a consumer session without the CLI module or internal access.
//
// The "provider" below is a raw Axoloty host that advertises a Timeline and its
// Runtime instance and registers scripted call handlers. It is not a Gnostic Node; the
// serve-side permission path is the production
// ``PermissionCoordinator`` plus ``PermissionProvider``. The
// consumer never advertises. Test-only internal scaffolding lives in
// `TurnClientFacadeServeBridge.swift`.

@Suite("Public turn client", .timeLimit(.minutes(1)))
@MainActor
struct TurnClientFacadeTests {
    private let host = "127.0.0.1"
    private let port = 1883

    @Test("consumer runs, streams, replays, and answers a mediated permission")
    func runsStreamsReplaysAndAnswersPermissions() async throws {
        let namespace = namespaced("turn")
        let provider = try await startProvider(namespace: namespace)
        defer { provider.manager.stop() }
        let providerID = provider.providerID
        let timelineID = provider.timelineID
        let clientTurnID = "turn-1"

        let store = TurnUpdateStore()
        let coordinator = PermissionCoordinator(updates: store)
        let permissionProvider = PermissionProvider(coordinator: coordinator)
        let responseObserver = try await permissionProvider.observeResponses(
            on: provider.manager,
            providerID: providerID
        )
        defer { responseObserver.cancel() }

        let updateBridge = TurnClientFacadeServeBridge.forwardUpdates(
            from: store,
            to: provider.manager
        )
        defer { updateBridge.cancel() }

        let scripted = [
            TurnUpdate(sequence: 1, kind: .assistantText, text: "Hel"),
            TurnUpdate(sequence: 2, kind: .assistantText, text: "lo"),
        ]

        let turnRegistration = try await provider.manager.registerCallHandler(
            operation: TurnProvider.turnOperation
        ) { snapshot in
            guard let parameters = snapshot.parameters,
                  let request = try? JSONDecoder().decode(
                      TurnRequest.self,
                      from: Data(parameters.utf8)
                  ),
                  let requestTurnID = request.clientTurnID else {
                return .failure(code: 400, message: "Invalid test turn request")
            }
            for update in scripted {
                _ = try? await store.append(
                    timelineID: request.timelineID,
                    clientTurnID: requestTurnID,
                    kind: update.kind,
                    text: update.text,
                    terminal: update.terminal
                )
            }
            let decision = await coordinator.requestApproval(for: BackendPermissionRequest(
                timelineID: request.timelineID,
                clientTurnID: requestTurnID,
                toolCallID: "tool-1",
                title: "Run the tool"
            ))
            guard decision.isApproved else {
                return .failure(
                    code: 403,
                    message: GnosticProtocol.failureMessage(
                        reasonCode: "permissionDenied",
                        message: "The permission request was denied.",
                        statusCode: 403
                    )
                )
            }
            _ = try? await store.append(
                timelineID: request.timelineID,
                clientTurnID: requestTurnID,
                kind: TurnUpdateKind.completion.rawValue,
                text: "Hello",
                terminal: true
            )
            try? await store.finish(timelineID: request.timelineID, clientTurnID: requestTurnID)
            guard let result = try? GnosticWirePayload.encode(
                TurnResult(clientTurnID: requestTurnID, text: "Hello"),
                context: "test turn result"
            ) else {
                return .failure(code: 500, message: "Could not encode test turn result")
            }
            return .success(result: String(decoding: result, as: UTF8.self))
        }
        defer { turnRegistration.cancel() }

        let replayRegistration = try await provider.manager.registerCallHandler(
            operation: TurnProvider.replayOperation
        ) { _ in
            guard let replay = try? GnosticWirePayload.encode(
                TurnReplay(updates: scripted, compacted: false, terminal: true),
                context: "test replay result"
            ) else {
                return .failure(code: 500, message: "Could not encode test replay result")
            }
            return .success(result: String(decoding: replay, as: UTF8.self))
        }
        defer { replayRegistration.cancel() }

        try await withSession(broker: .init(host: host, port: port, namespace: namespace, transport: .mqtt)) { session in
            try await session.discover()
            let client = try session.turnClient(timeout: .seconds(1), promptTimeout: .seconds(3))
            let updates = try await client.updates(
                for: clientTurnID,
                timelineID: timelineID,
                providerID: providerID
            )
            let runTask = Task {
                try await client.run(
                    message: "hi",
                    timelineID: timelineID,
                    clientTurnID: clientTurnID,
                    providerID: providerID
                )
            }

            let collector = Task { @MainActor in
                var kinds: [String] = []
                var observed: TurnPermissionState?
                for try await update in updates {
                    kinds.append(update.kind)
                    if let permission = update.permissionState, permission.permissionStatus == .pending {
                        observed = permission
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
                }
                return CollectedRoundTrip(kinds: kinds, permission: observed)
            }
            let outcome = await firstResult(collector, timeout: .seconds(10))
            collector.cancel()
            let roundTrip = try #require(
                outcome,
                "the mediated permission round trip did not complete within the deadline"
            )

            let result = try await runTask.value
            #expect(result.text == "Hello")
            #expect(roundTrip.kinds.first == TurnUpdateKind.assistantText.rawValue)
            #expect(roundTrip.kinds.contains(TurnUpdateKind.permissionState.rawValue))
            #expect(roundTrip.kinds.last == TurnUpdateKind.completion.rawValue)
            #expect(roundTrip.permission?.title == "Run the tool")
            #expect(roundTrip.permission?.permissionStatus == .pending)

            let replay = try await client.replay(
                timelineID: timelineID,
                clientTurnID: clientTurnID,
                message: "hi",
                providerID: providerID
            )
            #expect(replay.updates.count == scripted.count)
            #expect(replay.terminal)
        }
    }

    @Test("an answer reports that it was accepted, and a later one that the request is gone")
    func answerReportsAcceptedAndLate() async throws {
        try await withPendingPermission("answer") { client, pending in
            let first = try await client.answer(pending.allow, providerID: pending.providerID)
            // Stops here when no answer arrived, and does not wait for one.
            try #require(first == .accepted)
            #expect(await pending.decision.value == .approved)
            let late = try await client.answer(pending.allow, providerID: pending.providerID)
            #expect(late == .noLongerPending)
        }
    }

    @Test("a second client with the same choice learns that the request is gone")
    func secondClientWithTheSameChoiceIsLate() async throws {
        try await withPendingPermission("second") { client, pending in
            try await withSession(broker: .init(host: host, port: port, namespace: pending.namespace, transport: .mqtt)) { other in
                try await other.discover()
                let second = try other.turnClient(timeout: .seconds(2), promptTimeout: .seconds(3))
                let first = try await client.answer(pending.allow)
                let late = try await second.answer(pending.allow)
                #expect(first == .accepted)
                #expect(late == .noLongerPending)
            }
        }
    }

    @Test("a decision that cannot be recorded is an error, not a late answer", arguments: [nil, "clientCancelled"])
    func answerReportsAFailedJournalWrite(unavailableReason: String?) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let journals = TimelineJournalStore(directoryURL: directory)
        let coordinator = PermissionCoordinator(updates: TurnUpdateStore(timelineJournals: journals))
        try await withPendingPermission("journal", coordinator: coordinator) { client, pending in
            // The journal holds another decision, so it refuses this one.
            try await TimelineJournalRecorder(journals: journals).appendPermissionDecision(
                timelineID: pending.allow.timelineID, clientTurnID: pending.allow.clientTurnID,
                correlationID: pending.allow.correlationID, decision: "denied", approved: false
            )
            let answer = TurnPermissionResponse(
                correlationID: pending.allow.correlationID, timelineID: pending.allow.timelineID,
                clientTurnID: pending.allow.clientTurnID, approved: unavailableReason == nil,
                unavailableReason: unavailableReason
            )
            await expectCallFailure("journalUnavailable", status: 503) { try await client.answer(answer) }
        }
    }

    @Test("an unknown option is an error that leaves the request open")
    func answerReportsAnUnknownOption() async throws {
        let options = [BackendPermissionOption(optionID: "allow-once", name: "Allow once", kind: "allow_once")]
        try await withPendingPermission("option", options: options) { client, pending in
            let unknown = TurnPermissionResponse(
                correlationID: pending.allow.correlationID, timelineID: pending.allow.timelineID,
                clientTurnID: pending.allow.clientTurnID, approved: true, selectedOptionID: "allow-forever"
            )
            await expectCallFailure("permissionOptionUnknown", status: 400) { try await client.answer(unknown) }
            let next = try await client.answer(pending.allow)
            #expect(next == .accepted)
        }
    }

    @Test("a yes that matches no one-time option is not reported as accepted")
    func answerReportsARequiredOption() async throws {
        let options = [BackendPermissionOption(optionID: "allow-always", name: "Always allow", kind: "allow_always")]
        try await withPendingPermission("required", options: options) { client, pending in
            await expectCallFailure("permissionOptionRequired", status: 409) { try await client.answer(pending.allow) }
            #expect(await pending.decision.value == .unavailable(reason: "permissionOptionRequired"))
        }
    }

    @Test("an answer to a Node that stopped is an error")
    func answerReportsAStoppedNode() async throws {
        try await withPendingPermission("stopped") { client, pending in
            await pending.coordinator.denyAll(reason: .connectionLost)
            await expectCallFailure("permissionMediationStopped", status: 503) { try await client.answer(pending.allow) }
        }
    }

    @Test(
        "a Node that stops while it takes the answer records it once and leaves the result unknown",
        arguments: TurnClientFacadeServeBridge.StopPoint.allCases, [nil, "clientCancelled"]
    )
    func answerReportsAStopDuringTheAnswerAsUnknown(
        point: TurnClientFacadeServeBridge.StopPoint, unavailableReason: String?
    ) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let journals = TimelineJournalStore(directoryURL: directory)
        let coordinator = TurnClientFacadeServeBridge.coordinator(stoppingAt: point, journals: journals)
        try await withPendingPermission("stopping", coordinator: coordinator) { client, pending in
            let result = try await client.answer(TurnPermissionResponse(
                correlationID: pending.allow.correlationID, timelineID: pending.allow.timelineID,
                clientTurnID: pending.allow.clientTurnID, approved: unavailableReason == nil,
                unavailableReason: unavailableReason
            ))
            #expect(result == .unknown)
            // The Turn never gets an approval from the stopped Node.
            #expect(await pending.decision.value == .unavailable(reason: unavailableReason ?? "permissionMediationStopped"))
            let recorded = try await TurnClientFacadeServeBridge.decisions(
                of: pending.allow.correlationID, timelineID: pending.allow.timelineID, in: journals
            )
            #expect(recorded == [unavailableReason == nil ? "approved" : "unavailable"])
        }
    }

    @Test("an answer without a decision is accepted by a Node that confirms the record")
    func answerWithoutADecisionIsAccepted() async throws {
        try await withPendingPermission("no-decision") { client, pending in
            let result = try await client.answer(TurnPermissionResponse(
                correlationID: pending.allow.correlationID, timelineID: pending.allow.timelineID,
                clientTurnID: pending.allow.clientTurnID, approved: false, unavailableReason: "clientCancelled"
            ))
            #expect(result == .accepted)
            #expect(await pending.decision.value == .unavailable(reason: "clientCancelled"))
        }
    }

    /// The replies of `PermissionProvider` in 0.6.0, which the client reads as it
    /// reads any reply.
    @Test(
        "the replies of a 0.6.0 Node read as accepted or unknown",
        arguments: [true, false], [nil, "clientCancelled"]
    )
    func answerReadsA060Node(accepted: Bool, unavailableReason: String?) async throws {
        let recorded = try String(
            contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Fixtures/Wire/0.6.0/permission.respond.response.json"),
            encoding: .utf8
        )
        let reply: CallHandlerResult = accepted ? .success(result: recorded) : .failure(
            code: 409,
            message: GnosticProtocol.failureMessage(
                reasonCode: "permissionCorrelationStale", message: "Permission correlation is stale or mismatched",
                statusCode: 409
            )
        )
        let calls = CallCounter()
        try await withScriptedNode("release060", reply: { await calls.count(); return reply }) { client, answer in
            let result = try await client.answer(TurnPermissionResponse(
                correlationID: answer.correlationID, timelineID: answer.timelineID, clientTurnID: answer.clientTurnID,
                approved: unavailableReason == nil, unavailableReason: unavailableReason
            ))
            // A 0.6.0 Node accepts an answer without a decision also when it
            // could not record it.
            #expect(result == (accepted && unavailableReason == nil ? .accepted : .unknown))
            #expect(await calls.value == 1)
        }
    }

    @Test("a reply without a compatible protocol major is unknown", arguments: [
        #"{"accepted":true,"recorded":true}"#, #"{"protocolMajor":2,"accepted":true,"recorded":true}"#,
    ])
    func answerReadsAnIncompatibleReplyAsUnknown(reply: String) async throws {
        try await withScriptedNode("major", reply: { .success(result: reply) }) { client, answer in
            let result = try await client.answer(answer)
            #expect(result == .unknown)
        }
    }

    @Test("a lost reply leaves the result unknown, and the answer is sent once")
    func answerReportsALostReplyAsUnknown() async throws {
        let calls = CallCounter()
        try await withScriptedNode("lost", reply: {
            await calls.count()
            try? await Task.sleep(for: .seconds(4))
            return .failure(code: 500, message: "Too late")
        }) { client, answer in
            let result = try await client.answer(answer)
            #expect(result == .unknown)
            #expect(await calls.value == 1)
        }
    }

    @Test("an evicted owner never advances the replay cursor past a real update")
    func evictionDoesNotAdvanceReplayCursor() async throws {
        let namespace = namespaced("eviction-cursor")
        let timelineID = UUID()
        let runtimeInstanceID = UUID()
        let clientTurnID = "evict-1"

        // Axoloty delivers an identity deadvertisement only to a consumer that
        // observed the advertisement, so the session is live before the owner
        // advertises.
        try await withSession(broker: .init(host: host, port: port, namespace: namespace, transport: .mqtt)) { session in
            let owner = try await startProvider(
                namespace: namespace,
                name: "gnostic-turn-owner",
                runtimeInstanceID: runtimeInstanceID,
                timelineID: timelineID
            )
            defer { owner.manager.stop() }
            try await session.discover()

            let store = TurnUpdateStore()
            let bridge = TurnClientFacadeServeBridge.forwardUpdates(from: store, to: owner.manager)
            defer { bridge.cancel() }

            let client = try session.turnClient(timeout: .seconds(2), promptTimeout: .seconds(3))
            let updates = try await client.updates(
                for: clientTurnID,
                timelineID: timelineID,
                providerID: owner.providerID
            )
            let observed = ObservedUpdates()
            let collector = Task { @MainActor in
                do {
                    for try await update in updates { observed.received.append(update) }
                } catch {
                    observed.observationError = error
                }
                observed.streamEnded = true
            }
            defer { collector.cancel() }

            for text in ["one", "two"] {
                _ = try? await store.append(
                    timelineID: timelineID,
                    clientTurnID: clientTurnID,
                    kind: TurnUpdateKind.assistantText.rawValue,
                    text: text,
                    terminal: false
                )
            }
            let live = ContinuousClock().now + .seconds(5)
            while observed.received.count < 2, ContinuousClock().now < live {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(observed.received.map(\.sequence) == [1, 2])

            // The owner leaves; the catalog evicts it and the stream ends.
            owner.manager.stop()
            let streamDeadline = ContinuousClock().now + .seconds(10)
            while !observed.streamEnded, ContinuousClock().now < streamDeadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            // Losing the owner is a lost observation, not a Turn end: the stream
            // throws and yields no update with a fabricated sequence.
            #expect(observed.streamEnded)
            #expect(observed.received.allSatisfy { !$0.terminal })
            #expect(
                observed.observationError as? GnosticClientError
                    == .callFailed(reasonCode: "providerOffline", statusCode: 503, retryable: true)
            )
            let cursor = observed.received.map(\.sequence).max() ?? 0
            #expect(cursor == 2)

            // The Turn went on: update 3 is real and a successor serves it.
            let scripted = [
                TurnUpdate(sequence: 1, kind: .assistantText, text: "one"),
                TurnUpdate(sequence: 2, kind: .assistantText, text: "two"),
                TurnUpdate(sequence: 3, kind: .completion, text: "onetwo", terminal: true),
            ]
            let successor = try await startProvider(
                namespace: namespace,
                name: "gnostic-turn-successor",
                runtimeInstanceID: runtimeInstanceID,
                timelineID: timelineID
            )
            defer { successor.manager.stop() }
            let replayRegistration = try await successor.manager.registerCallHandler(
                operation: TurnProvider.replayOperation
            ) { snapshot in
                guard let parameters = snapshot.parameters,
                      let request = try? JSONDecoder().decode(
                          TurnReplayRequest.self,
                          from: Data(parameters.utf8)
                      ),
                      let replay = try? GnosticWirePayload.encode(
                          TurnReplay(
                              updates: scripted.filter { $0.sequence > request.afterSequence },
                              compacted: false,
                              terminal: true
                          ),
                          context: "test replay result"
                      ) else {
                    return .failure(code: 400, message: "Invalid test replay request")
                }
                return .success(result: String(decoding: replay, as: UTF8.self))
            }
            defer { replayRegistration.cancel() }
            try await session.discover()

            let replay = try await client.replay(
                timelineID: timelineID,
                clientTurnID: clientTurnID,
                afterSequence: cursor,
                providerID: successor.providerID
            )
            #expect(
                replay.updates.map(\.sequence) == [3],
                "replay from the saved cursor \(cursor) skipped a real update"
            )
        }
    }

    @Test("an update with sequence 0 ends a live stream with an error")
    func updateWithSequenceZeroEndsTheStream() async throws {
        let namespace = namespaced("lost-observation")
        let provider = try await startProvider(namespace: namespace)
        defer { provider.manager.stop() }

        try await withSession(broker: .init(host: host, port: port, namespace: namespace, transport: .mqtt)) { session in
            try await session.discover()
            let client = try session.turnClient(timeout: .seconds(2), promptTimeout: .seconds(3))
            let updates = try await client.updates(
                for: "lost", timelineID: provider.timelineID, providerID: provider.providerID
            )
            // A 0.6.0 Node that routes a Turn sends this when it loses the owner.
            let lost = TurnUpdate(
                sequence: 0, kind: .error, text: "The remote Turn failed.", terminal: true,
                reasonCode: "providerOffline", statusCode: 503, retryable: true
            )
            for update in [TurnUpdate(sequence: 1, kind: .assistantText, text: "one"), lost] {
                let event = TurnUpdateStore.Event(timelineID: provider.timelineID, clientTurnID: "lost", update: update)
                provider.manager.publishChannel(try TurnProvider.updateEvent(event))
            }
            var received: [Int] = []
            await #expect(throws: GnosticClientError.callFailed(reasonCode: "providerOffline", statusCode: 503, retryable: true)) {
                for try await update in updates { received.append(update.sequence) }
            }
            #expect(received == [1])
        }
    }

    @Test("the loss of an unadvertised Timeline's owner ends a stream that named no provider")
    func lossOfAnUnadvertisedOwnerEndsTheStream() async throws {
        let namespace = namespaced("hidden-owner-loss")
        try await withSession(broker: .init(host: host, port: port, namespace: namespace, transport: .mqtt)) { session in
            // The Node advertises its Runtime instance, and only answers for the Timeline.
            let owner = try await startProvider(namespace: namespace, advertisesTimeline: false)
            defer { owner.manager.stop() }
            let timelineID = owner.timelineID, runtimeInstanceID = owner.runtimeInstanceID
            let status = try await owner.manager.registerCallHandler(
                operation: TimelineStatusProvider.statusOperation, context: owner.manager.identity
            ) { _ in
                let status = TimelineStatus(
                    timelineID: timelineID, title: "Hidden", attachedWorkspaceIDs: [], isArchived: false,
                    runtimeInstanceID: runtimeInstanceID
                )
                return .success(result: String(decoding: try JSONEncoder().encode(status), as: UTF8.self))
            }
            defer { status.cancel() }
            try await session.discover()
            #expect(await session.networkObjects().contains { $0.objectID == timelineID } == false)

            let client = try session.turnClient(timeout: .seconds(2), promptTimeout: .seconds(3))
            let updates = try await client.updates(for: "hidden-loss", timelineID: timelineID)
            let observed = ObservedUpdates()
            let collector = Task { @MainActor in
                do {
                    for try await update in updates { observed.received.append(update) }
                } catch {
                    observed.observationError = error
                }
                observed.streamEnded = true
            }
            defer { collector.cancel() }

            owner.manager.stop()
            let deadline = ContinuousClock.now + .seconds(10)
            while !observed.streamEnded, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(observed.streamEnded)
            #expect(observed.received.isEmpty)
            #expect(
                observed.observationError as? GnosticClientError
                    == .callFailed(reasonCode: "providerOffline", statusCode: 503, retryable: true)
            )
        }
    }

    @Test("resolves the provider from discovery when none is supplied")
    func resolvesProviderFromDiscovery() async throws {
        let namespace = namespaced("discovery")
        let provider = try await startProvider(namespace: namespace)
        defer { provider.manager.stop() }

        let registration = try await provider.manager.registerCallHandler(
            operation: TurnProvider.turnOperation
        ) { snapshot in
            guard let parameters = snapshot.parameters,
                  let request = try? JSONDecoder().decode(
                      TurnRequest.self,
                      from: Data(parameters.utf8)
                  ),
                  let result = try? GnosticWirePayload.encode(
                      TurnResult(clientTurnID: request.clientTurnID, text: "discovered"),
                      context: "test turn result"
                  ) else {
                return .failure(code: 400, message: "Invalid test turn request")
            }
            return .success(result: String(decoding: result, as: UTF8.self))
        }
        defer { registration.cancel() }

        try await withSession(broker: .init(host: host, port: port, namespace: namespace, transport: .mqtt)) { session in
            let client = try session.turnClient(timeout: .seconds(2), promptTimeout: .seconds(3))
            let result = try await client.run(
                message: "hi",
                timelineID: provider.timelineID,
                clientTurnID: "discovery-1",
                providerID: nil
            )
            #expect(result.text == "discovered")
        }
    }

    @Test("runs a prompt larger than the label budget without truncation")
    func runsLongPromptWithoutTruncation() async throws {
        let namespace = namespaced("long-prompt")
        let provider = try await startProvider(namespace: namespace)
        defer { provider.manager.stop() }

        let registration = try await provider.manager.registerCallHandler(
            operation: TurnProvider.turnOperation
        ) { snapshot in
            guard let parameters = snapshot.parameters,
                  let request = try? JSONDecoder().decode(
                      TurnRequest.self,
                      from: Data(parameters.utf8)
                  ),
                  let result = try? GnosticWirePayload.encode(
                      TurnResult(clientTurnID: request.clientTurnID, text: request.message),
                      context: "test turn result"
                  ) else {
                return .failure(code: 400, message: "Invalid test turn request")
            }
            return .success(result: String(decoding: result, as: UTF8.self))
        }
        defer { registration.cancel() }

        let prompt = String(repeating: "p", count: 300)
        try await withSession(broker: .init(host: host, port: port, namespace: namespace, transport: .mqtt)) { session in
            try await session.discover()
            let client = try session.turnClient(timeout: .seconds(2), promptTimeout: .seconds(3))
            let result = try await client.run(
                message: prompt,
                timelineID: provider.timelineID,
                clientTurnID: "long-1",
                providerID: provider.providerID
            )
            #expect(result.text == prompt)
        }
    }

    @Test("rejects a prompt above the canonical bound at the client")
    func rejectsOversizePromptAtClient() async throws {
        let namespace = namespaced("oversize")
        let provider = try await startProvider(namespace: namespace)
        defer { provider.manager.stop() }

        try await withSession(broker: .init(host: host, port: port, namespace: namespace, transport: .mqtt)) { session in
            try await session.discover()
            let client = try session.turnClient(timeout: .seconds(2), promptTimeout: .seconds(3))
            let prompt = String(repeating: "p", count: GnosticWirePayload.maximumTurnMessageBytes + 1)
            do {
                _ = try await client.run(
                    message: prompt,
                    timelineID: provider.timelineID,
                    clientTurnID: "oversize-1",
                    providerID: provider.providerID
                )
                Issue.record("an oversize prompt was accepted by the client")
            } catch let error as GnosticWirePayload.Error {
                guard case let .tooLarge(_, actualBytes, maximumBytes) = error else {
                    Issue.record("unexpected payload error: \(error)")
                    return
                }
                #expect(actualBytes == prompt.utf8.count)
                #expect(maximumBytes == GnosticWirePayload.maximumTurnMessageBytes)
            }
        }
    }

    @Test("maps a serve protocol failure to a structured error")
    func mapsServeFailureToStructuredError() async throws {
        let namespace = namespaced("conflict")
        let provider = try await startProvider(namespace: namespace)
        defer { provider.manager.stop() }

        let registration = try await provider.manager.registerCallHandler(
            operation: TurnProvider.turnOperation
        ) { _ in
            .failure(
                code: 409,
                message: GnosticProtocol.failureMessage(
                    reasonCode: "turnConflict",
                    message: "clientTurnID was already used with different content",
                    statusCode: 409
                )
            )
        }
        defer { registration.cancel() }

        try await withSession(broker: .init(host: host, port: port, namespace: namespace, transport: .mqtt)) { session in
            try await session.discover()
            let client = try session.turnClient(timeout: .seconds(1), promptTimeout: .seconds(2))
            do {
                _ = try await client.run(
                    message: "hi",
                    timelineID: provider.timelineID,
                    clientTurnID: "conflict-1",
                    providerID: provider.providerID
                )
                Issue.record("a converged Turn conflict did not throw")
            } catch let error as GnosticClientError {
                #expect(error == .callFailed(
                    reasonCode: "turnConflict", statusCode: 409, retryable: false,
                    message: "clientTurnID was already used with different content"
                ))
                #expect(error.reasonCode == "turnConflict")
            }
        }
    }

    @Test("maps a transport timeout to a structured error")
    func mapsTransportTimeoutToStructuredError() async throws {
        let namespace = namespaced("timeout")
        let provider = try await startProvider(namespace: namespace)
        defer { provider.manager.stop() }

        try await withSession(broker: .init(host: host, port: port, namespace: namespace, transport: .mqtt)) { session in
            try await session.discover()
            let client = try session.turnClient(timeout: .seconds(1), promptTimeout: .milliseconds(300))
            do {
                _ = try await client.run(
                    message: "hi",
                    timelineID: provider.timelineID,
                    clientTurnID: "timeout-1",
                    providerID: provider.providerID
                )
                Issue.record("a Turn with no responder did not time out")
            } catch let error as GnosticClientError {
                #expect(error == .callFailed(reasonCode: "callTimedOut", statusCode: 504, retryable: true))
            }
        }
    }

    @Test("rejects an unadvertised timeline")
    func rejectsUnadvertisedTimeline() async throws {
        let namespace = namespaced("missing")
        try await withSession(broker: .init(host: host, port: port, namespace: namespace, transport: .mqtt)) { session in
            let client = try session.turnClient(timeout: .milliseconds(300), promptTimeout: .seconds(1))
            let timelineID = UUID()
            do {
                _ = try await client.run(message: "hi", timelineID: timelineID, clientTurnID: "missing-1")
                Issue.record("an unadvertised Timeline was accepted")
            } catch let error as GnosticClientError {
                #expect(error == .timelineUnavailable(timelineID))
            }
        }
    }

    @Test("rejects an explicit provider that does not own the timeline")
    func rejectsProviderMismatch() async throws {
        let namespace = namespaced("mismatch")
        let provider = try await startProvider(namespace: namespace)
        defer { provider.manager.stop() }

        try await withSession(broker: .init(host: host, port: port, namespace: namespace, transport: .mqtt)) { session in
            try await session.discover()
            let client = try session.turnClient(timeout: .seconds(1), promptTimeout: .seconds(1))
            do {
                _ = try await client.run(
                    message: "hi",
                    timelineID: provider.timelineID,
                    clientTurnID: "mismatch-1",
                    providerID: UUID().uuidString
                )
                Issue.record("a provider that does not own the Timeline was accepted")
            } catch let error as GnosticClientError {
                #expect(error == .providerMismatch)
            }
        }
    }

    @Test("a Timeline advertised by two providers needs the name of one, and reaches that one")
    func namedProviderResolvesAmbiguousTimeline() async throws {
        let namespace = namespaced("ambiguous")
        let timelineID = UUID()
        let runtimeInstanceID = UUID()
        let first = try await startProvider(
            namespace: namespace,
            name: "gnostic-turn-provider-a",
            runtimeInstanceID: runtimeInstanceID,
            timelineID: timelineID
        )
        defer { first.manager.stop() }
        let second = try await startProvider(
            namespace: namespace,
            name: "gnostic-turn-provider-b",
            runtimeInstanceID: runtimeInstanceID,
            timelineID: timelineID
        )
        defer { second.manager.stop() }
        let answers = [
            try await answerTurns(on: first.manager, text: "first"),
            try await answerTurns(on: second.manager, text: "second"),
        ]
        defer { answers.forEach { $0.cancel() } }

        try await withSession(broker: .init(host: host, port: port, namespace: namespace, transport: .mqtt)) { session in
            try await session.discover()
            let client = try session.turnClient(timeout: .seconds(1), promptTimeout: .seconds(3))
            for (provider, text) in [(first, "first"), (second, "second")] {
                let result = try await client.run(
                    message: "hi", timelineID: timelineID, clientTurnID: "named-\(text)", providerID: provider.providerID
                )
                #expect(result.text == text)
            }
            do {
                _ = try await client.run(message: "hi", timelineID: timelineID, clientTurnID: "unnamed")
                Issue.record("an ambiguous Timeline was accepted")
            } catch let error as GnosticClientError {
                #expect(error == .timelineAmbiguous(timelineID))
            }
        }
    }

    @Test("a Node ID reaches the new process of a Node while the old one is still listed")
    func nodeIDReachesARestartedNode() async throws {
        let namespace = namespaced("restarted")
        let nodeID = UUID(), timelineID = UUID(), runtimeInstanceID = UUID()
        let old = try await startProvider(
            namespace: namespace, name: "gnostic-turn-old-process",
            runtimeInstanceID: runtimeInstanceID, timelineID: timelineID, nodeID: nodeID
        )
        defer { old.manager.stop() }
        let new = try await startProvider(
            namespace: namespace, name: "gnostic-turn-new-process",
            runtimeInstanceID: runtimeInstanceID, timelineID: timelineID, nodeID: nodeID
        )
        defer { new.manager.stop() }
        let status = try await answerStatus(on: new)
        defer { status.cancel() }
        let turns = try await answerTurns(on: new.manager, text: "new")
        defer { turns.cancel() }

        try await withSession(broker: .init(host: host, port: port, namespace: namespace, transport: .mqtt)) { session in
            try await session.discover()
            let client = try session.turnClient(timeout: .seconds(2), promptTimeout: .seconds(3))
            #expect(try await client.run(
                message: "hi", timelineID: timelineID, clientTurnID: "by-node", nodeID: nodeID
            ).text == "new")
            #expect(try await client.run(message: "hi", timelineID: timelineID, clientTurnID: "unnamed").text == "new")
            await #expect(throws: GnosticClientError.nodeUnavailable) {
                _ = try await client.run(message: "hi", timelineID: timelineID, clientTurnID: "unknown", nodeID: UUID())
            }
        }
    }

    @Test(
        "an observation is refused when the chosen provider leaves during the choice",
        .timeLimit(.minutes(1)), arguments: [true, false]
    )
    func observationOfAProviderThatLeftIsRefused(byNode: Bool) async throws {
        let namespace = namespaced("left-during-choice")
        let nodeID = UUID(), timelineID = UUID(), runtimeInstanceID = UUID()
        let silent = try await startProvider(
            namespace: namespace, name: "gnostic-turn-silent-process",
            runtimeInstanceID: runtimeInstanceID, timelineID: timelineID, nodeID: nodeID
        )
        defer { silent.manager.stop() }
        let leaving = try await startProvider(
            namespace: namespace, name: "gnostic-turn-leaving-process",
            runtimeInstanceID: runtimeInstanceID, timelineID: timelineID, nodeID: nodeID
        )
        defer { leaving.manager.stop() }
        // It answers, and stops while the client still waits for the silent one.
        let departing = leaving.manager
        let status = try await answerStatus(on: leaving) {
            _ = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(300))
                departing.stop()
            }
        }
        defer { status.cancel() }

        try await withSession(broker: .init(host: host, port: port, namespace: namespace, transport: .mqtt)) { session in
            try await session.discover()
            let client = try session.turnClient(timeout: .seconds(2), promptTimeout: .seconds(3))
            do {
                let updates = try await client.updates(
                    for: "gone", timelineID: timelineID, nodeID: byNode ? nodeID : nil
                )
                let waiting = Task { for try await _ in updates {} }
                let ended = await firstResult(waiting, timeout: .seconds(3)) != nil
                Issue.record("a provider that left was observed; the stream ended within 3 s: \(ended)")
            } catch let error as GnosticClientError {
                #expect(error == .callFailed(reasonCode: "providerOffline", statusCode: 503, retryable: true))
            }
        }
    }

    @Test(
        "an unnamed observation is refused when two providers have the Timeline",
        .timeLimit(.minutes(1)), arguments: [true, false]
    )
    func unnamedObservationOfTwoOwnersIsRefused(advertised: Bool) async throws {
        let namespace = namespaced("observe-both")
        let nodeID = UUID(), timelineID = UUID(), runtimeInstanceID = UUID()
        let first = try await startProvider(
            namespace: namespace, name: "gnostic-turn-provider-a",
            runtimeInstanceID: runtimeInstanceID, timelineID: timelineID,
            advertisesTimeline: advertised, nodeID: nodeID
        )
        defer { first.manager.stop() }
        let second = try await startProvider(
            namespace: namespace, name: "gnostic-turn-provider-b",
            runtimeInstanceID: runtimeInstanceID, timelineID: timelineID,
            advertisesTimeline: advertised, nodeID: nodeID
        )
        defer { second.manager.stop() }
        let statuses = [try await answerStatus(on: first), try await answerStatus(on: second)]
        defer { statuses.forEach { $0.cancel() } }

        try await withSession(broker: .init(host: host, port: port, namespace: namespace, transport: .mqtt)) { session in
            try await session.discover()
            let client = try session.turnClient(timeout: .seconds(2), promptTimeout: .seconds(3))
            do {
                let updates = try await client.updates(for: "shared", timelineID: timelineID)
                try publish("from a", of: "shared", by: first, terminal: false)
                try await Task.sleep(for: .milliseconds(100))
                try publish("from b", of: "shared", by: second, terminal: true)
                let received = await firstResult(texts(of: updates), timeout: .seconds(3))
                Issue.record("a Timeline with two owners was observed, and gave \(received ?? [])")
            } catch let error as GnosticClientError {
                #expect(error == .timelineAmbiguous(timelineID))
            }
        }
    }

    @Test("an unnamed observation takes the updates of the one provider that answers", .timeLimit(.minutes(1)))
    func unnamedObservationFiltersToTheAnsweringProvider() async throws {
        let namespace = namespaced("observe-one")
        let nodeID = UUID(), timelineID = UUID(), runtimeInstanceID = UUID()
        let old = try await startProvider(
            namespace: namespace, name: "gnostic-turn-old-process",
            runtimeInstanceID: runtimeInstanceID, timelineID: timelineID, nodeID: nodeID
        )
        defer { old.manager.stop() }
        let new = try await startProvider(
            namespace: namespace, name: "gnostic-turn-new-process",
            runtimeInstanceID: runtimeInstanceID, timelineID: timelineID, nodeID: nodeID
        )
        defer { new.manager.stop() }
        let status = try await answerStatus(on: new)
        defer { status.cancel() }

        try await withSession(broker: .init(host: host, port: port, namespace: namespace, transport: .mqtt)) { session in
            try await session.discover()
            let client = try session.turnClient(timeout: .seconds(2), promptTimeout: .seconds(3))
            let updates = try await client.updates(for: "shared", timelineID: timelineID)
            try publish("from the old one", of: "shared", by: old, terminal: false)
            try await Task.sleep(for: .milliseconds(100))
            try publish("from the new one", of: "shared", by: new, terminal: true)
            #expect(await firstResult(texts(of: updates), timeout: .seconds(5)) == ["from the new one"])
        }
    }

    @Test("a bounded wait for an update that never comes ends", .timeLimit(.minutes(1)))
    func boundedWaitEndsWithoutTheUpdate() async {
        let (stream, continuation) = AsyncStream<Int>.makeStream()
        defer { continuation.finish() }
        let waiting = Task { () throws -> Int in
            var count = 0
            for await _ in stream { count += 1 }
            return count
        }
        #expect(await firstResult(waiting, timeout: .milliseconds(100)) == nil)
    }

    private func publish(
        _ text: String, of clientTurnID: String, by provider: AdvertisedProvider, terminal: Bool
    ) throws {
        let event = TurnUpdateStore.Event(
            timelineID: provider.timelineID, clientTurnID: clientTurnID,
            update: TurnUpdate(sequence: 1, kind: .assistantText, text: text, terminal: terminal)
        )
        provider.manager.publishChannel(try TurnProvider.updateEvent(event))
    }

    private func texts(of updates: AsyncThrowingStream<TurnUpdate, any Error>) -> Task<[String], any Error> {
        Task {
            var texts: [String] = []
            for try await update in updates { texts.append(update.text ?? "") }
            return texts
        }
    }

    @Test("two providers of one Node that both answer are ambiguous")
    func twoProvidersThatBothAnswerAreAmbiguous() async throws {
        let namespace = namespaced("both-answer")
        let nodeID = UUID(), timelineID = UUID(), runtimeInstanceID = UUID()
        let first = try await startProvider(
            namespace: namespace, name: "gnostic-turn-provider-a",
            runtimeInstanceID: runtimeInstanceID, timelineID: timelineID, nodeID: nodeID
        )
        defer { first.manager.stop() }
        let second = try await startProvider(
            namespace: namespace, name: "gnostic-turn-provider-b",
            runtimeInstanceID: runtimeInstanceID, timelineID: timelineID, nodeID: nodeID
        )
        defer { second.manager.stop() }
        let statuses = [try await answerStatus(on: first), try await answerStatus(on: second)]
        defer { statuses.forEach { $0.cancel() } }

        try await withSession(broker: .init(host: host, port: port, namespace: namespace, transport: .mqtt)) { session in
            try await session.discover()
            let client = try session.turnClient(timeout: .seconds(2), promptTimeout: .seconds(3))
            await #expect(throws: GnosticClientError.timelineAmbiguous(timelineID)) {
                _ = try await client.run(message: "hi", timelineID: timelineID, clientTurnID: "by-node", nodeID: nodeID)
            }
            await #expect(throws: GnosticClientError.timelineAmbiguous(timelineID)) {
                _ = try await client.run(message: "hi", timelineID: timelineID, clientTurnID: "unnamed")
            }
        }
    }

    @Test("a provider without a Node ID is unavailable by Node ID")
    func providerWithoutNodeIDIsNotFoundByOne() async throws {
        let namespace = namespaced("no-node-id")
        let provider = try await startProvider(namespace: namespace, nodeID: nil)
        defer { provider.manager.stop() }
        let turns = try await answerTurns(on: provider.manager, text: "done")
        defer { turns.cancel() }

        try await withSession(broker: .init(host: host, port: port, namespace: namespace, transport: .mqtt)) { session in
            try await session.discover()
            let client = try session.turnClient(timeout: .seconds(1), promptTimeout: .seconds(3))
            await #expect(throws: GnosticClientError.nodeUnavailable) {
                _ = try await client.run(
                    message: "hi", timelineID: provider.timelineID, clientTurnID: "by-node", nodeID: UUID()
                )
            }
            #expect(try await client.run(
                message: "hi", timelineID: provider.timelineID, clientTurnID: "by-provider",
                providerID: provider.providerID
            ).text == "done")
        }
    }

    @Test("each Turn call takes a Node ID")
    func eachTurnCallTakesANodeID() async throws {
        let namespace = namespaced("calls-by-node")
        let nodeID = UUID()
        let provider = try await startProvider(namespace: namespace, nodeID: nodeID)
        defer { provider.manager.stop() }
        let cancelReply = try GnosticWirePayload.encode(TurnCancellationResult(cancelled: true), context: "test")
        let replayReply = try GnosticWirePayload.encode(
            TurnReplay(updates: [], compacted: false, terminal: true), context: "test"
        )
        let replies = [
            (TurnProvider.cancelOperation, String(decoding: cancelReply, as: UTF8.self)),
            (TurnProvider.replayOperation, String(decoding: replayReply, as: UTF8.self)),
            (PermissionProvider.responseOperation, #"{"protocolMajor":3,"accepted":true,"recorded":true}"#),
        ]
        var registrations: [CallHandlerRegistration] = []
        defer { registrations.forEach { $0.cancel() } }
        for (operation, reply) in replies {
            registrations.append(try await provider.manager.registerCallHandler(operation: operation) { _ in
                .success(result: reply)
            })
        }

        try await withSession(broker: .init(host: host, port: port, namespace: namespace, transport: .mqtt)) { session in
            try await session.discover()
            let client = try session.turnClient(timeout: .seconds(2), promptTimeout: .seconds(3))
            let timelineID = provider.timelineID
            #expect(try await client.cancel(timelineID: timelineID, clientTurnID: "turn-1", nodeID: nodeID))
            #expect(try await client.replay(timelineID: timelineID, clientTurnID: "turn-1", nodeID: nodeID).terminal)
            let answer = TurnPermissionResponse(
                correlationID: "one", timelineID: timelineID, clientTurnID: "turn-1", approved: true
            )
            #expect(try await client.answer(answer, nodeID: nodeID) == .accepted)

            let updates = try await client.updates(for: "turn-1", timelineID: timelineID, nodeID: nodeID)
            let event = TurnUpdateStore.Event(
                timelineID: timelineID, clientTurnID: "turn-1",
                update: TurnUpdate(sequence: 1, kind: .completion, text: "done", terminal: true)
            )
            provider.manager.publishChannel(try TurnProvider.updateEvent(event))
            let received = Task { () throws -> [Int] in
                var sequences: [Int] = []
                for try await update in updates { sequences.append(update.sequence) }
                return sequences
            }
            defer { received.cancel() }
            #expect(await firstResult(received, timeout: .seconds(5)) == [1])
        }
    }

    /// Answers every Turn of a provider with `text` and the identifier of the request.
    private func answerTurns(on manager: CommunicationManager, text: String) async throws -> CallHandlerRegistration {
        try await manager.registerCallHandler(operation: TurnProvider.turnOperation) { snapshot in
            guard let parameters = snapshot.parameters,
                  let request = try? JSONDecoder().decode(TurnRequest.self, from: Data(parameters.utf8)),
                  let result = try? GnosticWirePayload.encode(
                      TurnResult(clientTurnID: request.clientTurnID, text: text), context: "test turn result"
                  ) else { return .failure(code: 400, message: "Invalid test turn request") }
            return .success(result: String(decoding: result, as: UTF8.self))
        }
    }

    @Test("rejects a Turn on a Timeline whose Runtime instance is not advertised")
    func rejectsUnadvertisedRuntimeInstance() async throws {
        let namespace = namespaced("runtime-instance")
        let provider = try await startProvider(namespace: namespace, advertisesRuntimeInstance: false)
        defer { provider.manager.stop() }

        try await withSession(broker: .init(host: host, port: port, namespace: namespace, transport: .mqtt)) { session in
            try await session.discover()
            let client = try session.turnClient(timeout: .seconds(1), promptTimeout: .seconds(1))
            do {
                _ = try await client.run(
                    message: "hi",
                    timelineID: provider.timelineID,
                    clientTurnID: "capability-1",
                    providerID: provider.providerID
                )
                Issue.record("a Turn on a Timeline with an unadvertised Runtime instance was accepted")
            } catch let error as GnosticClientError {
                #expect(error == .runtimeInstanceUnavailable(provider.runtimeInstanceID))
                #expect(error.reasonCode == "runtimeInstanceUnavailable")
            }
        }
    }

    @Test("turn client requires a running session")
    func requiresRunningSession() async throws {
        let session = try GnosticConsumerSession(
            broker: .init(host: host, port: port, namespace: namespaced("not-started"), transport: .mqtt),
            connectTimeout: .milliseconds(500)
        )
        defer { Task { @MainActor in await session.stop() } }

        do {
            _ = try session.turnClient()
            Issue.record("a turn client was created without a running session")
        } catch let error as GnosticClientError {
            #expect(error == .notStarted)
        }
    }

    private struct PendingPermission {
        let namespace: String
        let providerID: String
        let coordinator: PermissionCoordinator
        let decision: Task<PermissionDecision, Never>
        /// The answer "yes" to the request.
        let allow: TurnPermissionResponse
    }

    /// A provider whose `permission.respond` call the production coordinator
    /// answers, with one request that waits, and a client of it.
    private func withPendingPermission(
        _ label: String,
        coordinator: PermissionCoordinator = PermissionCoordinator(updates: TurnUpdateStore()),
        options: [BackendPermissionOption] = [],
        _ body: (GnosticTurnClient, PendingPermission) async throws -> Void
    ) async throws {
        let namespace = namespaced(label)
        let provider = try await startProvider(namespace: namespace)
        defer { provider.manager.stop() }
        let registration = try await PermissionProvider(coordinator: coordinator).register(on: provider.manager)
        defer { registration.cancel() }

        let request = BackendPermissionRequest(
            correlationID: "answered", timelineID: provider.timelineID,
            clientTurnID: "turn-1", toolCallID: "tool-1", title: "Run the tool", options: options
        )
        let decision = Task { await coordinator.requestApproval(for: request) }
        do {
            let deadline = ContinuousClock.now + .seconds(5)
            while await coordinator.pendingCount == 0, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            try await withSession(broker: .init(host: host, port: port, namespace: namespace, transport: .mqtt)) { session in
                try await session.discover()
                try await body(
                    session.turnClient(timeout: .seconds(2), promptTimeout: .seconds(3)),
                    PendingPermission(
                        namespace: namespace, providerID: provider.providerID, coordinator: coordinator,
                        decision: decision,
                        allow: TurnPermissionResponse(
                            correlationID: request.correlationID, timelineID: request.timelineID,
                            clientTurnID: request.clientTurnID, approved: true
                        )
                    )
                )
            }
        } catch {
            await coordinator.denyAll(reason: .connectionLost)
            throw error
        }
        await coordinator.denyAll(reason: .connectionLost)
    }

    private actor CallCounter {
        private(set) var value = 0

        func count() { value += 1 }
    }

    /// A provider whose `permission.respond` call gives a scripted reply, a
    /// client of it, and an answer to send.
    private func withScriptedNode(
        _ label: String,
        reply: @escaping @Sendable () async -> CallHandlerResult,
        _ body: (GnosticTurnClient, TurnPermissionResponse) async throws -> Void
    ) async throws {
        let namespace = namespaced(label)
        let provider = try await startProvider(namespace: namespace)
        defer { provider.manager.stop() }
        let registration = try await provider.manager.registerCallHandler(
            operation: PermissionProvider.responseOperation
        ) { _ in await reply() }
        defer { registration.cancel() }
        try await withSession(broker: .init(host: host, port: port, namespace: namespace, transport: .mqtt)) { session in
            try await session.discover()
            try await body(
                session.turnClient(timeout: .seconds(2), promptTimeout: .seconds(3)),
                TurnPermissionResponse(
                    correlationID: "scripted", timelineID: provider.timelineID, clientTurnID: "turn-1", approved: true
                )
            )
        }
    }

    private func expectCallFailure(
        _ reason: String, status: Int, _ call: () async throws -> TurnPermissionAnswerResult
    ) async {
        do {
            let result = try await call()
            Issue.record("Expected \(reason), got the result \(result).")
        } catch let GnosticClientError.callFailed(reasonCode, statusCode, _, _) {
            #expect(reasonCode == reason)
            #expect(statusCode == status)
        } catch {
            Issue.record("Expected \(reason), got \(error).")
        }
    }

    /// Answers `timeline.status`, so that a client that asks can tell that this
    /// provider has the Timeline.
    private func answerStatus(
        on provider: AdvertisedProvider, afterAnswer: @escaping @Sendable () -> Void = {}
    ) async throws -> CallHandlerRegistration {
        let timelineID = provider.timelineID, runtimeInstanceID = provider.runtimeInstanceID
        return try await provider.manager.registerCallHandler(
            operation: TimelineStatusProvider.statusOperation, context: provider.manager.identity
        ) { _ in
            let status = TimelineStatus(
                timelineID: timelineID, title: "Answered", attachedWorkspaceIDs: [],
                runtimeInstanceID: runtimeInstanceID
            )
            afterAnswer()
            return .success(result: String(decoding: try JSONEncoder().encode(status), as: UTF8.self))
        }
    }

    private struct AdvertisedProvider {
        let manager: CommunicationManager
        let providerID: String
        let runtimeInstanceID: UUID
        let timelineID: UUID
    }

    @MainActor
    private final class ObservedUpdates {
        var received: [TurnUpdate] = []
        var observationError: (any Error)?
        var streamEnded = false
    }

    private struct CollectedRoundTrip: Sendable {
        let kinds: [String]
        let permission: TurnPermissionState?
    }

    /// Returns the task's value, or `nil` once `timeout` elapses, so a missing
    /// round trip fails with a named assertion instead of the suite time limit.
    private func firstResult<T: Sendable>(
        _ task: Task<T, Error>,
        timeout: Duration
    ) async -> T? {
        // Cancelling a task that only awaits `task` does not end `task`.
        let watchdog = Task {
            try await Task.sleep(for: timeout)
            task.cancel()
        }
        let value = try? await task.value
        watchdog.cancel()
        // The watchdog succeeds only when it cancelled the task.
        if case .success = await watchdog.result { return nil }
        return value
    }

    private func namespaced(_ label: String) -> String {
        "gnostic-turn-client-\(label)-\(UUID().uuidString.prefix(8))"
    }

    private func makeProvider(namespace: String, name: String) throws -> CommunicationManager {
        try CommunicationManager(
            identity: Identity(name: name),
            communicationOptions: CommunicationOptions(
                namespace: namespace,
                shouldEnableCrossNamespacing: false,
                mqttClientOptions: MQTTClientOptions(
                    host: host,
                    port: UInt16(port),
                    shouldTryMDNSDiscovery: false,
                    autoReconnect: false
                ),
                shouldAutoStart: false
            ),
            commonOptions: nil
        )
    }

    private func startProvider(
        namespace: String,
        name: String = "gnostic-turn-provider",
        runtimeInstanceID: UUID = UUID(),
        timelineID: UUID = UUID(),
        advertisesRuntimeInstance: Bool = true,
        advertisesTimeline: Bool = true,
        nodeID: UUID? = UUID()
    ) async throws -> AdvertisedProvider {
        let manager = try makeProvider(namespace: namespace, name: name)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        if advertisesRuntimeInstance {
            manager.publishAdvertise(GnosticRuntimeInstanceObject(
                id: runtimeInstanceID,
                name: "Turn Runtime",
                kind: "acp",
                nodeID: nodeID,
                rawCapabilities: ["session": .dictionary([:])]
            ))
        }
        if advertisesTimeline {
            manager.publishAdvertise(GnosticTimelineObject(timeline: RuntimeInstanceTimeline(
                id: timelineID,
                title: "Turn Timeline",
                attachedWorkspaceIDs: [],
                runtimeInstanceID: runtimeInstanceID,
                isArchived: false,
                isPrivate: false,
                createdAt: now,
                updatedAt: now
            ), nodeID: nodeID))
        }
        try await manager.startAndWaitUntilReady()
        return AdvertisedProvider(
            manager: manager,
            providerID: manager.identity.objectId.string,
            runtimeInstanceID: runtimeInstanceID,
            timelineID: timelineID
        )
    }

    private func withSession(
        broker: GnosticBrokerSettings,
        connectTimeout: Duration = .seconds(3),
        discoverTimeout: Duration = .seconds(1),
        _ body: (GnosticConsumerSession) async throws -> Void
    ) async throws {
        let session = try GnosticConsumerSession(
            broker: broker,
            connectTimeout: connectTimeout,
            discoverTimeout: discoverTimeout
        )
        do {
            try await session.start()
            try await body(session)
        } catch {
            await session.stop()
            throw error
        }
        await session.stop()
    }
}
