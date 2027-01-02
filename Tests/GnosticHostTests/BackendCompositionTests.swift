// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
@testable import GnosticCore
import GnosticHost
import Testing

@Suite("Host backend composition")
struct BackendCompositionTests {
    @Test("production host rejects removed in-process backend kinds") @MainActor
    func rejectsRemovedBackendKinds() async throws {
        for kind in ["positronic", "letta"] {
            let runtimeInstanceID = UUID()
            let timelineID = UUID()
            let manifest = NodeManifest(
                broker: .init(host: "127.0.0.1", port: 1883, namespace: "host-removed-\(kind)"),
                node: .init(id: UUID()),
                runtimeInstances: [.init(
                    id: runtimeInstanceID,
                    name: "Removed runtime",
                    defaultTimelineID: timelineID,
                    backend: .init(kind: kind)
                )],
                timelines: [.init(id: timelineID, title: "Timeline", runtimeInstanceID: runtimeInstanceID)],
                workspaces: []
            )

            do {
                let plan = try manifest.compileLaunchPlan()
                _ = try await NodeRuntime(
                    plan: plan,
                    adapters: BackendComposition.default.makeAdapters(for: plan.runtimeInstances),
                    timelineJournalDirectory: FileManager.default.temporaryDirectory
                        .appendingPathComponent(UUID().uuidString, isDirectory: true)
                )
                Issue.record("production host accepted removed backend kind '\(kind)'")
            } catch let error as NodeRuntimeError {
                #expect(error.reasonCode == "unsupportedRuntimeInstanceKind")
                #expect(error.errorDescription?.contains(kind) == true)
                #expect(error.errorDescription?.contains("Configure an ACP v2 Runtime") == true)
            }
        }
    }

    @Test("each production backend kind promises a dispatch record before each prompt")
    func productionKindsRecordDispatch() {
        let registry = BackendComposition.default.makeAdapters().runtimeInstances
        #expect(!registry.registeredKinds.isEmpty)
        #expect(registry.registeredKinds.allSatisfy { registry.recordsDispatch(for: $0) })
    }

    @Test("a Node does not start with a Workspace in a cordoned path")
    func nodeEnforcesTheCordon() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let shared = root.appendingPathComponent("shared", isDirectory: true)
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = UUID.makeVersion4()
        func start(cordon: String) async throws {
            let json = """
                {"schemaVersion": \(NodeManifest.currentSchemaVersion), "runtimeInstances": [], "timelines": [],
                 "broker": {"host": "127.0.0.1", "port": 1883, "namespace": "cordon"},
                 "node": {"id": "\(UUID.makeVersion4())", "kind": "node", "approvalMode": "auto", "logLevel": "info",
                          "cordonedPaths": ["\(cordon)"]},
                 "workspaces": [{"id": "\(workspace)", "kind": "filesystem", "name": "Files", "uri": "\(shared.path)"}]}
                """
            let plan = try JSONDecoder().decode(NodeManifest.self, from: Data(json.utf8)).compileLaunchPlan()
            _ = try await NodeRuntime(plan: plan, adapters: BackendComposition.default.makeAdapters(for: []))
        }
        try await start(cordon: root.appendingPathComponent("other").path)
        do {
            try await start(cordon: root.path)
            Issue.record("The Node shared a cordoned path")
        } catch let error as NodeManifestError {
            #expect(error.reasonCode == "cordonedWorkspace")
        }
    }
}
