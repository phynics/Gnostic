// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyWire
import Foundation
@testable import GnosticCore
import Testing

@Suite("Turn wire contract")
struct TurnWireContractTests {
    private let timelineID = UUID(uuidString: "B21D0000-0000-4000-8000-000000000002")!

    @Test("Turn results round-trip text larger than the label budget")
    func resultRoundTripPreservesText() throws {
        let text = String(repeating: "x", count: 512)
        let result = TurnResult(clientTurnID: "turn-1", text: text)

        let data = try GnosticWirePayload.encode(result, context: "test result")
        let decoded = try JSONDecoder().decode(TurnResult.self, from: data)

        #expect(decoded.text == text)
        #expect(decoded.clientTurnID == "turn-1")
    }

    @Test("Turn requests round-trip a prompt larger than the label budget")
    func requestRoundTripPreservesText() throws {
        let message = String(repeating: "p", count: 512)
        let request = TurnRequest(message: message, timelineID: timelineID, clientTurnID: "turn-long")

        let data = try GnosticWirePayload.encode(request, context: "test request")
        let decoded = try JSONDecoder().decode(TurnRequest.self, from: data)

        #expect(decoded.message == message)
        #expect(decoded.clientTurnID == "turn-long")
    }

    @Test("Turn encode and decode share one prompt bound and reject instead of truncating")
    func requestRejectsOversizePrompt() throws {
        let message = String(repeating: "p", count: GnosticWirePayload.maximumTurnMessageBytes + 1)
        let request = TurnRequest(message: message, timelineID: timelineID, clientTurnID: "turn-long")

        do {
            _ = try GnosticWirePayload.encode(request, context: "test request")
            Issue.record("an oversize prompt was accepted by the encoder")
        } catch let error as GnosticWirePayload.Error {
            guard case let .tooLarge(context, actualBytes, maximumBytes) = error else {
                Issue.record("unexpected payload error: \(error)")
                return
            }
            #expect(context == "turn message")
            #expect(actualBytes == message.utf8.count)
            #expect(maximumBytes == GnosticWirePayload.maximumTurnMessageBytes)
        }

        let payload = try JSONSerialization.data(withJSONObject: [
            "protocolMajor": GnosticProtocol.currentMajor,
            "message": message,
            "timelineID": timelineID.uuidString,
        ])
        do {
            _ = try JSONDecoder().decode(TurnRequest.self, from: payload)
            Issue.record("an oversize prompt was accepted by the decoder")
        } catch let error as GnosticWirePayload.Error {
            guard case .tooLarge = error else {
                Issue.record("unexpected payload error: \(error)")
                return
            }
        }
    }

    /// 65,536 UTF-8 bytes each. One control character becomes six bytes in
    /// JSON, which is the most that any text can grow.
    static let largestTexts = [
        String(repeating: "p", count: 65_536),
        String(repeating: "\u{1F600}", count: 16_384),
        String(repeating: "\"", count: 65_536),
        String(repeating: "\u{1}", count: 65_536),
    ]

    @Test("The largest Turn text crosses the wire unchanged on both transports", arguments: largestTexts, [WireProfile.coaty3JSON, .axoloty1CBOR])
    func largestTurnTextRoundTrips(text: String, profile: WireProfile) throws {
        #expect(text.utf8.count == GnosticWirePayload.maximumTurnMessageBytes)
        #expect(text.utf8.count == GnosticWirePayload.maximumTurnResultTextBytes)
        let codec = AxolotyPayloadCodec(profile: profile)
        let turnID = String(repeating: "c", count: GnosticWirePayload.maximumIdentifierBytes)
        let limit = AxolotyPayloadCodec.maximumBytes(forOperation: TurnProvider.turnOperation, family: .call)

        let request = try GnosticWirePayload.encode(
            TurnRequest(message: text, timelineID: timelineID, clientTurnID: turnID), context: "test request"
        )
        let call = try codec.encode(
            ["parameters": JSONSerialization.jsonObject(with: request), "filter": ["conditions": ["objectId", [1, UUID().uuidString]]]],
            family: .call, maximumBytes: limit
        )
        #expect(call.count <= GnosticWirePayload.maximumBytes)
        let parameters = try #require(try codec.object(call, family: .call)["parameters"])
        let received = try JSONDecoder().decode(TurnRequest.self, from: JSONSerialization.data(withJSONObject: parameters))
        #expect(received.message == text)

        let result = try GnosticWirePayload.encode(TurnResult(clientTurnID: turnID, text: text), context: "test result")
        let response = try codec.encodeReturn(result: String(decoding: result, as: UTF8.self), maximumBytes: limit)
        let value = try #require(try codec.object(response, family: .returnEvent)["result"])
        let returned = try JSONDecoder().decode(TurnResult.self, from: JSONSerialization.data(withJSONObject: value))
        #expect(returned.text == text)
    }

    @Test("One byte over the largest prompt is refused, whatever characters it uses", arguments: largestTexts)
    func promptOverTheLimitIsRefused(text: String) throws {
        #expect(throws: GnosticWirePayload.Error.tooLarge(context: "turn message", actualBytes: 65_537, maximumBytes: 65_536)) {
            try GnosticWirePayload.encode(TurnRequest(message: text + "x", timelineID: timelineID), context: "test request")
        }
    }

    @Test("The largest Workspace result crosses the wire unchanged, and its Call stays small", arguments: largestTexts, [WireProfile.coaty3JSON, .axoloty1CBOR])
    func largestWorkspaceResultRoundTrips(text: String, profile: WireProfile) throws {
        let codec = AxolotyPayloadCodec(profile: profile)
        let operation = GnosticWorkspaceProtocol.invocationOperation
        let result = try JSONSerialization.data(withJSONObject: ["isSuccess": true, "output": text, "protocolMajor": 3])
        let response = try codec.encodeReturn(
            result: String(decoding: result, as: UTF8.self),
            maximumBytes: AxolotyPayloadCodec.maximumBytes(forOperation: operation, family: .returnEvent)
        )
        let value = try #require(try codec.object(response, family: .returnEvent)["result"] as? [String: Any])
        #expect(value["output"] as? String == text)
        #expect(AxolotyPayloadCodec.maximumBytes(forOperation: operation, family: .call) == 2_048)
    }

    @Test("Other events keep the common limit", arguments: [WireProfile.coaty3JSON, .axoloty1CBOR])
    func otherEventsKeepTheCommonLimit(profile: WireProfile) throws {
        let codec = AxolotyPayloadCodec(profile: profile)
        let value = ["parameters": ["text": String(repeating: "x", count: 4_096)]]
        let limit = AxolotyPayloadCodec.maximumBytes(forOperation: WorkspaceOpsProvider.attachOperation, family: .returnEvent)
        #expect(limit == 2_048)
        #expect(throws: GnosticWirePayload.Error.self) { try codec.encode(value, family: .call, maximumBytes: limit) }
        #expect(throws: GnosticWirePayload.Error.self) { try codec.encode(value, family: .channel) }
        let large = try codec.encode(value, family: .call, maximumBytes: GnosticWirePayload.maximumBytes)
        #expect(throws: GnosticWirePayload.Error.self) { try codec.json(large, family: .call, maximumBytes: limit) }
        #expect(throws: GnosticWirePayload.Error.self) { try codec.json(large, family: .channel) }
    }

    @Test(
        "A large permission event with a new detail kind and key is kept",
        arguments: [WireProfile.coaty3JSON, .axoloty1CBOR]
    )
    func largePermissionEventWithANewDetailKeyIsKept(profile: WireProfile) throws {
        let codec = AxolotyPayloadCodec(profile: profile)
        let text = String(repeating: "x", count: 4_096)
        let pending = TurnUpdateStore.Event(
            timelineID: timelineID, clientTurnID: "turn-1",
            update: TurnUpdate(
                sequence: 1,
                kind: .permissionState,
                permissionState: TurnPermissionState(
                    correlationID: "permission-1", toolCallID: "tool-1", title: "Run a command", status: "pending",
                    detail: TurnPermissionDetail(kind: .command, text: text)
                )
            )
        )
        // The event as a newer Node writes it: a new detail kind and a new key.
        var event = try #require(
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(pending)) as? [String: Any]
        )
        var update = try #require(event["update"] as? [String: Any])
        var state = try #require(update["permissionState"] as? [String: Any])
        var detail = try #require(state["detail"] as? [String: Any])
        detail["kind"] = "future_value"
        detail["futureKey"] = "future_value"
        state["detail"] = detail
        update["permissionState"] = state
        event["update"] = update

        let sent = try codec.encodeChannel(["privateData": event], channelID: TurnProvider.updateChannel)
        #expect(sent.count > GnosticWirePayload.maximumStandardEventBytes)
        let received = try codec.channelObject(sent, channelID: TurnProvider.updateChannel)
        let decoded = try JSONDecoder().decode(
            TurnUpdateStore.Event.self,
            from: JSONSerialization.data(withJSONObject: try #require(received["privateData"]))
        )

        #expect(decoded.timelineID == timelineID)
        #expect(decoded.clientTurnID == "turn-1")
        #expect(decoded.update.sequence == 1)
        #expect(decoded.update.permissionState?.correlationID == "permission-1")
        #expect(decoded.update.permissionState?.detail?.kind == "future_value")
        #expect(decoded.update.permissionState?.detail?.text == text)
    }

    @Test("A long prompt replay digests the same bytes as its run")
    func longPromptReplayDigestMatchesRun() async throws {
        let message = String(repeating: "p", count: 512)
        let store = TurnUpdateStore()
        let coordinator = TurnCoordinator(ledger: store)
        let provider = TurnProvider(
            execute: { request in
                try await coordinator.execute(request, runtimeInstanceID: UUID()) { request.message }
            },
            replayStore: store
        )
        let request = try JSONSerialization.data(withJSONObject: [
            "protocolMajor": GnosticProtocol.currentMajor,
            "message": message,
            "timelineID": timelineID.uuidString,
            "clientTurnID": "long-1",
        ])
        let response = try await provider.handle(operation: TurnProvider.turnOperation, parameters: String(decoding: request, as: UTF8.self))
        guard case .success = response else {
            Issue.record("the long-prompt run failed")
            return
        }

        let replayRequest = TurnReplayRequest(
            timelineID: timelineID,
            clientTurnID: "long-1",
            message: message
        )
        let replayResponse = try await provider.handle(
            operation: TurnProvider.replayOperation,
            parameters: String(decoding: try JSONEncoder().encode(replayRequest), as: UTF8.self)
        )
        guard case let .success(result: rawReplay, executionInfo: _) = replayResponse else {
            Issue.record("the long-prompt replay failed")
            return
        }
        let replay = try JSONDecoder().decode(TurnReplay.self, from: Data(rawReplay.utf8))
        #expect(!replay.conflict)
        #expect(replay.updates.last?.kind == "completion")
    }

    @Test("Turn IDs are canonical across provider results and replay keys")
    func canonicalIDIsSharedByTurnAndReplay() async throws {
        let store = TurnUpdateStore()
        let coordinator = TurnCoordinator(ledger: store)
        let provider = TurnProvider(
            execute: { request in
                #expect(request.clientTurnID == "turn-1")
                return try await coordinator.execute(request, runtimeInstanceID: UUID()) { "answer" }
            },
            replayStore: store
        )
        let request = try JSONSerialization.data(withJSONObject: [
            "protocolMajor": GnosticProtocol.currentMajor,
            "message": "hello",
            "timelineID": timelineID.uuidString,
            "clientTurnID": " turn-1 "
        ])
        let response = try await provider.handle(
            operation: TurnProvider.turnOperation,
            parameters: String(decoding: request, as: UTF8.self)
        )
        guard case let .success(result: rawResult, executionInfo: _) = response else {
            Issue.record("Turn request unexpectedly failed")
            return
        }
        let result = try JSONDecoder().decode(TurnResult.self, from: Data(rawResult.utf8))
        #expect(result.clientTurnID == "turn-1")

        let replayRequest = TurnReplayRequest(
            timelineID: timelineID, clientTurnID: "turn-1", message: "hello"
        )
        let replayResponse = try await provider.handle(
            operation: TurnProvider.replayOperation,
            parameters: String(decoding: try JSONEncoder().encode(replayRequest), as: UTF8.self)
        )
        guard case let .success(result: rawReplay, executionInfo: _) = replayResponse else {
            Issue.record("Replay request unexpectedly failed")
            return
        }
        let replay = try JSONDecoder().decode(TurnReplay.self, from: Data(rawReplay.utf8))
        #expect(replay.terminal)
        #expect(replay.updates.last?.kind == "completion")
    }

    @Test("cancellation wire request canonicalizes the ID and reports whether a Turn was active")
    func cancellationRequestIsScopedAndAcknowledged() async throws {
        let targetTimelineID = timelineID
        let provider = TurnProvider(
            execute: { _ in TurnResult(text: "unused") },
            cancel: { request in
                #expect(request.timelineID == targetTimelineID)
                #expect(request.clientTurnID == "turn-1")
                return true
            }
        )
        let parameters = try JSONSerialization.data(withJSONObject: [
            "protocolMajor": GnosticProtocol.currentMajor,
            "timelineID": targetTimelineID.uuidString,
            "clientTurnID": " turn-1 ",
        ])
        let response = try await provider.handle(
            operation: TurnProvider.cancelOperation,
            parameters: String(decoding: parameters, as: UTF8.self)
        )
        guard case let .success(result: rawResult, executionInfo: _) = response else {
            Issue.record("A valid cancellation request unexpectedly failed.")
            return
        }
        let result = try JSONDecoder().decode(TurnCancellationResult.self, from: Data(rawResult.utf8))
        #expect(result.cancelled)
    }

    @Test("Canonical IDs deduplicate coordinator execution")
    func canonicalIDsShareCoordinatorResult() async throws {
        let coordinator = TurnCoordinator()
        let counter = TurnExecutionCounter()
        let first = TurnRequest(message: "hello", timelineID: timelineID, clientTurnID: "turn-1")
        let duplicate = TurnRequest(message: "hello", timelineID: timelineID, clientTurnID: " turn-1 ")

        _ = try await coordinator.execute(first, runtimeInstanceID: UUID()) {
            await counter.increment()
            return "answer"
        }
        let replay = try await coordinator.execute(duplicate, runtimeInstanceID: UUID()) {
            await counter.increment()
            return "wrong"
        }

        #expect(replay.replayed)
        #expect(replay.clientTurnID == "turn-1")
        #expect(await counter.value == 1)
    }

    @Test("Replay requests preserve invalid IDs until the provider boundary")
    func replayRequestRejectsBlankIDAtProviderBoundary() async throws {
        let provider = TurnProvider(execute: { _ in TurnResult(text: "unused") }, replayStore: TurnUpdateStore())
        let request = TurnReplayRequest(timelineID: timelineID, clientTurnID: "   ")
        let parameters = String(decoding: try JSONEncoder().encode(request), as: UTF8.self)

        let response = try await provider.handle(operation: TurnProvider.replayOperation, parameters: parameters)
        guard case let .failure(code, message, _) = response else {
            Issue.record("Invalid replay client ID unexpectedly succeeded")
            return
        }
        #expect(code == 400)
        #expect(message.contains("invalidClientTurnID"))
    }

    @Test("Turn provider rejects blank and oversized client IDs")
    func invalidClientIDsAreRejected() async throws {
        let provider = TurnProvider { request in
            TurnResult(clientTurnID: request.clientTurnID, text: request.message)
        }

        for clientTurnID in ["   ", String(repeating: "x", count: GnosticWirePayload.maximumIdentifierBytes + 1)] {
            let payload = try JSONSerialization.data(withJSONObject: [
                "protocolMajor": GnosticProtocol.currentMajor,
                "message": "hello",
                "timelineID": timelineID.uuidString,
                "clientTurnID": clientTurnID
            ])
            let response = try await provider.handle(
                operation: TurnProvider.turnOperation,
                parameters: String(decoding: payload, as: UTF8.self)
            )
            guard case let .failure(code, message, _) = response else {
                Issue.record("Invalid client ID unexpectedly succeeded: \(clientTurnID)")
                continue
            }
            #expect(code == 400)
            #expect(message.contains("invalidClientTurnID"))
        }
    }
}

private actor TurnExecutionCounter {
    private(set) var value = 0

    func increment() { value += 1 }
}
