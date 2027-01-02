// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import Dispatch
import Foundation
import GnosticProtocol
import Synchronization

/// One unary Axoloty handler serving every local Workspace by workspace ID.
///
/// This is transport infrastructure: its registration and cancellation belong
/// to ``NodeTransport`` rather than the node composition root. Workspaces are
/// opaque ``LocalWorkspace`` capabilities, so the handler never sees a
/// provider-native value.
public actor MultiplexedWorkspaceProvider {
    public static let invocationOperation = GnosticWorkspaceProtocol.invocationOperation

    private let workspaces: [UUID: any LocalWorkspace]
    private let workspaceStatus: @Sendable (UUID) async -> NodeRegistry.WorkspaceEffectiveStatus?
    private let setWorkspaceStatus: @Sendable (UUID, NodeRegistry.WorkspaceEffectiveStatus) async -> Bool
    private let callerBoundAuthorization: @Sendable (String?, UUID?, UUID) async -> Bool
    private let admitInvocation: @Sendable (String?, UUID?, UUID) async -> WorkspaceCallAdmission
    private let isAvailable: @Sendable () async -> Bool
    private let executionDeadline: Duration
    private let now: @Sendable () -> ContinuousClock.Instant
    /// The tool executions that have not returned, also those that no call waits for.
    private let unfinishedExecutions = Mutex(0)
    /// As many as the handler calls that Axoloty runs at once.
    private static let maximumUnfinishedExecutions = 16

    init(
        workspaces: [UUID: any LocalWorkspace],
        workspaceStatus: @escaping @Sendable (UUID) async -> NodeRegistry.WorkspaceEffectiveStatus?,
        setWorkspaceStatus: @escaping @Sendable (UUID, NodeRegistry.WorkspaceEffectiveStatus) async -> Bool,
        callerBoundAuthorization: @escaping @Sendable (String?, UUID?, UUID) async -> Bool,
        admitInvocation: @escaping @Sendable (String?, UUID?, UUID) async -> WorkspaceCallAdmission,
        isAvailable: @escaping @Sendable () async -> Bool,
        executionDeadline: Duration = .seconds(4),
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        self.workspaces = workspaces
        self.workspaceStatus = workspaceStatus
        self.setWorkspaceStatus = setWorkspaceStatus
        self.callerBoundAuthorization = callerBoundAuthorization
        self.admitInvocation = admitInvocation
        self.isAvailable = isAvailable
        self.executionDeadline = executionDeadline
        self.now = now
    }

    public func handle(parameters: String?, expectedProviderID: String? = nil) async throws -> CallHandlerResult {
        try await handle(parameters: parameters, expectedProviderID: expectedProviderID, callerSourceID: nil)
    }

    func handle(parameters: String?, expectedProviderID: String?, callerSourceID: String?) async throws -> CallHandlerResult {
        // The caller waits 5 seconds for the answer, and the checks before the tool use part of them.
        let deadline = now().advanced(by: executionDeadline)
        do {
            guard await isAvailable() else { throw NodeRuntimeError.notRunning }
            try GnosticProtocol.validatePayload(parameters)
            guard let parameters else { throw WorkspaceServiceError.toolExecutionNotSupported }
            let invocation = try JSONDecoder().decode(WorkspaceInvocation.self, from: Data(parameters.utf8))
            if let expectedProviderID, let providerID = invocation.providerID,
               providerID.lowercased() != expectedProviderID.lowercased() {
                throw WorkspaceServiceError.connectionFailed
            }
            guard let workspace = workspaces[invocation.workspaceID] else {
                throw WorkspaceServiceError.workspaceNotFound
            }
            guard await callerBoundAuthorization(callerSourceID, invocation.timelineID, invocation.workspaceID) else {
                return Self.notAttached
            }
            try await requireAvailable(workspaceID: invocation.workspaceID)
            let tools = try await workspace.listTools()
            guard let tool = tools.first(where: { $0.id == invocation.toolID }) else {
                return .failure(code: 403, reasonCode: "workspaceToolNotAdvertised", message: "The Workspace does not advertise this tool.")
            }
            guard !tool.requiresPermission || invocation.permissionApproved else {
                return .failure(code: 403, reasonCode: "workspacePermissionRequired", message: "The Workspace tool requires an approved permission decision.")
            }
            // Health and effective status are settled before owner admission.
            // The admission closure brackets the atomic owner/attachment check
            // with a versioned registry snapshot; it is the invocation's
            // linearization point. Changes after admission do not retroactively
            // cancel arbitrary asynchronous provider code.
            try await requireAvailable(workspaceID: invocation.workspaceID)
            let admission = await admitInvocation(callerSourceID, invocation.timelineID, invocation.workspaceID)
            guard admission == .admitted else {
                // Preserve the structured unavailable response when a status
                // change invalidated the admission snapshot; attachment-only
                // denial remains a 403 after this authoritative status read.
                try await requireAvailable(workspaceID: invocation.workspaceID)
                return admission == .ownerDidNotAnswer ? Self.ownerDidNotAnswer : Self.notAttached
            }
            // The URI of this Workspace is fixed while its Node runs.
            if let folderDigest = invocation.folderDigest,
               await folderDigest != WorkspaceInvocation.folderDigest(of: workspace.reference.uri) {
                throw WorkspaceServiceError.bindingChanged
            }
            try Task.checkCancellation()
            guard now() < deadline else { return Self.outOfTime }
            let result = try await execute(invocation, on: workspace, until: deadline)
            return .success(result: try Self.encodeResult(result))
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return Self.invocationFailure(error)
        }
    }

    /// Runs the tool and stops waiting for it at the deadline. The tool is not
    /// stopped, because it can already have had its effect, and it keeps its place
    /// until it returns. A cancelled call cancels it.
    private func execute(
        _ invocation: WorkspaceInvocation, on workspace: any LocalWorkspace, until deadline: ContinuousClock.Instant
    ) async throws -> BackendWorkspaceResult {
        let admitted = unfinishedExecutions.withLock { count in
            guard count < Self.maximumUnfinishedExecutions else { return false }
            count += 1
            return true
        }
        guard admitted else { throw WorkspaceServiceError.busy }
        // The first answer counts. The execution hands in its own result, so a result
        // from before the deadline wins also when this call goes on late.
        let (answers, answer) = AsyncStream<Result<BackendWorkspaceResult, any Error>?>.makeStream(
            bufferingPolicy: .bufferingOldest(1)
        )
        // On the main actor, as the tool is, so that no other task runs before the hand-in.
        let execution = Task { @MainActor [self] in
            let result: Result<BackendWorkspaceResult, any Error>
            do {
                result = .success(try await workspace.executeTool(id: invocation.toolID, parameters: invocation.arguments))
            } catch {
                result = .failure(error)
            }
            // Before the answer, so that the caller's next call finds the place free.
            unfinishedExecutions.withLock { $0 -= 1 }
            answer.yield(now() < deadline ? result : nil)
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + now().duration(to: deadline) / .seconds(1)) {
            answer.yield(nil)
        }
        let first = await withTaskCancellationHandler {
            await answers.first { _ in true }
        } onCancel: {
            execution.cancel()
        }
        // The stream ends without an answer only for a cancelled call.
        guard let first else { throw CancellationError() }
        guard let result = first else { throw WorkspaceServiceError.outcomeUnknown }
        return try result.get()
    }

    private static let notAttached = CallHandlerResult.failure(
        code: 403, reasonCode: "workspaceNotAttached", message: "The Workspace is not attached to the active Timeline."
    )

    private static let outOfTime = CallHandlerResult.failure(
        code: 503, reasonCode: "workspaceBusy",
        message: "The time for the Workspace call ran out before the tool started, so the tool did not run.",
        retryable: true
    )

    private static let ownerDidNotAnswer = CallHandlerResult.failure(
        code: 503, reasonCode: "timelineOwnerNotAnswering",
        message: "The Node of the Timeline did not answer, so the Workspace call did not run.", retryable: true
    )

    private func requireAvailable(workspaceID: UUID) async throws {
        guard await isAvailable() else { throw NodeRuntimeError.notRunning }
        if let workspace = workspaces[workspaceID],
           let healthy = await (workspace as? any LocalWorkspaceHealth)?.isHealthy,
           !healthy, await workspaceStatus(workspaceID) == .available {
            // Persist an owner-local health revocation in the authoritative registry.
            guard await setWorkspaceStatus(workspaceID, .unavailable) else {
                throw DiscoveredWorkspaceAttachmentError.unavailable(.unavailable)
            }
        }
        // Re-read after health and registry awaits so a revocation during
        // either suspension is included in the admission decision.
        let status = await workspaceStatus(workspaceID)
        guard status == .available else {
            throw DiscoveredWorkspaceAttachmentError.unavailable(status == .unsupported ? .unsupported : .unavailable)
        }
    }

    /// Responds with one public tool object per query page. The page size is
    /// intentionally one because a tool schema is dynamic and cannot be
    /// safely combined with another schema under the wire budget. A page at or
    /// past the end of an owned Workspace's catalog gets an explicit empty
    /// answer so the querier stops without waiting for its timeout.
    public func handleQuery(_ request: QueryResponderRequest) async throws {
        guard let objects = try await queryObjects(request.snapshot) else { return }
        try request.retrieve(objects: objects)
    }

    /// A nil result means this handler does not own the query; an empty result
    /// is the terminal page of an owned Workspace's tool catalog.
    func queryObjects(_ snapshot: QueryEventSnapshot) async throws -> [GnosticWorkspaceToolObject]? {
        guard await isAvailable(), snapshot.objectTypes?.contains(GnosticObjectType.workspaceTool) == true else { return nil }
        guard let filter = snapshot.objectFilter,
              let workspaceIDString: String = GnosticWorkspaceToolQuery.value(String.self, key: "workspaceID", in: filter),
              let workspaceID = UUID(uuidString: workspaceIDString),
              filter.lowercased().contains(workspaceID.uuidString.lowercased()),
              let workspace = workspaces[workspaceID] else { return nil }
        let rawPage: Any? = GnosticWorkspaceToolQuery.value(Any.self, key: "page", in: filter)
        guard rawPage == nil || rawPage is Int else { return nil }
        let page = rawPage as? Int ?? 0
        guard page >= 0 else { return nil }
        let definitions = try await workspace.listTools()
            .map(Self.definition(from:))
            .sorted { $0.id < $1.id }
        guard let definition = definitions.dropFirst(page).first else { return [] }
        return [GnosticWorkspaceToolObject(workspaceID: workspaceID, definition: definition, page: page)]
    }

    @MainActor
    public func register(on communication: CommunicationManager) async throws -> CallHandlerRegistration {
        let providerID = communication.identity.objectId.string
        return try await communication.registerCallHandler(operation: Self.invocationOperation, context: communication.identity) { [self] request in
            try await handle(parameters: request.parameters, expectedProviderID: providerID, callerSourceID: request.sourceId)
        }
    }

    @MainActor
    public func registerQuery(on communication: CommunicationManager) async -> QueryResponderRegistration {
        await communication.registerQueryResponder { [self] request in
            try await self.handleQuery(request)
        }
    }

    private static func definition(from tool: BackendWorkspaceTool) -> GnosticWorkspaceToolDefinition {
        let parameters: [String: GnosticJSONValue]
        if case let .dictionary(values)? = tool.parametersSchema {
            parameters = values
        } else {
            parameters = [:]
        }
        return GnosticWorkspaceToolDefinition(
            id: tool.id,
            name: tool.name,
            description: tool.description,
            parametersSchema: parameters,
            requiresPermission: tool.requiresPermission
        )
    }

    private static func invocationFailure(_ error: Error) -> CallHandlerResult {
        if error is DecodingError {
            return .failure(code: 400, reasonCode: "invalidWorkspaceInvocationPayload", message: "Invalid workspace invocation payload")
        }
        return .failure(GnosticProtocol.publicFailure(
            for: error,
            fallbackCode: 500,
            fallbackReasonCode: "workspaceInvocationFailed",
            fallbackMessage: "The workspace invocation failed."
        ))
    }

    /// Keeps the released tool-result wire shape and its event payload budget.
    private static func encodeResult(_ result: BackendWorkspaceResult) throws -> String {
        var object: [String: Any] = [
            "isSuccess": result.isSuccess,
            "output": result.isSuccess ? result.output : "",
        ]
        if !result.isSuccess { object["error"] = result.message ?? "" }
        object["protocolMajor"] = GnosticProtocol.currentMajor
        let encoded = try JSONSerialization.data(withJSONObject: object)
        try GnosticWirePayload.validateEvent(
            encoded, context: "workspace.invoke result", maximumBytes: GnosticWirePayload.maximumLargeValueBytes
        )
        return String(decoding: encoded, as: UTF8.self)
    }
}
