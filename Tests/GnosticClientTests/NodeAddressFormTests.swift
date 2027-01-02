// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticClient
import GnosticProtocol
import Testing

/// Each client method has a form with `nodeID` and a form with `providerID`.
/// This file type-checks against the public API alone: a call without either
/// argument, a call with each one, and a reference to a method by its name alone
/// must each select one form. Nothing here runs.
@Suite("Node address forms")
struct NodeAddressFormTests {
    @Test("no call and no method reference is ambiguous")
    func everyFormCompiles() {
        let calls: [Any] = [Self.turnCalls, Self.timelineCalls, Self.workspaceCalls, Self.diagnosticsCalls]
        #expect(calls.count == 4)
    }

    @MainActor
    private static func turnCalls(
        _ client: GnosticTurnClient, _ id: UUID, _ node: UUID?, _ provider: String?,
        _ permission: TurnPermissionResponse
    ) async throws {
        _ = try await client.run(message: "", timelineID: id, clientTurnID: "")
        _ = try await client.run(message: "", timelineID: id, clientTurnID: "", nodeID: node)
        _ = try await client.run(message: "", timelineID: id, clientTurnID: "", providerID: provider)
        _ = try await client.cancel(timelineID: id, clientTurnID: "")
        _ = try await client.cancel(timelineID: id, clientTurnID: "", nodeID: node)
        _ = try await client.cancel(timelineID: id, clientTurnID: "", providerID: provider)
        _ = try await client.replay(timelineID: id, clientTurnID: "")
        _ = try await client.replay(timelineID: id, clientTurnID: "", message: "", afterSequence: 1, nodeID: node)
        _ = try await client.replay(timelineID: id, clientTurnID: "", providerID: provider)
        _ = try await client.updates(for: "", timelineID: id)
        _ = try await client.updates(for: "", timelineID: id, nodeID: node)
        _ = try await client.updates(for: "", timelineID: id, providerID: provider)
        _ = try await client.answer(permission)
        _ = try await client.answer(permission, nodeID: node)
        _ = try await client.answer(permission, providerID: provider)
        // Not `run`: inside this package its `package` form makes the name alone ambiguous.
        _ = (client.cancel, client.replay, client.updates, client.answer)
    }

    @MainActor
    private static func timelineCalls(
        _ client: GnosticTimelineClient, _ id: UUID, _ node: UUID?, _ provider: String?
    ) async throws {
        _ = try await client.create(title: "", runtimeInstanceID: id)
        _ = try await client.create(title: "", runtimeInstanceID: id, nodeID: node)
        _ = try await client.create(title: "", runtimeInstanceID: id, providerID: provider)
        _ = try await client.projectRoots(runtimeInstanceID: id)
        _ = try await client.projectRoots(runtimeInstanceID: id, nodeID: node)
        _ = try await client.projectRoots(runtimeInstanceID: id, providerID: provider)
        _ = try await client.update(timelineID: id, title: "")
        _ = try await client.update(timelineID: id, title: "", nodeID: node)
        _ = try await client.status(timelineID: id)
        _ = try await client.status(timelineID: id, nodeID: node)
        _ = try await client.status(timelineID: id, providerID: provider)
        _ = try await client.list()
        _ = try await client.list(nodeID: node)
        _ = try await client.list(providerID: provider)
        _ = try await client.history(timelineID: id)
        _ = try await client.history(timelineID: id, from: .newest, limit: 1, nodeID: node)
        _ = try await client.history(timelineID: id, providerID: provider)
        _ = (client.create, client.projectRoots, client.update, client.status, client.list, client.history)
    }

    @MainActor
    private static func workspaceCalls(
        _ client: GnosticWorkspaceClient, _ id: UUID, _ node: UUID?, _ provider: String?
    ) async throws {
        try await client.attach(workspaceID: id, to: id)
        try await client.attach(workspaceID: id, to: id, nodeID: node)
        try await client.attach(workspaceID: id, to: id, providerID: provider)
        try await client.detach(workspaceID: id, from: id)
        try await client.detach(workspaceID: id, from: id, nodeID: node)
        try await client.detach(workspaceID: id, from: id, providerID: provider)
        _ = (client.attach, client.detach)
    }

    @MainActor
    private static func diagnosticsCalls(
        _ client: GnosticDiagnosticsClient, _ id: UUID, _ node: UUID?, _ provider: String?
    ) async throws {
        _ = try await client.node()
        _ = try await client.node(nodeID: node)
        _ = try await client.node(providerID: provider)
        _ = try await client.runtimeInstance(id)
        _ = try await client.runtimeInstance(id, nodeID: node)
        _ = try await client.runtimeInstance(id, providerID: provider)
        _ = try await client.timeline(id)
        _ = try await client.timeline(id, nodeID: node)
        _ = try await client.timeline(id, providerID: provider)
        _ = (client.node, client.runtimeInstance, client.timeline)
    }
}
