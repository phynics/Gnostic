// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation

/// An opt-in on the existing Node and Runtime diagnostics Call operations.
package struct DiagnosticsPageRequest: Codable, Sendable {
    package static let version = 1
    package static let maximumCursorBytes = 85

    package struct Options: Codable, Sendable {
        package let version: Int
        package let cursor: String?
    }

    package let protocolMajor: Int
    package let id: UUID?
    package let page: Options?

    package init(id: UUID?, cursor: String?) {
        protocolMajor = GnosticProtocol.currentMajor
        self.id = id
        page = Options(version: Self.version, cursor: cursor)
    }
}

/// A versioned reply distinguishes a page from an older provider's snapshot.
package struct DiagnosticsPage<Snapshot: Codable & Sendable>: Codable, Sendable {
    package let diagnosticsPageVersion: Int?
    package let snapshot: Snapshot?
    package let totalItems: Int?
    package let nextCursor: String?

    package init(snapshot: Snapshot, totalItems: Int, nextCursor: String?) {
        diagnosticsPageVersion = DiagnosticsPageRequest.version
        self.snapshot = snapshot
        self.totalItems = totalItems
        self.nextCursor = nextCursor
    }
}

package protocol PagedDiagnostics: Codable, Sendable {
    var protocolMajor: Int { get }
    var pageItemCount: Int { get }
    var diagnosticsSubjectID: UUID? { get }
    func continues(_ first: Self) -> Bool
    var hasOrderedCollections: Bool { get }
    func page(offset: Int, count: Int) -> Self
    func pageIdentity(using encoder: JSONEncoder) throws -> Data
    static func combine(pages: [Self], first: Self) -> Self
}

extension NodeDiagnostics: PagedDiagnostics {
    package var pageItemCount: Int { runtimeInstances.count + timelines.count + workspaces.count }
    package var diagnosticsSubjectID: UUID? { nodeID }
    package func continues(_ first: Self) -> Bool {
        nodeID == first.nodeID && (label == nil || label == first.label)
    }
    package var hasOrderedCollections: Bool {
        strictlyOrdered(runtimeInstances, by: \.id)
            && strictlyOrdered(timelines, by: \.id)
            && strictlyOrdered(workspaces, by: \.id)
    }

    package func page(offset: Int, count: Int) -> Self {
        // The ordered sequence contains Runtimes, then Timelines, then Workspaces.
        let timelineOffset = runtimeInstances.count
        let workspaceOffset = timelineOffset + timelines.count
        func slice<Item>(_ items: [Item], startingAt start: Int) -> [Item] {
            let lower = min(items.count, max(0, offset - start))
            let upper = min(items.count, max(0, offset + count - start))
            return Array(items[lower..<upper])
        }
        return Self(
            nodeID: nodeID,
            label: offset == 0 ? label : nil,
            runtimeInstances: slice(runtimeInstances, startingAt: 0),
            timelines: slice(timelines, startingAt: timelineOffset),
            workspaces: slice(workspaces, startingAt: workspaceOffset),
            turns: turns,
            observer: observer
        )
    }

    package func pageIdentity(using encoder: JSONEncoder) throws -> Data {
        struct Collections: Encodable {
            let nodeID: UUID?
            let label: String?
            let runtimeInstances: [DiagnosticsRuntimeInstanceSummary]
            let timelines: [DiagnosticsTimelineSummary]
            let workspaces: [DiagnosticsWorkspaceSummary]
        }
        return try encoder.encode(Collections(
            nodeID: nodeID, label: label, runtimeInstances: runtimeInstances, timelines: timelines, workspaces: workspaces
        ))
    }

    package static func combine(pages: [Self], first: Self) -> Self {
        Self(
            nodeID: first.nodeID,
            label: first.label,
            runtimeInstances: pages.flatMap(\.runtimeInstances),
            timelines: pages.flatMap(\.timelines),
            workspaces: pages.flatMap(\.workspaces),
            turns: first.turns,
            observer: first.observer
        )
    }
}

extension RuntimeInstanceDiagnostics: PagedDiagnostics {
    package var pageItemCount: Int { timelines.count }
    package var diagnosticsSubjectID: UUID? { runtimeInstance.id }
    package func continues(_ first: Self) -> Bool { runtimeInstance.id == first.runtimeInstance.id }
    package var hasOrderedCollections: Bool { strictlyOrdered(timelines, by: \.id) }

    package func page(offset: Int, count: Int) -> Self {
        Self(
            runtimeInstance: runtimeInstance, description: description,
            timelines: Array(timelines[offset..<(offset + count)])
        )
    }

    package func pageIdentity(using encoder: JSONEncoder) throws -> Data {
        try encoder.encode(self)
    }

    package static func combine(pages: [Self], first: Self) -> Self {
        Self(
            runtimeInstance: first.runtimeInstance, description: first.description,
            timelines: pages.flatMap(\.timelines)
        )
    }
}

private func strictlyOrdered<Item>(_ values: [Item], by id: KeyPath<Item, UUID>) -> Bool {
    zip(values, values.dropFirst()).allSatisfy { pair in
        pair.0[keyPath: id].uuidString < pair.1[keyPath: id].uuidString
    }
}
