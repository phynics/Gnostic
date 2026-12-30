// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

/// Folds the message updates of one Turn into its assistant text.
///
/// ACP messages are upserts keyed by `messageId` (ADR 0019 section 2). A chunk
/// extends its message, and a whole-message update replaces that message only.
/// The messages join in the order in which the Runtime started them.
package struct ACPAssistantTextFold: Sendable {
    private var order: [String] = []
    private var messages: [String: String] = [:]

    package init() {}

    /// The text of every message, joined.
    package var text: String { order.map { messages[$0] ?? "" }.joined() }

    /// Visits the final messages in start order without joining their text.
    package func orderedMessages() -> some Sequence<String> {
        order.lazy.map { messages[$0] ?? "" }
    }

    /// Applies one update. Returns whether it was a message update with content.
    @discardableResult
    package mutating func apply(_ update: ACPSessionUpdate) -> Bool {
        let messageID: String
        switch update {
        case let .agentMessageChunk(chunk):
            guard case let .text(content) = chunk.content else { return false }
            messageID = chunk.messageId
            messages[messageID, default: ""] += content.text
        case let .agentMessage(message):
            // An update without content changes other fields of the message.
            guard let content = message.content else { return false }
            messageID = message.messageId
            messages[messageID] = Self.text(in: content)
        default:
            return false
        }
        if !order.contains(messageID) { order.append(messageID) }
        return true
    }

    /// The text blocks of `blocks`, joined.
    package static func text(in blocks: [ACPContentBlock]) -> String {
        blocks.reduce(into: "") { text, block in
            if case let .text(content) = block { text += content.text }
        }
    }
}
