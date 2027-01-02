// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import Foundation
import GnosticProtocol

/// What a Node decides about one Workspace call.
enum WorkspaceCallAdmission: Sendable, Equatable {
    case admitted
    /// The caller does not have the Workspace attached to the Timeline.
    case notAttached
    /// The Node of the Timeline did not say whether the Workspace is attached.
    case ownerDidNotAnswer
}

/// Decides whether a caller may use a Workspace for a Timeline.
///
/// For a Timeline of this Node the registry decides. For another Timeline the
/// caller itself is asked, once for each call, and the answer is not kept. An
/// advertisement can be old, so it never allows a call. It can only refuse one.
///
/// It holds no discovery, so a call cannot start one.
@MainActor
struct WorkspaceCallAuthorizer {
    enum OwnerAnswer: Sendable {
        case status(TimelineStatus)
        case notOwner
        case noAnswer
    }

    /// How long a Node waits for the Node of a Timeline. A Workspace call has
    /// 5 seconds in all.
    private static let answerTimeout: Duration = .seconds(2)

    /// The provider identity of this Node.
    let nodeProviderID: UUID?
    let registry: NodeRegistry
    let catalogContradicts: @Sendable (_ callerID: String, _ timelineID: UUID) async -> Bool
    let askOwner: @Sendable (_ callerID: String, _ timelineID: UUID) async -> OwnerAnswer

    /// The check before the Node reads its tools. It does not wait for a peer,
    /// so it refuses only what this Node already knows to be wrong.
    func mayCall(sourceID: String?, timelineID: UUID?, workspaceID: UUID) async -> Bool {
        guard let sourceID, let timelineID, let callerID = UUID(uuidString: sourceID) else { return false }
        if await registry.timeline(id: timelineID) != nil {
            return await hasLocalAttachment(callerID: callerID, timelineID: timelineID, workspaceID: workspaceID)
        }
        return !(await catalogContradicts(sourceID, timelineID))
    }

    /// The decisive check. It asks the caller, not a Node that the catalogue
    /// names.
    func admit(sourceID: String?, timelineID: UUID?, workspaceID: UUID) async -> WorkspaceCallAdmission {
        guard let sourceID, let timelineID, let callerID = UUID(uuidString: sourceID) else { return .notAttached }
        if await registry.timeline(id: timelineID) != nil {
            let attached = await hasLocalAttachment(callerID: callerID, timelineID: timelineID, workspaceID: workspaceID)
            return attached ? .admitted : .notAttached
        }
        switch await askOwner(sourceID, timelineID) {
        case let .status(status):
            let attached = status.timelineID == timelineID && !status.isArchived
                && status.attachedWorkspaceIDs.contains(workspaceID)
            return attached ? .admitted : .notAttached
        case .notOwner:
            return .notAttached
        case .noAnswer:
            return .ownerDidNotAnswer
        }
    }

    /// Asks one peer for the status of a Timeline with `timeline.status`.
    static func asking(
        over communication: CommunicationManager
    ) -> @Sendable (_ callerID: String, _ timelineID: UUID) async -> OwnerAnswer {
        { callerID, timelineID in
            do {
                let payload = try GnosticWirePayload.encode(
                    TimelineStatusRequest(timelineID: timelineID), context: "timeline.status request"
                )
                let answer = try await communication.call(
                    operation: TimelineStatusProvider.statusOperation,
                    parameters: String(decoding: payload, as: UTF8.self),
                    context: .provider(callerID),
                    answeredBy: callerID,
                    timeout: answerTimeout
                )
                guard answer.sourceId?.caseInsensitiveCompare(callerID) == .orderedSame,
                      let status = try? JSONDecoder().decode(TimelineStatus.self, from: Data(answer.result.utf8))
                else { return .notOwner }
                return .status(status)
            } catch let failure as RemoteCallFailure where failure.code == 404 {
                return .notOwner
            } catch {
                // Also a Node that is starting or stopping.
                return .noAnswer
            }
        }
    }

    private func hasLocalAttachment(callerID: UUID, timelineID: UUID, workspaceID: UUID) async -> Bool {
        guard let nodeProviderID else { return false }
        return await registry.authorizesLocalWorkspaceCall(
            sourceID: callerID.uuidString,
            expectedSourceID: nodeProviderID,
            workspaceID: workspaceID,
            timelineID: timelineID
        )
    }
}
