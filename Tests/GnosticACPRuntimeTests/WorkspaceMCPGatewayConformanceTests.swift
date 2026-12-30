// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import GnosticACPRuntime
import GnosticACPWire
@_spi(RuntimeHost) import GnosticCore
@testable import GnosticCore
import GnosticProtocol
import Testing
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Exercises the Workspace MCP gateway at its authenticated HTTP seam.
///
/// These cases separate three outcomes that a Runtime must be able to tell
/// apart: a JSON-RPC protocol error, a successful call whose tool reports a
/// failure, and a successful call with a result.
@Suite("Workspace MCP gateway conformance", .serialized)
struct WorkspaceMCPGatewayConformanceTests {
    private actor RecordingPermissionService: AscendantBackendPermissionService {
        let decision: AscendantPermissionDecision
        private(set) var requests: [BackendPermissionRequest] = []

        init(decision: AscendantPermissionDecision) {
            self.decision = decision
        }

        func requestApproval(for request: BackendPermissionRequest) async -> AscendantPermissionDecision {
            requests.append(request)
            return decision
        }
    }

    /// The steps a gateway call has reached, for the report of a call that does not finish.
    private final class PhaseLog: @unchecked Sendable { // SAFETY: Every access holds the lock.
        private let lock = NSLock()
        private var entries: [String] = []

        func note(_ phase: String) {
            lock.withLock { entries.append(phase) }
        }

        var report: String {
            lock.withLock { entries.isEmpty ? "no phase reached" : entries.joined(separator: " -> ") }
        }
    }

    /// Runs a state change while the approval prompt is pending, then approves.
    private actor ChangingPermissionService: AscendantBackendPermissionService {
        private let change: @MainActor @Sendable () -> Void
        private let phases: PhaseLog?

        init(phases: PhaseLog? = nil, change: @escaping @MainActor @Sendable () -> Void) {
            self.phases = phases
            self.change = change
        }

        func requestApproval(for request: BackendPermissionRequest) async -> AscendantPermissionDecision {
            phases?.note("approval requested")
            await change()
            phases?.note("state change applied")
            return .approved
        }
    }

    private struct Notification: Encodable {
        let jsonrpc = "2.0"
        let method: String
    }

    private struct ProviderOffline: LocalizedError {
        var errorDescription: String? { "provider is offline" }
    }

    @MainActor
    private final class HeldInvocation {
        private var continuation: CheckedContinuation<Void, Never>?
        private var released = false
        private(set) var wasCancelled: Bool?
        var isWaiting: Bool { continuation != nil }

        func waitForRelease() async {
            if !released {
                await withCheckedContinuation { continuation = $0 }
            }
            wasCancelled = Task.isCancelled
        }

        func release() {
            released = true
            continuation?.resume()
            continuation = nil
        }
    }

    @MainActor
    private final class ScriptedWorkspaceService: AscendantBackendWorkspaceService {
        var workspaceReference: BackendWorkspaceReference
        var outcome: Result<BackendWorkspaceResult, any Error> = .success(.success("workspace result"))
        var heldInvocation: HeldInvocation?
        var beforeReference: (() -> Void)?
        private(set) var invocations: [BackendWorkspaceInvocation] = []

        init(workspaceReference: BackendWorkspaceReference) {
            self.workspaceReference = workspaceReference
        }

        func reference(id: UUID) async -> BackendWorkspaceReference? {
            beforeReference?()
            return id == workspaceReference.id ? workspaceReference : nil
        }

        func invoke(_ invocation: BackendWorkspaceInvocation) async throws -> BackendWorkspaceResult {
            invocations.append(invocation)
            await heldInvocation?.waitForRelease()
            return try outcome.get()
        }
    }

    /// One started gateway with an attached Workspace.
    @MainActor
    private struct Fixture {
        let workspaceID: UUID
        let timelineID: UUID
        let registry: AscendantTimelineRegistry
        let service: ScriptedWorkspaceService
        let permission: RecordingPermissionService
        let gateway: WorkspaceMCPGateway
        let endpoint: URL
        var authorization: String
        var phases = PhaseLog()

        var toolName: String { toolName(for: "search") }

        func toolName(for toolID: String) -> String {
            "workspace_\(workspaceID.uuidString.lowercased().replacingOccurrences(of: "-", with: ""))__\(toolID)"
        }

        func authorized(with authorization: String) -> Fixture {
            var copy = self
            copy.authorization = authorization
            return copy
        }

        func reference(
            status: BackendWorkspaceStatus = .available,
            tools: [BackendWorkspaceTool]
        ) -> BackendWorkspaceReference {
            BackendWorkspaceReference(id: workspaceID, uri: "workspace://gateway-conformance", status: status, tools: tools)
        }

        func send(method: String, params: [String: ACPValue]) async throws -> (status: Int, message: ACPJSONRPCResponse?) {
            let body = try JSONEncoder().encode(ACPJSONRPCRequest(id: .string("test"), method: method, params: .object(params)))
            return try await post(body)
        }

        func post(_ body: Data) async throws -> (status: Int, message: ACPJSONRPCResponse?) {
            var request = URLRequest(url: endpoint)
            request.httpMethod = "POST"
            request.timeoutInterval = 20
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
            request.setValue("2025-06-18", forHTTPHeaderField: "MCP-Protocol-Version")
            request.setValue(authorization, forHTTPHeaderField: "Authorization")
            request.httpBody = body
            // A request that is only slow fails at `timeoutInterval` with an error. The
            // watchdog is for a call that never returns even then, such as a blocked
            // main thread. A Dispatch timer does not depend on the Swift task pool or the
            // main actor, so it can still report and end the run instead of holding the job.
            let phases = phases
            let watchdog = DispatchWorkItem {
                let report = "Gateway call did not finish within 60 s. Phases: \(phases.report)"
                FileHandle.standardError.write(Data((report + "\n").utf8))
                Issue.record(Comment(rawValue: report))
                fatalError(report)
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 60, execute: watchdog)
            defer { watchdog.cancel() }
            phases.note("request sent")
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 20
            let session = URLSession(configuration: configuration)
            defer { session.finishTasksAndInvalidate() }
            let (data, response) = try await session.data(for: request)
            phases.note("reply received")
            let status = try #require(response as? HTTPURLResponse).statusCode
            return (status, try? JSONDecoder().decode(ACPJSONRPCResponse.self, from: data))
        }

        func call(_ name: String? = nil, arguments: ACPValue? = .object([:])) async throws -> (status: Int, message: ACPJSONRPCResponse?) {
            var params: [String: ACPValue] = ["name": .string(name ?? toolName)]
            if let arguments { params["arguments"] = arguments }
            return try await send(method: "tools/call", params: params)
        }

        func listedTools() async throws -> [String: [String: ACPValue]] {
            let listed = try await send(method: "tools/list", params: [:])
            guard case let .object(result)? = listed.message?.result,
                  case let .array(tools)? = result["tools"] else {
                Issue.record("tools/list must return a tool array.")
                return [:]
            }
            var byName: [String: [String: ACPValue]] = [:]
            for case let .object(tool) in tools {
                if case let .string(name)? = tool["name"] { byName[name] = tool }
            }
            return byName
        }
    }

    private static func searchTool(requiresPermission: Bool = false, schema: GnosticJSONValue? = nil) -> BackendWorkspaceTool {
        BackendWorkspaceTool(
            id: "search",
            name: "Search",
            description: "Search workspace records",
            parametersSchema: schema,
            requiresPermission: requiresPermission
        )
    }

    @MainActor
    private func makeFixture(
        tools: [BackendWorkspaceTool] = [Self.searchTool()],
        decision: AscendantPermissionDecision = .approved,
        connectionTimeout: TimeInterval = 10,
        coordinator: AscendantPermissionCoordinator? = nil,
        sharing previous: Fixture? = nil
    ) throws -> Fixture {
        let ascendantID = UUID()
        let timelineID = previous?.timelineID ?? UUID()
        let workspaceID = previous?.workspaceID ?? UUID()
        let service = previous?.service ?? ScriptedWorkspaceService(workspaceReference: BackendWorkspaceReference(
            id: workspaceID,
            uri: "workspace://gateway-conformance",
            status: .available,
            tools: tools
        ))
        let registry = previous?.registry ?? AscendantTimelineRegistry(
            ascendantID: ascendantID,
            privateTimelineID: timelineID,
            configured: [.init(
                id: timelineID,
                title: "Gateway conformance",
                operatingAscendantID: ascendantID,
                attachments: [.local(workspaceID)]
            )],
            remote: .init(ensure: { _, _ in }, rename: { _, _ in }, delete: { _ in })
        )
        let permission = RecordingPermissionService(decision: decision)
        let gateway = WorkspaceMCPGateway(
            timelineID: timelineID,
            timelineRegistry: registry,
            workspaceService: service,
            permissionService: coordinator ?? permission,
            connectionTimeout: connectionTimeout,
            activeTurn: { _ in ("turn-1", "session-1") }
        )
        guard case let .http(_, endpoint, headers, _) = try gateway.start(),
              let url = URL(string: endpoint),
              let authorization = headers?.first(where: { $0.name == "Authorization" })?.value else {
            throw ProviderOffline()
        }
        return Fixture(
            workspaceID: workspaceID,
            timelineID: timelineID,
            registry: registry,
            service: service,
            permission: permission,
            gateway: gateway,
            endpoint: url,
            authorization: authorization
        )
    }

    private func manifestValue(_ value: ACPValue?) throws -> GnosticJSONValue {
        let value = try #require(value)
        return try JSONDecoder().decode(GnosticJSONValue.self, from: JSONEncoder().encode(value))
    }

    private func resultFields(_ message: ACPJSONRPCResponse?) throws -> [String: ACPValue] {
        _ = try #require(message, "No reply arrived.")
        #expect(message?.error == nil)
        guard case let .object(fields)? = message?.result else {
            Issue.record("tools/call must return a result object.")
            return [:]
        }
        return fields
    }

    private func resultText(_ fields: [String: ACPValue]) -> String? {
        guard case let .array(content)? = fields["content"],
              case let .object(first)? = content.first,
              case let .string(text)? = first["text"] else {
            return nil
        }
        return text
    }

    // MARK: Handshake

    @Test("the MCP handshake with its notification is accepted, and the tools are listed after it")
    @MainActor
    func handshake() async throws {
        let fixture = try makeFixture()
        defer { await fixture.gateway.stop() }
        let initialized = try await fixture.send(method: "initialize", params: [
            "protocolVersion": .string("2025-06-18"), "capabilities": .object([:]),
            "clientInfo": .object(["name": .string("client"), "version": .string("1")]),
        ])
        #expect(initialized.status == 200)
        #expect(initialized.message?.error == nil)
        for method in ["notifications/initialized", "notifications/cancelled"] {
            let reply = try await fixture.post(JSONEncoder().encode(Notification(method: method)))
            #expect(reply.status == 202)
            #expect(reply.message == nil)
        }
        #expect(try await fixture.listedTools().keys.sorted() == [fixture.toolName])
    }

    // MARK: Schema fidelity

    @Test("tools/list advertises a provider schema with semantic parity")
    @MainActor
    func schemaParity() async throws {
        let schema: GnosticJSONValue = .dictionary([
            "type": .string("object"),
            "required": .array([.string("query"), .string("target")]),
            "additionalProperties": .boolean(false),
            "properties": .dictionary([
                "query": .dictionary(["type": .string("string"), "minLength": .integer(1)]),
                "limit": .dictionary(["type": .string("integer"), "minimum": .integer(1), "default": .integer(20)]),
                "ratio": .dictionary(["type": .string("number"), "maximum": .number(0.5)]),
                "nullable": .dictionary(["type": .array([.string("string"), .string("null")]), "default": .null]),
                "tags": .dictionary(["type": .string("array"), "items": .dictionary(["type": .string("string")])]),
                "target": .dictionary([
                    "oneOf": .array([
                        .dictionary([
                            "type": .string("object"),
                            "required": .array([.string("kind"), .string("path")]),
                            "properties": .dictionary([
                                "kind": .dictionary(["const": .string("file")]),
                                "path": .dictionary(["type": .string("string")]),
                            ]),
                        ]),
                        .dictionary([
                            "type": .string("object"),
                            "required": .array([.string("kind"), .string("uri")]),
                            "properties": .dictionary([
                                "kind": .dictionary(["const": .string("remote")]),
                                "uri": .dictionary(["type": .string("string"), "format": .string("uri")]),
                            ]),
                        ]),
                    ]),
                ]),
            ]),
            "x-provider-extension": .dictionary(["cost": .integer(3), "stable": .boolean(true)]),
        ])
        let fixture = try makeFixture(tools: [Self.searchTool(schema: schema)])
        defer { await fixture.gateway.stop() }

        let tool = try #require(try await fixture.listedTools()[fixture.toolName])

        #expect(try manifestValue(tool["inputSchema"]) == schema)
    }

    @Test("an absent schema is advertised as an unconstrained object, and a schema without a type becomes an object")
    @MainActor
    func absentAndUntypedSchemas() async throws {
        let untyped: GnosticJSONValue = .dictionary(["properties": .dictionary(["query": .dictionary(["type": .string("string")])])])
        let fixture = try makeFixture(tools: [
            Self.searchTool(),
            BackendWorkspaceTool(id: "untyped", name: "Untyped", description: "No type", parametersSchema: untyped),
        ])
        defer { await fixture.gateway.stop() }

        let tools = try await fixture.listedTools()

        #expect(try manifestValue(tools[fixture.toolName]?["inputSchema"]) == .dictionary(["type": .string("object")]))
        #expect(try manifestValue(tools[fixture.toolName(for: "untyped")]?["inputSchema"]) == .dictionary([
            "type": .string("object"),
            "properties": .dictionary(["query": .dictionary(["type": .string("string")])]),
        ]))
    }

    @Test("the gateway does not validate arguments against the schema: they reach the provider, and its failure is a tool result")
    @MainActor
    func gatewayForwardsArgumentsWithoutSchemaValidation() async throws {
        let schema: GnosticJSONValue = .dictionary([
            "type": .string("object"),
            "required": .array([.string("query")]),
            "properties": .dictionary(["query": .dictionary(["type": .string("string")])]),
        ])
        let fixture = try makeFixture(tools: [Self.searchTool(schema: schema)])
        defer { await fixture.gateway.stop() }
        fixture.service.outcome = .success(BackendWorkspaceResult(message: "query is required", isSuccess: false))

        let reply = try await fixture.call(arguments: .object([
            "nested": .object(["list": .array([.int(1), .double(1.5), .bool(true), .null, .string("text")])]),
        ]))

        #expect(fixture.service.invocations.first?.arguments == [
            "nested": .dictionary(["list": .array([.integer(1), .number(1.5), .boolean(true), .null, .string("text")])]),
        ])
        let fields = try resultFields(reply.message)
        #expect(fields["isError"] == .bool(true))
        #expect(resultText(fields) == "query is required")
    }

    @Test("an integer argument above 2^53 reaches the provider unchanged")
    @MainActor
    func largeIntegerArgumentsStayExact() async throws {
        let fixture = try makeFixture()
        defer { await fixture.gateway.stop() }
        let beyondDouble = 9_007_199_254_740_993

        _ = try await fixture.call(arguments: .object(["id": .int(beyondDouble), "ids": .array([.int(Int.max), .int(Int.min)])]))

        #expect(fixture.service.invocations.first?.arguments == [
            "id": .integer(Int64(beyondDouble)),
            "ids": .array([.integer(Int64.max), .integer(Int64.min)]),
        ])
    }

    @Test("an unsigned integer above Int.max stays exact in arguments and in both result forms")
    @MainActor
    func unsignedIntegersStayExact() async throws {
        let fixture = try makeFixture()
        defer { await fixture.gateway.stop() }
        let value: GnosticJSONValue = .dictionary(["id": .unsignedInteger(UInt64.max)])
        fixture.service.outcome = .success(BackendWorkspaceResult(value: value))

        let reply = try await fixture.call(arguments: .object(["id": .uint(UInt64.max)]))

        #expect(fixture.service.invocations.first?.arguments == ["id": .unsignedInteger(UInt64.max)])
        let fields = try resultFields(reply.message)
        #expect(fields["structuredContent"] == .object(["id": .uint(UInt64.max)]))
        let text = try #require(resultText(fields))
        #expect(text.contains("18446744073709551615"))
        let encoded = try JSONEncoder().encode(fields["structuredContent"])
        #expect(String(decoding: encoded, as: UTF8.self).contains("18446744073709551615"))
        #expect(try JSONDecoder().decode(ACPValue.self, from: encoded) == .object(["id": .uint(UInt64.max)]))
    }

    // MARK: Results and protocol errors

    @Test("a structured success returns text and structured content without an error")
    @MainActor
    func structuredSuccess() async throws {
        let fixture = try makeFixture()
        defer { await fixture.gateway.stop() }
        let value: GnosticJSONValue = .dictionary(["count": .integer(2), "items": .array([.string("a"), .string("b")])])
        fixture.service.outcome = .success(BackendWorkspaceResult(value: value))

        let reply = try await fixture.call()

        #expect(reply.status == 200)
        let fields = try resultFields(reply.message)
        #expect(fields["isError"] == .bool(false))
        #expect(try manifestValue(fields["structuredContent"]) == value)
        let text = try #require(resultText(fields))
        #expect(try JSONDecoder().decode(GnosticJSONValue.self, from: Data(text.utf8)) == value)
    }

    @Test(
        "a non-object tool value stays in text content because MCP structured content must be an object",
        arguments: [
            GnosticJSONValue.string("plain text"),
            .array([.string("a"), .string("b")]),
            .integer(3),
            .boolean(true),
        ]
    )
    @MainActor
    func nonObjectValuesAreNotStructuredContent(value: GnosticJSONValue) async throws {
        let fixture = try makeFixture()
        defer { await fixture.gateway.stop() }
        fixture.service.outcome = .success(BackendWorkspaceResult(value: value))

        let fields = try resultFields(try await fixture.call().message)

        #expect(fields["isError"] == .bool(false))
        #expect(fields["structuredContent"] == nil)
        #expect(resultText(fields)?.isEmpty == false)
    }

    @Test("a tool-level failure is a successful call that reports isError")
    @MainActor
    func toolLevelFailure() async throws {
        let fixture = try makeFixture()
        defer { await fixture.gateway.stop() }
        fixture.service.outcome = .success(BackendWorkspaceResult(message: "record not found", isSuccess: false))

        let reply = try await fixture.call()

        #expect(reply.status == 200)
        let fields = try resultFields(reply.message)
        #expect(fields["isError"] == .bool(true))
        #expect(resultText(fields) == "record not found")
        #expect(fixture.service.invocations.count == 1)
    }

    @Test("a provider that goes offline during invocation is a protocol error, not a tool result")
    @MainActor
    func offlineProvider() async throws {
        let fixture = try makeFixture()
        defer { await fixture.gateway.stop() }
        fixture.service.outcome = .failure(ProviderOffline())

        let reply = try await fixture.call()

        #expect(reply.status == 200)
        #expect(reply.message?.error?.code == -32003)
        #expect(reply.message?.result == nil)
        #expect(fixture.service.invocations.count == 1)
    }

    @Test("a missing tool is a protocol error and dispatches nothing")
    @MainActor
    func missingTool() async throws {
        let fixture = try makeFixture()
        defer { await fixture.gateway.stop() }

        let reply = try await fixture.call(fixture.toolName(for: "absent"))

        #expect(reply.message?.error?.code == -32003)
        #expect(reply.message?.result == nil)
        #expect(fixture.service.invocations.isEmpty)
    }

    // MARK: Malformed requests

    @Test("tools/call without a tool name is invalid params")
    @MainActor
    func missingToolName() async throws {
        let fixture = try makeFixture()
        defer { await fixture.gateway.stop() }

        let reply = try await fixture.send(method: "tools/call", params: ["arguments": .object([:])])

        #expect(reply.message?.error?.code == ACPv2Protocol.ErrorCode.invalidParams)
        #expect(fixture.service.invocations.isEmpty)
    }

    @Test(
        "non-object arguments are invalid params before any permission prompt or dispatch",
        arguments: [
            ACPValue.string("query=needle"),
            .array([.string("needle")]),
            .int(1),
            .bool(true),
            .null,
        ]
    )
    @MainActor
    func malformedArguments(arguments: ACPValue) async throws {
        let fixture = try makeFixture(tools: [Self.searchTool(requiresPermission: true)])
        defer { await fixture.gateway.stop() }

        let reply = try await fixture.call(arguments: arguments)

        #expect(reply.message?.error?.code == ACPv2Protocol.ErrorCode.invalidParams)
        #expect(reply.message?.result == nil)
        #expect(fixture.service.invocations.isEmpty)
        #expect(await fixture.permission.requests.isEmpty)
    }

    @Test("omitted arguments dispatch as an empty object")
    @MainActor
    func omittedArguments() async throws {
        let fixture = try makeFixture()
        defer { await fixture.gateway.stop() }

        let reply = try await fixture.call(arguments: nil)

        _ = try #require(reply.message, "No reply arrived.")
        #expect(reply.message?.error == nil)
        #expect(fixture.service.invocations.first?.arguments == [:])
    }

    @Test("a body that is not JSON-RPC is rejected at HTTP and dispatches nothing")
    @MainActor
    func malformedBody() async throws {
        let fixture = try makeFixture()
        defer { await fixture.gateway.stop() }

        let reply = try await fixture.post(Data("{not json".utf8))

        #expect(reply.status == 400)
        #expect(fixture.service.invocations.isEmpty)
    }

    @Test("a body past the nesting bound, or in UTF-16, is rejected at HTTP and dispatches nothing")
    @MainActor
    func unsafeBodies() async throws {
        let fixture = try makeFixture()
        defer { await fixture.gateway.stop() }

        // The envelope and `params` take two levels.
        func body(depth: Int, prefix: String = "") -> String {
            #"{\#(prefix)"jsonrpc":"2.0","id":1,"method":"tools/list","params":{"deep":"#
                + String(repeating: "[", count: depth) + String(repeating: "]", count: depth) + "}}"
        }
        let bound = JSONNesting.maximumDecodedDepth
        let atBound = try await fixture.post(Data(body(depth: bound - 2).utf8))
        #expect(atBound.status != 400)

        for unsafe in [
            Data(body(depth: bound - 1).utf8),
            Data(body(depth: 100_000).utf8),
            Data(body(depth: 200, prefix: #""a":"\"","#).utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }),
        ] {
            let reply = try await fixture.post(unsafe)
            #expect(reply.status == 400)
        }
        #expect(fixture.service.invocations.isEmpty)
    }

    @Test("an unknown MCP method is method not found")
    @MainActor
    func unknownMethod() async throws {
        let fixture = try makeFixture()
        defer { await fixture.gateway.stop() }

        let reply = try await fixture.send(method: "resources/list", params: [:])

        #expect(reply.message?.error?.code == ACPv2Protocol.ErrorCode.methodNotFound)
    }

    // MARK: Authorization changes after tools/list

    @Test("a stale handle fails after its attachment is revoked and works again only after reattachment")
    @MainActor
    func revokedAttachmentAfterListing() async throws {
        let fixture = try makeFixture()
        defer { await fixture.gateway.stop() }
        #expect(try await fixture.listedTools()[fixture.toolName] != nil)

        fixture.registry.detachWorkspace(fixture.workspaceID, from: fixture.timelineID)

        #expect(try await fixture.listedTools().isEmpty)
        let revoked = try await fixture.call()
        #expect(revoked.message?.error?.code == -32003)
        #expect(fixture.service.invocations.isEmpty)

        try fixture.registry.attachWorkspace(fixture.workspaceID, to: fixture.timelineID)
        let restored = try await fixture.call()
        _ = try #require(restored.message, "No reply arrived.")
        #expect(restored.message?.error == nil)
        #expect(fixture.service.invocations.count == 1)
    }

    @Test("a tool removed by its provider after tools/list fails closed")
    @MainActor
    func toolRemovedAfterListing() async throws {
        let fixture = try makeFixture()
        defer { await fixture.gateway.stop() }
        #expect(try await fixture.listedTools()[fixture.toolName] != nil)

        fixture.service.workspaceReference = fixture.reference(tools: [])
        let reply = try await fixture.call()

        #expect(reply.message?.error?.code == -32003)
        #expect(fixture.service.invocations.isEmpty)
    }

    @Test("a Workspace that goes offline after tools/list fails closed")
    @MainActor
    func workspaceOfflineAfterListing() async throws {
        let fixture = try makeFixture()
        defer { await fixture.gateway.stop() }
        #expect(try await fixture.listedTools()[fixture.toolName] != nil)

        fixture.service.workspaceReference = fixture.reference(status: .unavailable, tools: [Self.searchTool()])
        let reply = try await fixture.call()

        #expect(reply.message?.error?.code == -32003)
        #expect(fixture.service.invocations.isEmpty)
    }

    // MARK: Credential lifetime and Timeline scope (#665)

    @Test("the credential of a stopped gateway does not work on the next gateway of the same Timeline")
    @MainActor
    func stoppedGatewayCredentialIsUseless() async throws {
        let old = try makeFixture()
        #expect(try await old.call().status == 200)
        await old.gateway.stop()

        let next = try makeFixture(sharing: old)
        defer { await next.gateway.stop() }
        #expect(next.authorization != old.authorization)

        let replayed = next.authorized(with: old.authorization)
        for reply in [try await replayed.send(method: "tools/list", params: [:]), try await replayed.call()] {
            #expect(reply.status == 401)
            #expect(reply.message == nil)
        }
        #expect(next.service.invocations.count == 1, "Only the call before the stop may reach the Workspace.")
        #expect(try await next.call().status == 200)
        #expect(next.service.invocations.count == 2)
    }

    @Test("the credential of one Timeline does not reach the tools of another")
    @MainActor
    func credentialIsBoundToItsTimeline() async throws {
        let first = try makeFixture()
        defer { await first.gateway.stop() }
        let second = try makeFixture()
        defer { await second.gateway.stop() }
        #expect(first.authorization != second.authorization)

        // On the gateway of the other Timeline.
        let foreign = second.authorized(with: first.authorization)
        #expect(try await foreign.send(method: "tools/list", params: [:]).status == 401)
        #expect(try await foreign.call().status == 401)

        // On its own gateway, with the tool name of the other Timeline.
        let named = try await first.call(second.toolName)
        #expect(named.message?.error?.code == -32003)
        #expect(try await first.listedTools()[second.toolName] == nil)

        #expect(first.service.invocations.isEmpty)
        #expect(second.service.invocations.isEmpty)
    }

    @Test("stopping the gateway closes an accepted idle connection")
    @MainActor
    func stopClosesAcceptedIdleConnection() async throws {
        let fixture = try makeFixture(connectionTimeout: 30)
        defer { await fixture.gateway.stop() }
        let client = try openIdleConnection(to: fixture.endpoint)
        defer { close(client) }
        let accepted = try await waitForAcceptedConnection(fixture.gateway)
        try #require(localPort(of: accepted) == fixture.endpoint.port)

        let clock = ContinuousClock()
        let start = clock.now
        await fixture.gateway.stop()
        #expect(start.duration(to: clock.now) < .seconds(5))
        // The descriptor number may already have been assigned to another file.
        #expect(localPort(of: accepted) != fixture.endpoint.port)

        try await expectClientEOF(client)
    }

    @Test("an idle connection expires and the gateway serves the next authenticated request")
    @MainActor
    func idleConnectionDoesNotBlockLaterRequests() async throws {
        let fixture = try makeFixture(connectionTimeout: 1)
        defer { await fixture.gateway.stop() }
        let client = try openIdleConnection(to: fixture.endpoint)
        defer { close(client) }
        _ = try await waitForAcceptedConnection(fixture.gateway)

        #expect(try await fixture.listedTools()[fixture.toolName] != nil)
    }

    @Test("stopping the gateway releases its sockets while an approved tool invocation is still running")
    @MainActor
    func stopDuringApprovedInvocation() async throws {
        let fixture = try makeFixture(tools: [Self.searchTool(requiresPermission: true)], connectionTimeout: 30)
        let held = HeldInvocation()
        fixture.service.heldInvocation = held
        defer {
            held.release()
            await fixture.gateway.stop()
        }
        let client = try openIdleConnection(to: fixture.endpoint)
        defer { close(client) }
        try sendToolCall(to: client, fixture: fixture)
        let accepted = try await waitForAcceptedConnection(fixture.gateway)
        try #require(localPort(of: accepted) == fixture.endpoint.port)
        try await waitForSocketTestCondition { held.isWaiting }
        #expect(fixture.service.invocations.first?.permissionApproved == true)

        // Release the fake even if stop() incorrectly waits for the invocation.
        let watchdog = Task {
            try await Task.sleep(for: .seconds(5))
            held.release()
        }
        defer { watchdog.cancel() }
        await fixture.gateway.stop()

        try #require(held.isWaiting, "stop() should finish before the held invocation is released.")
        #expect(localPort(of: accepted) != fixture.endpoint.port)
        #expect(throws: ProviderOffline.self) {
            let probe = try openIdleConnection(to: fixture.endpoint)
            close(probe)
        }
        try await expectClientEOF(client)

        held.release()
        try await waitForSocketTestCondition { held.wasCancelled != nil }
        #expect(held.wasCancelled == true)
        #expect(fixture.service.invocations.count == 1)
    }

    @MainActor
    private func expectClientEOF(_ client: Int32) async throws {
        var count = -1
        try await waitForSocketTestCondition {
            var byte: UInt8 = 0
            count = recv(client, &byte, 1, Int32(MSG_DONTWAIT))
            return count >= 0 || (errno != EAGAIN && errno != EWOULDBLOCK)
        }
        #expect(count == 0, "The client should see EOF without a reply.")
    }

    @Test("Unsupported or ambiguous request framing never invokes a tool", arguments: [
        "Transfer-Encoding: chunked", "tRaNsFeR-EnCoDiNg: gzip", "Content-Length: 0",
    ])
    @MainActor
    func ambiguousFraming(_ extraHeader: String) async throws {
        let fixture = try makeFixture(tools: [Self.searchTool(requiresPermission: false)])
        defer { await fixture.gateway.stop() }
        let client = try openIdleConnection(to: fixture.endpoint)
        defer { close(client) }
        try sendToolCall(to: client, fixture: fixture, extraHeaders: [extraHeader])
        var reply = Data()
        try await waitForSocketTestCondition {
            var bytes = [UInt8](repeating: 0, count: 512)
            let count = recv(client, &bytes, bytes.count, Int32(MSG_DONTWAIT))
            if count > 0 { reply.append(contentsOf: bytes.prefix(count)) }
            return reply.contains(10) || count == 0
        }
        #expect(String(decoding: reply, as: UTF8.self).hasPrefix("HTTP/1.1 400 "))
        #expect(fixture.service.invocations.isEmpty)
    }

    @MainActor
    private func sendToolCall(to client: Int32, fixture: Fixture, extraHeaders: [String] = []) throws {
        let body = try JSONEncoder().encode(ACPJSONRPCRequest(
            id: .string("held"), method: "tools/call", params: .object(["name": .string(fixture.toolName)])
        ))
        let headers = (["POST /mcp HTTP/1.1"] + extraHeaders + [
            "Content-Type: application/json",
            "Accept: application/json, text/event-stream",
            "Authorization: \(fixture.authorization)",
            "MCP-Protocol-Version: 2025-06-18",
            "Content-Length: \(body.count)",
            "", "",
        ]).joined(separator: "\r\n")
        var request = Data(headers.utf8)
        request.append(body)
        #if canImport(Darwin)
        var noSignal: Int32 = 1
        try #require(setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size)) == 0)
        let flags: Int32 = 0
        #else
        let flags = Int32(MSG_NOSIGNAL)
        #endif
        let sent = request.withUnsafeBytes { send(client, $0.baseAddress, $0.count, flags) }
        try #require(sent == request.count)
    }

    @MainActor
    private func waitForSocketTestCondition(_ condition: () -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        var satisfied = condition()
        while !satisfied && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
            satisfied = condition()
        }
        try #require(satisfied)
    }

    @MainActor
    private func waitForAcceptedConnection(_ gateway: WorkspaceMCPGateway) async throws -> Int32 {
        // The TCP handshake can finish while the socket is still queued for accept.
        try await waitForSocketTestCondition { gateway.activeConnectionDescriptor != nil }
        return try #require(gateway.activeConnectionDescriptor)
    }

    private func localPort(of descriptor: Int32) -> Int? {
        var address = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(descriptor, $0, &length)
            }
        }
        guard result == 0, address.sin_family == sa_family_t(AF_INET) else { return nil }
        return Int(UInt16(bigEndian: address.sin_port))
    }

    private func openIdleConnection(to endpoint: URL) throws -> Int32 {
        let port = try #require(endpoint.port)
        #if canImport(Darwin)
        let socketType = SOCK_STREAM
        #else
        let socketType = Int32(SOCK_STREAM.rawValue)
        #endif
        let descriptor = socket(AF_INET, socketType, 0)
        guard descriptor >= 0 else { throw ProviderOffline() }
        var address = sockaddr_in()
        #if canImport(Darwin)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(port).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else {
            close(descriptor)
            throw ProviderOffline()
        }
        return descriptor
    }

    @Test("a Workspace whose tools resolve after the Session started becomes listed and callable")
    @MainActor
    func toolsResolvedAfterSessionStart() async throws {
        let fixture = try makeFixture()
        defer { await fixture.gateway.stop() }
        let toolName = fixture.toolName
        // The attachment survived a restart; its tool pages have not arrived.
        fixture.service.workspaceReference = fixture.reference(status: .unavailable, tools: [])

        #expect(try await fixture.listedTools().isEmpty)
        let early = try await fixture.call()
        #expect(early.message?.error?.code == -32003)
        #expect(early.message?.error?.message.contains(fixture.workspaceID.uuidString) == true)
        #expect(early.message?.error?.message.contains("attached but unavailable") == true)
        #expect(fixture.service.invocations.isEmpty)

        // Resolution completes while the same gateway, and so the same Session, is live.
        fixture.service.workspaceReference = fixture.reference(tools: [Self.searchTool()])

        #expect(try await fixture.listedTools()[toolName] != nil)
        let late = try await fixture.call()
        _ = try #require(late.message, "No reply arrived.")
        #expect(late.message?.error == nil)
        #expect(fixture.service.invocations.count == 1)
    }

    @Test("A Workspace approval displays the actual arguments to a Turn observer")
    @MainActor
    func workspacePermissionUpdate() async throws {
        let updates = AscendantTurnUpdateStore()
        let coordinator = AscendantPermissionCoordinator(updates: updates, unansweredBound: .seconds(5))
        let fixture = try makeFixture(tools: [Self.searchTool(requiresPermission: true)], coordinator: coordinator)
        defer { await fixture.gateway.stop() }
        let events = await updates.events()
        let observer = Task {
            for await event in events {
                guard let state = event.update.permissionState, state.permissionStatus == .pending else { continue }
                #expect(state.detail == TurnPermissionDetail(kind: .toolInput, text: #"{"query":"sample"}"#))
                return await coordinator.respond(
                    correlationID: state.correlationID, timelineID: event.timelineID,
                    clientTurnID: event.clientTurnID, approved: true
                )
            }
            return false
        }
        defer { observer.cancel() }
        let reply = try await fixture.call(arguments: .object(["query": .string("sample")]))
        try #require(reply.message != nil && reply.message?.error == nil)
        #expect(await observer.value)
        #expect(fixture.service.invocations.first?.permissionApproved == true)
    }

    @Test("a permission requirement added after tools/list applies to the next call")
    @MainActor
    func permissionAddedAfterListing() async throws {
        let fixture = try makeFixture()
        defer { await fixture.gateway.stop() }
        #expect(try await fixture.listedTools()[fixture.toolName] != nil)
        #expect(await fixture.permission.requests.isEmpty)

        fixture.service.workspaceReference = fixture.reference(tools: [Self.searchTool(requiresPermission: true)])
        let reply = try await fixture.call(arguments: .object(["query": .string("sample")]))

        _ = try #require(reply.message, "No reply arrived.")
        #expect(reply.message?.error == nil)
        #expect(await fixture.permission.requests.count == 1)
        let detail = try #require(await fixture.permission.requests.first?.detail)
        #expect(detail.kind == .toolInput)
        #expect(detail.text == #"{"query":"sample"}"#)
        #expect(fixture.service.invocations.first?.permissionApproved == true)
    }

    @Test(
        "an unapproved permission is a protocol error and never invokes the tool",
        arguments: [AscendantPermissionDecision.denied, .unavailable(reason: "hostUnavailable")]
    )
    @MainActor
    func unapprovedPermission(decision: AscendantPermissionDecision) async throws {
        let fixture = try makeFixture(tools: [Self.searchTool(requiresPermission: true)], decision: decision)
        defer { await fixture.gateway.stop() }

        let reply = try await fixture.call()

        #expect(reply.message?.error?.code == -32003)
        #expect(reply.message?.result == nil)
        #expect(await fixture.permission.requests.count == 1)
        #expect(fixture.service.invocations.isEmpty)
    }

    // MARK: Changes during a call

    @MainActor
    private final class MutableTurn {
        var current: (clientTurnID: String, sessionID: String)? = ("turn-1", "session-1")
    }

    @MainActor
    private func startGateway(
        service: ScriptedWorkspaceService,
        registry: AscendantTimelineRegistry,
        timelineID: UUID,
        permission: any AscendantBackendPermissionService,
        journals: TimelineJournalStore? = nil,
        turn: MutableTurn
    ) throws -> (gateway: WorkspaceMCPGateway, endpoint: URL, authorization: String) {
        let gateway = WorkspaceMCPGateway(
            timelineID: timelineID,
            timelineRegistry: registry,
            workspaceService: service,
            permissionService: permission,
            timelineJournalRecorder: journals.map { TimelineJournalRecorder(journals: $0) },
            activeTurn: { _ in turn.current }
        )
        guard case let .http(_, endpoint, headers, _) = try gateway.start(),
              let url = URL(string: endpoint),
              let authorization = headers?.first(where: { $0.name == "Authorization" })?.value else {
            throw ProviderOffline()
        }
        return (gateway, url, authorization)
    }

    @MainActor
    private func rewire(
        _ base: Fixture,
        permission: any AscendantBackendPermissionService,
        journals: TimelineJournalStore? = nil,
        turn: MutableTurn
    ) async throws -> Fixture {
        await base.gateway.stop()
        let started = try startGateway(
            service: base.service,
            registry: base.registry,
            timelineID: base.timelineID,
            permission: permission,
            journals: journals,
            turn: turn
        )
        return Fixture(
            workspaceID: base.workspaceID,
            timelineID: base.timelineID,
            registry: base.registry,
            service: base.service,
            permission: base.permission,
            gateway: started.gateway,
            endpoint: started.endpoint,
            authorization: started.authorization,
            phases: base.phases
        )
    }

    @Test("an attachment revoked while approval is pending stops the dispatch")
    @MainActor
    func attachmentRevokedDuringApproval() async throws {
        let base = try makeFixture(tools: [Self.searchTool(requiresPermission: true)])
        let turn = MutableTurn()
        let registry = base.registry
        let workspaceID = base.workspaceID
        let timelineID = base.timelineID
        let fixture = try await rewire(base, permission: ChangingPermissionService(phases: base.phases) {
            registry.detachWorkspace(workspaceID, from: timelineID)
        }, turn: turn)
        defer { await fixture.gateway.stop() }

        let reply = try await fixture.call()

        #expect(reply.message?.error?.code == -32003)
        #expect(fixture.service.invocations.isEmpty)
    }

    @Test("a Workspace that goes offline while approval is pending stops the dispatch")
    @MainActor
    func workspaceOfflineDuringApproval() async throws {
        let base = try makeFixture(tools: [Self.searchTool(requiresPermission: true)])
        let turn = MutableTurn()
        let service = base.service
        let offline = base.reference(status: .unavailable, tools: [Self.searchTool(requiresPermission: true)])
        let fixture = try await rewire(base, permission: ChangingPermissionService(phases: base.phases) {
            service.workspaceReference = offline
        }, turn: turn)
        defer { await fixture.gateway.stop() }

        let reply = try await fixture.call()

        #expect(reply.message?.error?.code == -32003)
        #expect(fixture.service.invocations.isEmpty)
    }

    @Test("a Turn ending during final Workspace availability lookup prevents dispatch")
    @MainActor
    func turnEndedDuringRevalidation() async throws {
        let base = try makeFixture(tools: [Self.searchTool(requiresPermission: true)])
        let turn = MutableTurn()
        let fixture = try await rewire(base, permission: ChangingPermissionService(phases: base.phases) {
            base.service.beforeReference = { turn.current = nil }
        }, turn: turn)
        defer { await fixture.gateway.stop() }
        let reply = try await fixture.call()
        #expect(turn.current == nil)
        #expect(reply.message?.error?.code == -32003)
        #expect(fixture.service.invocations.isEmpty)
    }

    @Test("an approval granted to a Turn that has since ended does not authorize the call")
    @MainActor
    func turnEndedDuringApproval() async throws {
        let base = try makeFixture(tools: [Self.searchTool(requiresPermission: true)])
        let turn = MutableTurn()
        let fixture = try await rewire(base, permission: ChangingPermissionService(phases: base.phases) {
            turn.current = ("turn-2", "session-1")
        }, turn: turn)
        defer { await fixture.gateway.stop() }

        let reply = try await fixture.call()

        #expect(reply.message?.error?.code == -32003)
        #expect(fixture.service.invocations.isEmpty)
    }

    @Test("the gateway journals an unavailable decision as unavailable, not as a denial")
    @MainActor
    func gatewayJournalsUnavailable() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = TimelineJournalStore(directoryURL: directory)
        let base = try makeFixture(tools: [Self.searchTool(requiresPermission: true)])
        let fixture = try await rewire(
            base,
            permission: RecordingPermissionService(decision: .unavailable(reason: "hostUnavailable")),
            journals: store,
            turn: MutableTurn()
        )
        defer { await fixture.gateway.stop() }

        let reply = try await fixture.call()

        #expect(reply.message?.error?.code == -32003)
        let records = try await store.journal(for: fixture.timelineID).replay()
        let decisions = records.compactMap { record -> String? in
            if case let .permissionDecision(_, _, decision, approved) = record.payload, !approved {
                return decision
            }
            return nil
        }
        #expect(decisions == ["unavailable"])
    }
}
