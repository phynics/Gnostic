// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticClient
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
            // A valid approval that comes too late.
            #expect(offeredOptions(asked).contains { $0["optionId"] == .string("allow-once") })
            #expect(await isWithdrawn(asked, on: harness.wire))
            try await harness.answer(#require(asked.id), Self.selected("allow-once"))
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

    /// The fixture counts its requests into this file.
    private static func countingEnvironment(_ file: URL, choosing option: String) -> [String: String] {
        [
            "GNOSTIC_ACP_FIXTURE_PERMISSION_COUNT_FILE": file.path,
            "GNOSTIC_ACP_FIXTURE_PERMISSION_OUTCOME": "selected:\(option)",
        ]
    }

    private static func countFile() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("gnostic-permission-count-\(UUID().uuidString)")
    }

    private func offeredOptions(_ asked: JSONRPCRequest) -> [[String: GnosticJSONValue]] {
        guard case let .dictionary(params)? = asked.params, case let .array(options)? = params["options"] else { return [] }
        return options.compactMap { if case let .dictionary(option) = $0 { option } else { nil } }
    }

    private static func selected(_ option: String) -> String {
        #""result":{"outcome":{"outcome":"selected","optionId":"\#(option)"}}"#
    }

    @Test("an editor that chooses allow always is not asked again")
    @MainActor
    func editorLastingAnswerIsNotAskedAgain() async throws {
        let file = Self.countFile()
        defer { try? FileManager.default.removeItem(at: file) }
        guard let harness = try await ACPFrontendHarness.start(
            environment: Self.countingEnvironment(file, choosing: "allow-always")
        ) else { return }
        let prompt = await harness.prompt("[fixture:permission-remembered]")
        if let asked = await harness.wire.request(method: "session/request_permission", timeout: .seconds(20)) {
            #expect(offeredOptions(asked).compactMap { $0["optionId"] } == [
                .string("allow-always"), .string("allow-once"), .string("reject-always"), .string("reject-once"),
            ])
            try await harness.answer(#require(asked.id), Self.selected("allow-always"))
        } else {
            Issue.record("The client was never asked.")
        }
        let response = await harness.wire.response(id: prompt, timeout: .seconds(20))
        #expect(response?.result != nil, "\(String(describing: response))")
        #expect((try? String(contentsOf: file, encoding: .utf8)) == "1")
        await harness.tearDown()
    }

    @Test("a native client that chooses allow always is not asked again")
    @MainActor
    func nativeClientLastingAnswerIsNotAskedAgain() async throws {
        let file = Self.countFile()
        defer { try? FileManager.default.removeItem(at: file) }
        let node = try TimelineTestNode()
        node.fixtureEnvironment = Self.countingEnvironment(file, choosing: "allow-always")
        try await TimelineTestNode.run(node) { node in
            try await node.withSession { session in
                let client = try session.turnClient(timeout: .seconds(5), promptTimeout: .seconds(30))
                let updates = try await client.updates(for: "remembered", timelineID: node.timelineID)
                let turn = Task {
                    try await client.run(
                        message: "[fixture:permission-remembered]", timelineID: node.timelineID, clientTurnID: "remembered"
                    )
                }
                defer { turn.cancel() }
                for try await update in updates {
                    guard let state = update.permissionState, state.permissionStatus == .pending,
                          let always = state.options?.first(where: { $0.optionKind == .allowAlways }) else { continue }
                    let result = try await client.answer(TurnPermissionResponse(
                        permission: state, option: always, timelineID: node.timelineID, clientTurnID: "remembered"
                    ))
                    #expect(result == .accepted)
                }
                _ = try await turn.value
            }
        }
        #expect((try? String(contentsOf: file, encoding: .utf8)) == "1")
    }

    @Test("options that do not fit the live update reach the editor whole", arguments: ["names", "ids"])
    @MainActor
    func cutOptionsAreReadFromTheReplay(longPart: String) async throws {
        let ids = (0..<16).map { longPart == "ids" ? "option-\($0)-\(String(repeating: "i", count: 100))" : "option-\($0)" }
        guard let harness = try await ACPFrontendHarness.start(
            environment: ["GNOSTIC_ACP_FIXTURE_PERMISSION_OUTCOME": "selected:\(ids[15])"]
        ) else { return }
        // A short Turn ID leaves the live update room for the options with cut names.
        let updates = try await harness.turnUpdates(for: longPart)
        let live = Task { () -> TurnPermissionState? in
            for try await update in updates {
                if let state = update.permissionState, state.permissionStatus == .pending { return state }
            }
            return nil
        }
        let deadline = Task {
            try await Task.sleep(for: .seconds(30))
            live.cancel()
        }
        defer { deadline.cancel() }
        let prompt = await harness.prompt("[fixture:permission-long-\(longPart)]", clientTurnID: longPart)
        if let asked = await harness.wire.request(method: "session/request_permission", timeout: .seconds(20)) {
            #expect(offeredOptions(asked).compactMap { $0["optionId"] } == ids.map { .string($0) })
            #expect(offeredOptions(asked).compactMap { $0["name"] } == (0..<16).map {
                .string("Option \($0) \(String(repeating: "n", count: 200))")
            })
            try await harness.answer(#require(asked.id), Self.selected(ids[15]))
        } else {
            Issue.record("The client was never asked.")
        }
        let response = await harness.wire.response(id: prompt, timeout: .seconds(20))
        #expect(response?.result != nil, "\(String(describing: response))")
        // What the editor got is not what the live update held.
        let cut = try #require(try await live.value, "No live permission update arrived.")
        if longPart == "names" {
            #expect(cut.options?.count == 16)
            #expect(cut.options?.allSatisfy { $0.nameTruncated == true } == true)
        } else {
            #expect(cut.options == nil && cut.optionsTruncated == true)
        }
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
