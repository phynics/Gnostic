// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation

/// The protocol-bearing request for a Runtime-instance- or Timeline-scoped diagnostics operation.
package struct DiagnosticsTargetRequest: Codable, Sendable, Equatable {
    package let protocolMajor: Int
    package let id: UUID

    package init(id: UUID, protocolMajor: Int = GnosticProtocol.currentMajor) {
        self.protocolMajor = protocolMajor
        self.id = id
    }

    private enum CodingKeys: String, CodingKey { case protocolMajor, id }

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        protocolMajor = try GnosticProtocol.decodeMajor(from: container, key: .protocolMajor)
        id = try container.decode(UUID.self, forKey: .id)
    }
}

/// A payload-free summary of one Runtime instance's health.
public struct DiagnosticsRuntimeInstanceSummary: Codable, Sendable, Equatable {
    public let id: UUID
    public let name: String
    public let health: GnosticRuntimeInstanceHealth
    public let quarantined: Bool

    public init(id: UUID, name: String, health: GnosticRuntimeInstanceHealth, quarantined: Bool) {
        self.id = id
        self.name = GnosticWirePayload.boundedLabel(name)
        self.health = health
        self.quarantined = quarantined
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        health = GnosticRuntimeInstanceHealth(rawValue: try container.decode(String.self, forKey: .health)) ?? .unknown
        quarantined = try container.decode(Bool.self, forKey: .quarantined)
    }
}

/// A payload-free summary of one Timeline's runtime routing.
public struct DiagnosticsTimelineSummary: Codable, Sendable, Equatable {
    public let id: UUID
    public let title: String
    public let runtimeInstanceID: UUID?

    public init(id: UUID, title: String, runtimeInstanceID: UUID?) {
        self.id = id
        self.title = GnosticWirePayload.boundedLabel(title)
        self.runtimeInstanceID = runtimeInstanceID
    }
}

/// A payload-free summary of one Workspace's effective status.
public struct DiagnosticsWorkspaceSummary: Codable, Sendable, Equatable {
    public let id: UUID
    public let uri: String
    public let status: GnosticWorkspaceEffectiveStatus

    public init(id: UUID, uri: String, status: GnosticWorkspaceEffectiveStatus) {
        self.id = id
        self.uri = GnosticWirePayload.boundedLabel(uri)
        self.status = status
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        uri = try container.decode(String.self, forKey: .uri)
        status = GnosticWorkspaceEffectiveStatus(rawValue: try container.decode(String.self, forKey: .status))
            ?? .unsupported
    }
}

/// The durable state of the Timeline's latest ACP Session record.
public enum DiagnosticsTimelineSessionState: String, Codable, Sendable, Equatable {
    case live
    case resumable
    case lost
    case ambiguous
}

/// Payload-free Session continuity information for Timeline diagnostics.
public struct DiagnosticsTimelineSessionRecovery: Codable, Sendable, Equatable {
    /// The state of the latest Session record, as the Node wrote it. See ``state``.
    public let stateCode: String?
    public let contextWasLost: Bool
    public let message: String?

    /// The declared state. It is `nil` when there is no Session record, and when
    /// the Node sent a state this build does not know.
    public var state: DiagnosticsTimelineSessionState? {
        stateCode.flatMap(DiagnosticsTimelineSessionState.init(rawValue:))
    }

    public init(state: DiagnosticsTimelineSessionState?, contextWasLost: Bool, message: String?) {
        self.stateCode = state?.rawValue
        self.contextWasLost = contextWasLost
        self.message = message.map(GnosticWirePayload.boundedLabel)
    }

    private enum CodingKeys: String, CodingKey { case stateCode = "state", contextWasLost, message }
}

/// Whether the Timeline's authoritative journal accepts writes.
public enum DiagnosticsTimelineJournalState: String, Codable, Sendable, Equatable {
    case writable
    case quarantined
}

/// Payload-free journal availability for Timeline diagnostics. A quarantined
/// journal names neither a path nor the corrupt frame.
public struct DiagnosticsTimelineJournal: Codable, Sendable, Equatable {
    /// Whether the journal accepts writes, as the Node wrote it. See ``state``.
    public let stateCode: String
    public let message: String?

    /// The declared state, or `nil` when the Node sent a state this build does not
    /// know. Do not treat such a journal as writable.
    public var state: DiagnosticsTimelineJournalState? { .init(rawValue: stateCode) }

    public init(state: DiagnosticsTimelineJournalState, message: String? = nil) {
        self.stateCode = state.rawValue
        self.message = message.map(GnosticWirePayload.boundedLabel)
    }

    private enum CodingKeys: String, CodingKey { case stateCode = "state", message }
}

/// Live Turn counts. These are counts only; no Turn identity or body is carried.
public struct DiagnosticsTurnCounters: Codable, Sendable, Equatable {
    public let inFlight: Int
    public let completed: Int
    public let observationPending: Int
    public let observationClosed: Bool

    public init(inFlight: Int, completed: Int, observationPending: Int, observationClosed: Bool) {
        self.inFlight = inFlight
        self.completed = completed
        self.observationPending = observationPending
        self.observationClosed = observationClosed
    }
}

/// Observer drain statistics for the bounded Turn ledger.
public struct DiagnosticsObserverDrain: Codable, Sendable, Equatable {
    public let liveObservations: Int
    public let cleanupFailures: Int
    public let retainedInFlight: Int
    public let retainedCompleted: Int
    public let retainedTombstones: Int

    public init(
        liveObservations: Int,
        cleanupFailures: Int,
        retainedInFlight: Int,
        retainedCompleted: Int,
        retainedTombstones: Int
    ) {
        self.liveObservations = liveObservations
        self.cleanupFailures = cleanupFailures
        self.retainedInFlight = retainedInFlight
        self.retainedCompleted = retainedCompleted
        self.retainedTombstones = retainedTombstones
    }
}

/// Live, payload-free runtime state for one Node.
public struct NodeDiagnostics: Codable, Sendable, Equatable {
    public let protocolMajor: Int
    public let nodeID: UUID?
    /// Optional, non-unique display text chosen by the operator. Show the Node
    /// UUID when absent. Never use this value for routing or trust decisions.
    public let label: String?
    public let runtimeInstances: [DiagnosticsRuntimeInstanceSummary]
    public let timelines: [DiagnosticsTimelineSummary]
    public let workspaces: [DiagnosticsWorkspaceSummary]
    public let turns: DiagnosticsTurnCounters
    public let observer: DiagnosticsObserverDrain

    public init(
        nodeID: UUID?,
        runtimeInstances: [DiagnosticsRuntimeInstanceSummary],
        timelines: [DiagnosticsTimelineSummary],
        workspaces: [DiagnosticsWorkspaceSummary],
        turns: DiagnosticsTurnCounters,
        observer: DiagnosticsObserverDrain,
        protocolMajor: Int = GnosticProtocol.currentMajor
    ) {
        self.init(
            nodeID: nodeID, label: nil, runtimeInstances: runtimeInstances, timelines: timelines,
            workspaces: workspaces, turns: turns, observer: observer, protocolMajor: protocolMajor
        )
    }

    /// Creates a snapshot with an optional display label. Blank labels, control
    /// characters and labels over 64 bytes of escaped JSON content are omitted.
    public init(
        nodeID: UUID?,
        label: String?,
        runtimeInstances: [DiagnosticsRuntimeInstanceSummary],
        timelines: [DiagnosticsTimelineSummary],
        workspaces: [DiagnosticsWorkspaceSummary],
        turns: DiagnosticsTurnCounters,
        observer: DiagnosticsObserverDrain,
        protocolMajor: Int = GnosticProtocol.currentMajor
    ) {
        self.protocolMajor = protocolMajor
        self.nodeID = nodeID
        self.label = label.flatMap { Self.isValidLabel($0) ? $0 : nil }
        self.runtimeInstances = runtimeInstances
        self.timelines = timelines
        self.workspaces = workspaces
        self.turns = turns
        self.observer = observer
    }

    package static func isValidLabel(_ value: String) -> Bool {
        let limit = 64
        guard value.utf8.count <= limit,
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              value.rangeOfCharacter(from: CharacterSet.controlCharacters.union(.newlines)) == nil,
              let encoded = try? JSONEncoder().encode(value) else { return false }
        return encoded.count - 2 <= limit // Exclude the surrounding quotes.
    }

    private enum CodingKeys: String, CodingKey {
        case protocolMajor, nodeID, label, runtimeInstances, timelines, workspaces, turns, observer
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        protocolMajor = try GnosticProtocol.decodeMajor(from: container, key: .protocolMajor)
        nodeID = try container.decodeIfPresent(UUID.self, forKey: .nodeID)
        label = try container.decodeIfPresent(String.self, forKey: .label)
        if let label, !Self.isValidLabel(label) {
            throw DecodingError.dataCorruptedError(forKey: .label, in: container, debugDescription: "Invalid Node label.")
        }
        runtimeInstances = try container.decode([DiagnosticsRuntimeInstanceSummary].self, forKey: .runtimeInstances)
        timelines = try container.decode([DiagnosticsTimelineSummary].self, forKey: .timelines)
        workspaces = try container.decode([DiagnosticsWorkspaceSummary].self, forKey: .workspaces)
        turns = try container.decode(DiagnosticsTurnCounters.self, forKey: .turns)
        observer = try container.decode(DiagnosticsObserverDrain.self, forKey: .observer)
    }
}

/// Live, payload-free runtime state for one Runtime instance.
public struct RuntimeInstanceDiagnostics: Codable, Sendable, Equatable {
    public let protocolMajor: Int
    public let runtimeInstance: DiagnosticsRuntimeInstanceSummary
    public let description: String
    public let timelines: [DiagnosticsTimelineSummary]

    public init(
        runtimeInstance: DiagnosticsRuntimeInstanceSummary,
        description: String,
        timelines: [DiagnosticsTimelineSummary],
        protocolMajor: Int = GnosticProtocol.currentMajor
    ) {
        self.protocolMajor = protocolMajor
        self.runtimeInstance = runtimeInstance
        self.description = GnosticWirePayload.boundedLabel(description)
        self.timelines = timelines
    }
}

/// Live, payload-free runtime state for one Timeline.
public struct TimelineDiagnostics: Codable, Sendable, Equatable {
    public let protocolMajor: Int
    public let timeline: DiagnosticsTimelineSummary
    public let workspaces: [DiagnosticsWorkspaceSummary]
    public let sessionRecovery: DiagnosticsTimelineSessionRecovery?
    public let journal: DiagnosticsTimelineJournal?

    public init(
        timeline: DiagnosticsTimelineSummary,
        workspaces: [DiagnosticsWorkspaceSummary],
        sessionRecovery: DiagnosticsTimelineSessionRecovery? = nil,
        journal: DiagnosticsTimelineJournal? = nil,
        protocolMajor: Int = GnosticProtocol.currentMajor
    ) {
        self.protocolMajor = protocolMajor
        self.timeline = timeline
        self.workspaces = workspaces
        self.sessionRecovery = sessionRecovery
        self.journal = journal
    }
}
