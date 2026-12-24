// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticProtocol

/// Finds the Node of a Timeline that no Node advertises.
///
/// A Node with many Timelines advertises only its newest ones, but it answers
/// `timeline.status` for all of them. One lookup asks each Node at most once.
@MainActor
package struct TimelineOwnerLookup {
    package enum Answer: Sendable {
        case owner(providerID: String, status: TimelineStatus)
        /// More than one Node has the Timeline.
        case ambiguous
        /// No Node that this lookup asked has the Timeline.
        case unknown
    }

    private struct Owner: Sendable {
        let providerID: String
        let status: TimelineStatus
    }

    /// How long a lookup waits for the Nodes. A visible Node can be gone.
    private static let answerTimeout: Duration = .seconds(3)

    private let communication: CommunicationManager
    private let catalog: NetworkCatalog
    private var asked: Set<String>

    /// - Parameter excluding: A provider that the lookup does not ask.
    package init(communication: CommunicationManager, catalog: NetworkCatalog, excluding: String? = nil) {
        self.communication = communication
        self.catalog = catalog
        asked = excluding.map { [$0.lowercased()] } ?? []
    }

    /// Asks the visible Nodes that this lookup has not asked yet.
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
              ) else { return .unknown }
        let parameters = String(decoding: payload, as: UTF8.self)
        let communication = communication
        let owners = await withTaskGroup(of: Owner?.self, returning: [Owner].self) { group in
            for providerID in providers {
                group.addTask {
                    guard let answer = try? await communication.call(
                        operation: TimelineStatusProvider.statusOperation, parameters: parameters,
                        context: .provider(providerID), timeout: Self.answerTimeout
                    ), answer.sourceId?.caseInsensitiveCompare(providerID) == .orderedSame,
                        let status = try? JSONDecoder().decode(TimelineStatus.self, from: Data(answer.result.utf8)),
                        status.timelineID == timelineID else { return nil }
                    return Owner(providerID: providerID, status: status)
                }
            }
            var owners: [Owner] = []
            for await case let owner? in group { owners.append(owner) }
            return owners
        }
        guard let owner = owners.first else { return .unknown }
        return owners.count == 1 ? .owner(providerID: owner.providerID, status: owner.status) : .ambiguous
    }
}
