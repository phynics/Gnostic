// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
@testable import GnosticACPFrontend
import GnosticClient
import GnosticCore
import GnosticProtocol
import Testing

/// ADR 0021 "Timeline journal": a Timeline whose committed journal is corrupt is
/// quarantined read-only. A Turn on it fails with a distinct, non-retryable
/// `timelineQuarantined` code, and `gnostic acp` hands that code to the client.
@Suite("gnostic acp quarantined Timeline", .serialized)
struct ACPQuarantinedTimelineTests {
    @Test("a Node's timelineQuarantined rejection reaches an ACP client as a structured, non-retryable error")
    func clientSeesTimelineQuarantined() async throws {
        let wire = ACPWireCapture()
        let session = JSONRPCSession(
            handler: { _ in
                // The error the Turn client throws for the Node's wire rejection.
                throw await RemoteTurnClient.remoteError(
                    GnosticClientError.callFailed(reasonCode: "timelineQuarantined", statusCode: 423, retryable: false),
                    ofTurn: true
                )
            },
            output: { data in wire.record(frame: data) }
        )
        await session.receive(Data(
            (#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":2}}"# + "\n").utf8
        ))
        _ = await wire.response(id: 1, timeout: .seconds(5))
        await session.receive(Data(
            (#"{"jsonrpc":"2.0","id":2,"method":"session/prompt","params":{"sessionId":"s","prompt":[]}}"# + "\n").utf8
        ))

        let response = try #require(await wire.response(id: 2, timeout: .seconds(5)))
        let error = try #require(response.error, "The prompt on a quarantined Timeline succeeded.")
        #expect(error.code == JSONRPCErrorCode.invalidState.rawValue)
        #expect(error.data == .dictionary(["gnosticCode": .string("timelineQuarantined")]))
        #expect(error.message == RemoteTurnClientError.timelineQuarantined.errorDescription)
        #expect(!error.message.contains("/"), "The error message names a path.")
    }

    /// 0.6.0 does not know `sessionOptionsUnknown`, so its `remoteError` hands
    /// the client error to `JSONRPCSession`, which is unchanged since 0.6.0.
    @Test("a 0.6.0 gnostic acp answers sessionOptionsUnknown as a failed prompt")
    func olderClientSeesAFailedPrompt() async throws {
        let wire = ACPWireCapture()
        let session = JSONRPCSession(
            handler: { _ in
                throw GnosticClientError.callFailed(reasonCode: "sessionOptionsUnknown", statusCode: 500, retryable: false)
            },
            output: { data in wire.record(frame: data) }
        )
        await session.receive(Data(
            (#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":2}}"# + "\n").utf8
        ))
        _ = await wire.response(id: 1, timeout: .seconds(5))
        await session.receive(Data(
            (#"{"jsonrpc":"2.0","id":2,"method":"session/prompt","params":{"sessionId":"s","prompt":[]}}"# + "\n").utf8
        ))

        let response = try #require(await wire.response(id: 2, timeout: .seconds(5)))
        let error = try #require(response.error)
        #expect(error.code == JSONRPCErrorCode.internalError.rawValue)
        #expect(error.message == "Internal error")
        #expect(error.data == nil)
    }

    @Test("a Node's reason code maps to the ACP error of the call that failed")
    @MainActor
    func reasonCodesOfTurnsAndTimelineCalls() {
        func mapped(_ code: String, ofTurn: Bool) -> any Error {
            RemoteTurnClient.remoteError(
                GnosticClientError.callFailed(reasonCode: code, statusCode: 409, retryable: false, message: "No."), ofTurn: ofTurn
            )
        }
        #expect(mapped("projectUnavailable", ofTurn: false) as? ProjectSelectionError == .unavailable)
        #expect(mapped("projectUnavailable", ofTurn: true) is GnosticClientError)
        #expect((mapped("timelineBusy", ofTurn: true) as? RemoteTurnClientError)?.gnosticCode == "timelineBusy")
        #expect(mapped("timelineBusy", ofTurn: false) is GnosticClientError)
        let unknown = mapped("sessionOptionsUnknown", ofTurn: true) as? RemoteTurnClientError
        #expect(unknown?.gnosticCode == "sessionOptionsUnknown")
    }

    @Test("a Timeline call and a Turn report a missing Runtime instance with the same codes")
    @MainActor
    func runtimeInstanceErrorCodes() throws {
        let id = UUID()
        let errors: [(GnosticClientError, Bool, String)] = [
            (.runtimeInstanceUnavailable(id), false, "runtimeUnavailable"),
            (.runtimeInstanceUnavailable(id), true, "runtimeUnavailable"),
            (.runtimeInstanceAmbiguous(id), false, "ambiguousRuntime"),
        ]
        for (error, ofTurn, code) in errors {
            let mapped = try #require(RemoteTurnClient.remoteError(error, ofTurn: ofTurn) as? RemoteTurnClientError)
            #expect(mapped.gnosticCode == code)
            #expect(mapped.errorDescription?.contains("Ascendant") == false)
        }
    }
}
