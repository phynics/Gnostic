// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticProtocol

enum ACPPermissionBridge {
    /// The choices for a request without the Runtime's options: from a 0.6.0
    /// Node, or when the replay cannot supply them either.
    private static let yesOrNo = [
        TurnPermissionOption(optionID: "allow_once", name: "Allow once", kind: "allow_once"),
        TurnPermissionOption(optionID: "reject_once", name: "Reject once", kind: "reject_once"),
    ]

    private static func runtimeOptions(of state: TurnPermissionState) -> [TurnPermissionOption]? {
        state.options.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Whether the state lacks options or parts of their names. A live update is
    /// cut to stay small, and the replay of the Turn can have the rest.
    static func hasCutOptions(_ state: TurnPermissionState) -> Bool {
        state.optionsTruncated == true || state.options?.contains { $0.nameTruncated == true } == true
    }

    static func parameters(sessionID: String, state: TurnPermissionState) -> GnosticJSONValue {
        var title = state.title
        if state.titleTruncated == true { title += " [title truncated]" }
        if state.detailUnavailable == true { title += " [action unavailable on replay]" }
        if state.detail?.truncated == true { title += " [action truncated]" }
        if state.optionsTruncated == true { title += " [options left out]" }
        var fields: [String: GnosticJSONValue] = [
            "sessionId": .string(sessionID),
            "title": .string(title),
            "subject": subject(state, title: title),
            "options": .array((runtimeOptions(of: state) ?? yesOrNo).map { option in
                .dictionary([
                    "optionId": .string(option.optionID),
                    "name": .string(option.nameTruncated == true ? option.name + " [name truncated]" : option.name),
                    "kind": .string(option.kind),
                ])
            }),
        ]
        // The client must also see an action of a kind that this build does not know.
        if let detail = state.detail, detail.truncated || detail.detailKind == .other || detail.detailKind == nil {
            fields["description"] = .string(detail.text)
        }
        return .dictionary(fields)
    }

    private static func subject(_ state: TurnPermissionState, title: String) -> GnosticJSONValue {
        if let detail = state.detail, detail.detailKind == .command, let cwd = detail.cwd {
            return .dictionary([
                "type": .string("command"), "command": .string(detail.text),
                "cwd": .string(cwd), "toolCallId": .string(state.toolCallID),
            ])
        }
        var call: [String: GnosticJSONValue] = [
            "toolCallId": .string(state.toolCallID), "title": .string(title), "status": .string("pending"),
        ]
        if let detail = state.detail, detail.detailKind == .toolInput, !detail.truncated {
            call["rawInput"] = try? JSONDecoder().decode(GnosticJSONValue.self, from: Data(detail.text.utf8))
        }
        return .dictionary(["type": .string("tool_call"), "toolCall": .dictionary(call)])
    }

    /// What an ACP client said about one permission request.
    enum Answer: Equatable {
        case approved
        case denied
        /// One of the options of the Runtime.
        case chose(TurnPermissionOption)
        /// The client ended the request without deciding. This is not a denial.
        case undecided
    }

    /// Reads a client's response to the request for `state`, or returns `nil`
    /// when it is malformed or names an option that the client was not offered.
    static func answer(from response: GnosticJSONValue, to state: TurnPermissionState? = nil) -> Answer? {
        guard case let .dictionary(root) = response,
              case let .dictionary(outcome)? = root["outcome"],
              case let .string(kind)? = outcome["outcome"] else { return nil }
        if kind == "cancelled" { return .undecided }
        guard kind == "selected", case let .string(optionID)? = outcome["optionId"] else { return nil }
        if let options = state.flatMap(runtimeOptions) {
            return options.first { $0.optionID == optionID }.map(Answer.chose)
        }
        switch optionID {
        case "allow_once": return .approved
        case "reject_once": return .denied
        default: return nil
        }
    }

    /// Waits for a client's answer until the Node withdraws the request, so a
    /// silent client cannot hold the prompt after the Node has moved on.
    ///
    /// - Returns: The answer, or `nil` when the request was withdrawn. The client
    ///   is told to end its dialog, and a later answer is dropped.
    /// - Throws: The request's failure, including a cancellation from a session close.
    static func answerUnlessWithdrawn(
        from request: Task<GnosticJSONValue, any Error>,
        isWithdrawn: @escaping @Sendable () async -> Bool
    ) async throws -> GnosticJSONValue? {
        let withdrawal = Task { () -> Bool in
            while await !isWithdrawn() {
                guard (try? await Task.sleep(for: .milliseconds(40))) != nil else { return false }
            }
            request.cancel()
            return true
        }
        defer { withdrawal.cancel() }
        do {
            // A stopping session cancels the prompt, which must not wait for the client.
            return try await withTaskCancellationHandler { try await request.value } onCancel: { request.cancel() }
        } catch is CancellationError {
            // Only the Node withdraws quietly. A session close still ends the prompt.
            withdrawal.cancel()
            guard await withdrawal.value else { throw CancellationError() }
            return nil
        }
    }
}
