// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

/// Folds the tool call patches of one Turn into whole tool calls.
///
/// A `tool_call_update` is an ACP v2 patch: an omitted field keeps its value,
/// `null` clears it, and `locations` is replaced as a whole list. A call that the
/// fold has not seen starts with the defaults of a client.
package struct ACPToolCallFold: Sendable {
    package struct Call: Sendable, Equatable {
        package let toolCallID: String
        /// The programmatic name of the tool, which stands in for a missing title.
        package var name: String?
        package var title: String?
        package var kind: String?
        /// The Runtime's word for the status, which can be one that this build does not know.
        package var status: String = defaultStatus
        package var locations: [ACPToolCallLocation] = []
        package var rawOutput: ACPValue?
    }

    private static let defaultStatus = "pending"

    /// The tool call IDs, in the order in which the Runtime started them.
    package private(set) var order: [String] = []
    private var calls: [String: Call] = [:]

    package init() {}

    /// Applies one patch. Returns the whole call after it.
    package mutating func apply(_ update: ACPToolCallUpdate) -> Call {
        let id = update.toolCallId
        if calls[id] == nil { order.append(id) }
        var call = calls[id] ?? Call(toolCallID: id)
        let cleared = update.clearedFields
        call.name = update.name ?? (cleared.contains(.name) ? nil : call.name)
        call.title = update.title ?? (cleared.contains(.title) ? nil : call.title)
        call.kind = update.kind ?? (cleared.contains(.kind) ? nil : call.kind)
        call.status = update.status ?? (cleared.contains(.status) ? Self.defaultStatus : call.status)
        call.locations = update.locations ?? (cleared.contains(.locations) ? [] : call.locations)
        call.rawOutput = update.rawOutput ?? (cleared.contains(.rawOutput) ? nil : call.rawOutput)
        calls[id] = call
        return call
    }

    /// Every call, in start order.
    package func orderedCalls() -> [Call] { order.compactMap { calls[$0] } }
}
