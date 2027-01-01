// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import Foundation
@testable import GnosticCore
import GnosticProtocol
import Testing

/// The 0.6.0 answers whose current decoder needs a broker (issue #1042).
///
/// `WireCompatibilityTests` covers the other files and needs no broker.
@MainActor
@Suite("Wire compatibility with 0.6.0 over a broker", .serialized)
struct WireCompatibilityBrokerTests {
    @Test("The current invoker reads the recorded Workspace answers", .timeLimit(.minutes(1)), arguments: [
        ("workspace.invoke.response.json", BackendWorkspaceResult(message: "No such file.", isSuccess: false)),
        ("workspace.invoke.response.success.json", BackendWorkspaceResult(value: .string("file contents"))),
    ])
    func currentInvokerReadsTheRecordedAnswers(file: String, expected: BackendWorkspaceResult) async throws {
        let recorded = try String(contentsOf: WireCompatibilityTests.directory.appendingPathComponent(file), encoding: .utf8)
        let namespace = "wire-\(UUID().uuidString.lowercased())"
        let owner = try TestBroker.makeManager(name: "wire-owner", namespace: namespace)
        let caller = try TestBroker.makeManager(name: "wire-caller", namespace: namespace)
        let registration = try await owner.registerCallHandler(
            operation: GnosticWorkspaceProtocol.invocationOperation, context: owner.identity
        ) { _ in .success(result: recorded) }
        defer {
            registration.cancel()
            owner.stop()
            caller.stop()
        }
        try await owner.startAndWaitUntilReady()
        try await caller.startAndWaitUntilReady()

        let workspaceID = UUID()
        let catalog = NetworkCatalog()
        await catalog.ingest(try Self.advertisement(of: workspaceID, from: owner.identity.objectId.string))
        let invoker = AxolotyNetworkWorkspaceInvoker(catalog: catalog, communication: caller, timeout: .seconds(20))
        let result = try await invoker.invoke(BackendWorkspaceInvocation(workspaceID: workspaceID, toolID: "read"))

        #expect(result == expected)
    }

    private static func advertisement(of workspaceID: UUID, from providerID: String) throws -> AdvertiseEventSnapshot {
        let object = GnosticWorkspaceObject(workspace: GnosticWorkspaceReference(id: workspaceID, uri: "workspace://notes"))
        return AdvertiseEventSnapshot(sourceId: providerID, object: CoatyObjectSnapshot(
            objectId: object.objectId.string,
            coreType: .coatyObject,
            objectType: GnosticObjectType.workspace,
            name: object.name,
            payload: String(decoding: try JSONEncoder().encode(object), as: UTF8.self)
        ))
    }
}
