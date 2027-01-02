// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
@testable import GnosticACPFrontend
import GnosticProtocol
import Testing

@Suite("ACP permission bridge")
struct ACPPermissionBridgeTests {
    private func response(outcome: String, optionID: String? = nil) -> GnosticJSONValue {
        var fields: [String: GnosticJSONValue] = ["outcome": .string(outcome)]
        if let optionID { fields["optionId"] = .string(optionID) }
        return .dictionary(["outcome": .dictionary(fields)])
    }

    @Test("The frontend keeps command and tool subjects distinct and marks incomplete requests")
    func permissionSubjects() throws {
        func fields(_ detail: TurnPermissionDetail?, unavailable: Bool = false) throws -> [String: GnosticJSONValue] {
            let state = TurnPermissionState(
                correlationID: "c", toolCallID: "t", title: "Action", status: "pending",
                detail: detail, titleTruncated: true, detailUnavailable: unavailable
            )
            guard case let .dictionary(result) = ACPPermissionBridge.parameters(sessionID: "s", state: state) else {
                throw CancellationError()
            }
            return result
        }
        let command = try fields(.init(kind: .command, text: "echo hello", cwd: "/here"))
        #expect(command["subject"] == .dictionary([
            "type": .string("command"), "command": .string("echo hello"), "cwd": .string("/here"), "toolCallId": .string("t"),
        ]))
        #expect(command["title"] == .string("Action [title truncated]"))
        let input = try fields(.init(kind: .toolInput, text: #"{"path":"a"}"#))
        guard case let .dictionary(subject)? = input["subject"],
              case let .dictionary(call)? = subject["toolCall"] else {
            Issue.record("Expected a tool call")
            return
        }
        #expect(call["rawInput"] == .dictionary(["path": .string("a")]))
        let replay = try fields(nil, unavailable: true)
        #expect(replay["title"] == .string("Action [title truncated] [action unavailable on replay]"))
        let oversized = TurnPermissionDetail(kind: .command, text: String(repeating: "x", count: 65_535) + "é", cwd: "/")
        #expect(oversized.truncated)
        #expect(oversized.text.utf8.count == 65_535)
        #expect(try fields(oversized)["title"] == .string("Action [title truncated] [action truncated]"))
    }

    @Test("An action of a kind that this build does not know is shown as text")
    func unknownDetailKindIsShownAsText() throws {
        let raw = #"{"kind":"future_value","text":"{\"path\":\"a\"}","cwd":"/here","truncated":false}"#
        let detail = try JSONDecoder().decode(TurnPermissionDetail.self, from: Data(raw.utf8))
        let state = TurnPermissionState(
            correlationID: "c", toolCallID: "t", title: "Action", status: "pending", detail: detail
        )
        guard case let .dictionary(fields) = ACPPermissionBridge.parameters(sessionID: "s", state: state) else {
            throw CancellationError()
        }

        #expect(fields["description"] == .string(#"{"path":"a"}"#))
        // Neither a command nor raw tool input: this build cannot tell which it is.
        guard case let .dictionary(subject)? = fields["subject"],
              case let .dictionary(call)? = subject["toolCall"] else {
            Issue.record("Expected a tool call")
            return
        }
        #expect(call["rawInput"] == nil)
    }

    private static let runtimeOptions = [
        TurnPermissionOption(optionID: "allow-always", name: "Always allow", kind: "allow_always"),
        TurnPermissionOption(optionID: "allow-once", name: "Allow once", kind: "allow_once"),
        TurnPermissionOption(optionID: "reject-always", name: "Always reject", kind: "reject_always"),
        TurnPermissionOption(optionID: "other", name: "Ask me later", kind: "later"),
    ]

    private func offered(_ state: TurnPermissionState) -> [GnosticJSONValue] {
        guard case let .dictionary(fields) = ACPPermissionBridge.parameters(sessionID: "s", state: state),
              case let .array(options)? = fields["options"] else { return [] }
        return options
    }

    private static func option(_ id: String, _ name: String, _ kind: String) -> GnosticJSONValue {
        .dictionary(["optionId": .string(id), "name": .string(name), "kind": .string(kind)])
    }

    @Test("the options of the Runtime are offered with their IDs, names and kinds")
    func runtimeOptionsAreOffered() {
        let state = TurnPermissionState(
            correlationID: "c", toolCallID: "t", title: "Action", status: "pending", options: Self.runtimeOptions
        )

        #expect(offered(state) == Self.runtimeOptions.map { Self.option($0.optionID, $0.name, $0.kind) })
    }

    @Test("only an offered option of the Runtime is a decision")
    func runtimeSelections() {
        let state = TurnPermissionState(
            correlationID: "c", toolCallID: "t", title: "Action", status: "pending", options: Self.runtimeOptions
        )
        func answer(_ optionID: String) -> ACPPermissionBridge.Answer? {
            ACPPermissionBridge.answer(from: response(outcome: "selected", optionID: optionID), to: state)
        }

        #expect(answer("allow-always") == .chose(Self.runtimeOptions[0]))
        #expect(answer("other") == .chose(Self.runtimeOptions[3]))
        #expect(answer("allow_once") == nil)
    }

    @Test("a cancelled client answer is undecided, not a denial")
    func cancelledIsUndecided() {
        #expect(ACPPermissionBridge.answer(from: response(outcome: "cancelled")) == .undecided)
    }

    @Test("only an explicit option selection is a decision")
    func explicitSelections() {
        #expect(ACPPermissionBridge.answer(from: response(outcome: "selected", optionID: "allow_once")) == .approved)
        #expect(ACPPermissionBridge.answer(from: response(outcome: "selected", optionID: "reject_once")) == .denied)
    }

    @Test("a malformed answer is not a decision")
    func malformedAnswers() {
        #expect(ACPPermissionBridge.answer(from: response(outcome: "selected", optionID: "allow_always")) == nil)
        #expect(ACPPermissionBridge.answer(from: response(outcome: "selected")) == nil)
        #expect(ACPPermissionBridge.answer(from: .dictionary([:])) == nil)
    }

    private func silentClient() -> Task<GnosticJSONValue, any Error> {
        Task {
            try await Task.sleep(for: .seconds(60))
            return .dictionary([:])
        }
    }

    @Test("a silent client stops holding the prompt when the Node withdraws the request")
    func silentClientIsBounded() async throws {
        let answer = try await ACPPermissionBridge.answerUnlessWithdrawn(from: silentClient(), isWithdrawn: { true })

        #expect(answer == nil)
    }

    @Test("a session close during the wait still ends the prompt")
    func sessionCloseIsNotAQuietExpiry() async {
        let request = silentClient()
        request.cancel()

        await #expect(throws: CancellationError.self) {
            _ = try await ACPPermissionBridge.answerUnlessWithdrawn(from: request, isWithdrawn: { false })
        }
    }

    @Test("an answer before a withdrawal is returned")
    func answerBeforeAWithdrawal() async throws {
        let answer = try await ACPPermissionBridge.answerUnlessWithdrawn(
            from: Task { self.response(outcome: "cancelled") },
            isWithdrawn: { false }
        )

        #expect(answer == response(outcome: "cancelled"))
    }

    @Test("a client failure is not a quiet withdrawal")
    func clientFailureIsThrown() async {
        struct ClientFailure: Error {}
        await #expect(throws: ClientFailure.self) {
            _ = try await ACPPermissionBridge.answerUnlessWithdrawn(
                from: Task { throw ClientFailure() },
                isWithdrawn: { false }
            )
        }
    }
}
