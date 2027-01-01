// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import GnosticACPRuntime
import GnosticACPWire
@testable import GnosticCore
import GnosticProtocol
import Testing

extension ACPRuntimeBackendTests {
    @Test("MCP gateway lists attached tools and rechecks status before each call")
    @MainActor
    func mcpGatewayRechecksStatusAtInvocation() async throws {
        let runtimeInstanceID = UUID()
        let timelineID = UUID()
        let workspaceID = UUID()
        let tool = BackendWorkspaceTool(
            id: "search",
            name: "Search",
            description: "Search workspace records",
            parametersSchema: .dictionary(["type": .string("object"), "properties": .dictionary(["query": .dictionary(["type": .string("string")])])]),
            requiresPermission: true
        )
        let workspaceService = GatewayWorkspaceService(workspaceReference: BackendWorkspaceReference(
            id: workspaceID,
            uri: "workspace://gateway-test",
            status: .available,
            tools: [tool]
        ))
        let timelineRegistry = TimelineRegistry(
            runtimeInstanceID: runtimeInstanceID,
            privateTimelineID: timelineID,
            configured: [.init(
                id: timelineID,
                title: "Gateway test",
                runtimeInstanceID: runtimeInstanceID,
                attachments: [.local(workspaceID)]
            )],
            remote: .init(ensure: { _, _ in }, rename: { _, _ in }, delete: { _ in })
        )
        let gateway = WorkspaceMCPGateway(
            timelineID: timelineID,
            timelineRegistry: timelineRegistry,
            workspaceService: workspaceService,
            activeTurn: { _ in ("turn-1", "session-1") }
        )
        guard case let .http(_, endpoint, headers, _ ) = try gateway.start(),
              let endpointURL = URL(string: endpoint),
              let token = headers?.first(where: { $0.name == "Authorization" })?.value else {
            Issue.record("The gateway must return an authenticated HTTP MCP endpoint.")
            return
        }
        defer { await gateway.stop() }

        let listResponse = try await mcpRequest(
            url: endpointURL,
            authorization: token,
            method: "tools/list",
            params: [:]
        )
        #expect(listResponse.response.statusCode == 200)
        guard case let .object(listResult)? = listResponse.message?.result,
              case let .array(listedTools)? = listResult["tools"],
              case let .object(listedTool)? = listedTools.first,
              case let .string(toolName)? = listedTool["name"] else {
            Issue.record("tools/list must return the attached Workspace tool.")
            return
        }

        let missingAuthorization = try await mcpRequest(
            url: endpointURL,
            authorization: nil,
            method: "tools/list",
            params: [:]
        )
        #expect(missingAuthorization.response.statusCode == 401)

        let unattachedWorkspaceID = UUID()
        let unattachedCall = try await mcpRequest(
            url: endpointURL,
            authorization: token,
            method: "tools/call",
            params: ["name": .string("workspace_\(unattachedWorkspaceID.uuidString.lowercased().replacingOccurrences(of: "-", with: ""))__search"), "arguments": .object([:])]
        )
        #expect(unattachedCall.message?.error?.code == -32003)
        #expect(workspaceService.invocations.isEmpty)

        let successfulCall = try await mcpRequest(
            url: endpointURL,
            authorization: token,
            method: "tools/call",
            params: ["name": .string(toolName), "arguments": .object(["query": .string("needle")])]
        )
        #expect(successfulCall.response.statusCode == 200)
        _ = try #require(successfulCall.message, "No reply arrived.")
        #expect(successfulCall.message?.error == nil)
        #expect(workspaceService.invocations == [BackendWorkspaceInvocation(
            timelineID: timelineID,
            permissionApproved: true,
            workspaceID: workspaceID,
            toolID: "search",
            arguments: ["query": .string("needle")]
        )])

        timelineRegistry.detachWorkspace(workspaceID, from: timelineID)
        let detachedCall = try await mcpRequest(
            url: endpointURL,
            authorization: token,
            method: "tools/call",
            params: ["name": .string(toolName), "arguments": .object([:])]
        )
        #expect(detachedCall.message?.error?.code == -32003)
        #expect(workspaceService.invocations.count == 1)
        try timelineRegistry.attachWorkspace(workspaceID, to: timelineID)

        workspaceService.workspaceReference = BackendWorkspaceReference(
            id: workspaceID,
            uri: "workspace://gateway-test",
            status: .unavailable,
            tools: [tool]
        )
        let staleCall = try await mcpRequest(
            url: endpointURL,
            authorization: token,
            method: "tools/call",
            params: ["name": .string(toolName), "arguments": .object([:])]
        )
        #expect(staleCall.response.statusCode == 200)
        #expect(staleCall.message?.error?.code == -32003)
        #expect(workspaceService.invocations.count == 1)
    }

    @Test("a refused Session setup closes only the newly offered gateway", arguments: ["new", "resume"])
    @MainActor
    func failedSessionSetupReleasesGateway(_ method: String) async throws {
        let home = try makeTemporaryStateHome()
        defer { home.cleanup() }
        let runtimeID = UUID(), workspaceID = UUID()
        let workspace = GatewayWorkspaceService(workspaceReference: .init(
            id: workspaceID, uri: "workspace://setup", status: .available, tools: [SearchWorkspace.tool]
        ))
        let sibling = NodeManifest.Timeline(id: UUID(), title: "Live", attachments: [.local(workspaceID)])
        let target = NodeManifest.Timeline(id: UUID(), title: "Refused", project: .local(home.url.path))
        var settings = try fixtureSettings(stateHome: home.url, mcpGateway: true)
        if method == "resume" {
            let first = try backend(settings: settings, timelines: [target], runtimeInstanceID: runtimeID)
            defer { await first.shutdown() }
            _ = try await first.runTurn(.init(timelineID: target.id, message: "first"), updates: RecordingUpdateSink())
            settings["env.GNOSTIC_ACP_FIXTURE_REJECT_RESUME"] = .string("1")
        } else {
            settings["env.GNOSTIC_ACP_FIXTURE_REFUSE_CWD"] = .string(home.url.path)
        }
        let log = home.url.appendingPathComponent("gateways")
        settings["env.GNOSTIC_ACP_FIXTURE_GATEWAY_URLS"] = .string(log.path)
        let instance = try backend(
            settings: settings, timelines: [sibling, target], runtimeInstanceID: runtimeID, workspace: workspace
        )
        defer { await instance.shutdown() }
        _ = try await instance.runTurn(.init(timelineID: sibling.id, message: "start"), updates: RecordingUpdateSink())
        do {
            _ = try await instance.runTurn(.init(timelineID: target.id, message: "fail"), updates: RecordingUpdateSink())
            Issue.record("The Runtime should have refused Session setup.")
        } catch let RuntimeBackendError.terminal(failure) {
            #expect(failure.code == (method == "resume" ? "acpSessionRecoveryAmbiguous" : "acpAgentFailure"))
        }

        let endpoints = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").compactMap { URL(string: String($0)) }
        try #require(endpoints.count == 2)
        #expect(endpoints[0] != endpoints[1])
        try await expectClosedGateway(endpoints[1])
        _ = try await instance.runTurn(
            .init(timelineID: sibling.id, message: "[fixture:workspace-tool]"), updates: RecordingUpdateSink()
        )
        #expect(workspace.invocations.count == 1)
        await instance.shutdown()
        try await expectClosedGateway(endpoints[0])
    }

    @Test("an accepted resume keeps its gateway if saving the Session map fails")
    @MainActor
    func acceptedResumeKeepsGatewayAfterMapFailure() async throws {
        let home = try makeTemporaryStateHome()
        defer { home.cleanup() }
        let runtimeID = UUID(), workspaceID = UUID()
        let workspace = GatewayWorkspaceService(workspaceReference: .init(
            id: workspaceID, uri: "workspace://resume", status: .available, tools: [SearchWorkspace.tool]
        ))
        let timeline = NodeManifest.Timeline(id: UUID(), title: "Resume", attachments: [.local(workspaceID)])
        let settings = try fixtureSettings(stateHome: home.url, mcpGateway: true)
        do {
            let first = try backend(settings: settings, timelines: [timeline], runtimeInstanceID: runtimeID)
            defer { await first.shutdown() }
            _ = try await first.runTurn(.init(timelineID: timeline.id, message: "first"), updates: RecordingUpdateSink())
        }
        let instance = try backend(settings: settings, timelines: [timeline], runtimeInstanceID: runtimeID, workspace: workspace)
        defer { await instance.shutdown() }
        // The backend has read the binding. Only the write after resume will fail.
        let map = home.url.appendingPathComponent("\(runtimeID.uuidString).json")
        try FileManager.default.removeItem(at: map)
        try FileManager.default.createDirectory(at: map, withIntermediateDirectories: false)
        await #expect(throws: RuntimeBackendError.self) {
            _ = try await instance.runTurn(.init(timelineID: timeline.id, message: "resume"), updates: RecordingUpdateSink())
        }
        _ = try await instance.runTurn(
            .init(timelineID: timeline.id, message: "[fixture:workspace-tool]"), updates: RecordingUpdateSink()
        )
        #expect(workspace.invocations.count == 1)
    }

    @MainActor
    func expectClosedGateway(_ endpoint: URL) async throws {
        do {
            let reply = try await mcpRequest(url: endpoint, authorization: nil, method: "ping", params: [:])
            Issue.record("The listener still answered with HTTP \(reply.response.statusCode).")
        } catch let error as URLError {
            #expect(error.code == .cannotConnectToHost)
        }
    }

    @Test("ACP sessions receive the live MCP gateway for attached Workspaces")
    @MainActor
    func acpSessionInvokesAttachedWorkspaceThroughMCP() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let workspaceID = UUID()
        let definition = BackendWorkspaceTool(id: "search", name: "Search", description: "Search records")
        let workspaceService = GatewayWorkspaceService(workspaceReference: BackendWorkspaceReference(
            id: workspaceID,
            uri: "workspace://mcp-integration",
            status: .available,
            tools: [definition]
        ))
        let timeline = NodeManifest.Timeline(
            id: timelineID,
            title: "Workspace MCP",
            attachments: [.local(workspaceID)]
        )
        let backend = try backend(
            settings: fixtureSettings(stateHome: stateHome.url, mcpGateway: true),
            timelines: [timeline],
            workspace: workspaceService
        )
        defer { Task { await backend.shutdown() } }

        _ = try await backend.runTurn(
            .init(timelineID: timelineID, message: "[fixture:workspace-tool]"),
            updates: RecordingUpdateSink()
        )

        #expect(workspaceService.invocations.count == 1)
        #expect(workspaceService.invocations.first?.workspaceID == workspaceID)
        #expect(workspaceService.invocations.first?.toolID == "search")

        let localProject = stateHome.url.appendingPathComponent("repository", isDirectory: true)
        try FileManager.default.createDirectory(at: localProject, withIntermediateDirectories: false)
        try await backend.setProject(.local(localProject.path), for: timelineID)
        _ = try await backend.runTurn(
            .init(timelineID: timelineID, message: "[fixture:workspace-tool]"),
            updates: RecordingUpdateSink()
        )
        #expect(workspaceService.invocations.count == 2)
    }

    @Test("a tool that can change something runs only for a Turn that is not cancelled", .timeLimit(.minutes(1)))
    @MainActor
    func changingToolNeedsTheActiveTurn() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID(), workspaceID = UUID()
        let service = GatewayWorkspaceService(workspaceReference: .init(
            id: workspaceID, uri: "workspace://changing", status: .available,
            tools: [.init(id: "write", name: "Write", description: "Changes a record", requiresPermission: true)]
        ))
        let requests = stateHome.url.appendingPathComponent("mcp.log")
        var settings = try fixtureSettings(stateHome: stateHome.url, mcpGateway: true)
        settings["env.GNOSTIC_ACP_FIXTURE_MCP_DIAGNOSTICS_FILE"] = .string(requests.path)
        let backend = try backend(
            settings: settings,
            timelines: [.init(id: timelineID, title: "Changing", attachments: [.local(workspaceID)])],
            workspace: service
        )
        defer { await backend.shutdown() }
        func run(_ message: String, _ turnID: String) async throws {
            _ = try await backend.runTurn(
                .init(timelineID: timelineID, message: message, clientTurnID: turnID), updates: RecordingUpdateSink()
            )
        }
        func refusals() -> Int {
            let log = (try? String(contentsOf: requests, encoding: .utf8)) ?? ""
            return log.split(separator: "\n").filter { $0.contains("tools/call") && $0.contains("-32003") }.count
        }

        try await run("[fixture:workspace-tool]", "first")
        #expect(service.invocations.count == 1)

        // The Runtime goes on to call the tool although its Turn is cancelled.
        service.beforeReference = { await backend.cancelTurn(timelineID: timelineID, clientTurnID: "cancelled") }
        try? await run("[fixture:workspace-tool-rejected]", "cancelled")
        for _ in 0..<500 where refusals() == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(refusals() == 1)
        #expect(service.invocations.count == 1)

        service.beforeReference = nil
        try await run("[fixture:workspace-tool]", "next")
        #expect(service.invocations.count == 2)
    }

    @Test("an active ACP Session sees Workspace attachments added and removed at runtime")
    @MainActor
    func acpSessionReflectsRuntimeWorkspaceAttachmentChanges() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let workspaceID = UUID()
        let definition = BackendWorkspaceTool(id: "search", name: "Search", description: "Search records")
        let reference = BackendWorkspaceReference(
            id: workspaceID,
            uri: "workspace://dynamic-mcp",
            status: .available,
            tools: [definition]
        )
        let workspaceService = GatewayWorkspaceService(workspaceReference: reference)
        let timeline = NodeManifest.Timeline(id: timelineID, title: "Dynamic Workspace")
        let backend = try backend(
            settings: fixtureSettings(stateHome: stateHome.url, mcpGateway: true),
            timelines: [timeline],
            workspace: workspaceService
        )
        defer { Task { await backend.shutdown() } }

        _ = try await backend.runTurn(.init(timelineID: timelineID, message: "start"), updates: RecordingUpdateSink())
        let workspaceCapability = try backend.requireCapability(.workspace, as: (any RuntimeBackendWorkspaceCapability).self)
        try await workspaceCapability.attachWorkspace(reference, to: timelineID)
        _ = try await backend.runTurn(
            .init(timelineID: timelineID, message: "[fixture:workspace-tool]"),
            updates: RecordingUpdateSink()
        )
        #expect(workspaceService.invocations.count == 1)

        try await workspaceCapability.detachWorkspace(workspaceID, from: timelineID)
        _ = try await backend.runTurn(
            .init(timelineID: timelineID, message: "[fixture:workspace-tool][fixture:workspace-tool-empty]"),
            updates: RecordingUpdateSink()
        )
        #expect(workspaceService.invocations.count == 1)
    }

    @Test("attaching a Workspace before the first Turn opens no Session in a client's folder")
    @MainActor
    func attachBeforeFirstTurnOpensNoSession() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let folder = stateHome.url.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let reference = BackendWorkspaceReference(id: UUID(), uri: "workspace://early", status: .available, tools: [])
        var settings = try fixtureSettings(stateHome: stateHome.url)
        settings["projectRoots"] = .string(String(decoding: try JSONEncoder().encode([folder.path]), as: UTF8.self))
        let backend = try backend(settings: settings, workspace: GatewayWorkspaceService(workspaceReference: reference))
        defer { Task { await backend.shutdown() } }
        let timelineID = UUID()
        _ = try await backend.createTimeline(id: timelineID, title: "Early", project: .local(folder.path))

        try await backend.attachWorkspace(reference, to: timelineID)
        let attached = try await backend.operatedTimelines().first { $0.id == timelineID }
        #expect(attached?.attachedWorkspaceIDs == [reference.id])
        try await backend.detachWorkspace(reference.id, from: timelineID)
        let detached = try await backend.operatedTimelines().first { $0.id == timelineID }
        #expect(detached?.attachedWorkspaceIDs == [])
        #expect(backend.sessionBinding(for: timelineID) == nil)

        _ = try await backend.runTurn(.init(timelineID: timelineID, message: "start"), updates: RecordingUpdateSink())
        #expect(backend.sessionBinding(for: timelineID) != nil)
    }

    @MainActor
    func mcpRequest(
        url: URL,
        authorization: String?,
        method: String,
        params: [String: ACPValue]
    ) async throws -> (response: HTTPURLResponse, message: ACPJSONRPCResponse?) {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        if method != "initialize" { request.setValue("2025-03-26", forHTTPHeaderField: "MCP-Protocol-Version") }
        if let authorization { request.setValue(authorization, forHTTPHeaderField: "Authorization") }
        request.httpBody = try JSONEncoder().encode(ACPJSONRPCRequest(id: .string("test"), method: method, params: .object(params)))
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (httpResponse, try? JSONDecoder().decode(ACPJSONRPCResponse.self, from: data))
    }
}
