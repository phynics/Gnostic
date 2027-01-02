import GnosticProtocol
// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import GnosticCore

struct ACPRenderedNotification: Sendable {
    let method: String
    let params: GnosticJSONValue
}

enum ACPUpdateRenderer {
    static func updates(
        sessionID: String,
        turnID: String,
        update: TurnUpdate,
        replayed: Bool
    ) -> [ACPRenderedNotification] {
        var metadata: [String: GnosticJSONValue] = [
            "clientTurnID": .string(turnID),
            "sequence": .integer(Int64(update.sequence)),
            "kind": .string(update.kind),
            "replayed": .boolean(replayed),
        ]

        var payloads: [GnosticJSONValue] = []
        if update.carriesAssistantText, let text = update.text {
            payloads.append(.dictionary([
                "sessionUpdate": .string("agent_message_chunk"),
                "messageId": .string(agentMessageID(turnID)),
                "content": .dictionary(["type": .string("text"), "text": .string(text)]),
                "_meta": .dictionary(metadata),
            ]))
        }
        if update.updateKind == .thought, let text = update.text {
            payloads.append(.dictionary([
                "sessionUpdate": .string("agent_thought_chunk"),
                "messageId": .string("acp:thought:\(turnID)"),
                "content": .dictionary(["type": .string("text"), "text": .string(text)]),
                "_meta": .dictionary(metadata),
            ]))
        }
        if let toolState = update.toolState {
            payloads.append(toolPayload(toolState, initial: update.updateKind == .toolCall, metadata: metadata))
        }
        for toolState in update.toolStates {
            metadata["compacted"] = .boolean(true)
            payloads.append(toolPayload(toolState, initial: false, metadata: metadata))
        }
        // A plan update holds the whole plan and replaces the plan with its ID. A snapshot
        // holds the latest plan of each ID that retention folded.
        for plan in update.plans {
            var planMetadata = metadata
            planMetadata["compacted"] = .boolean(true)
            payloads.append(planPayload(plan, metadata: planMetadata))
        }
        if let plan = update.plan {
            payloads.append(planPayload(plan, metadata: metadata))
        }

        return payloads.map { payload in
            ACPRenderedNotification(
                method: "session/update",
                params: .dictionary([
                    "sessionId": .string(sessionID),
                    "update": payload,
                ])
            )
        }
    }

    private static func agentMessageID(_ turnID: String) -> String { "acp:agent:\(turnID)" }

    /// An ACP v2 `agent_message`, which replaces the assistant message of a Turn.
    static func replacement(
        sessionID: String,
        turnID: String,
        text: String,
        update: TurnUpdate
    ) -> ACPRenderedNotification {
        ACPRenderedNotification(
            method: "session/update",
            params: .dictionary([
                "sessionId": .string(sessionID),
                "update": .dictionary([
                    "sessionUpdate": .string("agent_message"),
                    "messageId": .string(agentMessageID(turnID)),
                    "content": .array([.dictionary(["type": .string("text"), "text": .string(text)])]),
                    "_meta": .dictionary([
                        "clientTurnID": .string(turnID),
                        "sequence": .integer(Int64(update.sequence)),
                        "kind": .string(update.kind),
                        "replayed": .boolean(false),
                    ]),
                ]),
            ])
        )
    }

    /// An ACP v2 `plan_update`. A plan that lost entries ends in a marker entry and
    /// carries `_meta.truncated`, so a client that ignores `_meta` still sees the cut.
    private static func planPayload(
        _ plan: TurnPlan,
        metadata: [String: GnosticJSONValue]
    ) -> GnosticJSONValue {
        var metadata = metadata
        var entries = plan.entries.map { entry in
            GnosticJSONValue.dictionary([
                "content": .string(entry.content),
                "priority": .string(entry.priority),
                "status": .string(entry.status),
            ])
        }
        if plan.truncated {
            metadata["truncated"] = .boolean(true)
            entries.append(.dictionary([
                "content": .string(TurnUpdate.truncationMarker),
                "priority": .string("low"),
                "status": .string("pending"),
            ]))
        }
        return .dictionary([
            "sessionUpdate": .string("plan_update"),
            "plan": .dictionary([
                "type": .string("items"),
                "planId": .string(plan.planID),
                "entries": .array(entries),
            ]),
            "_meta": .dictionary(metadata),
        ])
    }

    /// An ACP v2 `tool_call_update`. It is a patch: the editor keeps a field that is
    /// omitted here, clears one that is `null`, and replaces `locations` as a whole
    /// list, also with an empty one. ACP v2 takes any string as a status or a kind,
    /// so a word that it does not name is forwarded as it is. A cut state carries
    /// `_meta.truncated`.
    private static func toolPayload(
        _ state: TurnToolState,
        initial: Bool,
        metadata: [String: GnosticJSONValue]
    ) -> GnosticJSONValue {
        var metadata = metadata
        if state.truncated == true { metadata["truncated"] = .boolean(true) }
        var payload: [String: GnosticJSONValue] = [
            "sessionUpdate": .string("tool_call_update"),
            "toolCallId": .string(state.toolCallID),
            "status": .string(state.status),
            "_meta": .dictionary(metadata),
        ]
        if let title = state.title ?? (initial ? state.toolCallID : nil) {
            payload["title"] = .string(title)
        }
        // A Node that sends `locations` sends the whole state, so a kind that it does
        // not have is one to clear. An older Node sends neither.
        if let locations = state.locations {
            payload["kind"] = state.kind.map(GnosticJSONValue.string) ?? .null
            payload["locations"] = .array(locations.map { location in
                var entry: [String: GnosticJSONValue] = ["path": .string(location.path)]
                // ACP takes a line as a `UInt32`.
                if let line = location.line, UInt32(exactly: line) != nil { entry["line"] = .integer(Int64(line)) }
                return .dictionary(entry)
            })
        } else if let kind = state.kind {
            payload["kind"] = .string(kind)
        }
        if let content = state.content {
            payload["content"] = .array([.dictionary([
                "type": .string("content"),
                "content": .dictionary(["type": .string("text"), "text": .string(content)]),
            ])])
        }
        return .dictionary(payload)
    }
}
