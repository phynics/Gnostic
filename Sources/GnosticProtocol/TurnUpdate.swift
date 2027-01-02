// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation

/// The declared vocabulary of ``TurnUpdate/kind`` values.
///
/// The wire representation stays a `String` so that a peer emitting a kind
/// from a newer build decodes without loss. Use ``TurnUpdate/updateKind``
/// to read a kind that this build understands.
public enum TurnUpdateKind: String, Codable, Sendable, Equatable, CaseIterable {
    /// Incremental assistant output produced while a Turn runs.
    case assistantText = "assistant_text"
    /// Assistant output accumulated by retention compaction.
    case assistantTextSnapshot = "assistant_text_snapshot"
    /// Incremental Runtime thought (reasoning) text. It is never assistant text.
    case thought
    /// The Runtime's current plan. Each update holds the whole plan and replaces
    /// the plan with the same ``TurnPlan/planID``.
    case plan
    /// The first update announcing a tool call.
    case toolCall = "tool_call"
    /// A subsequent state change for an announced tool call.
    case toolState = "tool_state"
    /// A permission request or its resolution.
    case permissionState = "permission_state"
    /// The terminal update for a Turn that produced a result.
    case completion
    /// The terminal update for a cancelled Turn.
    case cancellation
    /// The terminal update for a failed Turn.
    case error
}

/// The declared vocabulary of ``TurnToolState/status`` values.
public enum TurnToolStatus: String, Codable, Sendable, Equatable, CaseIterable {
    /// The tool call is announced but has not started executing.
    case pending
    /// The tool call is executing.
    case inProgress = "in_progress"
    /// The tool call finished successfully.
    case completed
    /// The tool call failed.
    case failed
    /// The tool call was cancelled before it finished.
    case cancelled
}

/// The declared vocabulary of ``TurnPermissionState/status`` values.
public enum TurnPermissionStatus: String, Codable, Sendable, Equatable, CaseIterable {
    /// The request is awaiting a decision.
    case pending
    /// The client approved the request, or chose an option of a kind that the
    /// Node does not know. ``TurnPermissionState/selectedOptionID`` names the
    /// chosen option.
    case selected
    /// The client denied the request.
    case denied
    /// The host could not commit or mediate the permission decision.
    case unavailable
    /// The host withdrew the request because the connection was lost.
    case connectionLost = "connection_lost"
}


/// One step of a ``TurnPlan``.
public struct TurnPlanEntry: Codable, Sendable, Equatable {
    /// The step's description, at most 120 bytes. A longer one ends in ``TurnUpdate/truncationMarker``.
    public let content: String
    /// The Runtime's priority, usually `high`, `medium` or `low`.
    public let priority: String
    /// The Runtime's status, usually `pending`, `in_progress` or `completed`.
    public let status: String

    public init(content: String, priority: String, status: String) {
        self.content = content
        self.priority = priority
        self.status = status
    }
}

/// A Runtime plan, bounded to fit one ``TurnUpdate``.
///
/// A plan update replaces the plan with the same ``planID``: it holds every step,
/// not a change to the previous plan. A consumer replaces and never appends. A plan
/// over the bound keeps its leading entries and sets ``truncated``. The journal
/// keeps the whole plan.
public struct TurnPlan: Codable, Sendable, Equatable {
    /// The Runtime's plan identifier.
    public let planID: String
    /// The plan's steps, in order. At most 32, and fewer when they do not fit one update.
    public let entries: [TurnPlanEntry]
    /// Whether the plan lost entries to the bound. The rendered ACP plan then ends in a
    /// marker entry.
    public let truncated: Bool

    public init(planID: String, entries: [TurnPlanEntry], truncated: Bool = false) {
        self.planID = planID
        self.entries = entries
        self.truncated = truncated
    }

    private enum CodingKeys: String, CodingKey { case planID, entries, truncated }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        planID = try container.decode(String.self, forKey: .planID)
        entries = try container.decode([TurnPlanEntry].self, forKey: .entries)
        truncated = try container.decodeIfPresent(Bool.self, forKey: .truncated) ?? false
    }
}

/// A file that a tool call touches.
public struct TurnToolLocation: Codable, Sendable, Equatable {
    /// The path as the Runtime sent it. A Node drops a long path and never shortens it.
    public let path: String
    public let line: Int?

    public init(path: String, line: Int? = nil) {
        self.path = path
        self.line = line
    }
}

/// The whole state of one tool call, bounded to fit one ``TurnUpdate``.
public struct TurnToolState: Codable, Sendable, Equatable {
    public let toolCallID: String
    public let title: String?
    public let status: String
    public let content: String?
    /// The ACP tool kind, for example `edit`.
    public let kind: String?
    /// The files of the call. `nil` from an older Node. Empty when there is none to show.
    public let locations: [TurnToolLocation]?
    /// Whether a part of the state, such as the title, the output or a location, was cut.
    public let truncated: Bool?

    public init(toolCallID: String, title: String? = nil, status: String, content: String? = nil) {
        self.init(toolCallID: toolCallID, title: title, status: status, content: content, kind: nil, locations: nil)
    }

    public init(
        toolCallID: String, title: String? = nil, status: String, content: String? = nil,
        kind: String?, locations: [TurnToolLocation]?, truncated: Bool? = nil
    ) {
        self.toolCallID = toolCallID
        self.title = title
        self.status = status
        self.content = content
        self.kind = kind
        self.locations = locations
        self.truncated = truncated
    }

    /// Creates a tool state from a declared status.
    public init(toolCallID: String, title: String? = nil, status: TurnToolStatus, content: String? = nil) {
        self.init(toolCallID: toolCallID, title: title, status: status.rawValue, content: content)
    }

    /// The declared status, or `nil` when the peer sent a status this build
    /// does not know.
    public var toolStatus: TurnToolStatus? { .init(rawValue: status) }
}

public struct TurnPermissionState: Codable, Sendable, Equatable {
    public let correlationID: String
    public let toolCallID: String
    public let title: String
    public let status: String

    /// Present only on a pending request.
    public let detail: TurnPermissionDetail?
    /// True when the title was shortened. Absent on older updates.
    public let titleTruncated: Bool?
    /// True when replay cannot supply the original detail.
    public let detailUnavailable: Bool?
    /// The choices of a pending request. `nil` from an older Node, or when they
    /// were left out. A live event can carry shorter names than the replay.
    public let options: [TurnPermissionOption]?
    /// True when some or all options were left out. A live event that carries
    /// none has them in the replay of the Turn.
    public let optionsTruncated: Bool?
    /// The chosen option, in the state of a resolved request.
    public let selectedOptionID: String?

    public init(correlationID: String, toolCallID: String, title: String, status: String) {
        self.init(correlationID: correlationID, toolCallID: toolCallID, title: title, status: status, detail: nil)
    }

    public init(
        correlationID: String, toolCallID: String, title: String, status: String,
        detail: TurnPermissionDetail?, titleTruncated: Bool? = nil, detailUnavailable: Bool? = nil
    ) {
        self.init(
            correlationID: correlationID, toolCallID: toolCallID, title: title, status: status, detail: detail,
            titleTruncated: titleTruncated, detailUnavailable: detailUnavailable, options: nil
        )
    }

    /// Creates a permission state with the Runtime's options.
    public init(
        correlationID: String, toolCallID: String, title: String, status: String,
        detail: TurnPermissionDetail? = nil, titleTruncated: Bool? = nil, detailUnavailable: Bool? = nil,
        options: [TurnPermissionOption]?, optionsTruncated: Bool? = nil, selectedOptionID: String? = nil
    ) {
        self.options = options
        self.optionsTruncated = optionsTruncated
        self.selectedOptionID = selectedOptionID
        self.detail = status == TurnPermissionStatus.pending.rawValue ? detail : nil
        self.titleTruncated = titleTruncated
        self.detailUnavailable = detailUnavailable
        self.correlationID = correlationID
        self.toolCallID = toolCallID
        self.title = title
        self.status = status
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            correlationID: try fields.decode(String.self, forKey: .correlationID),
            toolCallID: try fields.decode(String.self, forKey: .toolCallID),
            title: try fields.decode(String.self, forKey: .title),
            status: try fields.decode(String.self, forKey: .status),
            detail: try fields.decodeIfPresent(TurnPermissionDetail.self, forKey: .detail),
            titleTruncated: try fields.decodeIfPresent(Bool.self, forKey: .titleTruncated),
            detailUnavailable: try fields.decodeIfPresent(Bool.self, forKey: .detailUnavailable),
            options: try fields.decodeIfPresent([TurnPermissionOption].self, forKey: .options),
            optionsTruncated: try fields.decodeIfPresent(Bool.self, forKey: .optionsTruncated),
            selectedOptionID: try fields.decodeIfPresent(String.self, forKey: .selectedOptionID)
        )
    }

    /// Creates a permission state from a declared status.
    public init(correlationID: String, toolCallID: String, title: String, status: TurnPermissionStatus) {
        self.init(correlationID: correlationID, toolCallID: toolCallID, title: title, status: status.rawValue)
    }

    /// The declared status, or `nil` when the peer sent a status this build
    /// does not know.
    public var permissionStatus: TurnPermissionStatus? { .init(rawValue: status) }
}

/// A replayable, transport-neutral update emitted for an identified
/// Turn. The ACP adapter maps these values to `session/update` notifications.
public struct TurnUpdate: Codable, Sendable, Equatable {
    public let protocolMajor: Int
    public let sequence: Int
    public let kind: String
    public let text: String?
    public let toolState: TurnToolState?
    public let toolStates: [TurnToolState]
    public let permissionState: TurnPermissionState?
    public let permissionStates: [TurnPermissionState]
    /// The plan of a ``TurnUpdateKind/plan`` update.
    public let plan: TurnPlan?
    /// The latest plan for each plan ID that retention folded into a snapshot.
    public let plans: [TurnPlan]
    public let terminal: Bool
    public let reasonCode: String?
    public let statusCode: Int?
    public let retryable: Bool?

    public init(
        sequence: Int,
        kind: String,
        text: String? = nil,
        toolState: TurnToolState? = nil,
        toolStates: [TurnToolState] = [],
        permissionState: TurnPermissionState? = nil,
        permissionStates: [TurnPermissionState] = [],
        plan: TurnPlan? = nil,
        plans: [TurnPlan] = [],
        terminal: Bool = false,
        reasonCode: String? = nil,
        statusCode: Int? = nil,
        retryable: Bool? = nil,
        protocolMajor: Int = GnosticProtocol.currentMajor
    ) {
        self.protocolMajor = protocolMajor
        self.sequence = sequence
        self.kind = kind
        self.text = text
        self.toolState = toolState
        self.toolStates = toolStates
        self.permissionState = permissionState
        self.permissionStates = permissionStates
        self.plan = plan
        self.plans = plans
        self.terminal = terminal
        self.reasonCode = reasonCode.map(GnosticWirePayload.boundedIdentifier)
        self.statusCode = statusCode.map(GnosticProtocol.boundedStatusCode)
        self.retryable = retryable
    }

    /// Creates an update from a declared kind.
    public init(
        sequence: Int,
        kind: TurnUpdateKind,
        text: String? = nil,
        toolState: TurnToolState? = nil,
        toolStates: [TurnToolState] = [],
        permissionState: TurnPermissionState? = nil,
        permissionStates: [TurnPermissionState] = [],
        plan: TurnPlan? = nil,
        plans: [TurnPlan] = [],
        terminal: Bool = false,
        reasonCode: String? = nil,
        statusCode: Int? = nil,
        retryable: Bool? = nil,
        protocolMajor: Int = GnosticProtocol.currentMajor
    ) {
        self.init(
            sequence: sequence,
            kind: kind.rawValue,
            text: text,
            toolState: toolState,
            toolStates: toolStates,
            permissionState: permissionState,
            permissionStates: permissionStates,
            plan: plan,
            plans: plans,
            terminal: terminal,
            reasonCode: reasonCode,
            statusCode: statusCode,
            retryable: retryable,
            protocolMajor: protocolMajor
        )
    }

    /// The declared kind, or `nil` when the peer sent a kind this build does
    /// not know.
    public var updateKind: TurnUpdateKind? { .init(rawValue: kind) }

    /// Ends text that retention or a size bound cut.
    package static let truncationMarker = "…[truncated]"

    /// The sequence of the report of a 0.6.0 Node that routes a Turn and lost
    /// its owner. Real updates start at 1, so this can never be saved as a
    /// replay cursor.
    package static let observationLostSequence = 0

    /// Whether ``text`` holds assistant output, whether streamed live or
    /// accumulated by retention compaction.
    public var carriesAssistantText: Bool {
        switch updateKind {
        case .assistantText, .assistantTextSnapshot: true
        default: false
        }
    }

    /// This update without its assistant text, or `nil` when it holds nothing else.
    package var withoutAssistantText: TurnUpdate? {
        guard carriesAssistantText else { return self }
        guard toolState != nil || permissionState != nil || plan != nil
            || !toolStates.isEmpty || !permissionStates.isEmpty || !plans.isEmpty else { return nil }
        return TurnUpdate(
            sequence: sequence, kind: kind, toolState: toolState, toolStates: toolStates,
            permissionState: permissionState, permissionStates: permissionStates, plan: plan, plans: plans,
            terminal: terminal, reasonCode: reasonCode, statusCode: statusCode, retryable: retryable,
            protocolMajor: protocolMajor
        )
    }

    /// Whether this update terminates its Turn without a result. A successful
    /// ``TurnUpdateKind/completion`` is terminal but not a failure.
    public var isTerminalFailure: Bool {
        switch updateKind {
        case .error, .cancellation: true
        default: false
        }
    }

    private enum CodingKeys: String, CodingKey {
        case protocolMajor, sequence, kind, text, toolState, toolStates, permissionState, permissionStates, plan, plans, terminal, reasonCode, statusCode, retryable
    }

    /// Omits an empty ``plans`` so an update without a plan encodes as it did before plans existed.
    public func encode(to encoder: Encoder) throws {
        try encode(to: encoder, protocolMajor: protocolMajor)
    }

    /// Encodes the update for a stored record, whose protocol major the storage code sets.
    package func encode(storedIn encoder: any Encoder, protocolMajor: Int) throws {
        try encode(to: encoder, protocolMajor: protocolMajor)
    }

    private func encode(to encoder: any Encoder, protocolMajor: Int) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(protocolMajor, forKey: .protocolMajor)
        try container.encode(sequence, forKey: .sequence)
        try container.encode(kind, forKey: .kind)
        try container.encodeIfPresent(text, forKey: .text)
        try container.encodeIfPresent(toolState, forKey: .toolState)
        try container.encode(toolStates, forKey: .toolStates)
        try container.encodeIfPresent(permissionState, forKey: .permissionState)
        try container.encode(permissionStates, forKey: .permissionStates)
        try container.encodeIfPresent(plan, forKey: .plan)
        if !plans.isEmpty { try container.encode(plans, forKey: .plans) }
        try container.encode(terminal, forKey: .terminal)
        try container.encodeIfPresent(reasonCode, forKey: .reasonCode)
        try container.encodeIfPresent(statusCode, forKey: .statusCode)
        try container.encodeIfPresent(retryable, forKey: .retryable)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let protocolMajor = try GnosticProtocol.decodeMajor(from: container, key: .protocolMajor)
        try self.init(fields: container, protocolMajor: protocolMajor)
    }

    /// Decodes an update from a stored record. The stored protocol major has no meaning for a
    /// reader, and the update gets the major of this build, because replay sends it on the wire.
    package init(storedIn decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(fields: container, protocolMajor: GnosticProtocol.currentMajor)
    }

    private init(fields container: KeyedDecodingContainer<CodingKeys>, protocolMajor: Int) throws {
        self.protocolMajor = protocolMajor
        sequence = try container.decode(Int.self, forKey: .sequence)
        kind = try container.decode(String.self, forKey: .kind)
        text = try container.decodeIfPresent(String.self, forKey: .text)
        toolState = try container.decodeIfPresent(TurnToolState.self, forKey: .toolState)
        toolStates = try container.decodeIfPresent([TurnToolState].self, forKey: .toolStates) ?? []
        permissionState = try container.decodeIfPresent(TurnPermissionState.self, forKey: .permissionState)
        permissionStates = try container.decodeIfPresent([TurnPermissionState].self, forKey: .permissionStates) ?? []
        plan = try container.decodeIfPresent(TurnPlan.self, forKey: .plan)
        plans = try container.decodeIfPresent([TurnPlan].self, forKey: .plans) ?? []
        terminal = try container.decode(Bool.self, forKey: .terminal)
        reasonCode = try container.decodeIfPresent(String.self, forKey: .reasonCode).map(GnosticWirePayload.boundedIdentifier)
        statusCode = try container.decodeIfPresent(Int.self, forKey: .statusCode).map(GnosticProtocol.boundedStatusCode)
        retryable = try container.decodeIfPresent(Bool.self, forKey: .retryable)
    }
}

/// The declared vocabulary of ``TurnReplay/state`` values.
public enum TurnReplayState: String, Sendable, Equatable, CaseIterable {
    /// The Node runs the Turn, or is admitting it.
    case running
    /// The Turn has ended.
    case ended
    /// The Node neither runs the Turn nor has its end. A Turn that is not admitted
    /// yet is also not held, so just after `run` this means "not yet".
    case notHeld
}

/// One page of the retained updates for an identified Turn.
///
/// A replay returns the updates whose sequence is greater than the requested
/// `afterSequence`, in order, up to the wire payload bound. A consumer drains
/// the pages before it concludes anything. See `Documentation/Compatibility/0.5.0.md`,
/// "Observe a Turn and reconnect".
public struct TurnReplay: Codable, Sendable, Equatable {
    public let protocolMajor: Int
    /// The updates of this page, in sequence order.
    public let updates: [TurnUpdate]
    /// Whether retention folded updates that the caller's cursor had not passed.
    /// The first update can then be an ``TurnUpdateKind/assistantTextSnapshot``
    /// that holds the older text.
    public let compacted: Bool
    /// Whether the Turn has reached its terminal update. It can be `true` while
    /// more pages remain, so drain every page even when it is `true`.
    public let terminal: Bool
    /// Whether the supplied message differs from the one recorded under this
    /// client Turn ID. A conflicting replay has no updates and is `terminal`,
    /// which says nothing about the caller's own Turn.
    public let conflict: Bool
    /// `nil` on the last page. When another page remains, the **last sequence
    /// this page returned**, not the next event number. Pass it unchanged as
    /// `afterSequence` in the next replay. Adding one skips an update.
    public let nextSequence: Int?
    /// Whether the Node holds the Turn, as the Node wrote it. `nil` from a Node up
    /// to 0.6.0. See ``replayState``.
    public let state: String?
    /// The declared state, or `nil` when the Node sent none or one that this build
    /// does not know.
    public var replayState: TurnReplayState? { state.flatMap(TurnReplayState.init(rawValue:)) }

    public init(updates: [TurnUpdate], compacted: Bool, terminal: Bool, conflict: Bool = false, nextSequence: Int? = nil, protocolMajor: Int = GnosticProtocol.currentMajor, state: String? = nil) {
        self.protocolMajor = protocolMajor
        self.updates = updates
        self.compacted = compacted
        self.terminal = terminal
        self.conflict = conflict
        self.nextSequence = nextSequence
        self.state = state
    }

    private enum CodingKeys: String, CodingKey {
        case protocolMajor, updates, compacted, terminal, conflict, nextSequence, state
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        protocolMajor = try GnosticProtocol.decodeMajor(from: container, key: .protocolMajor)
        updates = try container.decode([TurnUpdate].self, forKey: .updates)
        compacted = try container.decode(Bool.self, forKey: .compacted)
        terminal = try container.decode(Bool.self, forKey: .terminal)
        conflict = try container.decodeIfPresent(Bool.self, forKey: .conflict) ?? false
        nextSequence = try container.decodeIfPresent(Int.self, forKey: .nextSequence)
        state = try container.decodeIfPresent(String.self, forKey: .state)
    }
}
