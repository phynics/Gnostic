// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticCore
import GnosticProtocol

enum ACPPermissionBridge {
    static func parameters(sessionID: String, state: TurnPermissionState) -> GnosticJSONValue {
        var title = state.title
        if state.titleTruncated == true { title += " [title truncated]" }
        if state.detailUnavailable == true { title += " [action unavailable on replay]" }
        if state.detail?.truncated == true { title += " [action truncated]" }
        var fields: [String: GnosticJSONValue] = [
            "sessionId": .string(sessionID),
            "title": .string(title),
            "subject": subject(state, title: title),
            "options": .array([
                .dictionary([
                    "optionId": .string("allow_once"),
                    "name": .string("Allow once"),
                    "kind": .string("allow_once"),
                ]),
                .dictionary([
                    "optionId": .string("reject_once"),
                    "name": .string("Reject once"),
                    "kind": .string("reject_once"),
                ]),
            ]),
        ]
        if let detail = state.detail, detail.truncated || detail.kind == .other {
            fields["description"] = .string(detail.text)
        }
        return .dictionary(fields)
    }

    private static func subject(_ state: TurnPermissionState, title: String) -> GnosticJSONValue {
        if let detail = state.detail, detail.kind == .command, let cwd = detail.cwd {
            return .dictionary([
                "type": .string("command"), "command": .string(detail.text),
                "cwd": .string(cwd), "toolCallId": .string(state.toolCallID),
            ])
        }
        var call: [String: GnosticJSONValue] = [
            "toolCallId": .string(state.toolCallID), "title": .string(title), "status": .string("pending"),
        ]
        if let detail = state.detail, detail.kind == .toolInput, !detail.truncated {
            call["rawInput"] = try? JSONDecoder().decode(GnosticJSONValue.self, from: Data(detail.text.utf8))
        }
        return .dictionary(["type": .string("tool_call"), "toolCall": .dictionary(call)])
    }

    /// What an ACP client said about one permission request.
    enum Answer: Equatable {
        case approved
        case denied
        /// The client ended the request without deciding. This is not a denial.
        case undecided
    }

    /// Reads a client's response, or returns `nil` when it is malformed.
    static func answer(from response: GnosticJSONValue) -> Answer? {
        guard case let .dictionary(root) = response,
              case let .dictionary(outcome)? = root["outcome"],
              case let .string(kind)? = outcome["outcome"] else { return nil }
        if kind == "cancelled" { return .undecided }
        guard kind == "selected", case let .string(optionID)? = outcome["optionId"] else { return nil }
        switch optionID {
        case "allow_once": return .approved
        case "reject_once": return .denied
        default: return nil
        }
    }

    /// Waits for a client's answer no longer than the Node's own bound, so a
    /// silent client cannot hold the prompt after the Node has moved on.
    ///
    /// - Returns: The answer, or `nil` when the bound passed. The caller stops
    ///   waiting, but the client is not told, and a later answer is dropped.
    /// - Throws: The request's failure, including a cancellation from a session close.
    static func boundedAnswer(
        from request: Task<GnosticJSONValue, any Error>,
        bound: Duration = AscendantPermissionCoordinator.defaultUnansweredBound
    ) async throws -> GnosticJSONValue? {
        let expiry = Task { () -> Bool in
            guard (try? await Task.sleep(for: bound)) != nil else { return false }
            request.cancel()
            return true
        }
        defer { expiry.cancel() }
        do {
            // A stopping session cancels the prompt, which must not wait for the client.
            return try await withTaskCancellationHandler { try await request.value } onCancel: { request.cancel() }
        } catch is CancellationError {
            // Only the bound withdraws quietly. A session close still ends the prompt.
            expiry.cancel()
            guard await expiry.value else { throw CancellationError() }
            return nil
        }
    }
}
