// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticProtocol

/// Finds the Node of a Timeline that no Node advertises.
///
/// A Node with many Timelines advertises only its newest ones, but it answers
/// `timeline.status` for all of them. One lookup asks a Node again only if it did
/// not answer.
@MainActor
package struct TimelineOwnerLookup {
    package enum Answer: Sendable {
        case owner(providerID: String, status: TimelineStatus)
        /// More than one Node has the Timeline.
        case ambiguous
        /// Each Node that this lookup asked said that it does not have the Timeline.
        case unknown
        /// No Node has reported the Timeline, but at least one never answered,
        /// also if that Node is no longer visible.
        case noAnswer
    }

    private enum Reply: Sendable {
        case owner(providerID: String, status: TimelineStatus)
        case notOwner(providerID: String)
        case none(providerID: String)
    }

    /// How long a lookup waits for the Nodes. A visible Node can be gone.
    private static let answerTimeout: Duration = .seconds(3)

    private let communication: CommunicationManager
    private let catalog: NetworkCatalog
    private var asked: Set<String>
    private var silent: Set<String> = []

    /// - Parameter excluding: A provider that the lookup does not ask.
    package init(communication: CommunicationManager, catalog: NetworkCatalog, excluding: String? = nil) {
        self.communication = communication
        self.catalog = catalog
        asked = excluding.map { [$0.lowercased()] } ?? []
    }

    /// Asks the visible Nodes that have not answered this lookup yet.
    ///
    /// It waits for all of them up to a time limit, also after one reports the
    /// Timeline. Otherwise a Turn could run on one of two Nodes that both have it,
    /// and nobody would know. A second owner that does not answer in time stays
    /// unknown.
    ///
    /// - Parameter expected: The only provider to ask, or `nil` for each Node
    ///   that advertises a Runtime instance.
    package mutating func ask(about timelineID: UUID, expected: String? = nil) async -> Answer {
        var providers: [String] = []
        for entry in await catalog.networkObjects() where entry.objectType == GnosticObjectType.runtimeInstance {
            if let expected, expected.caseInsensitiveCompare(entry.providerID) != .orderedSame { continue }
            if asked.insert(entry.providerID.lowercased()).inserted { providers.append(entry.providerID) }
        }
        guard !providers.isEmpty,
              let payload = try? GnosticWirePayload.encode(
                  TimelineStatusRequest(timelineID: timelineID), context: "timeline.status request"
              ) else { return silent.isEmpty ? .unknown : .noAnswer }
        let parameters = String(decoding: payload, as: UTF8.self)
        let communication = communication
        let replies = await withTaskGroup(of: Reply.self, returning: [Reply].self) { group in
            for providerID in providers {
                group.addTask {
                    do {
                        let answer = try await communication.call(
                            operation: TimelineStatusProvider.statusOperation, parameters: parameters,
                            context: .provider(providerID), answeredBy: providerID, timeout: Self.answerTimeout
                        )
                        guard answer.sourceId?.caseInsensitiveCompare(providerID) == .orderedSame,
                              let status = try? JSONDecoder().decode(TimelineStatus.self, from: Data(answer.result.utf8)),
                              status.timelineID == timelineID else { return .notOwner(providerID: providerID) }
                        return .owner(providerID: providerID, status: status)
                    } catch let failure as RemoteCallFailure where failure.code == 404 {
                        return .notOwner(providerID: providerID)
                    } catch {
                        // Also a Node that is starting or stopping.
                        return .none(providerID: providerID)
                    }
                }
            }
            var replies: [Reply] = []
            for await reply in group { replies.append(reply) }
            return replies
        }
        var found = Answer.unknown
        for reply in replies {
            switch (reply, found) {
            case (.owner, .owner), (.owner, .ambiguous): found = .ambiguous
            case let (.owner(providerID, status), _): found = .owner(providerID: providerID, status: status)
            case let (.none(providerID), _):
                asked.remove(providerID.lowercased())
                silent.insert(providerID.lowercased())
            case let (.notOwner(providerID), _):
                silent.remove(providerID.lowercased())
            }
        }
        if case .unknown = found, !silent.isEmpty { return .noAnswer }
        return found
    }
}
