// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation

/// The wire payload requesting timeline state.
package struct TimelineStatusRequest: Codable, Sendable {
    package let protocolMajor: Int
    package let timelineID: UUID

    package init(timelineID: UUID, protocolMajor: Int = GnosticProtocol.currentMajor) {
        self.protocolMajor = protocolMajor
        self.timelineID = timelineID
    }

    private enum CodingKeys: String, CodingKey { case protocolMajor, timelineID }

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        protocolMajor = try GnosticProtocol.decodeMajor(from: container, key: .protocolMajor)
        timelineID = try container.decode(UUID.self, forKey: .timelineID)
    }
}

/// A momentary observation of the foreground Turn by the Timeline's owning Node.
public enum TimelineActivity: String, Codable, Sendable, Equatable {
    /// No Turn is active and the journal confirms quiescence.
    case idle
    /// A Turn is active without an answerable permission request.
    case running
    /// At least one permission request for the active Turn is answerable.
    case waiting
    /// No Turn is active and the resume of the Runtime Session is not
    /// confirmed. The Node sends no prompt before a resume succeeds. The next
    /// prompt tries the resume again when there is one to send. Readers up to
    /// 0.6.0 read this value as `nil`.
    case blocked
}

/// The wire result describing a timeline's attachment state.
public struct TimelineStatus: Codable, Sendable {
    public let protocolMajor: Int
    public let timelineID: UUID
    public let title: String
    public let attachedWorkspaceIDs: [UUID]
    public let isArchived: Bool
    public let isPrivate: Bool
    /// The Runtime instance that operates the Timeline, when one does.
    public let runtimeInstanceID: UUID?
    /// The Project the Node applied, in the answer to a create request that
    /// chose one. A local path is canonical, so it can differ from the requested
    /// path. It is `nil` in every other answer, and when the Node applied a kind
    /// of Project that this build does not know.
    public let project: Project?
    /// Only a list row reports activity. A missing, unrecognized or uncertain
    /// observation is `nil`. Rows and pages can reflect different instants.
    public package(set) var activity: TimelineActivity?
    /// The identifier of the Turn that runs or waits. Only a list row reports it.
    /// It is `nil` when the Timeline is idle, when the identifier is not known,
    /// and when it does not fit in the row. It gives no right to answer a
    /// permission request.
    public package(set) var activeClientTurnID: String?

    /// `true` when a Turn runs or waits and this row does not name it.
    public var activeTurnIDIsUnknown: Bool {
        activeClientTurnID == nil && (activity == .running || activity == .waiting)
    }

    public init(
        timelineID: UUID,
        title: String,
        attachedWorkspaceIDs: [UUID],
        isArchived: Bool = false,
        isPrivate: Bool = false,
        runtimeInstanceID: UUID? = nil,
        project: Project? = nil,
        protocolMajor: Int = GnosticProtocol.currentMajor
    ) {
        self.protocolMajor = protocolMajor
        self.timelineID = timelineID
        // A status with every Workspace must still fit in one message.
        self.title = GnosticWirePayload.boundedJSONLabel(title)
        self.attachedWorkspaceIDs = GnosticWirePayload.boundedWorkspaceIDs(attachedWorkspaceIDs)
        self.isArchived = isArchived
        self.isPrivate = isPrivate
        self.runtimeInstanceID = runtimeInstanceID
        self.project = project
    }

    private enum CodingKeys: String, CodingKey {
        case protocolMajor, timelineID, title, attachedWorkspaceIDs, isArchived, isPrivate, runtimeInstanceID, project, activity, activeClientTurnID
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        protocolMajor = try GnosticProtocol.decodeMajor(from: container, key: .protocolMajor)
        timelineID = try container.decode(UUID.self, forKey: .timelineID)
        title = GnosticWirePayload.boundedJSONLabel(try container.decode(String.self, forKey: .title))
        attachedWorkspaceIDs = GnosticWirePayload.boundedWorkspaceIDs(try container.decode([UUID].self, forKey: .attachedWorkspaceIDs))
        isArchived = try container.decode(Bool.self, forKey: .isArchived)
        isPrivate = try container.decode(Bool.self, forKey: .isPrivate)
        activeClientTurnID = try? container.decodeIfPresent(String.self, forKey: .activeClientTurnID)
        runtimeInstanceID = try container.decodeIfPresent(UUID.self, forKey: .runtimeInstanceID)
        project = try Self.knownProject(in: container)
        activity = try? container.decode(TimelineActivity.self, forKey: .activity)
    }

    /// Leaves out a Project of a kind that this build does not know. A Project of
    /// a known kind must still decode.
    private static func knownProject(in container: KeyedDecodingContainer<CodingKeys>) throws -> Project? {
        struct Tag: Decodable { let kind: String }
        guard let tag = try container.decodeIfPresent(Tag.self, forKey: .project),
              Project.Kind(rawValue: tag.kind) != nil else { return nil }
        return try container.decode(Project.self, forKey: .project)
    }
}
