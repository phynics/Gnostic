// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticProtocol

/// The 0.6.0 decoders, copied from commit b05445b8 (issue #1042).
///
/// A test reads with them what the current encoders write. That shows what a
/// 0.6.0 client or Node can still read. Do not change these copies when the
/// production types change.
///
/// The copies keep every rule that can reject a value. They leave out the rules
/// that only shorten one, except where the large permission event depends on it.
enum Release060 {
    private static func major<Key: CodingKey>(_ container: KeyedDecodingContainer<Key>, _ key: Key) throws -> Int {
        let value = try container.decodeIfPresent(Int.self, forKey: key)
        guard let value, value == 3 else {
            throw DecodingError.dataCorruptedError(forKey: key, in: container, debugDescription: "Unsupported protocol major.")
        }
        return value
    }

    private static func prefix(_ value: String, maximumBytes: Int) -> String {
        guard value.utf8.count > maximumBytes else { return value }
        var result = String()
        for scalar in value.unicodeScalars {
            result.unicodeScalars.append(scalar)
            if result.utf8.count > maximumBytes {
                result.unicodeScalars.removeLast()
                break
            }
        }
        return result
    }

    private static func clientTurnID(_ value: String) throws -> String {
        let canonical = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !canonical.isEmpty, canonical.utf8.count <= 128 else {
            throw GnosticWirePayload.Error.invalidIdentifier(context: "clientTurnID")
        }
        return canonical
    }

    // MARK: Closed vocabularies

    enum TurnTerminalOutcome: String, Decodable {
        case completed, endedUnspecified, cancelled, failed, insertionUnknown, unavailable
    }

    enum JournalState: String, Decodable { case writable, quarantined }

    enum SessionState: String, Decodable { case live, resumable, lost, ambiguous }

    enum RuntimeInstanceHealth: String, Decodable { case healthy, failed, unknown }

    enum WorkspaceTrustLevel: String, Decodable { case full, restricted, readOnly }

    enum WorkspaceStatus: String, Decodable { case active, missing, unknown }

    enum WorkspaceEffectiveStatus: String, Decodable { case available, unavailable, unsupported }

    enum TimelineActivity: String, Decodable { case idle, running, waiting }

    struct Project: Decodable {
        enum Kind: String, Decodable { case local, scratch }
        let kind: Kind
        let path: String?
    }

    // MARK: Timeline journal

    /// The one journal case that 0.7.0 adds a field to, copied from the tag
    /// `0.6.0`. Its decoder is the one that Swift makes, as in 0.6.0.
    enum TimelineJournalPayload: Decodable {
        case turnCompleted(clientTurnID: String, outcome: TurnTerminalOutcome, messageID: String?)
    }

    // MARK: History

    struct TimelineHistoryEntry: Decodable {
        let clientTurnID: String
        let turnSequence: Int
        let part: Int
        let kind: String
        let text: String?
        let outcome: TurnTerminalOutcome?
        let timestamp: Date
        let turnIsRunning: Bool
    }

    struct TimelineHistoryPage: Decodable {
        let protocolMajor: Int
        let timelineID: UUID
        let entries: [TimelineHistoryEntry]
        let startCursor: String?
        let endCursor: String?
        let hasMore: Bool
        let journalState: JournalState

        private enum CodingKeys: String, CodingKey {
            case protocolMajor, timelineID, entries, startCursor, endCursor, hasMore, journalState
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            protocolMajor = try major(container, .protocolMajor)
            timelineID = try container.decode(UUID.self, forKey: .timelineID)
            entries = try container.decode([TimelineHistoryEntry].self, forKey: .entries)
            startCursor = try container.decodeIfPresent(String.self, forKey: .startCursor)
            endCursor = try container.decodeIfPresent(String.self, forKey: .endCursor)
            hasMore = try container.decode(Bool.self, forKey: .hasMore)
            journalState = try container.decode(JournalState.self, forKey: .journalState)
        }
    }

    // MARK: Timeline status and list

    struct TimelineStatus: Decodable {
        let protocolMajor: Int
        let timelineID: UUID
        let title: String
        let attachedWorkspaceIDs: [UUID]
        let isArchived: Bool
        let isPrivate: Bool
        let runtimeInstanceID: UUID?
        let project: Project?
        let activity: TimelineActivity?

        private enum CodingKeys: String, CodingKey {
            case protocolMajor, timelineID, title, attachedWorkspaceIDs, isArchived, isPrivate, runtimeInstanceID, project, activity
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            protocolMajor = try major(container, .protocolMajor)
            timelineID = try container.decode(UUID.self, forKey: .timelineID)
            title = try container.decode(String.self, forKey: .title)
            attachedWorkspaceIDs = try container.decode([UUID].self, forKey: .attachedWorkspaceIDs)
            isArchived = try container.decode(Bool.self, forKey: .isArchived)
            isPrivate = try container.decode(Bool.self, forKey: .isPrivate)
            runtimeInstanceID = try container.decodeIfPresent(UUID.self, forKey: .runtimeInstanceID)
            project = try container.decodeIfPresent(Project.self, forKey: .project)
            activity = try? container.decode(TimelineActivity.self, forKey: .activity)
        }
    }

    struct TimelineListResult: Decodable {
        let protocolMajor: Int
        let timelines: [TimelineStatus]
        let nextOffset: Int?

        private enum CodingKeys: String, CodingKey { case protocolMajor, timelines, nextOffset }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            protocolMajor = try major(container, .protocolMajor)
            timelines = try container.decode([TimelineStatus].self, forKey: .timelines)
            nextOffset = try container.decodeIfPresent(Int.self, forKey: .nextOffset)
        }
    }

    // MARK: Workspace invocation

    /// The request as a 0.6.0 Node that serves a Workspace reads it, from tag 0.6.0.
    struct WorkspaceInvocation: Decodable {
        let protocolMajor: Int
        let timelineID: UUID?
        let permissionApproved: Bool
        let workspaceID: UUID
        let providerID: String?
        let toolID: String
        let arguments: [String: GnosticJSONValue]

        private enum CodingKeys: String, CodingKey { case protocolMajor, timelineID, permissionApproved, workspaceID, providerID, toolID, arguments }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            protocolMajor = try major(container, .protocolMajor)
            timelineID = try container.decodeIfPresent(UUID.self, forKey: .timelineID)
            permissionApproved = try container.decodeIfPresent(Bool.self, forKey: .permissionApproved) ?? false
            workspaceID = try container.decode(UUID.self, forKey: .workspaceID)
            providerID = try container.decodeIfPresent(String.self, forKey: .providerID)
            toolID = try container.decode(String.self, forKey: .toolID)
            arguments = try container.decode([String: GnosticJSONValue].self, forKey: .arguments)
        }
    }

    // MARK: Turn result, update, and replay

    struct TurnResult: Decodable {
        let protocolMajor: Int
        let clientTurnID: String?
        let text: String
        let replayed: Bool

        private enum CodingKeys: String, CodingKey { case protocolMajor, clientTurnID, text, replayed }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            protocolMajor = try major(container, .protocolMajor)
            clientTurnID = try container.decodeIfPresent(String.self, forKey: .clientTurnID).map { try Release060.clientTurnID($0) }
            text = try container.decode(String.self, forKey: .text)
            replayed = try container.decodeIfPresent(Bool.self, forKey: .replayed) ?? false
        }
    }

    struct TurnPermissionResponse: Decodable {
        let protocolMajor: Int
        let correlationID: String
        let timelineID: UUID
        let clientTurnID: String
        let approved: Bool
        let targetProviderID: String?
        let unavailableReason: String?

        private enum CodingKeys: String, CodingKey { case protocolMajor, correlationID, timelineID, clientTurnID, approved, targetProviderID, unavailableReason }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            protocolMajor = try major(container, .protocolMajor)
            correlationID = try container.decode(String.self, forKey: .correlationID)
            timelineID = try container.decode(UUID.self, forKey: .timelineID)
            clientTurnID = try container.decode(String.self, forKey: .clientTurnID)
            approved = try container.decode(Bool.self, forKey: .approved)
            targetProviderID = try container.decodeIfPresent(String.self, forKey: .targetProviderID)
            unavailableReason = try container.decodeIfPresent(String.self, forKey: .unavailableReason)
        }
    }

    struct TurnPermissionDetail: Decodable {
        enum Kind: String, Decodable {
            case command
            case toolInput = "tool_input"
            case other
        }

        let kind: Kind
        let text: String
        let cwd: String?
        let truncated: Bool

        private enum CodingKeys: String, CodingKey { case kind, text, cwd, truncated }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            kind = try fields.decode(Kind.self, forKey: .kind)
            text = prefix(try fields.decode(String.self, forKey: .text), maximumBytes: 65_536)
            cwd = try fields.decodeIfPresent(String.self, forKey: .cwd).map { prefix($0, maximumBytes: 4_096) }
            truncated = try fields.decode(Bool.self, forKey: .truncated)
        }
    }

    struct TurnPlanEntry: Decodable {
        let content: String
        let priority: String
        let status: String
    }

    struct TurnPlan: Decodable {
        let planID: String
        let entries: [TurnPlanEntry]
        let truncated: Bool

        private enum CodingKeys: String, CodingKey { case planID, entries, truncated }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            planID = try container.decode(String.self, forKey: .planID)
            entries = try container.decode([TurnPlanEntry].self, forKey: .entries)
            truncated = try container.decodeIfPresent(Bool.self, forKey: .truncated) ?? false
        }
    }

    struct TurnToolState: Decodable {
        let toolCallID: String
        let title: String?
        let status: String
        let content: String?
    }

    struct TurnPermissionState: Decodable {
        let correlationID: String
        let toolCallID: String
        let title: String
        let status: String
        let detail: TurnPermissionDetail?
        let titleTruncated: Bool?
        let detailUnavailable: Bool?
    }

    struct TurnUpdate: Decodable {
        let protocolMajor: Int
        let sequence: Int
        let kind: String
        let text: String?
        let toolState: TurnToolState?
        let toolStates: [TurnToolState]
        let permissionState: TurnPermissionState?
        let permissionStates: [TurnPermissionState]
        let plan: TurnPlan?
        let plans: [TurnPlan]
        let terminal: Bool
        let reasonCode: String?
        let statusCode: Int?
        let retryable: Bool?

        private enum CodingKeys: String, CodingKey {
            case protocolMajor, sequence, kind, text, toolState, toolStates, permissionState, permissionStates, plan, plans, terminal, reasonCode, statusCode, retryable
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            protocolMajor = try major(container, .protocolMajor)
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
            reasonCode = try container.decodeIfPresent(String.self, forKey: .reasonCode)
            statusCode = try container.decodeIfPresent(Int.self, forKey: .statusCode)
            retryable = try container.decodeIfPresent(Bool.self, forKey: .retryable)
        }
    }

    /// The value of the `turn.update` channel.
    struct TurnUpdateEvent: Decodable {
        let protocolMajor: Int
        let timelineID: UUID
        let clientTurnID: String
        let update: TurnUpdate

        private enum CodingKeys: String, CodingKey { case protocolMajor, timelineID, clientTurnID, update }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            protocolMajor = try major(container, .protocolMajor)
            timelineID = try container.decode(UUID.self, forKey: .timelineID)
            clientTurnID = try Release060.clientTurnID(container.decode(String.self, forKey: .clientTurnID))
            update = try container.decode(TurnUpdate.self, forKey: .update)
        }
    }

    struct TurnReplay: Decodable {
        let protocolMajor: Int
        let updates: [TurnUpdate]
        let compacted: Bool
        let terminal: Bool
        let conflict: Bool
        let nextSequence: Int?

        private enum CodingKeys: String, CodingKey { case protocolMajor, updates, compacted, terminal, conflict, nextSequence }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            protocolMajor = try major(container, .protocolMajor)
            updates = try container.decode([TurnUpdate].self, forKey: .updates)
            compacted = try container.decode(Bool.self, forKey: .compacted)
            terminal = try container.decode(Bool.self, forKey: .terminal)
            conflict = try container.decodeIfPresent(Bool.self, forKey: .conflict) ?? false
            nextSequence = try container.decodeIfPresent(Int.self, forKey: .nextSequence)
        }
    }

    /// The 0.6.0 rule that gives a pending permission detail the large event limit.
    /// A receiver drops a large event that fails it.
    static func hasPermissionDetail(_ envelope: [String: Any]) -> Bool {
        guard var event = envelope["privateData"] as? [String: Any],
              var update = event["update"] as? [String: Any],
              update["kind"] as? String == "permission_state",
              var state = update["permissionState"] as? [String: Any],
              state["status"] as? String == "pending",
              let detail = state.removeValue(forKey: "detail") as? [String: Any],
              let data = try? JSONSerialization.data(withJSONObject: detail),
              let decoded = try? JSONDecoder().decode(TurnPermissionDetail.self, from: data),
              decoded.text == detail["text"] as? String,
              decoded.cwd == detail["cwd"] as? String,
              detail.keys.allSatisfy({ ["kind", "text", "cwd", "truncated"].contains($0) }) else { return false }
        update["permissionState"] = state
        event["update"] = update
        var ordinary = envelope
        ordinary["privateData"] = event
        guard let encoded = try? JSONSerialization.data(withJSONObject: ordinary) else { return false }
        return encoded.count <= 2_048
    }

    // MARK: Diagnostics

    struct DiagnosticsRuntimeInstanceSummary: Decodable {
        let id: UUID
        let name: String
        let health: RuntimeInstanceHealth
        let quarantined: Bool
    }

    struct DiagnosticsTimelineSummary: Decodable {
        let id: UUID
        let title: String
        let runtimeInstanceID: UUID?
    }

    struct DiagnosticsWorkspaceSummary: Decodable {
        let id: UUID
        let uri: String
        let status: WorkspaceEffectiveStatus
    }

    struct DiagnosticsTurnCounters: Decodable {
        let inFlight: Int
        let completed: Int
        let observationPending: Int
        let observationClosed: Bool
    }

    struct DiagnosticsObserverDrain: Decodable {
        let liveObservations: Int
        let cleanupFailures: Int
        let retainedInFlight: Int
        let retainedCompleted: Int
        let retainedTombstones: Int
    }

    struct NodeDiagnostics: Decodable {
        let protocolMajor: Int
        let nodeID: UUID?
        let label: String?
        let runtimeInstances: [DiagnosticsRuntimeInstanceSummary]
        let timelines: [DiagnosticsTimelineSummary]
        let workspaces: [DiagnosticsWorkspaceSummary]
        let turns: DiagnosticsTurnCounters
        let observer: DiagnosticsObserverDrain

        private enum CodingKeys: String, CodingKey {
            case protocolMajor, nodeID, label, runtimeInstances, timelines, workspaces, turns, observer
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            protocolMajor = try major(container, .protocolMajor)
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

        private static func isValidLabel(_ value: String) -> Bool {
            let limit = 64
            guard value.utf8.count <= limit,
                  !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  value.rangeOfCharacter(from: CharacterSet.controlCharacters.union(.newlines)) == nil,
                  let encoded = try? JSONEncoder().encode(value) else { return false }
            return encoded.count - 2 <= limit
        }
    }

    struct RuntimeInstanceDiagnostics: Decodable {
        let protocolMajor: Int
        let runtimeInstance: DiagnosticsRuntimeInstanceSummary
        let description: String
        let timelines: [DiagnosticsTimelineSummary]
    }

    struct DiagnosticsTimelineSessionRecovery: Decodable {
        let state: SessionState?
        let contextWasLost: Bool
        let message: String?
    }

    struct DiagnosticsTimelineJournal: Decodable {
        let state: JournalState
        let message: String?
    }

    struct TimelineDiagnostics: Decodable {
        let protocolMajor: Int
        let timeline: DiagnosticsTimelineSummary
        let workspaces: [DiagnosticsWorkspaceSummary]
        let sessionRecovery: DiagnosticsTimelineSessionRecovery?
        let journal: DiagnosticsTimelineJournal?
    }

    struct DiagnosticsPage<Snapshot: Decodable>: Decodable {
        let diagnosticsPageVersion: Int?
        let snapshot: Snapshot?
        let totalItems: Int?
        let nextCursor: String?
    }

    // MARK: Advertisements

    /// The keys that every advertised object carries.
    private struct ObjectFields: Decodable {
        enum CoreType: String, Decodable {
            case coatyObject = "CoatyObject"
            case identity = "Identity"
        }

        let coreType: CoreType
        let objectType: String
        let objectId: UUID
        let name: String
        let externalId: String?
        let parentObjectId: UUID?
        let locationId: UUID?
        let isDeactivated: Bool?
    }

    struct RuntimeInstanceAdvertisement: Decodable {
        let protocolMajor: Int
        let runtimeID: UUID
        let nodeID: UUID?
        let runtimeKind: String
        let runtimeVersion: String?
        let launchFingerprint: String?
        let health: RuntimeInstanceHealth
        let rawCapabilities: [String: GnosticJSONValue]

        private enum CodingKeys: String, CodingKey {
            case protocolMajor, runtimeID, nodeID, runtimeKind, runtimeVersion, launchFingerprint, health, rawCapabilities
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            protocolMajor = try major(container, .protocolMajor)
            runtimeID = try container.decode(UUID.self, forKey: .runtimeID)
            nodeID = try container.decodeIfPresent(UUID.self, forKey: .nodeID)
            runtimeKind = try container.decode(String.self, forKey: .runtimeKind)
            runtimeVersion = try container.decodeIfPresent(String.self, forKey: .runtimeVersion)
            launchFingerprint = try container.decodeIfPresent(String.self, forKey: .launchFingerprint)
            health = try container.decodeIfPresent(RuntimeInstanceHealth.self, forKey: .health) ?? .unknown
            rawCapabilities = try container.decodeIfPresent([String: GnosticJSONValue].self, forKey: .rawCapabilities) ?? [:]
            _ = try ObjectFields(from: decoder)
        }
    }

    struct TimelineAdvertisement: Decodable {
        let protocolMajor: Int
        let title: String
        let isArchived: Bool
        let isPrivate: Bool
        let runtimeInstanceID: UUID?
        let attachedWorkspaceIDs: [UUID]
        let nodeID: UUID?
        let createdAt: Date
        let updatedAt: Date

        private enum CodingKeys: String, CodingKey {
            case protocolMajor, title, isArchived, isPrivate, runtimeInstanceID, attachedWorkspaceIDs, nodeID, createdAt, updatedAt
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            protocolMajor = try major(container, .protocolMajor)
            title = try container.decode(String.self, forKey: .title)
            isArchived = try container.decode(Bool.self, forKey: .isArchived)
            isPrivate = try container.decode(Bool.self, forKey: .isPrivate)
            runtimeInstanceID = try container.decodeIfPresent(UUID.self, forKey: .runtimeInstanceID)
            attachedWorkspaceIDs = try container.decode([UUID].self, forKey: .attachedWorkspaceIDs)
            nodeID = try container.decodeIfPresent(UUID.self, forKey: .nodeID)
            createdAt = try container.decode(Date.self, forKey: .createdAt)
            updatedAt = try container.decode(Date.self, forKey: .updatedAt)
            _ = try ObjectFields(from: decoder)
        }
    }

    struct WorkspaceTool: Decodable {
        let id: String
        let name: String
        let toolDescription: String
        let parametersSchema: [String: GnosticJSONValue]
        let usageExample: String?
        let requiresPermission: Bool
    }

    struct WorkspaceAdvertisement: Decodable {
        let protocolMajor: Int
        let uri: String
        let isAvailable: Bool?
        let trustLevel: WorkspaceTrustLevel
        let status: WorkspaceStatus
        let effectiveStatus: WorkspaceEffectiveStatus?
        let tools: [WorkspaceTool]
        let toolsComplete: Bool
        let createdAt: Date

        private enum CodingKeys: String, CodingKey {
            case protocolMajor, uri, isAvailable, trustLevel, status, effectiveStatus, tools, toolsComplete, createdAt
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            protocolMajor = try major(container, .protocolMajor)
            uri = try container.decode(String.self, forKey: .uri)
            isAvailable = try container.decodeIfPresent(Bool.self, forKey: .isAvailable)
            trustLevel = try container.decodeIfPresent(WorkspaceTrustLevel.self, forKey: .trustLevel) ?? .full
            status = try container.decodeIfPresent(WorkspaceStatus.self, forKey: .status) ?? .unknown
            effectiveStatus = try container.decodeIfPresent(WorkspaceEffectiveStatus.self, forKey: .effectiveStatus)
            tools = try container.decodeIfPresent([WorkspaceTool].self, forKey: .tools) ?? []
            toolsComplete = try container.decodeIfPresent(Bool.self, forKey: .toolsComplete) ?? true
            createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? .distantPast
            _ = try ObjectFields(from: decoder)
        }
    }

    struct WorkspaceToolAdvertisement: Decodable {
        let protocolMajor: Int
        let workspaceID: UUID
        let toolID: String
        let toolName: String
        let toolDescription: String
        let parametersSchema: [String: GnosticJSONValue]
        let usageExample: String?
        let requiresPermission: Bool
        let page: Int
        let schemaTruncated: Bool

        private enum CodingKeys: String, CodingKey {
            case protocolMajor, workspaceID, toolID, toolName, toolDescription
            case parametersSchema, usageExample, requiresPermission, page, schemaTruncated
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            protocolMajor = try major(container, .protocolMajor)
            workspaceID = try container.decode(UUID.self, forKey: .workspaceID)
            toolID = try container.decode(String.self, forKey: .toolID)
            toolName = try container.decode(String.self, forKey: .toolName)
            toolDescription = try container.decode(String.self, forKey: .toolDescription)
            parametersSchema = try container.decode([String: GnosticJSONValue].self, forKey: .parametersSchema)
            usageExample = try container.decodeIfPresent(String.self, forKey: .usageExample)
            requiresPermission = try container.decode(Bool.self, forKey: .requiresPermission)
            page = try container.decodeIfPresent(Int.self, forKey: .page) ?? 0
            schemaTruncated = try container.decodeIfPresent(Bool.self, forKey: .schemaTruncated) ?? false
            _ = try ObjectFields(from: decoder)
        }
    }
}
