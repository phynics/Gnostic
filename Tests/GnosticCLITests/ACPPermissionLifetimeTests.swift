// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticProtocol
import Testing

@testable import GnosticACPFrontend

/// What a `gnostic acp` client sees when a permission request ends without its decision.
@Suite(
    "gnostic acp permission lifetime",
    .serialized,
    .timeLimit(.minutes(2)),
    .enabled(
        if: ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"] != nil,
        "GNOSTIC_ACP_AGENT_FIXTURE is not set"
    )
)
struct ACPPermissionLifetimeTests {
    /// The fixture fails its Turn unless the Runtime gets this outcome.
    private static let undecided = ["GNOSTIC_ACP_FIXTURE_PERMISSION_OUTCOME": "cancelled"]
    private static let allow = #""result":{"outcome":{"outcome":"selected","optionId":"allow_once"}}"#

    /// Whether the client was told that `asked` needs no answer.
    private func isWithdrawn(_ asked: JSONRPCRequest, on wire: ACPWireCapture) async -> Bool {
        let notice = await wire.request(method: "$/cancel_request", timeout: .seconds(10))
        guard case let .number(id)? = asked.id else { return false }
        return notice != nil && notice?.id == nil && notice?.params == .dictionary(["requestId": .integer(id)])
    }

    @Test("the Node's own timeout ends the client's dialog, and a late answer changes nothing")
    @MainActor
    func timeoutWithdrawsTheRequest() async throws {
        guard let harness = try await ACPFrontendHarness.start(
            environment: Self.undecided, permissionTimeoutSeconds: 1
        ) else { return }
        let prompt = await harness.prompt("[fixture:permission]")
        if let asked = await harness.wire.request(method: "session/request_permission", timeout: .seconds(20)) {
            #expect(await isWithdrawn(asked, on: harness.wire))
            try await harness.answer(#require(asked.id), Self.allow)
        } else {
            Issue.record("The client was never asked.")
        }
        let response = await harness.wire.response(id: prompt, timeout: .seconds(20))
        #expect(response?.result != nil, "\(String(describing: response))")
        await harness.tearDown()
    }

    @Test("cancelling the Turn ends the client's dialog")
    @MainActor
    func cancelWithdrawsTheRequest() async throws {
        guard let harness = try await ACPFrontendHarness.start(environment: Self.undecided) else { return }
        let prompt = await harness.prompt("[fixture:permission]")
        if let asked = await harness.wire.request(method: "session/request_permission", timeout: .seconds(20)) {
            await harness.notify("session/cancel", #"{"sessionId":"\#(harness.sessionID)"}"#)
            #expect(await isWithdrawn(asked, on: harness.wire))
        } else {
            Issue.record("The client was never asked.")
        }
        #expect(await harness.wire.response(id: prompt, timeout: .seconds(20))?.result != nil)
        await harness.tearDown()
    }

    @Test("a client that fails to answer makes no decision, and the prompt goes on", arguments: [
        #""error":{"code":-32603,"message":"no dialog"}"#,
        #""result":{"outcome":{"outcome":"selected","optionId":"unknown"}}"#,
        #""result":{}"#,
    ])
    @MainActor
    func failedAnswerIsNoDecision(_ outcome: String) async throws {
        guard let harness = try await ACPFrontendHarness.start(environment: Self.undecided) else { return }
        let prompt = await harness.prompt("[fixture:permission]")
        if let asked = await harness.wire.request(method: "session/request_permission", timeout: .seconds(20)) {
            try await harness.answer(#require(asked.id), outcome)
        } else {
            Issue.record("The client was never asked.")
        }
        let response = await harness.wire.response(id: prompt, timeout: .seconds(20))
        #expect(response?.result != nil, "\(String(describing: response))")
        await harness.tearDown()
    }
}
