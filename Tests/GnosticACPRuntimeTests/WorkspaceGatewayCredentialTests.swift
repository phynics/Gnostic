// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
@testable import GnosticACPRuntime
@_spi(RuntimeHost) import GnosticCore
@testable import GnosticCore
import GnosticProtocol
import Testing

/// Where the Workspace gateway credential may appear (#665).
extension ACPRuntimeBackendTests {
    @Test("the gateway credential reaches the Runtime, and no Node file or diagnostics snapshot holds it")
    @MainActor
    func gatewayCredentialStaysOutOfRecords() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID(), runtimeID = UUID(), workspaceID = UUID()
        let manifest = NodeManifest(
            broker: .init(host: "127.0.0.1", port: 1883, namespace: "acp-credential-\(UUID().uuidString.lowercased())"),
            node: .init(id: UUID()),
            runtimeInstances: [.init(
                id: runtimeID, name: "Credential fixture", defaultTimelineID: timelineID,
                backend: .init(
                    kind: ACPRuntimeBackend.kind,
                    settings: try fixtureSettings(stateHome: stateHome.url, mcpGateway: true)
                )
            )],
            timelines: [.init(
                id: timelineID, title: "Credential", runtimeInstanceID: runtimeID, attachments: [.local(workspaceID)]
            )],
            workspaces: [.init(id: workspaceID, name: "Search", uri: "workspace://credential", kind: "credential-fixture")]
        )
        var adapters = NodeRuntimeAdapters.default
        adapters.runtimeInstances.registerBackend(
            kind: ACPRuntimeBackend.kind, settings: ACPRuntimeBackend.settingsSchema
        ) { runtimeInstance, configuration, services, timelines in
            try ACPRuntimeBackend(
                runtimeInstance: runtimeInstance, configuration: configuration, services: services, timelines: timelines
            )
        }
        adapters.workspaces.registerProduct(kind: "credential-fixture") { configuration in
            SearchWorkspace(reference: .init(
                id: configuration.id, uri: configuration.uri, status: .available, tools: [SearchWorkspace.tool]
            ))
        }
        let journals = stateHome.url.appendingPathComponent("journals", isDirectory: true)
        let node = try await NodeRuntime(
            plan: manifest.compileLaunchPlan(), adapters: adapters, timelineJournalDirectory: journals
        )
        var diagnostics: [Data] = []
        do {
            try await node.start()
            // The fixture calls the Workspace tool through the gateway in this Turn.
            _ = try await node.turn(.init(
                message: "[fixture:workspace-tool]", timelineID: timelineID, clientTurnID: "credential"
            ))
            let encoder = JSONEncoder()
            diagnostics = [
                try encoder.encode(await node.diagnosticsNodeSnapshot()),
                try encoder.encode(await node.diagnosticsRuntimeInstanceSnapshot(runtimeID)),
                try encoder.encode(await node.diagnosticsTimelineSnapshot(timelineID)),
            ]
        } catch {
            await node.shutdown()
            throw error
        }
        await node.shutdown()

        // The Runtime's own session file is the only place that may hold the credential.
        let runtimeFile = stateHome.url.appendingPathComponent("agent-sessions.json")
        let offered = try String(contentsOf: runtimeFile, encoding: .utf8)
        let token = try #require(offered.firstMatch(of: /Bearer ([0-9a-f]{64})/)?.1, "The Runtime got no credential.")

        let files = try #require(FileManager.default.enumerator(at: stateHome.url, includingPropertiesForKeys: [.isRegularFileKey]))
            .compactMap { $0 as? URL }
            .filter { try $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true }
            .filter { $0.lastPathComponent != runtimeFile.lastPathComponent }
        #expect(files.contains { $0.path.contains("/journals/") }, "The Node wrote no journal, so this test proves nothing.")
        for file in files {
            #expect(try Data(contentsOf: file).range(of: Data(token.utf8)) == nil, "\(file.lastPathComponent) holds the credential.")
        }
        for snapshot in diagnostics {
            #expect(snapshot.range(of: Data(token.utf8)) == nil, "A diagnostics snapshot holds the credential.")
        }
    }
}
