// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticProtocol

/// A Timeline-addressed operation supplied to a Runtime backend.
public struct RuntimeBackendTurnRequest: Sendable, Equatable {
    /// The Timeline the Turn runs on.
    public let timelineID: UUID
    /// The prompt text.
    public let message: String
    /// The caller's idempotency key, when the Turn is identified.
    public let clientTurnID: String?
    /// The options that the client's user chose. The adapter refuses the prompt when the Session lost one.
    package var expectedOptions: [String: GnosticJSONValue]?

    /// Creates a Timeline-addressed Turn request.
    public init(timelineID: UUID, message: String, clientTurnID: String? = nil) {
        self.timelineID = timelineID
        self.message = message
        self.clientTurnID = clientTurnID
    }
}

/// The small update shape a backend can emit without knowing Axoloty or ACP.
///
/// The kind is the declared ``TurnUpdateKind`` vocabulary, not a raw
/// string, so a backend cannot emit an update the host does not understand.
public struct RuntimeBackendUpdate: Sendable, Equatable {
    /// The update kind.
    public let kind: TurnUpdateKind
    /// Assistant or thought text, for text-bearing kinds.
    public let text: String?
    /// Tool call state, for tool-bearing kinds.
    public let toolState: TurnToolState?
    /// Permission state, for permission-bearing kinds.
    public let permissionState: TurnPermissionState?
    /// The Runtime's plan, for a ``TurnUpdateKind/plan`` update.
    public let plan: TurnPlan?
    /// Whether this update ends the Turn.
    public let terminal: Bool
    /// A stable, low-cardinality reason. A terminal failure names its failure
    /// here. A completion names `endedUnspecified` when the Runtime's idle update
    /// carried no stop reason.
    public let reasonCode: String?
    /// The failure status code, for a terminal failure.
    public let statusCode: Int?
    /// Whether an identical retry could succeed, for a terminal failure.
    public let retryable: Bool?

    /// Creates one backend update.
    public init(
        kind: TurnUpdateKind,
        text: String? = nil,
        toolState: TurnToolState? = nil,
        permissionState: TurnPermissionState? = nil,
        plan: TurnPlan? = nil,
        terminal: Bool = false,
        reasonCode: String? = nil,
        statusCode: Int? = nil,
        retryable: Bool? = nil
    ) {
        self.kind = kind
        self.text = text
        self.toolState = toolState
        self.permissionState = permissionState
        self.plan = plan
        self.terminal = terminal
        self.reasonCode = reasonCode
        self.statusCode = statusCode
        self.retryable = retryable
    }
}

/// The terminal update Core emits for one thrown backend error.
///
/// Failure terminalization is Core-owned so every backend kind presents the
/// same client-visible failure. A backend emits only success and incremental
/// updates; this conversion runs behind the backend seam.
extension RuntimeBackendUpdate {
    /// Builds the terminal failure update for one error.
    ///
    /// - Parameter error: The error a backend Turn threw.
    /// - Returns: A terminal update whose kind is ``TurnUpdateKind/cancellation``
    ///   for a cancelled Turn and ``TurnUpdateKind/error`` otherwise.
    public static func terminalFailure(for error: any Error) -> RuntimeBackendUpdate {
        if let backendError = error as? RuntimeBackendError {
            switch backendError {
            case .cancelled:
                return RuntimeBackendUpdate(
                    kind: .cancellation,
                    terminal: true,
                    reasonCode: backendError.reasonCode,
                    statusCode: backendError.statusCode,
                    retryable: false
                )
            default:
                return RuntimeBackendUpdate(
                    kind: .error,
                    text: backendError.errorDescription,
                    terminal: true,
                    reasonCode: backendError.reasonCode,
                    statusCode: backendError.statusCode,
                    retryable: backendError.retryable
                )
            }
        }
        if error is CancellationError {
            return RuntimeBackendUpdate(
                kind: .cancellation,
                terminal: true,
                reasonCode: "cancelled",
                statusCode: 499,
                retryable: false
            )
        }
        return RuntimeBackendUpdate(
            kind: .error,
            text: error.localizedDescription,
            terminal: true,
            reasonCode: "backendFailure",
            statusCode: 500,
            retryable: false
        )
    }
}

/// Runs one backend Turn body and guarantees a terminal failure update.
///
/// Core owns the failure terminal update. A backend implements ``RuntimeBackend/runTurn(_:updates:)``
/// with this wrapper, so it emits only success and incremental updates while a
/// thrown error still reaches the client as exactly one terminal update.
///
/// - Parameters:
///   - updates: The sink receiving the terminal failure update.
///   - operation: The backend-owned Turn body.
/// - Returns: The body's result on success.
/// - Throws: The body's error after the terminal update is appended.
@MainActor
public func withTerminalFailureUpdate<T>(
    updates: any RuntimeBackendUpdateSink,
    _ operation: () async throws -> T
) async throws -> T {
    do {
        return try await operation()
    } catch {
        // A capacity rejection leaves the committed outcome as replay state;
        // it must not replace the backend error the caller sees.
        try? await updates.append(RuntimeBackendUpdate.terminalFailure(for: error))
        throw error
    }
}

/// Host-owned sink for backend turn updates.
public protocol RuntimeBackendUpdateSink: Sendable {
    /// Appends one update to the Turn's stream.
    ///
    /// - Parameter update: The update to record and forward.
    /// - Throws: When the host cannot accept the update, for example because
    ///   update retention is full.
    func append(_ update: RuntimeBackendUpdate) async throws

    /// Binds the Turn to the Runtime's identifier for its user message.
    ///
    /// A backend calls this once, when the Runtime's successful response to the
    /// prompt confirms insertion (ADR 0019 section 2). The host records the
    /// identifier with the Turn's outcome. A sink that keeps no such record
    /// ignores the call.
    ///
    /// - Parameter messageID: The Runtime's message identifier.
    func bindMessage(_ messageID: String) async
}

extension RuntimeBackendUpdateSink {
    public func bindMessage(_ messageID: String) async {}
}

/// A generic, backend-neutral description of a Workspace capability.
public struct BackendWorkspaceTool: Sendable, Equatable {
    /// The tool identifier used to invoke it.
    public let id: String
    /// The tool's display name.
    public let name: String
    /// What the tool does, as shown to a model.
    public let description: String
    /// The tool's JSON Schema parameters, when it declares any.
    public let parametersSchema: GnosticJSONValue?
    /// Whether the tool can change something. The gateway tells the Runtime, which
    /// decides whether to ask (ADR 0023).
    public let requiresPermission: Bool

    /// The tool identifier used to invoke it.
    public var toolID: String { id }

    /// Creates a backend-neutral tool description.
    public init(
        id: String,
        name: String,
        description: String,
        parametersSchema: GnosticJSONValue? = nil,
        requiresPermission: Bool = false
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.parametersSchema = parametersSchema
        self.requiresPermission = requiresPermission
    }
}

/// Effective Workspace status as consumed by a backend. Attachment intent is
/// held by ``NodeRegistry`` and is deliberately absent from this projection.
public enum BackendWorkspaceStatus: String, Codable, Sendable, Equatable {
    /// The Workspace is attached and can serve tool calls.
    case available
    /// The Workspace is known but cannot currently serve tool calls.
    case unavailable
    /// The Workspace advertises nothing this host can consume.
    case unsupported
}

/// A Workspace as a backend sees it.
public struct BackendWorkspaceReference: Sendable, Equatable {
    /// The Gnostic-owned Workspace identifier.
    public let id: UUID
    /// The Workspace URI.
    public let uri: String
    /// Whether the Workspace can currently serve tool calls.
    public let status: BackendWorkspaceStatus
    /// The tools the Workspace advertises.
    public let tools: [BackendWorkspaceTool]
    /// The Workspace placement relative to its runtime.
    public let location: GnosticWorkspaceLocation
    /// The Workspace creation timestamp.
    public let createdAt: Date

    /// Creates a backend's view of one Workspace.
    public init(
        id: UUID,
        uri: String,
        status: BackendWorkspaceStatus,
        tools: [BackendWorkspaceTool] = [],
        location: GnosticWorkspaceLocation = .runtime,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.uri = uri
        self.status = status
        self.tools = tools
        self.location = location
        self.createdAt = createdAt
    }
}

/// A request to invoke one tool on one attached Workspace.
public struct BackendWorkspaceInvocation: Sendable, Equatable {
    /// The active Timeline authorizing this invocation, when supplied by the MCP gateway.
    public let timelineID: UUID?
    /// Whether the gateway of the Timeline's Node let a call through to a tool that
    /// can change something. The owner of the Workspace refuses such a call without it.
    public let permissionApproved: Bool
    /// The Workspace that owns the tool.
    public let workspaceID: UUID
    /// The advertised tool identifier.
    public let toolID: String
    /// The tool arguments, matching its declared schema.
    public let arguments: [String: GnosticJSONValue]
    /// The URI that the Timeline was attached with. The Node's Workspace service
    /// sets it from its own record before it calls another Node, which gets
    /// only a digest of it.
    public var workspaceURI: String?

    /// Creates a Workspace tool invocation.
    public init(timelineID: UUID? = nil, permissionApproved: Bool = false, workspaceID: UUID, toolID: String, arguments: [String: GnosticJSONValue] = [:], workspaceURI: String? = nil) {
        self.timelineID = timelineID
        self.permissionApproved = permissionApproved
        self.workspaceID = workspaceID
        self.toolID = toolID
        self.arguments = arguments
        self.workspaceURI = workspaceURI
    }
}

/// The result of one Workspace tool invocation.
public struct BackendWorkspaceResult: Sendable, Equatable {
    /// The structured result, when the tool returned one.
    public let value: GnosticJSONValue?
    /// A human-readable result or failure description.
    public let message: String?
    /// Whether the tool reported success.
    public let isSuccess: Bool

    /// Creates a Workspace tool result.
    ///
    /// - Parameters:
    ///   - value: The structured result, when the tool returned one.
    ///   - message: A human-readable result or failure description.
    ///   - isSuccess: Whether the tool reported success.
    public init(value: GnosticJSONValue? = nil, message: String? = nil, isSuccess: Bool = true) {
        self.value = value
        self.message = message
        self.isSuccess = isSuccess
    }

    /// Creates a successful result from a message.
    ///
    /// - Parameter message: The human-readable result.
    /// - Returns: A successful result.
    public static func success(_ message: String = "") -> BackendWorkspaceResult {
        BackendWorkspaceResult(message: message)
    }

    /// Creates a failed result from a message.
    ///
    /// - Parameter message: The human-readable failure description.
    /// - Returns: A failed result.
    public static func failure(_ message: String) -> BackendWorkspaceResult {
        BackendWorkspaceResult(message: message, isSuccess: false)
    }

    /// The textual output of a successful result.
    public var output: String { value.flatMap(Self.describe) ?? message ?? "" }

    private static func describe(_ value: GnosticJSONValue) -> String? {
        guard case let .string(text) = value else { return nil }
        return text
    }
}

/// Tool-call access to attached Workspaces.
///
/// This is the Workspace surface every Workspace-consuming backend gets: look
/// up a Workspace, invoke one of its advertised tools. File access is a
/// separate, optional surface -- see ``RuntimeBackendWorkspaceFileService``.
///
/// Workspace consumption is an optional host capability, not a transport
/// object passed to every backend. Backends that do not consume Workspaces can
/// use ``RuntimeBackendServices/empty`` without manufacturing a no-op
/// Workspace service.
@MainActor
public protocol RuntimeBackendWorkspaceService: Sendable {
    /// Looks up one attached Workspace.
    ///
    /// - Parameter id: The Gnostic-owned Workspace identifier.
    /// - Returns: The Workspace, or `nil` when it is not attached.
    func reference(id: UUID) async -> BackendWorkspaceReference?
    /// Invokes one tool on an attached Workspace.
    ///
    /// - Parameter invocation: The Workspace, tool, and arguments.
    /// - Returns: The tool's result.
    /// - Throws: When the Workspace is unavailable or the tool rejects the call.
    func invoke(_ invocation: BackendWorkspaceInvocation) async throws -> BackendWorkspaceResult
}

/// One choice that a Runtime offers with a permission request.
public struct BackendPermissionOption: Sendable, Equatable {
    /// The Runtime's identifier of the option.
    public let optionID: String
    /// The Runtime's label for a person.
    public let name: String
    /// The Runtime's ACP kind, unchanged.
    public let kind: String

    public init(optionID: String, name: String, kind: String) {
        self.optionID = optionID
        self.name = name
        self.kind = kind
    }
}

/// Permission mediation is intentionally a narrow host service.
public struct BackendPermissionRequest: Sendable, Equatable {
    /// Correlates the request with its response and its replayed update.
    public let correlationID: String
    /// The Timeline whose Turn requires approval.
    public let timelineID: UUID
    /// The identified Turn requiring approval.
    public let clientTurnID: String
    /// The tool call awaiting approval.
    public let toolCallID: String
    /// The Runtime's own ID of the tool call, which the journal records. `nil`
    /// when the Runtime gave none and ``toolCallID`` is a display ID.
    package var runtimeToolCallID: String?
    /// What the client is being asked to approve.
    public let title: String

    /// A bounded display copy, separate from the invocation and decision.
    public let detail: TurnPermissionDetail?

    /// The choices of the Runtime. Empty when the backend offers none.
    public let options: [BackendPermissionOption]

    /// Creates a correlated permission request.
    public init(
        correlationID: String = UUID().uuidString.lowercased(), timelineID: UUID,
        clientTurnID: String, toolCallID: String, title: String, detail: TurnPermissionDetail? = nil
    ) {
        self.init(
            correlationID: correlationID, timelineID: timelineID, clientTurnID: clientTurnID,
            toolCallID: toolCallID, title: title, detail: detail, options: []
        )
    }

    /// Creates a correlated permission request with the Runtime's options.
    public init(
        correlationID: String = UUID().uuidString.lowercased(), timelineID: UUID,
        clientTurnID: String, toolCallID: String, title: String, detail: TurnPermissionDetail? = nil,
        options: [BackendPermissionOption]
    ) {
        self.detail = detail
        self.options = options
        self.correlationID = correlationID
        self.timelineID = timelineID
        self.clientTurnID = clientTurnID
        self.toolCallID = toolCallID
        runtimeToolCallID = toolCallID
        self.title = title
    }
}

/// What a decision does to a request. The journal record, the Turn update and the
/// answer to the Runtime all come from it, so the two journal writers agree.
package struct PermissionResolution: Sendable, Equatable {
    /// The journal's word.
    package let decision: String
    package let approved: Bool
    package let status: TurnPermissionStatus
    /// The option that the decision selects. `nil` when none was chosen.
    package let option: BackendPermissionOption?
}

extension BackendPermissionRequest {
    /// Whether a client can be offered these options and the Runtime can tell the
    /// answers apart. Only an ACP Runtime gives options, and it must give one.
    package var hasUsableOptions: Bool {
        !options.isEmpty
            && Set(options.map(\.optionID)).count == options.count
            && Set(options.map { TurnUpdateStore.displayOptionID($0.optionID) }).count == options.count
    }

    /// - Returns: `nil` when the decision names no option of the request: an
    ///   unknown option ID, or a yes or no without a one-time option.
    package func resolution(of decision: PermissionDecision) -> PermissionResolution? {
        func oneTime(_ kinds: String...) -> BackendPermissionOption? {
            kinds.lazy.compactMap { kind in options.first { $0.kind == kind } }.first
        }
        let option: BackendPermissionOption?
        switch decision {
        case .unavailable:
            return .init(decision: "unavailable", approved: false, status: .unavailable, option: nil)
        case let .selected(optionID):
            guard let chosen = options.first(where: { $0.optionID == optionID }) else { return nil }
            return switch chosen.kind {
            case "allow_once", "allow_always", "allow":
                .init(decision: "approved", approved: true, status: .selected, option: chosen)
            case "reject_once", "reject_always", "reject":
                .init(decision: "denied", approved: false, status: .denied, option: chosen)
            default:
                .init(decision: "selected", approved: false, status: .selected, option: chosen)
            }
        case .approved:
            // A yes or no never selects a lasting option.
            option = oneTime("allow_once", "allow")
        case .denied:
            option = oneTime("reject_once", "reject")
        }
        guard option != nil || options.isEmpty else { return nil }
        let approved = decision == .approved
        return .init(
            decision: approved ? "approved" : "denied", approved: approved,
            status: approved ? .selected : .denied, option: option
        )
    }
}

/// The outcome of a mediated permission request.
///
/// ``unavailable(reason:)`` is deliberately distinct from ``denied``: the
/// client was never shown a choice, so reporting it as a denial would
/// misattribute a host failure to the user.
public enum PermissionDecision: Sendable, Equatable {
    /// The client approved the request.
    case approved
    /// The client was asked and refused.
    case denied
    /// The client chose one of the request's options.
    case selected(optionID: String)
    /// The host could not put the request to the client.
    ///
    /// - Parameter reason: A stable, low-cardinality reason code. It carries
    ///   no user content.
    case unavailable(reason: String)

    /// Whether the client answered yes without naming an option. The kind of a
    /// chosen option says what it allows.
    public var isApproved: Bool { self == .approved }
}

/// Host-owned mediation for tool calls that require client approval.
public protocol RuntimeBackendPermissionService: Sendable {
    /// Puts one permission request to the client and awaits its decision.
    ///
    /// - Parameter request: The correlated request to mediate.
    /// - Returns: The client's decision, or ``PermissionDecision/unavailable(reason:)``
    ///   when the host could not ask.
    func requestApproval(for request: BackendPermissionRequest) async -> PermissionDecision
}

/// Optional capability marker for services that are meaningful only to one
/// backend implementation. The mandatory contract never depends on it.
public protocol RuntimeBackendOptionalCapability: Sendable {}

/// Optional Workspace operations implemented only by backends that consume
/// Gnostic's Workspace service. A backend that does not support Workspaces can
/// satisfy the mandatory contract without manufacturing no-op operations.
@MainActor
public protocol RuntimeBackendWorkspaceCapability: AnyObject, Sendable {
    /// Attaches a Workspace to one Timeline.
    ///
    /// - Parameters:
    ///   - reference: The Workspace to attach.
    ///   - timelineID: The Timeline receiving it.
    /// - Throws: When the backend cannot project the attachment.
    func attachWorkspace(_ reference: BackendWorkspaceReference, to timelineID: UUID) async throws
    /// Detaches a Workspace from one Timeline.
    ///
    /// - Parameters:
    ///   - workspaceID: The Workspace to detach.
    ///   - timelineID: The Timeline losing it.
    /// - Throws: When the backend cannot project the detachment.
    func detachWorkspace(_ workspaceID: UUID, from timelineID: UUID) async throws
    /// Lists the tools currently enabled on one Timeline.
    ///
    /// - Parameter timelineID: The Timeline to inspect.
    /// - Returns: The enabled tool identifiers.
    func enabledToolIDs(for timelineID: UUID) async -> [String]
}

/// The only construction-time host values available to a backend-neutral
/// contract. Axoloty and Coaty objects remain in the Gnostic host composition
/// layer and in backend-specific adapters.
public struct RuntimeBackendServices: Sendable {
    /// Workspace consumption, when the host offers it.
    public let workspace: any RuntimeBackendWorkspaceService?
    /// Permission mediation. Always present; see ``RuntimeBackendServices/empty``.
    public let permission: any RuntimeBackendPermissionService
    /// Backend-specific services the mandatory contract never depends on.
    public let optionalCapabilities: [any RuntimeBackendOptionalCapability]

    /// Creates the construction-time services for one backend.
    public init(
        workspace: any RuntimeBackendWorkspaceService? = nil,
        permission: any RuntimeBackendPermissionService,
        optionalCapabilities: [any RuntimeBackendOptionalCapability] = []
    ) {
        self.workspace = workspace
        self.permission = permission
        self.optionalCapabilities = optionalCapabilities
    }

    /// Services for a backend that consumes no Workspace and has no host
    /// permission mediation. Every permission request reports
    /// ``PermissionDecision/unavailable(reason:)``.
    @MainActor
    public static var empty: Self {
        .init(permission: EmptyBackendPermissionService())
    }

    /// Resolves one optional capability by type.
    ///
    /// - Parameter _: The capability type to look for.
    /// - Returns: The first matching capability, or `nil` when none is installed.
    public func capability<C: RuntimeBackendOptionalCapability>(_: C.Type) -> C? {
        optionalCapabilities.compactMap { $0 as? C }.first
    }
}

/// Structured terminal failure returned by backend-owned model/tool work.
public struct RuntimeBackendTerminalFailure: Error, Codable, Sendable, Equatable, LocalizedError {
    /// A stable, low-cardinality failure code.
    public let code: String
    /// A client-safe failure description.
    public let message: String
    /// Whether an identical retry could succeed.
    public let retryable: Bool
    /// Set when the backend can no longer serve either. The host retires it as
    /// for ``RuntimeBackendError/lifecycleUnusable(_:)``, and the Turn keeps this failure.
    package var lifecycleFailure: RuntimeBackendLifecycleFailure?

    /// Creates a terminal failure.
    public init(code: String, message: String, retryable: Bool = false) {
        self.code = code
        self.message = message
        self.retryable = retryable
    }

    /// The client-safe failure description.
    public var errorDescription: String? { message }
}

/// Explicitly means that the backend can no longer serve its bound Runtime instance.
/// Ordinary model/provider/tool/cancellation failures must not use this case.
public struct RuntimeBackendLifecycleFailure: Error, Codable, Sendable, Equatable, LocalizedError {
    /// A Session cannot safely be routed once two Timelines claim its ID.
    package static let sessionCollisionCode = "sessionIdentityCollision"

    /// A stable, low-cardinality failure code.
    public let code: String
    /// A client-safe failure description.
    public let message: String

    /// Creates a lifecycle failure.
    public init(code: String = "backendLifecycleUnusable", message: String) {
        self.code = code
        self.message = message
    }

    /// The client-safe failure description.
    public var errorDescription: String? { message }
}

/// Every failure the mandatory backend contract can produce.
public enum RuntimeBackendError: Error, Sendable, Equatable, LocalizedError {
    /// The backend envelope is structurally or semantically invalid.
    case invalidConfiguration(String)
    /// The Timeline is not operated by this backend.
    case timelineNotFound(UUID)
    /// Model or tool work failed. The backend remains usable.
    case terminal(RuntimeBackendTerminalFailure)
    /// The Turn was cancelled.
    case cancelled
    /// The backend can no longer serve its Runtime instance.
    case lifecycleUnusable(RuntimeBackendLifecycleFailure)
    /// The Runtime's response to the Turn's prompt was lost, so the backend
    /// cannot tell whether the prompt was inserted. The backend never sends it
    /// again and never guesses (ADR 0019 section 2). When the loss also made the
    /// backend unusable, the associated failure says so and the host retires the
    /// backend as it does for ``lifecycleUnusable(_:)``.
    case insertionUnknown(RuntimeBackendLifecycleFailure?)
    /// A Core operation required an optional surface the backend does not
    /// declare, or declares but does not implement. This is the single
    /// absent-capability outcome.
    case capabilityUnavailable(RuntimeBackendOptionalSurfaces)

    /// A client-safe description of the failure.
    public var errorDescription: String? {
        switch self {
        case let .invalidConfiguration(detail): detail
        case let .timelineNotFound(id): "Timeline \(id.uuidString) is not operated by this backend."
        case let .terminal(failure): failure.message
        case .cancelled: "The backend turn was cancelled."
        case let .lifecycleUnusable(failure): failure.message
        case .insertionUnknown: "The Runtime did not confirm whether it inserted the prompt."
        case .capabilityUnavailable: "The backend does not provide the requested optional capability."
        }
    }

    /// A stable, low-cardinality code identifying the failure.
    public var reasonCode: String {
        switch self {
        case .invalidConfiguration: return "invalidConfiguration"
        case .timelineNotFound: return "timelineNotFound"
        case .terminal(let failure): return failure.code
        case .cancelled: return "cancelled"
        case .lifecycleUnusable(let failure): return failure.code
        case .insertionUnknown: return "insertionUnknown"
        case .capabilityUnavailable: return "capabilityUnavailable"
        }
    }

    /// Whether an identical retry could succeed. Only a retryable terminal
    /// failure asks the client to try again; every other outcome is final.
    public var retryable: Bool {
        if case let .terminal(failure) = self { return failure.retryable }
        return false
    }

    /// The Gnostic protocol status code for this failure.
    public var statusCode: Int {
        switch self {
        case .invalidConfiguration: return 400
        case .timelineNotFound: return 404
        case .terminal: return 500
        case .cancelled: return 499
        case .lifecycleUnusable: return 503
        case .insertionUnknown: return 502
        case .capabilityUnavailable: return 501
        }
    }
}

/// The configuration keys one backend kind understands.
///
/// A backend advertises this so a composition root -- notably the CLI -- can
/// list and check keys without knowing the kind at compile time. It describes
/// *which keys exist*, not what values are valid: semantic validation stays in
/// ``RuntimeBackend/validateConfiguration()``.
public struct RuntimeBackendSettingsSchema: Sendable, Equatable {
    /// One configuration key a backend understands.
    public struct Key: Sendable, Equatable {
        /// The key as it appears in ``RuntimeBackendConfiguration/settings``
        /// or ``RuntimeBackendConfiguration/secrets``.
        public let name: String
        /// A one-line description, suitable for CLI help output.
        public let summary: String
        /// Whether the value belongs in `secrets` and must be redacted.
        public let isSecret: Bool

        /// Creates one configuration key description.
        ///
        /// - Parameters:
        ///   - name: The key as stored in the backend envelope.
        ///   - summary: A one-line description for help output.
        ///   - isSecret: Whether the value belongs in `secrets`.
        public init(name: String, summary: String, isSecret: Bool = false) {
            self.name = name
            self.summary = summary
            self.isSecret = isSecret
        }
    }

    /// A family of keys whose suffix names one environment variable.
    ///
    /// A matching key is the prefix followed by an environment-variable name.
    /// The value is stored in `settings` or `secrets` according to `isSecret`.
    public struct KeyFamily: Sendable, Equatable {
        /// Prefix shared by every key in this family.
        public let prefix: String
        /// A one-line description, suitable for CLI help output.
        public let summary: String
        /// Whether values belong in `secrets` and must be redacted.
        public let isSecret: Bool

        /// Creates one dynamic environment-variable key family.
        ///
        /// - Parameters:
        ///   - prefix: The key prefix, including any delimiter (for example `env.`).
        ///   - summary: A one-line description for help output.
        ///   - isSecret: Whether values belong in `secrets`.
        public init(prefix: String, summary: String, isSecret: Bool = false) {
            self.prefix = prefix
            self.summary = summary
            self.isSecret = isSecret
        }
    }

    /// Literal keys this backend kind understands, in presentation order.
    public let keys: [Key]
    /// Dynamic environment-variable key families, in presentation order.
    public let keyFamilies: [KeyFamily]

    /// Creates a schema from ordered literal keys and dynamic key families.
    ///
    /// - Parameters:
    ///   - keys: The literal keys, in presentation order.
    ///   - keyFamilies: Dynamic environment-variable families, in presentation order.
    public init(keys: [Key] = [], keyFamilies: [KeyFamily] = []) {
        self.keys = keys
        self.keyFamilies = keyFamilies
    }

    /// A schema for a backend that advertises no keys.
    ///
    /// This is distinct from a kind that is not registered at all: the kind
    /// exists, but a caller cannot be told which keys it accepts.
    public static var unspecified: Self { .init() }

    /// Whether the backend advertises no keys.
    public var isUnspecified: Bool { keys.isEmpty && keyFamilies.isEmpty }

    /// The names of keys stored in `settings`.
    public var settingNames: [String] { keys.filter { !$0.isSecret }.map(\.name) }

    /// The names of keys stored in `secrets`.
    public var secretNames: [String] { keys.filter(\.isSecret).map(\.name) }

    /// Looks up one advertised key.
    ///
    /// - Parameter name: The key name to find.
    /// - Returns: The key, or `nil` when this kind does not advertise it.
    public func key(named name: String) -> Key? { keys.first { $0.name == name } }

    /// Prefix-matches a dynamic family and returns the suffix as its member.
    ///
    /// This method does not validate the member. Callers must validate it
    /// before accepting the dynamic key.
    ///
    /// - Parameter name: The full configuration key.
    /// - Returns: The matching family and variable name, or `nil` when no
    ///   declared prefix matches.
    public func dynamicFamily(matching name: String) -> (family: KeyFamily, member: String)? {
        guard let family = keyFamilies
            .filter({ name.hasPrefix($0.prefix) })
            .max(by: { $0.prefix.count < $1.prefix.count }) else { return nil }
        return (family, String(name.dropFirst(family.prefix.count)))
    }

    /// Whether a name is a valid environment-variable identifier.
    public static func isValidEnvironmentVariableName(_ name: String) -> Bool {
        let bytes = Array(name.utf8)
        guard let first = bytes.first,
              (first == 95 || (65...90).contains(first) || (97...122).contains(first)) else {
            return false
        }
        return bytes.dropFirst().allSatisfy {
            $0 == 95 || (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0)
        }
    }
}

/// The optional surfaces one backend implements.
///
/// Each backend declares this once, on ``RuntimeBackend/capabilities``.
/// Core consults the declaration before it narrows a backend to an optional
/// protocol, so an undeclared surface is refused the same way at every site.
/// The mandatory contract never depends on these members (ADR 0009).
public struct RuntimeBackendOptionalSurfaces: OptionSet, Sendable, Hashable {
    /// The raw bit set.
    public let rawValue: Int

    /// Creates a capability set from raw bits.
    public init(rawValue: Int) {
        self.rawValue = rawValue
    }

    /// Implements ``RuntimeBackendWorkspaceCapability``: Workspace attachment,
    /// detachment, and enabled tool listing.
    public static let workspace = Self(rawValue: 1 << 0)
    /// Implements ``RuntimeBackendTurnCancellation``: scoped cancellation of
    /// one identified Turn.
    public static let turnCancellation = Self(rawValue: 1 << 1)
    /// Reads and writes Workspace files through the host's
    /// ``RuntimeBackendWorkspaceFileService``.
    public static let workspaceFiles = Self(rawValue: 1 << 2)
    /// Consumes the type-erased Timeline store carrier from
    /// ``RuntimeBackendServices/optionalCapabilities``. Core never narrows it.
    public static let timelineStore = Self(rawValue: 1 << 3)
    /// Implements ``RuntimeBackendProjectSelection``: a client chooses the
    /// Project of a new Timeline.
    public static let projectSelection = Self(rawValue: 1 << 4)
    /// The adapter can establish a Session and read its Runtime-owned options.
    package static let sessionConfiguration = Self(rawValue: 1 << 5)
}

/// Structural validation common to every backend envelope. Semantic settings
/// remain owned by the selected backend implementation.
public enum RuntimeBackendConfigurationValidator {
    /// Validates the bounded envelope shape.
    ///
    /// - Parameter configuration: The backend envelope to check.
    /// - Throws: ``RuntimeBackendError/invalidConfiguration(_:)`` when the
    ///   envelope is structurally invalid.
    public static func validate(_ configuration: RuntimeBackendConfiguration) throws {
        guard configuration.validate() else {
            throw RuntimeBackendError.invalidConfiguration("Invalid backend configuration for '\(configuration.kind)'.")
        }
    }
}

/// The mandatory Runtime backend contract. It deliberately contains no
/// transport, provider-native identity/thread, or Coaty types.
@MainActor
public protocol RuntimeBackend: AnyObject, Sendable {
    /// The Gnostic-owned identity this backend serves.
    var identity: RuntimeInstanceIdentity { get }
    /// The optional surfaces this backend implements. Declared once, here;
    /// ``requireCapability(_:as:)`` and ``optionalCapability(_:as:)`` read it.
    nonisolated var capabilities: RuntimeBackendOptionalSurfaces { get }

    /// Validates backend-owned semantics after Gnostic has checked the
    /// bounded envelope shape and before the backend is published.
    func validateConfiguration() throws
    /// Lists the Timelines this backend operates.
    ///
    /// - Returns: The backend's Timeline projections.
    /// - Throws: When the backend cannot enumerate them.
    func operatedTimelines() async throws -> [RuntimeInstanceTimeline]
    /// Creates one Timeline.
    ///
    /// - Parameters:
    ///   - id: The Gnostic-owned identifier to adopt.
    ///   - title: The Timeline title.
    /// - Returns: The created projection.
    /// - Throws: When the backend cannot create it.
    func createTimeline(id: UUID, title: String) async throws -> RuntimeInstanceTimeline
    /// Removes one Timeline. Removing an unknown Timeline is not an error.
    func removeTimeline(id: UUID) async
    /// Renames one Timeline.
    ///
    /// - Parameters:
    ///   - id: The Timeline to rename.
    ///   - title: The new title.
    /// - Returns: The updated projection.
    /// - Throws: ``RuntimeBackendError/timelineNotFound(_:)`` when the
    ///   Timeline is not operated by this backend.
    func renameTimeline(id: UUID, title: String) async throws -> RuntimeInstanceTimeline
    /// Runs one Turn to completion.
    ///
    /// Incremental output must be delivered to `updates` as it is produced;
    /// the return value is the Turn's final assistant text, not an identifier.
    /// A Turn that completes without producing text returns an empty string.
    ///
    /// - Parameters:
    ///   - request: The Timeline-addressed prompt.
    ///   - updates: The sink receiving incremental updates.
    /// - Returns: The final assistant text.
    /// - Throws: ``RuntimeBackendError/cancelled`` when the Turn was
    ///   cancelled, ``RuntimeBackendError/terminal(_:)`` when model or tool
    ///   work failed, and ``RuntimeBackendError/lifecycleUnusable(_:)`` when
    ///   the backend can no longer serve its Runtime instance.
    func runTurn(_ request: RuntimeBackendTurnRequest, updates: any RuntimeBackendUpdateSink) async throws -> String
    /// Cancels all running work for backend retirement or shutdown. This is
    /// backend-wide; use ``RuntimeBackendTurnCancellation`` for one Turn.
    func cancel() async
    /// Releases the backend's resources. Called once, and not concurrently with a Turn.
    func shutdown() async
}

/// Optional discovery data for a backend that is an ACP Runtime process.
///
/// The host can inspect the Runtime's pinned protocol version, implementation
/// version, launch identity, and raw advertised capabilities without depending
/// on the process implementation.
@MainActor
public protocol RuntimeInstanceSnapshotProviding: AnyObject, Sendable {
    /// The initialized Runtime snapshot, or `nil` before successful ACP
    /// negotiation and after the backend has shut down.
    var runtimeInstanceObject: GnosticRuntimeInstanceObject? { get }
}

/// Optional scoped cancellation for one identified Timeline Turn.
///
/// `cancel()` remains the backend-wide lifecycle operation. Backends that can
/// target a user-requested cancellation implement this capability instead.
@MainActor
public protocol RuntimeBackendTurnCancellation: AnyObject, Sendable {
    /// Requests cancellation of the identified Turn on this Timeline.
    func cancelTurn(timelineID: UUID, clientTurnID: String) async
}

/// Optional Project choice for a client that creates a Timeline.
///
/// The backend owns the operator's list of allowed folders and checks the
/// choice against it when it creates the Timeline and when it opens a Session.
@MainActor
public protocol RuntimeBackendProjectSelection: AnyObject, Sendable {
    /// The folders in which a client may choose a local Project.
    var projectRoots: [String] { get }
    /// Creates one Timeline whose Sessions start in a client's Project.
    ///
    /// - Returns: The created projection and the Project the backend applied.
    /// - Throws: ``ProjectSelectionError`` when the choice is refused. A refused
    ///   call creates no Timeline.
    func createTimeline(id: UUID, title: String, project: Project) async throws
        -> (timeline: RuntimeInstanceTimeline, project: Project)
}

extension RuntimeBackend {
    /// Narrows the backend to one optional surface it declares.
    ///
    /// Use this where the operation requires the surface. An undeclared surface,
    /// or a declared one the type does not implement, throws the same
    /// ``RuntimeBackendError/capabilityUnavailable(_:)``.
    ///
    /// - Parameters:
    ///   - capability: The declared surface to require.
    ///   - type: The protocol the surface is implemented through.
    /// - Returns: The backend viewed through `type`.
    /// - Throws: ``RuntimeBackendError/capabilityUnavailable(_:)``.
    nonisolated public func requireCapability<C>(_ capability: RuntimeBackendOptionalSurfaces, as _: C.Type = C.self) throws -> C {
        guard capabilities.contains(capability), let narrowed = self as? C else {
            throw RuntimeBackendError.capabilityUnavailable(capability)
        }
        return narrowed
    }

    /// Looks up an optional surface where absence is a deliberate no-op.
    ///
    /// Use this only where a backend without the surface is expected and the
    /// caller's result does not depend on it, such as best-effort cancellation.
    ///
    /// - Parameters:
    ///   - capability: The declared surface to look for.
    ///   - type: The protocol the surface is implemented through.
    /// - Returns: The backend viewed through `type`, or `nil` when undeclared.
    nonisolated public func optionalCapability<C>(_ capability: RuntimeBackendOptionalSurfaces, as _: C.Type = C.self) -> C? {
        guard capabilities.contains(capability) else { return nil }
        return self as? C
    }
}

private struct EmptyBackendPermissionService: RuntimeBackendPermissionService {
    /// Reports that no host mediation is installed.
    ///
    /// - Returns: Always ``PermissionDecision/unavailable(reason:)``.
    ///   This is not a denial: no client was ever asked.
    func requestApproval(for _: BackendPermissionRequest) async -> PermissionDecision {
        .unavailable(reason: "permissionMediationUnavailable")
    }
}
