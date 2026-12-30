// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticACPWire
import GnosticCore
import GnosticProtocol
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

@MainActor
final class WorkspaceMCPGateway {
    private struct Tool: Equatable {
        let workspaceID: UUID
        let providerToolID: String
        let definition: BackendWorkspaceTool
        let gatewayName: String
    }

    private let timelineID: UUID
    private let timelineRegistry: AscendantTimelineRegistry
    private let workspaceService: any AscendantBackendWorkspaceService
    private let timelineJournalRecorder: TimelineJournalRecorder?
    private let permissionService: any AscendantBackendPermissionService
    private let activeTurn: @MainActor (UUID) -> (clientTurnID: String, sessionID: String)?
    private let connectionTimeout: TimeInterval
    private var server: WorkspaceMCPHTTPServer?
    // The HTTP loop handles one request at a time for this Timeline.
    private var approval: Task<AscendantPermissionDecision, Never>?
    /// The tools in the Runtime's last `tools/list` answer, or `nil` before the first.
    private var listedTools: [Tool]?
    /// The tools that existed at the last ``offerChangedTools()`` that found a change.
    private var offeredTools: [Tool]?
    /// Counts the offers. It is part of the URL, so a Runtime that compares
    /// server settings sees a change and connects again.
    private var revision = 0

    init(
        timelineID: UUID,
        timelineRegistry: AscendantTimelineRegistry,
        workspaceService: any AscendantBackendWorkspaceService,
        permissionService: any AscendantBackendPermissionService,
        timelineJournalRecorder: TimelineJournalRecorder? = nil,
        connectionTimeout: TimeInterval = 10,
        activeTurn: @escaping @MainActor (UUID) -> (clientTurnID: String, sessionID: String)?
    ) {
        self.connectionTimeout = connectionTimeout
        self.timelineID = timelineID
        self.timelineRegistry = timelineRegistry
        self.workspaceService = workspaceService
        self.permissionService = permissionService
        self.timelineJournalRecorder = timelineJournalRecorder
        self.activeTurn = activeTurn
    }

    func start() throws -> ACPMcpServer {
        if let server {
            guard !server.isStopping else { throw POSIXError(.ECANCELED) }
            return server.configuration(revision: revision)
        }
        let token = "\(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())\(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())"
        let server = try WorkspaceMCPHTTPServer(token: token, connectionTimeout: connectionTimeout) { [weak self] request in
            guard let self else { return nil }
            return await self.handle(request)
        }
        server.start()
        self.server = server
        return server.configuration(revision: revision)
    }

    /// Whether the Runtime holds an outdated tool list and has to connect again.
    ///
    /// Returns `true` once per change, so a Runtime that does not react is not
    /// asked again on every Turn. A Runtime that has not listed tools yet reads
    /// the current ones when it does. An attached Workspace that is only
    /// unavailable is not a change: its tools stay listed, and a call says why
    /// it failed.
    func offerChangedTools() async -> Bool {
        let (current, unavailable) = await currentTools()
        guard let listedTools, current != offeredTools, !Task.isCancelled else { return false }
        let expected = current + listedTools.filter { unavailable.contains($0.workspaceID) }
        guard expected.sorted(by: Self.inNameOrder) != listedTools else {
            offeredTools = nil
            return false
        }
        offeredTools = current
        revision += 1
        return true
    }

    /// Makes the next ``offerChangedTools()`` repeat an offer that the Runtime did not get.
    func withdrawOffer() { offeredTools = nil }

    /// End the current Turn's wait without closing the next Turn's gateway.
    func withdrawApproval() {
        approval?.cancel()
    }

    /// Interrupts the gateway before its caller reaches a suspension point.
    func beginStopping() {
        server?.beginStopping()
    }

    func stop() async {
        guard let server else { return }
        await server.stop()
        if self.server === server { self.server = nil }
    }

    var activeConnectionDescriptor: Int32? { server?.activeConnectionDescriptor }

    private func handle(_ request: ACPJSONRPCRequest) async -> ACPJSONRPCResponse? {
        switch request.method {
        case "initialize":
            let version: String
            if case let .object(params)? = request.params,
               case let .string(value)? = params["protocolVersion"],
                ["2025-03-26", "2025-06-18", "2025-11-25"].contains(value) {
                version = value
            } else {
                version = "2025-03-26"
            }
            return response(id: request.id, result: .object([
                "protocolVersion": .string(version),
                "capabilities": .object(["tools": .object([:])]),
                "serverInfo": .object(["name": .string("gnostic-workspace-gateway"), "version": .string(GnosticRelease.version)]),
            ]))
        case "ping":
            return response(id: request.id, result: .object([:]))
        case "tools/list":
            let tools = await availableTools()
            guard !Task.isCancelled else { return nil }
            listedTools = tools
            return response(id: request.id, result: .object([
                "tools": .array(tools.map { tool in
                    .object([
                        "name": .string(tool.gatewayName),
                        "description": .string("Workspace \(tool.workspaceID.uuidString): \(tool.definition.description)"),
                        "inputSchema": Self.schema(tool.definition.parametersSchema),
                    ])
                }),
            ]))
        case "tools/call":
            return await callTool(request)
        default:
            return ACPJSONRPCResponse(id: request.id, error: ACPJSONRPCError(
                code: ACPv2Protocol.ErrorCode.methodNotFound,
                message: "Unknown MCP method."
            ))
        }
    }

    private func callTool(_ request: ACPJSONRPCRequest) async -> ACPJSONRPCResponse? {
        guard case let .object(params)? = request.params,
              case let .string(name)? = params["name"] else {
            return error(request.id, code: ACPv2Protocol.ErrorCode.invalidParams, "tools/call requires a tool name.")
        }
        let arguments: [String: GnosticJSONValue]
        switch params["arguments"] {
        case nil:
            arguments = [:]
        case let .object(values)?:
            arguments = values.mapValues(Self.manifestValue)
        default:
            return error(request.id, code: ACPv2Protocol.ErrorCode.invalidParams, "tools/call arguments must be an object.")
        }
        let caller = activeTurn(timelineID)
        let tools = await availableTools()
        guard !Task.isCancelled else { return nil }
        guard let tool = tools.first(where: { $0.gatewayName == name }) else {
            if let pending = pendingWorkspaceID(forToolName: name) {
                return error(
                    request.id,
                    code: -32003,
                    "Workspace \(pending.uuidString) is attached but unavailable: its Node is offline, revoked, or not discoverable yet. Retry when the Workspace is available."
                )
            }
            return error(request.id, code: -32003, "Workspace tool is not attached or is unavailable.")
        }
        guard timelineRegistry.attachedWorkspaceIDs(for: timelineID).contains(tool.workspaceID) else {
            return error(request.id, code: -32003, "Workspace is not attached to this Timeline.")
        }
        if tool.definition.requiresPermission {
            guard let turn = caller, let current = activeTurn(timelineID), current == turn else {
                return error(request.id, code: -32003, "Workspace tool requires an active, approved Turn.")
            }
            guard let detail = try? TurnPermissionDetail.json(arguments) else {
                return error(request.id, code: -32602, "Workspace arguments cannot be displayed.")
            }
            let permissionRequest = BackendPermissionRequest(
                timelineID: timelineID,
                clientTurnID: turn.clientTurnID,
                toolCallID: "mcp-\(UUID().uuidString.lowercased())",
                title: "Run Workspace tool \(tool.definition.name)",
                detail: detail
            )
            let waiting = Task { [permissionService] in
                guard !Task.isCancelled else { return AscendantPermissionDecision.unavailable(reason: "turnCancelled") }
                return await permissionService.requestApproval(for: permissionRequest)
            }
            approval = waiting
            let decision = await withTaskCancellationHandler {
                await waiting.value
            } onCancel: {
                waiting.cancel()
            }
            approval = nil
            // Keep the decision record for an approval request already made.
            let value: String
            switch decision {
            case .approved: value = "approved"
            case .denied: value = "denied"
            case .unavailable: value = "unavailable"
            }
            do {
                try await timelineJournalRecorder?.appendPermissionDecision(
                    timelineID: timelineID, clientTurnID: turn.clientTurnID,
                    correlationID: permissionRequest.correlationID, decision: value, approved: decision.isApproved
                )
            } catch {
                return self.error(request.id, code: -32003, "Workspace permission could not be committed.")
            }
            guard !Task.isCancelled else { return nil }
            guard decision == .approved else {
                return error(request.id, code: -32003, "Workspace tool permission was not approved.")
            }
        }
        guard await availableTools().contains(tool),
              timelineRegistry.attachedWorkspaceIDs(for: timelineID).contains(tool.workspaceID) else {
            return error(request.id, code: -32003, "Workspace attachment or availability changed before dispatch.")
        }
        guard !Task.isCancelled else { return nil }
        // Availability lookup suspends. Recheck authority after the last
        // suspension so a cancelled or replaced Turn cannot spend an approval.
        if tool.definition.requiresPermission {
            guard let caller, let current = activeTurn(timelineID), current == caller else {
                return error(request.id, code: -32003, "Workspace tool permission was not approved.")
            }
        }
        do {
            let result = try await workspaceService.invoke(BackendWorkspaceInvocation(
                timelineID: timelineID,
                permissionApproved: tool.definition.requiresPermission,
                workspaceID: tool.workspaceID,
                toolID: tool.providerToolID,
                arguments: arguments
            ))
            var fields: [String: ACPValue] = [
                "content": .array([.object(["type": .string("text"), "text": .string(Self.outputText(result))])]),
                "isError": .bool(!result.isSuccess),
            ]
            // MCP defines structured content as an object. Other values stay in the text content.
            if case .dictionary? = result.value, let value = result.value {
                fields["structuredContent"] = Self.acpValue(value)
            }
            return response(id: request.id, result: .object(fields))
        } catch {
            return self.error(request.id, code: -32003, error.localizedDescription)
        }
    }

    private func availableTools() async -> [Tool] { await currentTools().available }

    /// The callable tools, and the attached Workspaces that offer none because they are unavailable.
    private func currentTools() async -> (available: [Tool], unavailable: Set<UUID>) {
        let attached = timelineRegistry.attachedWorkspaceIDs(for: timelineID)
        var tools: [Tool] = []
        var unavailable: Set<UUID> = []
        for workspaceID in attached {
            guard !Task.isCancelled else { return ([], []) }
            guard let reference = await workspaceService.reference(id: workspaceID), reference.status == .available else {
                unavailable.insert(workspaceID)
                continue
            }
            for definition in reference.tools {
                tools.append(Tool(
                    workspaceID: workspaceID,
                    providerToolID: definition.id,
                    definition: definition,
                    gatewayName: Self.gatewayToolName(workspaceID: workspaceID, toolID: definition.id)
                ))
            }
        }
        return (tools.sorted(by: Self.inNameOrder), unavailable)
    }

    private static func inNameOrder(_ first: Tool, _ second: Tool) -> Bool { first.gatewayName < second.gatewayName }

    /// Names the attached Workspace a tool name belongs to, so a call to a
    /// Workspace whose tools are not resolved yet fails with the cause.
    private func pendingWorkspaceID(forToolName name: String) -> UUID? {
        timelineRegistry.attachedWorkspaceIDs(for: timelineID).first {
            name.hasPrefix(Self.gatewayToolName(workspaceID: $0, toolID: ""))
        }
    }

    private static func gatewayToolName(workspaceID: UUID, toolID: String) -> String {
        "workspace_\(workspaceID.uuidString.lowercased().replacingOccurrences(of: "-", with: ""))__\(toolID)"
    }

    private func response(id: ACPRequestId, result: ACPValue) -> ACPJSONRPCResponse {
        ACPJSONRPCResponse(id: id, result: result)
    }

    private func error(_ id: ACPRequestId, code: Int, _ message: String) -> ACPJSONRPCResponse {
        ACPJSONRPCResponse(id: id, error: ACPJSONRPCError(code: code, message: message))
    }

    private static func schema(_ value: GnosticJSONValue?) -> ACPValue {
        guard case let .dictionary(properties)? = value else { return .object(["type": .string("object")]) }
        var output = properties.mapValues(acpValue)
        output["type"] = output["type"] ?? .string("object")
        return .object(output)
    }

    private static func acpValue(_ value: GnosticJSONValue) -> ACPValue {
        switch value {
        case let .string(value): .string(value)
        case let .integer(value): Int(exactly: value).map(ACPValue.int) ?? .double(Double(value))
        case let .unsignedInteger(value): Int(exactly: value).map(ACPValue.int) ?? .uint(value)
        case let .number(value): .double(value)
        case let .boolean(value): .bool(value)
        case let .array(values): .array(values.map(acpValue))
        case let .dictionary(values): .object(values.mapValues(acpValue))
        case .null: .null
        }
    }

    private static func outputText(_ result: BackendWorkspaceResult) -> String {
        guard let value = result.value else { return result.message ?? "" }
        if case let .string(text) = value { return text }
        guard let data = try? JSONEncoder().encode(value) else { return result.message ?? "" }
        return String(decoding: data, as: UTF8.self)
    }

    private static func manifestValue(_ value: ACPValue) -> GnosticJSONValue {
        switch value {
        case let .string(value): .string(value)
        case let .int(value): .integer(Int64(value))
        case let .uint(value): .unsignedInteger(value)
        case let .double(value): .number(value)
        case let .bool(value): .boolean(value)
        case let .array(values): .array(values.map(manifestValue))
        case let .object(values): .dictionary(values.mapValues(manifestValue))
        case .null: .null
        }
    }
}

@MainActor
private final class WorkspaceMCPHTTPServer {
    nonisolated private static let maximumRequestBytes = 1_048_576
    private let token: String
    private let connectionTimeout: TimeInterval
    private let handler: @MainActor @Sendable (ACPJSONRPCRequest) async -> ACPJSONRPCResponse?
    private var listenerFD: Int32
    private(set) var activeConnectionDescriptor: Int32?
    private var acceptTask: Task<Void, Never>?
    private let port: UInt16

    var isStopping: Bool { acceptTask?.isCancelled == true || listenerFD < 0 }

    init(
        token: String,
        connectionTimeout: TimeInterval,
        handler: @escaping @MainActor @Sendable (ACPJSONRPCRequest) async -> ACPJSONRPCResponse?
    ) throws {
        guard connectionTimeout > 0, connectionTimeout <= Double(Int32.max) else { throw POSIXError(.EINVAL) }
        let (fd, port) = try Self.makeListener()
        self.token = token
        self.connectionTimeout = connectionTimeout
        self.handler = handler
        self.listenerFD = fd
        self.port = port
    }

    func configuration(revision: Int) -> ACPMcpServer {
        .http(
            name: "gnostic-workspaces",
            url: "http://127.0.0.1:\(port)/mcp" + (revision == 0 ? "" : "?revision=\(revision)"),
            headers: [.init(name: "Authorization", value: "Bearer \(token)")],
            meta: nil
        )
    }

    func start() {
        let fd = listenerFD
        let timeout = connectionTimeout
        acceptTask = Task.detached(
            executorPreference: BlockingIOTaskExecutor(label: "me.atkn.gnostic.acp.workspace-mcp")
        ) { [weak self] in
            // Darwin may not wake a polling listener on shutdown.
            var listener = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            while !Task.isCancelled {
                let ready = poll(&listener, 1, 250)
                if ready == 0 { continue }
                if ready < 0, errno == EINTR { continue }
                guard ready > 0, !Task.isCancelled, listener.revents & Int16(POLLIN) != 0 else { break }
                let client = accept(fd, nil, nil)
                if client < 0 {
                    if errno == EINTR || errno == EWOULDBLOCK || errno == ECONNABORTED { continue }
                    break
                }
                guard let self, await self.adopt(client) else {
                    Self.close(client)
                    break
                }
                defer { await self.release(client) }
                guard Self.configureClient(client, timeout: timeout), !Task.isCancelled else { continue }
                let payload = Self.readRequest(client)
                guard !Task.isCancelled else { break }
                let reply: HTTPReply? = if let payload {
                    await self.handle(payload)
                } else {
                    HTTPReply(status: 400, body: Data())
                }
                if let reply, !Task.isCancelled { Self.writeReply(reply, to: client) }
            }
        }
    }

    private func adopt(_ client: Int32) -> Bool {
        guard !Task.isCancelled else { return false }
        activeConnectionDescriptor = client
        return true
    }

    private func release(_ client: Int32) {
        Self.close(client)
        activeConnectionDescriptor = nil
    }

    func beginStopping() {
        guard let acceptTask, !acceptTask.isCancelled else { return }
        acceptTask.cancel()
        shutdown(listenerFD, Int32(SHUT_RDWR))
        // The loop owns the descriptor until I/O returns. Closing from
        // here could let the OS reuse its number while the loop uses it.
        if let client = activeConnectionDescriptor { shutdown(client, Int32(SHUT_RDWR)) }
    }

    func stop() async {
        guard let acceptTask else { return }
        beginStopping()
        await acceptTask.value
        if listenerFD >= 0 {
            Self.close(listenerFD)
            listenerFD = -1
        }
        self.acceptTask = nil
    }

    private func handle(_ payload: HTTPRequest) async -> HTTPReply? {
        guard !Task.isCancelled else { return nil }
        guard payload.path.prefix(while: { $0 != "?" }) == "/mcp" else { return HTTPReply(status: 404, body: Data()) }
        guard payload.method == "POST" else { return HTTPReply(status: 405, body: Data()) }
        guard payload.headers["content-type"]?.lowercased().hasPrefix("application/json") == true else {
            return HTTPReply(status: 415, body: Data())
        }
        guard let accept = payload.headers["accept"]?.lowercased(),
              accept.contains("application/json"), accept.contains("text/event-stream") else {
            return HTTPReply(status: 406, body: Data())
        }
        guard payload.headers["authorization"] == "Bearer \(token)" else { return HTTPReply(status: 401, body: Data()) }
        // The body is a Runtime's text, so check it before the recursive decode.
        guard JSONNesting.isSafeToDecode(payload.body),
              let message = try? JSONDecoder().decode(ACPJSONRPCMessage.self, from: payload.body) else {
            return HTTPReply(status: 400, body: Data())
        }
        let isInitializeRequest: Bool
        if case let .request(request) = message {
            isInitializeRequest = request.method == "initialize"
        } else {
            isInitializeRequest = false
        }
        guard isInitializeRequest || payload.headers["mcp-protocol-version"] != nil else {
            return HTTPReply(status: 400, body: Data())
        }
        let requestedVersion: String?
        if case let .request(request) = message, request.method == "initialize",
           case let .object(params)? = request.params,
           case let .string(version)? = params["protocolVersion"] {
            requestedVersion = version
        } else {
            requestedVersion = payload.headers["mcp-protocol-version"]
        }
        if let requestedVersion,
           !["2025-03-26", "2025-06-18", "2025-11-25"].contains(requestedVersion) {
            return HTTPReply(status: 400, body: Data())
        }
        let responseHeaders = ["MCP-Protocol-Version": requestedVersion ?? "2025-03-26"]
        switch message {
        case let .request(request):
            let response = await waitForResponse(to: request)
            guard !Task.isCancelled else { return nil }
            guard let response, let body = try? JSONEncoder().encode(response) else {
                return HTTPReply(status: 202, body: Data(), headers: responseHeaders)
            }
            return HTTPReply(status: 200, body: body, headers: responseHeaders)
        case let .notification(notification):
            guard notification.method == "notifications/initialized" || notification.method == "notifications/cancelled" else {
                return HTTPReply(status: 202, body: Data(), headers: responseHeaders)
            }
            return HTTPReply(status: 202, body: Data(), headers: responseHeaders)
        case .response:
            return HTTPReply(status: 400, body: Data(), headers: responseHeaders)
        }
    }

    private func waitForResponse(to request: ACPJSONRPCRequest) async -> ACPJSONRPCResponse? {
        guard !Task.isCancelled else { return nil }
        // The loop waits for one reply at a time. Cancelling this wait releases
        // the socket even if application code takes longer to honor cancellation.
        let (responses, continuation) = AsyncStream<ACPJSONRPCResponse>.makeStream()
        let requestTask = Task { [handler] in
            defer { continuation.finish() }
            guard !Task.isCancelled else { return }
            if let response = await handler(request), !Task.isCancelled {
                continuation.yield(response)
            }
        }
        return await withTaskCancellationHandler {
            var iterator = responses.makeAsyncIterator()
            return await iterator.next()
        } onCancel: {
            requestTask.cancel()
            continuation.finish()
        }
    }

    private static func makeListener() throws -> (Int32, UInt16) {
        #if canImport(Darwin)
        let socketType = SOCK_STREAM
        #elseif canImport(Glibc)
        let socketType = Int32(SOCK_STREAM.rawValue)
        #endif
        let fd = socket(AF_INET, socketType, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: in_addr_t(0x0100007f))
        #if canImport(Darwin)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                #if canImport(Darwin)
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                #elseif canImport(Glibc)
                Glibc.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                #endif
            }
        }
        guard result == 0 else {
            Self.close(fd)
            throw POSIXError(.EADDRNOTAVAIL)
        }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        // A pending connection can disappear between poll and accept.
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0, listen(fd, 16) == 0,
              withUnsafeMutablePointer(to: &address, { pointer in
                  pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
              }) == 0 else {
            Self.close(fd)
            throw POSIXError(.EIO)
        }
        return (fd, UInt16(bigEndian: address.sin_port))
    }

    private struct HTTPRequest {
        let method: String
        let path: String
        let headers: [String: String]
        let body: Data
    }

    private struct HTTPReply {
        let status: Int
        let body: Data
        var headers: [String: String] = [:]
    }

    /// Configure blocking I/O with an inactivity bound before serving the client.
    nonisolated private static func configureClient(_ fd: Int32, timeout: TimeInterval) -> Bool {
        // Darwin inherits O_NONBLOCK from the listener.
        let flags = fcntl(fd, F_GETFL, 0)
        guard flags >= 0, fcntl(fd, F_SETFL, flags & ~O_NONBLOCK) == 0 else { return false }
        #if canImport(Darwin)
        var noSignal: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            return false
        }
        #endif
        // `tv_sec` and `tv_usec` have different integer types on Linux and Darwin.
        let microseconds = Int((timeout * 1_000_000).rounded(.up))
        var interval = timeval()
        interval.tv_sec = numericCast(microseconds / 1_000_000)
        interval.tv_usec = numericCast(microseconds % 1_000_000)
        let size = socklen_t(MemoryLayout<timeval>.size)
        return setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &interval, size) == 0
            && setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &interval, size) == 0
    }

    nonisolated private static func readRequest(_ fd: Int32) -> HTTPRequest? {
        var data = Data()
        let delimiter = Data([13, 10, 13, 10])
        var buffer = [UInt8](repeating: 0, count: 4096)
        while data.count < maximumRequestBytes {
            let count = buffer.withUnsafeMutableBytes { bytes in
                recv(fd, bytes.baseAddress, bytes.count, 0)
            }
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { return nil }
            data.append(contentsOf: buffer.prefix(count))
            guard data.count <= maximumRequestBytes else { return nil }
            if let range = data.range(of: delimiter) {
                let headerData = data[..<range.lowerBound]
                guard let header = String(data: headerData, encoding: .utf8) else { return nil }
                let lines = header.components(separatedBy: "\r\n")
                guard let first = lines.first else { return nil }
                let parts = first.split(separator: " ")
                guard parts.count >= 2 else { return nil }
                var headers: [String: String] = [:]
                for line in lines.dropFirst() {
                    guard let colon = line.firstIndex(of: ":") else { return nil }
                    let name = line[..<colon].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    // The gateway accepts one fixed-length body per connection.
                    // Refuse ambiguous framing before reading or dispatching it.
                    guard name != "transfer-encoding",
                          name != "content-length" || headers[name] == nil else { return nil }
                    headers[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
                }
                let length = headers["content-length"] ?? "0"
                guard length.utf8.allSatisfy({ (48...57).contains($0) }),
                      let contentLength = Int(length), contentLength <= maximumRequestBytes else { return nil }
                let expectedSize = range.upperBound + contentLength
                guard expectedSize <= maximumRequestBytes else { return nil }
                if data.count >= expectedSize {
                    let body = data[range.upperBound..<expectedSize]
                    return HTTPRequest(method: String(parts[0]), path: String(parts[1]), headers: headers, body: Data(body))
                }
            }
        }
        return nil
    }

    nonisolated private static func writeReply(_ reply: HTTPReply, to fd: Int32) {
        let reason = switch reply.status {
        case 200: "OK"
        case 202: "Accepted"
        case 400: "Bad Request"
        case 401: "Unauthorized"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 406: "Not Acceptable"
        case 415: "Unsupported Media Type"
        default: "Internal Server Error"
        }
        var header = "HTTP/1.1 \(reply.status) \(reason)\r\nContent-Type: application/json\r\nContent-Length: \(reply.body.count)\r\nConnection: close\r\n"
        for (name, value) in reply.headers { header += "\(name): \(value)\r\n" }
        header += "\r\n"
        var data = Data(header.utf8)
        data.append(reply.body)
        data.withUnsafeBytes { bytes in
            guard let baseAddress = bytes.baseAddress else { return }
            var sent = 0
            while sent < bytes.count {
                #if os(Linux)
                let count = send(fd, baseAddress.advanced(by: sent), bytes.count - sent, Int32(MSG_NOSIGNAL))
                #else
                let count = send(fd, baseAddress.advanced(by: sent), bytes.count - sent, 0)
                #endif
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { return }
                sent += count
            }
        }
    }

    nonisolated private static func close(_ fd: Int32) {
        #if canImport(Darwin)
        Darwin.close(fd)
        #elseif canImport(Glibc)
        Glibc.close(fd)
        #endif
    }
}
