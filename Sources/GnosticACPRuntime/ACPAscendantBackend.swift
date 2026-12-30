// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import GnosticProtocol
import Foundation
import GnosticACPWire
import GnosticCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// Runtime Session IDs are opaque. Swift String equality folds canonically
// equivalent spellings, so keep the wire string and index by its UTF-8 bytes.
private typealias SessionKey = [UInt8]

private extension String {
    var sessionKey: SessionKey { Array(utf8) }
}

/// An optional backend configuration surface for an external ACP agent.
///
/// This target owns the ACP client process, sessions, and private Timeline map.
@MainActor
public final class ACPAscendantBackend: AscendantBackend, AscendantBackendTurnCancellation, AscendantBackendWorkspaceCapability, AscendantBackendProjectSelection, RuntimeInstanceSnapshotProviding, RuntimeSessionConfiguring {
    private nonisolated let hasWorkspaceService: Bool
    public nonisolated var capabilities: AscendantBackendOptionalSurfaces {
        hasWorkspaceService ? [.turnCancellation, .sessionConfiguration, .projectSelection, .workspace] : [.turnCancellation, .sessionConfiguration, .projectSelection]
    }
    // Expected page counts are single-digit; this abusive-cursor guard truncates sessions beyond 100 pages.
    private static let maximumSessionListPages = 100

    /// The manifest backend kind served by this implementation.
    public nonisolated static let kind = "acp-client"
    private nonisolated static let processGroupLauncherPath = "/usr/bin/perl"
    private nonisolated static let defaultProtocolTimeoutSeconds: TimeInterval = 30
    // #418: allow long Turns; revisit if Turns exceed 1h and consider a settings key.
    private nonisolated static let defaultPromptTimeoutSeconds = TimeInterval(
        GnosticWirePayload.maximumTurnDuration.components.seconds
    )
    /// How long a cancelled Turn waits for the Runtime to settle: an answer to
    /// `$/cancel_request`, or an `idle` after `session/cancel`. When it expires
    /// the Turn ends without the Runtime's confirmation and the backend is
    /// retired, so a Runtime that ignores cancellation cannot hold the
    /// Timeline busy for the prompt timeout.
    nonisolated static let defaultCancellationSettleSeconds: TimeInterval = 30

    /// The configuration keys accepted by the ACP client backend.
    public nonisolated static let settingsSchema = AscendantBackendSettingsSchema(keys: [
        .init(name: "command", summary: "Executable command used to start the ACP agent."),
        .init(name: "args", summary: "Command-line arguments encoded as a JSON string array."),
        .init(name: "cwd", summary: "Optional working directory for the ACP agent process."),
        .init(name: "scratchRoot", summary: "Optional root directory for Gnostic-managed scratch Projects."),
        .init(name: "projectRoots", summary: "Folders in which a client may choose a Project, as a JSON string array. Default: gnostic-projects in the scratch root; [] allows none."),
        .init(name: "env", summary: "Optional JSON object of non-secret environment-variable strings."),
        .init(name: "displayName", summary: "Optional display name for the external ACP agent."),
    ], keyFamilies: [
        .init(prefix: "env.", summary: "One non-secret process environment variable."),
        .init(prefix: "env-secret.", summary: "One secret process environment variable.", isSecret: true),
    ])

    /// Gnostic-owned identity for the Ascendant served by this backend.
    public let identity: RuntimeInstanceIdentity

    /// Parsed process settings. This value does not start a process.
    public let launchSpec: ACPLaunchSpec

    private let configuration: AscendantBackendConfiguration
    private let protocolTimeoutSeconds: TimeInterval
    private let promptTimeoutSeconds: TimeInterval
    private let cancellationSettleSeconds: TimeInterval
    private let makeRuntimeOutputPipes: () throws -> (stdout: Pipe, stderr: Pipe)
    private let diagnosticOutput: ACPDiagnosticOutput
    private let configuredTimelines: [NodeManifest.Timeline]
    private let projectResolver: ProjectDirectoryResolver
    private let projectPolicy: ProjectFolderPolicy
    private let explicitProjectIDs: Set<UUID>
    /// Timelines whose Project must stay inside the folders the operator allows.
    private var clientTimelineIDs: Set<UUID>
    private var projects: [UUID: Project]
    private var sessionIDs: [UUID: String]
    private var sessionStates: [UUID: TimelineJournalSessionState] = [:]
    private var pendingSessionCreations = 0
    private var bindingTimelineIDsBySessionID: [SessionKey: UUID] = [:]
    // A nil update marks a configuration frame discarded by the reader.
    // Keep its position through binding, without retaining the unsafe text.
    private var pendingSessionUpdates: [SessionKey: [(update: ReceivedACPUpdate?, configPosition: UInt64?)]] = [:]
    private let configOrder = ACPConfigOrder()
    // The single stdout reader awaits each update before reading the next frame.
    private var waitingConfigUpdate: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var sessionConfigurations: [UUID: ACPSessionConfiguration] = [:]
    // Only an editor that has read choices needs a chance to configure a
    // replacement before the first prompt. Native Turns keep lazy refresh.
    private var observedUnusedOptions: Set<UUID> = []
    // A no-choice Session can keep prompting with its old tools after a
    // timeout. Its connection can still deliver unconfirmed option frames.
    private var unconfirmedToolRefreshes: Set<UUID> = []
    // A timeout without choices can be retried only until this connection
    // supplies the first evidence that the resume carried configuration.
    private var retryableUnusedResumes: [UUID: ACPRequestId] = [:]
    private var setupClears: [UUID: ACPSetupClear] = [:]
    private var updatingAfterClear: Set<UUID> = []
    private var waitingForClear: [UUID: CheckedContinuation<Void, Never>] = [:]
    // A resume may report options before its reply. Keep only the latest
    // checked snapshot until the Runtime confirms this particular resume.
    private final class ResumeOptions {
        var retry = false
        var requestID: ACPRequestId?
        var receivedOptions = false
        var snapshot: ACPSessionConfiguration?
        var values: [String: GnosticJSONValue]?
    }
    private var resumingOptions: [UUID: ResumeOptions] = [:]
    private var pendingConfigSetups: [UUID: TimelineJournalSessionSetup] = [:]
    package var sessionConfigUpdated: (@MainActor @Sendable (UUID, SessionConfigObservation) -> Void)?
    /// Sessions that lost an update because the queue was full while a Session was created.
    private var sessionIDsWithLostUpdates: Set<SessionKey> = []
    /// Whether more Sessions lost an update than ``sessionIDsWithLostUpdates`` holds.
    private var hasUnnamedLostUpdates = false
    /// Sessions that this backend does not know and has already warned about.
    private var reportedUnknownSessionIDs: Set<SessionKey> = []
    private static let maximumPendingSessionUpdates = 1_024
    private static let maximumReportedUnknownSessions = 64
    private var timelineIDsBySessionID: [SessionKey: UUID]
    private var sessionCwds: [UUID: String]
    private var sessionProjectKinds: [UUID: Project.Kind]
    private var sessionStartedAt: [UUID: Date]
    private var activeSessionIDs: Set<UUID> = []
    /// Timelines whose Session accepted no prompt yet, so it holds no context. The journal keeps the same fact.
    private var unusedSessionTimelineIDs: Set<UUID> = []
    /// The operation that opens, replaces or retires a Timeline's Session. See ``withSessionSetup(of:_:)``.
    private var sessionSetups: [UUID: Task<Void, Never>] = [:]
    private var runtimeNeedsCloseToReplaceServers = false
    private var journalSessionBindingsRestored = false
    private var recoveredCollision: (first: UUID, second: UUID)?
    private let sessionMapURL: URL
    private var workspaceGateways: [UUID: WorkspaceMCPGateway] = [:]

    /// Shared Gnostic Timeline bookkeeping. This backend supplies only the
    /// remote ACP session operations.
    private lazy var timelineRegistry = AscendantTimelineRegistry(
        ascendantID: identity.id,
        privateTimelineID: identity.privateTimelineID,
        configured: configuredTimelines,
        remote: .init(
            // The first Turn or configuration read opens the remote Session
            // after NodeRegistry has committed Timeline genesis.
            ensure: { _, _ in },
            rename: { [weak self] id, title in _ = try await self?.renameTimelineRemote(id: id, title: title) },
            delete: { [weak self] id in _ = await self?.deleteTimelineRemote(id: id) }
        )
    )
    private var process: Process?
    private var processGroupID: pid_t?
    private var processTeardown: RuntimeProcessTeardown?
#if DEBUG
    var testHasPendingConfiguration: Bool { transport?.testHasPendingConfiguration == true }
    var testAfterConfigResponse: (@MainActor () async throws -> Void)?
    var testConfigUpdatePending: (@MainActor () -> Void)?
    var testBeforeConfigPublication: (@MainActor () async throws -> Void)?
    var testRefusalRouted: (@MainActor () async -> Void)?
    var testDuringSetupClear: (@MainActor () async throws -> Void)?
    var testProvisionalReceived: (@MainActor () -> Void)?
    var testReplyReceived: (@MainActor () -> Void)?
    func testDiscardConfiguration(_ id: String) async throws {
        _ = try await recordRawSessionUpdate(sessionID: id, update: nil, turn: nil)
    }
    var testBeforeResumeClear: (@MainActor () async throws -> Void)?
    var testBeforeConfigDispatch: (@MainActor () async throws -> Void)?
    var testBeforePrompt: (@MainActor () async throws -> Void)?
    var testAfterPromptResponse: (@MainActor () async throws -> Void)?
    var testLeaderIsRunning: Bool { processTeardown?.isLeaderRunning ?? false }
    var testProcessGroupID: pid_t? { processGroupID }
#endif
    private var stderrDrainTask: Task<Void, Never>?
    private var transport: ACPProcessStdioTransport?
    private var connection: ACPProtocolLayer?
    private var connectionTask: Task<ACPProtocolLayer, Error>?
    private var connectionTaskID: UUID?
    private var isShuttingDown = false
    private var shutdownTask: Task<Void, Never>?
    private var sessionCapabilities: ACPAgentSessionCapabilities?
    public private(set) var runtimeInstanceObject: GnosticRuntimeInstanceObject?
    private let permissionService: any AscendantBackendPermissionService
    private let workspaceService: (any AscendantBackendWorkspaceService)?
    private let timelineJournalRecorder: TimelineJournalRecorder?
    // The backend contract serializes Turns per Timeline; one active entry per Timeline is intentional.
    private var activeTurns: [UUID: ACPActiveTurn] = [:]
    private let updateRouter = ACPUpdateRouter()
    private var lifecycleFailure: AscendantBackendLifecycleFailure? {
        didSet {
            guard lifecycleFailure != nil else { return }
            // Retirement may wait on a blocked update sink. Stop taking
            // decisions at the fence, leaving queued Turn outcomes intact.
            for gateway in workspaceGateways.values { gateway.beginStopping() }
            for turn in activeTurns.values { turn.endPermissionRequests() }
        }
    }

    /// Creates the ACP backend and projects its configured Gnostic Timelines.
    ///
    /// - Parameters:
    ///   - ascendant: The manifest Ascendant served by this backend.
    ///   - configuration: The backend-owned configuration envelope.
    ///   - services: Host-provided Workspace and permission services.
    ///   - timelines: Timelines assigned to this Ascendant in the manifest.
    /// - Throws: ``AscendantBackendError/invalidConfiguration(_:)`` when the
    ///   envelope or launch settings are invalid.
    public convenience init(
        ascendant: NodeManifest.Ascendant,
        configuration: AscendantBackendConfiguration,
        services: AscendantBackendServices,
        timelines configuredTimelines: [NodeManifest.Timeline]
    ) throws {
        try self.init(
            ascendant: ascendant,
            configuration: configuration,
            services: services,
            timelines: configuredTimelines,
            protocolTimeoutSeconds: Self.defaultProtocolTimeoutSeconds,
            promptTimeoutSeconds: Self.defaultPromptTimeoutSeconds
        )
    }

    init(
        ascendant: NodeManifest.Ascendant,
        configuration: AscendantBackendConfiguration,
        services: AscendantBackendServices,
        timelines configuredTimelines: [NodeManifest.Timeline],
        protocolTimeoutSeconds: TimeInterval = 30,
        promptTimeoutSeconds: TimeInterval = 60 * 60,
        cancellationSettleSeconds: TimeInterval = ACPAscendantBackend.defaultCancellationSettleSeconds,
        diagnosticOutput: ACPDiagnosticOutput = .shared,
        makeRuntimeOutputPipes: @escaping () throws -> (stdout: Pipe, stderr: Pipe) = { (Pipe(), Pipe()) }
    ) throws {
        try AscendantBackendConfigurationValidator.validate(configuration)
        let parsedLaunchSpec = try Self.parse(configuration)
        launchSpec = parsedLaunchSpec
        let configuredScratchRoot = try Self.optionalStringSetting("scratchRoot", in: configuration.settings)
        if let configuredScratchRoot,
           (!configuredScratchRoot.hasPrefix("/") || configuredScratchRoot.contains("\0")) {
            throw Self.invalidConfiguration("The ACP backend setting 'scratchRoot' must be an absolute directory path.")
        }
        projectResolver = ProjectDirectoryResolver(
            scratchRoot: configuredScratchRoot.map { URL(fileURLWithPath: $0, isDirectory: true) }
        )
        do {
            projectPolicy = try ProjectFolderPolicy(
                listed: Self.optionalStringSetting("projectRoots", in: configuration.settings)
                    .map(ProjectFolderPolicy.decodeList),
                scratchRoot: projectResolver.absoluteScratchRoot
            )
        } catch is ProjectSelectionError {
            throw Self.invalidConfiguration("The ACP backend setting 'projectRoots' must be a JSON array of absolute directory paths without '..', at most 1,000 bytes each and 1,600 bytes in total.")
        }
        self.configuration = configuration
        self.protocolTimeoutSeconds = protocolTimeoutSeconds
        self.promptTimeoutSeconds = promptTimeoutSeconds
        self.makeRuntimeOutputPipes = makeRuntimeOutputPipes
        self.diagnosticOutput = diagnosticOutput
        self.cancellationSettleSeconds = cancellationSettleSeconds
        permissionService = services.permission
        workspaceService = services.workspace
        timelineJournalRecorder = services.capability(TimelineJournalRecorder.self)
        hasWorkspaceService = services.workspace != nil
        self.configuredTimelines = configuredTimelines
        explicitProjectIDs = Set(configuredTimelines.filter { $0.project != nil }.map(\.id))
        clientTimelineIDs = Set(configuredTimelines.filter {
            $0.flags.contains(NodeManifest.Timeline.createdByClientFlag)
        }.map(\.id))
        projects = Dictionary(uniqueKeysWithValues: configuredTimelines.map { ($0.id, $0.project ?? .scratch) })
        sessionMapURL = Self.sessionMapURL(for: ascendant.id)
        let recoveredSessions = timelineJournalRecorder == nil ? Self.loadSessionMap(at: sessionMapURL) : [:]
        let configuredTimelineIDs = Set(configuredTimelines.map(\.id))
        sessionIDs = recoveredSessions.reduce(into: [:]) { result, entry in
            guard configuredTimelineIDs.contains(entry.key) else { return }
            result[entry.key] = entry.value.sessionID
        }
        sessionStates = Dictionary(uniqueKeysWithValues: sessionIDs.keys.map { ($0, .resumable) })
        var timelineIDsBySessionID: [SessionKey: UUID] = [:]
        for (timelineID, session) in recoveredSessions where configuredTimelineIDs.contains(timelineID) {
            if let otherTimelineID = timelineIDsBySessionID[session.sessionID.sessionKey], otherTimelineID != timelineID {
                // Report through hydration so the supervisor can retire this instance.
                recoveredCollision = (otherTimelineID, timelineID)
                break
            }
            timelineIDsBySessionID[session.sessionID.sessionKey] = timelineID
        }
        self.timelineIDsBySessionID = timelineIDsBySessionID
        sessionCwds = recoveredSessions.reduce(into: [:]) { result, entry in
            guard configuredTimelineIDs.contains(entry.key) else { return }
            // Older session maps did not persist cwd. Preserve their original
            // launch-directory binding rather than resuming them with a newly
            // allocated scratch path.
            result[entry.key] = entry.value.cwd ?? parsedLaunchSpec.workingDirectory ?? FileManager.default.currentDirectoryPath
        }
        sessionProjectKinds = recoveredSessions.reduce(into: [:]) { result, entry in
            guard configuredTimelineIDs.contains(entry.key), let kind = entry.value.projectKind else { return }
            result[entry.key] = kind
        }
        sessionStartedAt = recoveredSessions.reduce(into: [:]) { result, entry in
            guard configuredTimelineIDs.contains(entry.key), let startedAt = entry.value.startedAt else { return }
            result[entry.key] = startedAt
        }

        let now = Date()
        identity = RuntimeInstanceIdentity(
            id: ascendant.id,
            name: ascendant.name,
            description: ascendant.description,
            privateTimelineID: ascendant.defaultTimelineID,
            primaryWorkspaceID: nil,
            lastActiveAt: now,
            createdAt: now,
            updatedAt: now,
            capabilities: .init(
                backendKind: Self.kind,
                backendVersion: "0.1.16"
            )
        )
        if recoveredCollision == nil, sessionIDs.count != recoveredSessions.count {
            // Runtime-created Timelines are process-scoped; prune their stale ACP sessions without
            // making startup depend on this best-effort cleanup write.
            try? persistSessionMap()
        }
    }

    /// Revalidates the stored envelope and its process launch settings.
    public func validateConfiguration() throws {
        try AscendantBackendConfigurationValidator.validate(configuration)
        let candidate = try Self.parse(configuration)
        guard FileManager.default.isExecutableFile(atPath: Self.processGroupLauncherPath) else {
            throw Self.invalidConfiguration("The ACP backend setting 'command' requires the Perl process-group launcher at /usr/bin/perl.")
        }
        let directory = candidate.workingDirectory ?? FileManager.default.currentDirectoryPath
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw Self.invalidConfiguration("The ACP backend setting 'cwd' must name an existing directory.")
        }
        if let configuredScratchRoot = try Self.optionalStringSetting("scratchRoot", in: configuration.settings) {
            guard configuredScratchRoot.hasPrefix("/"), !configuredScratchRoot.contains("\0") else {
                throw Self.invalidConfiguration("The ACP backend setting 'scratchRoot' must be an absolute directory path.")
            }
            let root = URL(fileURLWithPath: configuredScratchRoot, isDirectory: true).standardizedFileURL
            var scratchRootIsDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: root.path, isDirectory: &scratchRootIsDirectory),
               !scratchRootIsDirectory.boolValue {
                throw Self.invalidConfiguration("The ACP backend setting 'scratchRoot' must name a directory.")
            }
        }
        for timeline in configuredTimelines {
            // A client's folder can disappear. That blocks its own Timeline when
            // a Session opens, not the Runtime.
            guard let project = timeline.project, !clientTimelineIDs.contains(timeline.id) else { continue }
            do {
                try project.validate()
                if project.kind == .local { _ = try projectResolver.resolve(project) }
            } catch {
                throw Self.invalidConfiguration("Timeline \(timeline.id.uuidString) has an invalid Project: \(error.localizedDescription)")
            }
        }
        do {
            _ = try resolvedExecutableURL(command: candidate.command, environment: Self.childEnvironment(from: candidate))
        } catch {
            throw Self.invalidConfiguration("The ACP backend setting 'command' must name an executable file.")
        }
    }

    /// Returns the Gnostic Timelines of this Runtime.
    ///
    /// The Node owns its Timelines, so a Session that the Runtime does not list
    /// does not remove one, and does not stop the others. Its next Turn tries to
    /// resume the Session and reports the result (ADR 0021).
    ///
    /// - Returns: The ordered Timeline projections owned by this backend.
    public func operatedTimelines() async throws -> [RuntimeInstanceTimeline] {
        if let recoveredCollision {
            throw sessionCollision(recoveredCollision.first, recoveredCollision.second)
        }
        do {
            let connection = try await requireConnection()
            let timelineIDs = timelineRegistry.operatedTimelines().map(\.id)
            try await restoreSessionBindingsFromJournal(for: timelineIDs)
            guard sessionCapabilities?.supportsList == true else {
                return timelineRegistry.operatedTimelines()
            }
            // NodeRuntime uses this call during startup hydration.
            try await ensureSessions(for: timelineIDs, using: connection)
            let available: Set<SessionKey>
            do {
                available = try await listedSessionIDs(using: connection)
            } catch where !(error is ACPTransportError || error is CancellationError) {
                diagnosticOutput.warn("The ACP Runtime did not return a usable Session list.", component: "acp.backend")
                return timelineRegistry.operatedTimelines()
            }
            // Codex lists a Session only after its first prompt, so an unused or
            // active Session that is not listed is no reason for a warning.
            for id in timelineIDs where !activeSessionIDs.contains(id) && !unusedSessionTimelineIDs.contains(id) {
                guard let sessionID = sessionIDs[id], !available.contains(sessionID.sessionKey) else { continue }
                diagnosticOutput.warn(
                    "The ACP Runtime does not list the Session of Timeline \(id.uuidString). Its next Turn may fail.",
                    component: "acp.backend"
                )
            }
            return timelineRegistry.operatedTimelines()
        } catch {
            throw map(error, context: "Could not list ACP sessions")
        }
    }

    private func listedSessionIDs(using connection: ACPProtocolLayer) async throws -> Set<SessionKey> {
        var cursor: String?
        var seenCursors: Set<String> = []
        var available: Set<SessionKey> = []
        for _ in 0..<Self.maximumSessionListPages {
            let response = try await connection.listSessions(
                // Sessions may have different Project directories. Listing
                // with the process launch cwd would hide local and scratch
                // Project sessions from startup hydration.
                request: ACPListSessionsRequest(cwd: nil, cursor: cursor)
            )
            available.formUnion(response.sessions.map { $0.sessionId.sessionKey })
            guard let nextCursor = response.nextCursor,
                  seenCursors.insert(nextCursor).inserted else {
                break
            }
            cursor = nextCursor
        }
        return available
    }

    /// Creates the Gnostic Timeline projection; its ACP Session opens on the first Turn.
    ///
    /// - Parameters:
    ///   - id: The Gnostic-owned Timeline identifier to adopt.
    ///   - title: The Timeline title.
    /// - Returns: The new in-memory Timeline projection.
    public func createTimeline(id: UUID, title: String) async throws -> RuntimeInstanceTimeline {
        do {
            let timeline = try await timelineRegistry.create(id: id, title: title)
            projects[id] = .scratch
            try persistSessionMap()
            return timeline
        } catch {
            throw map(error, context: "Could not create ACP session")
        }
    }

    /// The folders in which a client may choose a local Project.
    public var projectRoots: [String] { projectPolicy.roots }

    /// Creates a Timeline whose Sessions start in the Project a client chose.
    public func createTimeline(
        id: UUID, title: String, project: Project
    ) async throws -> (timeline: RuntimeInstanceTimeline, project: Project) {
        let admitted = try projectPolicy.admit(project, creatingMissing: true)
        let timeline = try await createTimeline(id: id, title: title)
        projects[id] = admitted
        clientTimelineIDs.insert(id)
        return (timeline, admitted)
    }

    /// Closes its ACP session when the agent advertises session/close.
    public func removeTimeline(id: UUID) async {
        let gateway = workspaceGateways.removeValue(forKey: id)
        gateway?.beginStopping()
        defer { await gateway?.stop() }
        await timelineRegistry.remove(id: id)
        try? persistSessionMap()
    }

    /// Renames an in-memory Timeline projection.
    ///
    /// - Parameters:
    ///   - id: The Timeline identifier to rename.
    ///   - title: The new title.
    /// - Returns: The updated in-memory Timeline projection.
    /// - Throws: ``AscendantBackendError/timelineNotFound(_:)`` when this
    ///   backend does not project the Timeline.
    public func renameTimeline(id: UUID, title: String) async throws -> RuntimeInstanceTimeline {
        let renamed = try await timelineRegistry.rename(id: id, title: title)
        try persistSessionMap()
        return renamed
    }

    /// Adds an attached Workspace to the Timeline's live MCP tool catalog.
    ///
    /// - Parameters:
    ///   - reference: The available Workspace supplied by the host.
    ///   - timelineID: The Timeline that receives the Workspace.
    /// - Throws: When the Timeline is unknown or the Workspace is unavailable.
    public func attachWorkspace(_ reference: BackendWorkspaceReference, to timelineID: UUID) async throws {
        guard timelineRegistry.contains(id: timelineID) else {
            throw AscendantBackendError.timelineNotFound(timelineID)
        }
        guard reference.status == .available else {
            throw DiscoveredWorkspaceAttachmentError.unavailable(.unavailable)
        }
        try timelineRegistry.attachWorkspace(reference.id, to: timelineID)
    }

    /// Removes a Workspace from a Timeline's live MCP tool catalog.
    ///
    /// - Parameters:
    ///   - workspaceID: The Workspace to remove.
    ///   - timelineID: The Timeline that loses the Workspace.
    /// - Throws: When the Timeline is unknown.
    public func detachWorkspace(_ workspaceID: UUID, from timelineID: UUID) async throws {
        guard timelineRegistry.contains(id: timelineID) else {
            throw AscendantBackendError.timelineNotFound(timelineID)
        }
        timelineRegistry.detachWorkspace(workspaceID, from: timelineID)
    }

    /// Lists the tool identifiers currently available on a Timeline.
    ///
    /// - Parameter timelineID: The Timeline to inspect.
    /// - Returns: The attached Workspaces' currently available tool identifiers.
    public func enabledToolIDs(for timelineID: UUID) async -> [String] {
        guard timelineRegistry.contains(id: timelineID), let workspaceService else { return [] }
        var toolIDs: Set<String> = []
        for workspaceID in timelineRegistry.attachedWorkspaceIDs(for: timelineID) {
            guard let reference = await workspaceService.reference(id: workspaceID), reference.status == .available else { continue }
            toolIDs.formUnion(reference.tools.map(\.id))
        }
        return toolIDs.sorted()
    }

    /// Changes the Project used by future Turns on a Timeline.
    ///
    /// If a Session already exists, Gnostic closes it when the Runtime supports
    /// `session/close`, retires its binding, and opens a fresh ACP Session on
    /// the next operation. The Timeline ID and its Gnostic history do not
    /// change. The new Session makes no model-context continuity claim.
    ///
    /// The change waits for a Session setup of this Timeline that is running.
    /// A Turn that arrives during the change waits for it.
    ///
    /// - Parameters:
    ///   - project: The new Project; `nil` selects a fresh scratch Project.
    ///   - timelineID: The Timeline whose Project changes.
    /// - Throws: When the Timeline is unknown, has an active Turn, or the local
    ///   Project cannot be validated.
    public func setProject(_ project: Project?, for timelineID: UUID) async throws {
        guard timelineRegistry.contains(id: timelineID) else {
            throw AscendantBackendError.timelineNotFound(timelineID)
        }
        let nextProject = project ?? .scratch
        do {
            try nextProject.validate()
            if nextProject.kind == .local { _ = try projectResolver.resolve(nextProject) }
        } catch {
            throw AscendantBackendError.invalidConfiguration(error.localizedDescription)
        }

        try await withSessionSetup(of: timelineID) { [self] in
            guard timelineRegistry.contains(id: timelineID) else {
                throw AscendantBackendError.timelineNotFound(timelineID)
            }
            guard activeTurns[timelineID] == nil else {
                throw AscendantBackendError.terminal(.init(
                    code: "projectChangeDuringActiveTurn",
                    message: "The Project cannot change while a Turn is active."
                ))
            }
            guard projects[timelineID] != nextProject else { return }
            try await replaceProject(of: timelineID, with: nextProject)
        }
    }

    /// Retires the Session of a Timeline and stores its new Project. Runs inside its Session setup.
    private func replaceProject(of timelineID: UUID, with nextProject: Project) async throws {
        try await timelineJournalRecorder?.appendProjectChange(timelineID: timelineID, project: nextProject)
        let oldCWD = sessionCwds[timelineID]
        let oldKind = sessionProjectKinds[timelineID]
        // The Project transition retires editor choices immediately. The
        // Runtime can still emit final frames before its close reply.
        let previous = sessionIDs[timelineID]
        removeSessionBinding(for: timelineID, keepJournalRoute: true)
        var oldSessionClosed = false
        if let sessionID = previous,
           let connection,
           sessionCapabilities?.supportsClose == true {
            do {
                _ = try await connection.closeSession(request: ACPCloseSessionRequest(sessionId: sessionID))
                oldSessionClosed = true
            } catch { /* A Project transition must not depend on best-effort close. */ }
        }
        if let previous, timelineIDsBySessionID[previous.sessionKey] == timelineID {
            timelineIDsBySessionID.removeValue(forKey: previous.sessionKey)
        }
        let gateway = workspaceGateways.removeValue(forKey: timelineID)
        defer { await gateway?.stop() }
        pendingConfigSetups[timelineID] = nil
        sessionCwds.removeValue(forKey: timelineID)
        sessionProjectKinds.removeValue(forKey: timelineID)
        sessionStartedAt.removeValue(forKey: timelineID)
        activeSessionIDs.remove(timelineID)
        unusedSessionTimelineIDs.remove(timelineID)
        sessionStates.removeValue(forKey: timelineID)
        if oldSessionClosed, let oldCWD, oldKind == .scratch {
            try? projectResolver.discard(.init(
                kind: .scratch,
                cwd: oldCWD,
                scratchRoot: projectResolver.scratchRoot.standardizedFileURL.path
            ))
        }
        projects[timelineID] = nextProject
        try persistSessionMap()
    }

    /// Returns the active or most recently opened Session binding for a Timeline.
    ///
    /// - Parameter timelineID: The Timeline to inspect.
    /// - Returns: Its Session binding, or `nil` before a Session is opened.
    public func sessionBinding(for timelineID: UUID) -> ACPProjectSessionBinding? {
        guard let sessionID = sessionIDs[timelineID],
              let cwd = sessionCwds[timelineID],
              let kind = sessionProjectKinds[timelineID] else { return nil }
        return ACPProjectSessionBinding(
            timelineID: timelineID,
            sessionID: sessionID,
            cwd: cwd,
            projectKind: kind,
            startedAt: sessionStartedAt[timelineID] ?? Date()
        )
    }

    // MARK: - Remote Timeline operations

    /// ACP sessions carry no remote title; the Gnostic projection is
    /// authoritative.
    private func renameTimelineRemote(id _: UUID, title _: String) async throws {}

    /// Closes the remote ACP session and drops its backend-private indexes,
    /// after a Session setup that is running. A cancelled caller still cleans up.
    private func deleteTimelineRemote(id: UUID) async {
        await Task { try? await withSessionSetup(of: id) { [self] in await retireRemovedTimeline(id: id) } }.value
    }

    // A replacement can reuse a retired opaque ID. Until it is bound,
    // its updates must go through the opening queue like any other new ID.
    private func removeSessionBinding(for timelineID: UUID, keepJournalRoute: Bool = false) {
        observedUnusedOptions.remove(timelineID)
        unconfirmedToolRefreshes.remove(timelineID)
        retryableUnusedResumes.removeValue(forKey: timelineID)
        retireConfiguration(for: timelineID)
        guard let id = sessionIDs.removeValue(forKey: timelineID), !keepJournalRoute,
              timelineIDsBySessionID[id.sessionKey] == timelineID else { return }
        timelineIDsBySessionID.removeValue(forKey: id.sessionKey)
    }

    private func retireConfiguration(for timelineID: UUID) {
        if let old = sessionConfigurations.removeValue(forKey: timelineID) {
            // Retire the old generation independently of the next open.
            // A Project change may have no successor, or its options may
            // be too large or unsafe to publish.
            var retirement = SessionConfigObservation(generation: old.generation, revision: old.position, options: nil)
            retirement.isCurrent = { false }
            sessionConfigUpdated?(timelineID, retirement)
        }
    }

    private func retireRemovedTimeline(id: UUID) async {
        if let sessionID = sessionIDs[id],
           let connection,
           sessionCapabilities?.supportsClose == true {
            do {
                _ = try await connection.closeSession(
                    request: ACPCloseSessionRequest(sessionId: sessionID)
                )
            } catch { /* Closing a removed Timeline is best effort, not a backend health failure. */ }
        }
        removeSessionBinding(for: id)
        pendingConfigSetups[id] = nil
        let cwd = sessionCwds.removeValue(forKey: id)
        let kind = sessionProjectKinds.removeValue(forKey: id)
        sessionStartedAt.removeValue(forKey: id)
        activeSessionIDs.remove(id)
        unusedSessionTimelineIDs.remove(id)
        projects.removeValue(forKey: id)
        clientTimelineIDs.remove(id)
        if let cwd, kind == .scratch {
            try? projectResolver.discard(.init(
                kind: .scratch,
                cwd: cwd,
                scratchRoot: projectResolver.scratchRoot.standardizedFileURL.path
            ))
        }
    }

    /// Runs a prompt through the ACP session and forwards streamed updates.
    ///
    /// - Parameters:
    ///   - request: The Timeline-addressed Turn request.
    ///   - updates: The host update sink receiving streamed ACP events.
    /// - Returns: The concatenated assistant text.
    /// - Throws: A terminal failure for an agent error, or lifecycle unusable
    ///   when the process or transport is no longer available.
    public func runTurn(
        _ request: AscendantBackendTurnRequest,
        updates: any AscendantBackendUpdateSink
    ) async throws -> String {
        // Core owns the failure terminal update, so this body emits only
        // success and incremental updates.
        try await withTerminalFailureUpdate(updates: updates) {
            try await performTurn(request, updates: updates)
        }
    }

    private static var refreshRequired: AscendantBackendError {
        .terminal(.init(
            code: "acpSessionRefreshRequired",
            message: "The Session changed. Resume and check its options before prompting."
        ))
    }

    private static var resumeUnknown: AscendantBackendError {
        .terminal(.init(
            code: "acpSessionResumeUnknown", message: "The Runtime did not confirm resumption of the Session."
        ))
    }

    private func checkGeneration(_ expected: UUID?, for timelineID: UUID) throws {
        if pendingConfigSetups[timelineID] == .resume { throw Self.resumeUnknown }
        if let expected, sessionConfigurations[timelineID]?.generation != expected {
            throw Self.refreshRequired
        }
    }

    private func performTurn(
        _ request: AscendantBackendTurnRequest,
        updates: any AscendantBackendUpdateSink
    ) async throws -> String {
        guard timelineRegistry.contains(id: request.timelineID) else {
            throw AscendantBackendError.timelineNotFound(request.timelineID)
        }
        do {
            let connection = try await requireConnection()
            guard !Task.isCancelled else { throw AscendantBackendError.cancelled }
            // Nothing can replace the Session between its setup and the Turn, because
            // the Turn becomes active inside the setup.
            let activeTurn = try await withSessionSetup(of: request.timelineID) { [self] in
                // While the Turn waits for another operation, the backend can stop
                // and the Timeline can be removed.
                let connection = try await requireConnection()
                guard timelineRegistry.contains(id: request.timelineID) else {
                    throw AscendantBackendError.timelineNotFound(request.timelineID)
                }
                guard activeTurns[request.timelineID] == nil else {
                    throw AscendantBackendError.terminal(.init(
                        code: "acpTurnAlreadyActive",
                        message: "An ACP Turn is already active for this Timeline."
                    ))
                }
                // Check under the same setup lock that admits the Turn.
                // A rediscovered Node must not substitute a new Session.
                try checkGeneration(request.expectedSessionGeneration, for: request.timelineID)
                let sessionID = try await requireSession(
                    for: request.timelineID, connection: connection, existingOnly: request.expectedSessionGeneration != nil
                )
                try checkGeneration(request.expectedSessionGeneration, for: request.timelineID)
                guard !isShuttingDown else {
                    throw AscendantBackendError.lifecycleUnusable(.init(
                        code: "acpBackendShuttingDown",
                        message: "The ACP backend is shutting down."
                    ))
                }
                let activeTurn = ACPActiveTurn(
                    clientTurnID: request.clientTurnID ?? "", sessionID: sessionID,
                    expectedSessionGeneration: request.expectedSessionGeneration
                )
                activeTurn.workspaceGateway = workspaceGateways[request.timelineID]
                activeTurns[request.timelineID] = activeTurn
                return activeTurn
            }
            let sessionID = activeTurn.sessionID
            defer {
                activeTurn.isFinished = true
                activeTurn.cancellationDeadline?.cancel()
                activeTurn.endPermissionRequests()
                activeTurns.removeValue(forKey: request.timelineID)
            }
            let wasUnused = unusedSessionTimelineIDs.contains(request.timelineID)
            // Committed before the prompt: after an interruption, a Session that
            // may have context must not count as unused. The Turn is already active,
            // so a cancel or a shutdown during this write reaches it, and the marker
            // comes back below. It does not observe updates yet, because an `idle`
            // that follows a resume would end it before its prompt.
            if wasUnused { try await recordSessionUse(true, sessionID: sessionID, timelineID: request.timelineID) }
            // One limit covers the answer to the prompt and the wait for `idle`.
            let deadline = ContinuousClock.now + .seconds(promptTimeoutSeconds)
            let eventStream = updateRouter.beginTurn(sessionID: sessionID, turn: activeTurn)
            let forwardingTask = Task {
                await Self.forward(eventStream, to: updates)
            }
            let response: ACPPromptResponse
            do {
#if DEBUG
                try await testBeforePrompt?()
#endif
                // A Turn cancelled before dispatch never sends `session/prompt`
                // (ADR 0019 section 5).
                if Task.isCancelled || activeTurn.isTurnCancelled { throw AscendantBackendError.cancelled }
                // ACP v2 acknowledges insertion, not completion. The turn is
                // finished by the idle state update, which the forwarding task
                // consumes before it returns.
                //
                // The prompt runs in its own task, which cancelling this Turn's
                // task does not cancel. A cancelled wait would discard the
                // Runtime's answer to `$/cancel_request`, and that answer
                // decides whether `session/cancel` follows. Cancelling the Turn
                // sends the cancel instead (ADR 0019 section 5), and the
                // cancellation deadline bounds the wait.
                let promptTask = Task {
                    // Session setup and the durable use marker both suspend.
                    // A sibling Turn may have retired the connection meanwhile.
                    if let failure = activeTurn.interruptionFailure ?? self.lifecycleFailure {
                        throw AscendantBackendError.lifecycleUnusable(failure)
                    }
                    return try await connection.prompt(
                        request: ACPPromptRequest(
                            sessionId: sessionID,
                            prompt: [.text(ACPTextContent(text: request.message))]
                        ),
                        timeoutSeconds: promptTimeoutSeconds,
                        didSend: { requestID in
                            // The prompt is pending insertion from here. A cancel
                            // that arrived while it was being sent reaches the
                            // Runtime now, after the request it cancels.
                            if await activeTurn.promptSent(requestID) {
                                try? await connection.cancelRequest(requestId: requestID)
                            }
                        }
                    )
                }
                response = try await withTaskCancellationHandler {
                    try await promptTask.value
                } onCancel: {
                    Task { @MainActor [weak self] in await self?.cancelActiveTurn(activeTurn) }
                }
            } catch {
                activeTurn.endPermissionRequests()
                updateRouter.endTurn(sessionID: sessionID)
                // Only a local pre-dispatch failure or a JSON-RPC refusal
                // proves non-insertion. A lost or malformed response leaves
                // work outstanding even if storing an earlier update failed.
                let pendingConfiguration = error is ACPProcessStdioTransport.ConfigurationPending
                if !pendingConfiguration, !(error is AscendantBackendError), !Self.isRefusal(error) {
                    let failure = AscendantBackendLifecycleFailure(
                        code: "acpTransportUnusable",
                        message: "The ACP Runtime did not return a usable response to session/prompt."
                    )
                    lifecycleFailure = failure
                    _ = await forwardingTask.value
                    throw AscendantBackendError.insertionUnknown(failure)
                }
                if wasUnused {
                    try? await recordSessionUse(false, sessionID: sessionID, timelineID: request.timelineID)
                }
                let outcome = await forwardingTask.value
                // A sibling can retire the connection while the marker is
                // restored or forwarding drains. That cannot undo a refusal
                // confirming that cancellation prevented insertion.
                if activeTurn.isTurnCancelled,
                   case let ACPError.custom(code, _, _) = error,
                   code == ACPv2Protocol.ErrorCode.requestCancelled {
                    throw AscendantBackendError.cancelled
                }
                if let failure = activeTurn.interruptionFailure {
                    throw AscendantBackendError.lifecycleUnusable(failure)
                }
                if let updateError = outcome.error { throw updateError }
                if pendingConfiguration { throw Self.refreshRequired }
                throw error
            }
#if DEBUG
            try await testAfterPromptResponse?()
#endif
            activeTurn.insertion = .inserted
            // The router closes the stream on the first idle. If the deadline
            // closes it instead, fence new prompts immediately, even while the
            // sink is still binding the message or appending an earlier update.
            let missingIdle = AscendantBackendLifecycleFailure(
                code: "acpTurnStopped",
                message: "ACP agent did not report an idle state for the Turn."
            )
            let idleTimeout = Task { @MainActor in
                try? await Task.sleep(until: deadline, clock: .continuous)
                guard !Task.isCancelled, updateRouter.endTurn(sessionID: sessionID) else { return }
                activeTurn.interruptionFailure = missingIdle
                lifecycleFailure = missingIdle
            }
            await updates.bindMessage(response.messageId)
            // Insertion won a race with $/cancel_request (ADR 0019 section 5).
            if activeTurn.isTurnCancelled { await sendSessionCancel(for: activeTurn) }
            let outcome = await forwardingTask.value
            idleTimeout.cancel()
            guard outcome.idleReported else {
                if let failure = activeTurn.interruptionFailure {
                    throw AscendantBackendError.lifecycleUnusable(failure)
                }
                lifecycleFailure = missingIdle
                throw AscendantBackendError.lifecycleUnusable(missingIdle)
            }
            // A requested cancellation cannot override the Runtime's stop reason.
            if let streamError = outcome.error { throw streamError }
            if let stopReason = outcome.stopReason {
                if stopReason == .cancelled { throw AscendantBackendError.cancelled }
                if stopReason != .endTurn {
                    let message = "ACP agent stopped the Turn with reason '\(stopReason.wireValue)'."
                    throw AscendantBackendError.terminal(.init(code: "acpTurnStopped", message: message))
                }
            }
            // An idle without a stop reason ends the Turn `endedUnspecified`,
            // which is neither success nor failure (ADR 0019 section 2). The
            // completion carries that reason code so the ledger, the journal,
            // and the client record the Turn as unspecified.
            try await updates.append(.init(
                kind: .completion,
                terminal: true,
                reasonCode: outcome.stopReason == nil ? TurnTerminalOutcome.endedUnspecified.rawValue : nil
            ))
            return outcome.text
        } catch let error as AscendantBackendError {
            throw error
        } catch {
            throw map(error, context: "ACP Turn failed")
        }
    }

    /// Stops all work. Retirement of a failed Runtime interrupts its other
    /// Turns without attributing a cancellation request to their callers.
    public func cancel() async {
        if lifecycleFailure != nil {
            interruptActiveTurns(.init(
                code: "acpRuntimeRetired",
                message: "ACP Runtime \(identity.id) was retired before the Turn settled."
            ))
        } else {
            for turn in activeTurns.values {
                turn.cancelTurn()
                updateRouter.cancelTurn(sessionID: turn.sessionID)
            }
        }
        // Backend-wide cancellation must actually reach every live ACP session:
        // marking the turn alone leaves the agent running until its own deadline
        // (GNO-PLAT-060 conformance, #452). Retirement does not wait for a
        // pending prompt to be answered, so it sends `session/cancel` as well.
        let connection = self.connection
        for activeTurn in activeTurns.values {
            if let connection {
                if case let .pending(requestID) = activeTurn.insertion {
                    try? await connection.cancelRequest(requestId: requestID)
                }
                try? await connection.sendNotification(
                    method: ACPv2Protocol.AgentMethod.sessionCancel,
                    params: ACPCancelSessionNotification(sessionId: activeTurn.sessionID)
                )
            }
        }
    }

    /// Cancels only the matching Timeline Turn, as ADR 0019 section 5 orders.
    ///
    /// - Before dispatch, nothing is sent: the Turn sends no prompt.
    /// - While the prompt is pending insertion, `$/cancel_request` names it. The
    ///   prompt's answer decides what follows: `-32800` ends the Turn cancelled,
    ///   and a success is followed by `session/cancel`.
    /// - After insertion, `session/cancel`.
    public func cancelTurn(timelineID: UUID, clientTurnID: String) async {
        guard let canonicalClientTurnID = try? GnosticWirePayload.canonicalClientTurnID(clientTurnID) else { return }
        guard let activeTurn = activeTurns[timelineID],
              activeTurn.clientTurnID == canonicalClientTurnID else { return }
        await cancelActiveTurn(activeTurn)
    }

    /// Cancels one Turn once. Cancelling the Turn's task reaches this too, so a
    /// repeated cancel sends nothing more.
    ///
    /// The Runtime gets ``cancellationSettleSeconds`` to settle the Turn, in up
    /// to two bounds that each start when Gnostic sends something the Runtime
    /// can answer. The first starts here and bounds the answer to a pending
    /// prompt. The second starts when `session/cancel` is sent and bounds the
    /// `idle` that follows. A cancel that finds the prompt inserted starts only
    /// the second bound. The Turn therefore ends within twice
    /// ``cancellationSettleSeconds`` of the cancel, plus the time to send
    /// `session/cancel`.
    private func cancelActiveTurn(_ activeTurn: ACPActiveTurn) async {
        guard let insertion = activeTurn.beginCancellation() else { return }
        updateRouter.cancelTurn(sessionID: activeTurn.sessionID)
        startCancellationBound(for: activeTurn)
        guard let connection else { return }
        switch insertion {
        case .notDispatched:
            break
        case let .pending(requestID):
            try? await connection.cancelRequest(requestId: requestID)
        case .inserted:
            await sendSessionCancel(for: activeTurn)
        }
    }

    /// Starts a cancellation bound of ``cancellationSettleSeconds``, replacing
    /// the one that is running.
    private func startCancellationBound(for activeTurn: ACPActiveTurn) {
        activeTurn.cancellationDeadline?.cancel()
        let settleSeconds = cancellationSettleSeconds
        activeTurn.cancellationDeadline = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(settleSeconds))
            guard !Task.isCancelled else { return }
            await self?.expireCancellation(of: activeTurn)
        }
    }

    private func sendSessionCancel(for activeTurn: ACPActiveTurn) async {
        guard activeTurn.claimSessionCancel() else { return }
        // The Runtime has the full bound to idle, counted from this cancel
        // rather than from the earlier one it may already have outlasted.
        if !activeTurn.isFinished { startCancellationBound(for: activeTurn) }
        guard let connection else { return }
        try? await connection.sendNotification(
            method: ACPv2Protocol.AgentMethod.sessionCancel,
            params: ACPCancelSessionNotification(sessionId: activeTurn.sessionID)
        )
    }

    /// Ends a cancelled Turn that the Runtime did not settle in time.
    ///
    /// - A prompt whose answer is still missing leaves insertion unknown: the
    ///   wait ends as a timeout, which the Turn records as `insertionUnknown`.
    /// - A prompt whose answer reached the protocol layer in the meantime is no
    ///   longer abandoned. The Turn is about to record insertion and send
    ///   `session/cancel`, so it gets the second bound, which also covers a
    ///   Turn that never gets that far.
    /// - An inserted prompt whose Turn never reported `idle` ends with a
    ///   lifecycle failure. The Runtime may still be working, and a later Turn
    ///   must not start beside that work, so the failure retires the backend.
    ///   Gnostic does not record the Turn `cancelled`, because the Runtime did
    ///   not confirm it (ADR 0021).
    private func expireCancellation(of activeTurn: ACPActiveTurn) async {
        guard !activeTurn.isFinished else { return }
        let insertion = activeTurn.insertion
        if case let .pending(requestID) = insertion,
           await connection?.abandonRequest(id: requestID, error: ACPTransportError.timeout) == true {
            return
        }
        // The Turn may have sent `session/cancel` during that wait, which starts
        // a fresh bound and cancels this one.
        guard !Task.isCancelled, !activeTurn.isFinished else { return }
        // The prompt was answered, but `session/cancel` has not gone out. Its
        // bound starts when it does, so this one is extended at most once.
        switch insertion {
        case .notDispatched:
            break
        case .pending, .inserted:
            if activeTurn.extendBoundForSessionCancel() {
                startCancellationBound(for: activeTurn)
                return
            }
        }
        let failure = AscendantBackendLifecycleFailure(
            code: "acpCancellationUnconfirmed",
            message: "The ACP Runtime did not settle a cancelled Turn within \(Int(cancellationSettleSeconds)) seconds."
        )
        // Idle can be queued behind a suspended sink before this bound.
        guard updateRouter.endTurn(sessionID: activeTurn.sessionID) else { return }
        activeTurn.interruptionFailure = failure
        lifecycleFailure = failure
    }

    /// Records that the Runtime's transport stopped, and ends the active Turns.
    ///
    /// No `idle` can arrive for them any more. The transport enqueued every
    /// update it read before it reported the failure, so a Turn still gets those,
    /// and an `idle` among them ends it as usual.
    private func transportDidFail() {
        let failure = AscendantBackendLifecycleFailure(
            code: "acpTransportUnusable",
            message: "The ACP process transport stopped unexpectedly."
        )
        guard !isShuttingDown else { return }
        lifecycleFailure = failure
        interruptActiveTurns(failure)
    }

    /// Finish all streams before teardown can send a cleanup cancellation.
    /// An idle already queued still reaches the Turn, as on transport loss.
    private func interruptActiveTurns(_ failure: AscendantBackendLifecycleFailure) {
        for turn in activeTurns.values where turn.interruptionFailure == nil {
            turn.interruptionFailure = failure
            turn.endPermissionRequests()
            updateRouter.endTurn(sessionID: turn.sessionID)
        }
    }

    /// Closes the ACP transport and terminates the child process.
    public func shutdown() async {
        if let shutdownTask {
            await shutdownTask.value
            return
        }
        guard !isShuttingDown else { return }
        isShuttingDown = true
        // Take ownership before yielding. Rollback can clear the published
        // startup state as soon as the pending connection is cancelled.
        let pendingConnection = connectionTask
        let teardown = processTeardown
        pendingConnection?.cancel()
        let task = Task { await finishShutdown(pendingConnection: pendingConnection, teardown: teardown) }
        shutdownTask = task
        await task.value
        shutdownTask = nil
    }

    private func finishShutdown(
        pendingConnection: Task<ACPProtocolLayer, Error>?,
        teardown: RuntimeProcessTeardown?
    ) async {
        await cancel()
        if let teardown { await stopProcess(teardown) }
        // Initialization can still be waiting for a response when a writer
        // holds stdout open. Close the connection before joining startup.
        await connection?.close()
        if let pendingConnection { _ = await pendingConnection.result }
        connectionTask = nil
        connectionTaskID = nil
        connection = nil
        await transport?.close()
        transport = nil
        // The closed connection can report no `idle`, so nothing else ends these
        // Turns.
        for activeTurn in activeTurns.values { updateRouter.endTurn(sessionID: activeTurn.sessionID) }
        for gateway in workspaceGateways.values { await gateway.stop() }
        workspaceGateways.removeAll()
        process = nil
        processGroupID = nil
        processTeardown = nil
        await stopStderrDrain()
        sessionCapabilities = nil
        runtimeInstanceObject = nil
        lifecycleFailure = nil
        activeSessionIDs.removeAll()
        sessionConfigurations.removeAll()
        observedUnusedOptions.removeAll()
        unconfirmedToolRefreshes.removeAll()
        retryableUnusedResumes.removeAll()
    }

    private var workingDirectory: String {
        launchSpec.workingDirectory ?? FileManager.default.currentDirectoryPath
    }

    private func requireConnection() async throws -> ACPProtocolLayer {
        if let lifecycleFailure { throw AscendantBackendError.lifecycleUnusable(lifecycleFailure) }
        guard !isShuttingDown else {
            throw AscendantBackendError.lifecycleUnusable(.init(
                code: "acpBackendShuttingDown",
                message: "The ACP backend is shutting down."
            ))
        }
        if let connectionTask { return try await connectionTask.value }
        if let connection { return connection }
        let taskID = UUID()
        let task = Task { @MainActor in try await establishConnection() }
        connectionTaskID = taskID
        connectionTask = task
        do {
            let established = try await task.value
            if connectionTaskID == taskID {
                connectionTask = nil
                connectionTaskID = nil
            }
            return established
        } catch {
            if connectionTaskID == taskID {
                connectionTask = nil
                connectionTaskID = nil
            }
            throw error
        }
    }

    private func establishConnection() async throws -> ACPProtocolLayer {
        let child = Process()
        let input = Pipe()
        child.arguments = launchSpec.arguments
        child.currentDirectoryURL = URL(fileURLWithPath: workingDirectory, isDirectory: true)
        child.environment = Self.childEnvironment(from: launchSpec)
        child.standardInput = input
        var connection: ACPProtocolLayer?
        var connectionStage = "resolve configured agent executable"
        do {
            try Task.checkCancellation()
            let agentExecutable = try resolvedExecutableURL(command: launchSpec.command, environment: child.environment ?? [:])
            // Perl sets a dedicated process group before exec so shutdown can signal all descendants.
            child.executableURL = URL(fileURLWithPath: Self.processGroupLauncherPath)
            child.arguments = [
                "-MPOSIX",
                "-e",
                "setpgid(0, 0) or die; $SIG{INT} = 'DEFAULT'; $SIG{TERM} = 'DEFAULT'; my $program = shift; exec {$program} $program, @ARGV or die;",
                agentExecutable.path,
            ] + launchSpec.arguments
            connectionStage = "allocate ACP Runtime output pipes"
            let (output, errorOutput) = try makeRuntimeOutputPipes()
            let stderr = try ACPProcessPipe(errorOutput.fileHandleForReading)
            child.standardOutput = output
            child.standardError = errorOutput
            connectionStage = "start agent through the Perl process-group launcher"
            try child.run()
            // The launcher creates a dedicated process group whose ID is its PID.
            // Keep the ID independently of Process.isRunning; descendants can
            // outlive the leader and still belong to this group.
            processGroupID = child.processIdentifier
            processTeardown = RuntimeProcessTeardown(process: child, processGroupID: processGroupID)
            try? input.fileHandleForReading.close()
            try? output.fileHandleForWriting.close()
            try? errorOutput.fileHandleForWriting.close()
            process = child
            stderrDrainTask = Task.detached(
                executorPreference: BlockingIOTaskExecutor(label: "me.atkn.gnostic.acp.stderr")
            ) { [secrets = launchSpec.secretEnvironmentValues, diagnosticOutput] in
                defer { stderr.close() }
                Self.drainStderr(stderr, redacting: secrets, output: diagnosticOutput)
            }
            let processTransport = ACPProcessStdioTransport(
                input: output.fileHandleForReading,
                output: input.fileHandleForWriting,
                checkPrompt: { [weak self] id in
                    // First use and protocol dispatch both suspend. Recheck
                    // in the same actor turn that queues the prompt.
                    guard let self, let timelineID = timelineIDsBySessionID[id.sessionKey],
                          let turn = activeTurns[timelineID], turn.sessionID.utf8.elementsEqual(id.utf8) else {
                        throw AscendantBackendError.cancelled
                    }
                    try checkGeneration(turn.expectedSessionGeneration, for: timelineID)
                    return turn.expectedSessionGeneration != nil
                },
                checkResume: { [weak self] id, requestID in
                    guard let self, !isShuttingDown, lifecycleFailure == nil,
                          let timelineID = timelineIDsBySessionID[id.sessionKey],
                          sessionIDs[timelineID]?.sessionKey == id.sessionKey,
                          configOrder.isPending(requestID, on: timelineID),
                          let attempt = resumingOptions[timelineID] else { throw Self.resumeUnknown }
                    attempt.requestID = requestID
                    guard attempt.retry else { return nil }
                    // The reader can learn about the original attempt after
                    // retry selection. Consume eligibility only at enqueue.
                    guard attempt.snapshot == nil, let previous = retryableUnusedResumes[timelineID] else {
                        throw Self.resumeUnknown
                    }
                    return previous
                },
                resumeEnqueued: { [weak self] id in
                    // A refusal before queue admission leaves the previous
                    // attempt eligible to receive its own late reply.
                    guard let self, let timelineID = timelineIDsBySessionID[id.sessionKey] else { return }
                    retryableUnusedResumes.removeValue(forKey: timelineID)
                },
                checkSetter: { [weak self] id, requestID in
                    // Live updates can change the available choices even
                    // while this setter owns the Session setup lock.
                    guard let self, !isShuttingDown, lifecycleFailure == nil,
                          let timelineID = timelineIDsBySessionID[id.sessionKey], sessionIDs[timelineID]?.sessionKey == id.sessionKey,
                          timelineRegistry.contains(id: timelineID), activeSessionIDs.contains(timelineID),
                          let setter = configOrder.setter(for: requestID, on: timelineID),
                          let configuration = sessionConfigurations[timelineID] else {
                        throw SetterRefusal(reason: .unavailable)
                    }
                    do {
                        _ = try configuration.request(sessionID: id, change: setter.change)
                        return setter.admission
                    } catch let reason as SessionConfigError {
                        throw SetterRefusal(reason: reason)
                    }
                },
                onDiscardedResponse: { [weak self, configOrder] id in
                    let pending = configOrder.received(id)
                    try await self?.receiveResumeEvidence(id)
                    return pending
                },
                onPromptWritten: { [updateRouter] id, requestID, sequence in
                    updateRouter.promptWritten(sessionID: id, requestID: requestID, sequence: sequence)
                },
                onResponse: { [weak self, configOrder] response, writes in
                    configOrder.received(response.id)
                    guard let self else { return }
                    if response.carriesResumeOptions { try await self.receiveResumeEvidence(response.id) }
                    await self.updateRouter.received(response, through: writes)
#if DEBUG
                    await self.testReplyReceived?()
                    if response.error != nil { await self.testRefusalRouted?() }
#endif
                },
                onSessionUpdate: { [weak self] sessionID, update, writes in
                    try await self?.receiveSessionUpdate(sessionID: sessionID, update: update, through: writes)
                },
                onSkippedConfiguration: { [weak self] sessionID in
                    _ = try await self?.recordRawSessionUpdate(sessionID: sessionID, update: nil, turn: nil)
                },
                onFailure: { [weak self] in
                    Task { @MainActor [weak self] in self?.transportDidFail() }
                },
                onDiagnostic: { [diagnosticOutput] in diagnosticOutput.warn($0, component: "acp.transport") }
            )
            let protocolConnection = ACPProtocolLayer(transport: processTransport, defaultTimeoutSeconds: protocolTimeoutSeconds)
            connection = protocolConnection
            self.transport = processTransport
            self.connection = protocolConnection
            await protocolConnection.onRequest(method: ACPv2Protocol.ClientMethod.sessionRequestPermission) { [weak self] request in
                guard let self else {
                    let outcome = ACPRequestPermissionResponse(outcome: .cancelled)
                    let data = try JSONEncoder().encode(outcome)
                    let val = try JSONDecoder().decode(ACPValue.self, from: data)
                    return ACPJSONRPCResponse(id: request.id, result: val)
                }
                return try await self.handlePermissionRequest(request)
            }
            connectionStage = "start ACP transport"
            try Task.checkCancellation()
            try await protocolConnection.start()
            let initialize = ACPInitializeRequest(
                protocolVersion: ACPv2Protocol.protocolVersion,
                info: ACPImplementation(name: "Gnostic", version: GnosticRelease.version),
                capabilities: ACPClientCapabilities()
            )
            connectionStage = "initialize ACP agent"
            let response = try await protocolConnection.initialize(request: initialize)
            try Task.checkCancellation()
            guard response.protocolVersion == ACPv2Protocol.protocolVersion else {
                let failure = AscendantBackendLifecycleFailure(
                    code: "acpProtocolVersionMismatch",
                    message: "The ACP Runtime negotiated protocol version \(response.protocolVersion); Gnostic requires version \(ACPv2Protocol.protocolVersion)."
                )
                lifecycleFailure = failure
                throw AscendantBackendError.lifecycleUnusable(failure)
            }
            sessionCapabilities = response.capabilities?.session
            runtimeNeedsCloseToReplaceServers = Self.runtimesNeedingCloseToReplaceServers.contains(response.info.name)
            runtimeInstanceObject = GnosticRuntimeInstanceObject(
                id: identity.id,
                name: launchSpec.displayName ?? response.info.name,
                kind: "local-command",
                version: response.info.version,
                launchFingerprint: launchSpec.launchFingerprint,
                health: .healthy,
                rawCapabilities: (response.rawCapabilities ?? [:]).mapValues(GnosticJSONValue.init(acp:))
            )
            return protocolConnection
        } catch {
            let failure: AscendantBackendError
            if connectionStage == "initialize ACP agent", Self.isProtocolVersionNegotiationFailure(error) {
                let lifecycle = AscendantBackendLifecycleFailure(
                    code: "acpProtocolVersionMismatch",
                    message: "The ACP Runtime refused Gnostic's required protocol version \(ACPv2Protocol.protocolVersion)."
                )
                lifecycleFailure = lifecycle
                failure = .lifecycleUnusable(lifecycle)
            } else if !child.isRunning {
                let lifecycle = AscendantBackendLifecycleFailure(
                    code: "acpTransportUnusable",
                    message: "Could not connect to the configured ACP agent process while attempting to \(connectionStage)."
                )
                lifecycleFailure = lifecycle
                failure = .lifecycleUnusable(lifecycle)
            } else {
                failure = map(error, context: "Could not initialize the ACP agent")
            }
            if let processTeardown, !isShuttingDown {
                await stopProcess(processTeardown)
            }
            await connection?.close()
            self.connection = nil
            self.transport = nil
            process = nil
            processGroupID = nil
            processTeardown = nil
            await stopStderrDrain()
            throw failure
        }
    }

    /// Runs an operation that opens, replaces or retires the Session of a
    /// Timeline, after the one that runs already. Two at the same time could
    /// replace a Session that received a prompt (#851).
    ///
    /// A caller that is cancelled before its operation starts does not run it.
    /// Cancelling the caller later does not cancel the operation. A lost answer to
    /// `session/new`, `session/resume` or `session/close` would leave the state of
    /// the Session unknown, and an ambiguous Session blocks the Timeline. The
    /// protocol timeout bounds the wait.
    private func withSessionSetup<Value: Sendable>(
        of timelineID: UUID, _ operation: @escaping @MainActor () async throws -> Value
    ) async throws -> Value {
        while let running = sessionSetups[timelineID] { await running.value }
        guard !Task.isCancelled else { throw AscendantBackendError.cancelled }
        let setup = Task {
            // Before a waiting operation continues, so that it finds no entry.
            defer { sessionSetups.removeValue(forKey: timelineID) }
            return try await operation()
        }
        sessionSetups[timelineID] = Task { _ = await setup.result }
        return try await setup.value
    }

    /// A read can open the Session before the first prompt, but changing an
    /// option never opens, resumes or replaces a Session on the caller's behalf.
    package func sessionConfig(
        timelineID: UUID, change: SessionConfigChange?, existingOnly: Bool = false
    ) async throws -> SessionConfigObservation {
        do {
            return try await withSessionSetup(of: timelineID) { [self] in
                let connection = try await requireConnection()
                guard timelineRegistry.contains(id: timelineID) else { throw SessionConfigError.unavailable }
                guard pendingConfigSetups[timelineID] == nil else { throw SessionConfigError.outcomeUnknown }
                // Check inside the serialized setup, after any competing open.
                // A second editor may have read the provisional registry entry
                // before the first editor received the Runtime's refusal.
                if existingOnly && sessionIDs[timelineID] == nil { throw SessionConfigError.unavailable }
                if let change {
                    // Check before selecting the current options. A notification
                    // can arrive while we await the journal's status.
                    let admission = try await timelineJournalRecorder?.writeAdmission(for: timelineID)
                    if admission?.isWritable == false { throw SessionConfigError.unavailable }
                    guard activeTurns[timelineID] == nil else { throw SessionConfigError.busy }
                    guard !isShuttingDown, lifecycleFailure == nil,
                          activeSessionIDs.contains(timelineID), let sessionID = sessionIDs[timelineID],
                          let configuration = sessionConfigurations[timelineID] else { throw SessionConfigError.unavailable }
                    let request = try configuration.request(sessionID: sessionID, change: change)
#if DEBUG
                    try await testBeforeConfigDispatch?()
#endif
                    defer { finishConfigurationRequest(for: timelineID) }
                    do {
                        let (response, position): (ACPSetConfigResponse, UInt64) = try await configurationRequest(
                            ACPv2Protocol.AgentMethod.sessionSetConfigOption, request, for: timelineID, using: connection,
                            setter: .init(change: change, admission: admission)
                        )
                        try await confirmConfiguration(
                            response.configOptions, for: timelineID, at: position, setterAfter: configuration.position
                        )
                    } catch is ACPProcessStdioTransport.ConfigurationPending {
                        throw SessionConfigError.unavailable
                    } catch let refusal as SetterRefusal {
                        throw refusal.reason
                    } catch let ACPError.custom(code, _, _) {
                        // A Runtime can echo even a freshly issued gateway token.
                        throw SessionConfigError.rejected(code: code)
                    } catch {
                        await invalidateUnconfirmedOptions(for: timelineID, sessionID: sessionID)
                        throw SessionConfigError.outcomeUnknown
                    }
                } else if !activeSessionIDs.contains(timelineID) {
                    _ = try await requireSession(
                        for: timelineID, connection: connection, configuring: true, existingOnly: existingOnly
                    )
                } else if sessionConfigurations[timelineID]?.needsRefresh == true {
                    // An explicit editor resume can refresh an unconfirmed
                    // selection. Never replay the setter or replace the Session.
                    guard activeTurns[timelineID] == nil else { throw SessionConfigError.busy }
                    guard sessionCapabilities?.supportsResume == true, let id = sessionIDs[timelineID],
                          let cwd = sessionCwds[timelineID] else { throw SessionConfigError.unavailable }
                    let request = ACPResumeSessionRequest(sessionId: id, cwd: cwd, mcpServers: try mcpServers(for: timelineID))
                    try await resumeSession(request, for: timelineID, using: connection, configuring: true)
                } else if !existingOnly, runtimeNeedsCloseToReplaceServers, unusedSessionTimelineIDs.contains(timelineID),
                          activeTurns[timelineID] == nil {
                    // Only the explicit configuration read may replace the
                    // Session whose choices an editor already saw.
                    _ = try await requireSession(for: timelineID, connection: connection, configuring: true)
                }
                guard !isShuttingDown, lifecycleFailure == nil, activeSessionIDs.contains(timelineID),
                      timelineRegistry.contains(id: timelineID), let configuration = sessionConfigurations[timelineID] else {
                    throw SessionConfigError.unavailable
                }
                let observation = try observation(of: configuration, for: timelineID)
                if unusedSessionTimelineIDs.contains(timelineID), observation.options?.isEmpty == false {
                    observedUnusedOptions.insert(timelineID)
                }
                return observation
            }
        } catch let error as SessionConfigError {
            throw error
        } catch {
            throw map(error, context: "Configuring the ACP Session")
        }
    }

    private func configuration(
        _ options: [ACPValue]?, for timelineID: UUID, at position: UInt64,
        meta: [String: ACPValue]? = nil, generation: UUID? = nil
    ) -> ACPSessionConfiguration {
        ACPSessionConfiguration(
            options, position: position, generation: generation ?? sessionConfigurations[timelineID]?.generation ?? UUID(), meta: meta
        ) { text in
            launchSpec.secretEnvironmentValues.contains { !$0.isEmpty && text.contains($0) }
                || workspaceGateways.values.contains { $0.containsCredential(in: text) }
        }
    }

    private func observation(
        of configuration: ACPSessionConfiguration, for timelineID: UUID
    ) throws -> SessionConfigObservation {
        var value = try configuration.observation()
        let generation = configuration.generation
        value.isCurrent = { [weak self] in
            guard let self, lifecycleFailure == nil, !isShuttingDown else { return false }
            if updatingAfterClear.contains(timelineID) {
                return false
            }
            return pendingConfigSetups[timelineID] == nil && sessionConfigurations[timelineID]?.generation == generation
        }
        return value
    }

    private func acceptConfiguration(
        _ configuration: ACPSessionConfiguration, for timelineID: UUID, publish: Bool = false
    ) {
        guard !isShuttingDown, configuration.position > (sessionConfigurations[timelineID]?.position ?? 0) else { return }
        // Rejected payloads carry no publishable choices. Invalidate pages
        // and queued editor replies without retiring the Runtime Session.
        if configuration.needsRefresh, sessionConfigurations[timelineID]?.needsRefresh == false {
            retireConfiguration(for: timelineID)
        }
        sessionConfigurations[timelineID] = configuration
        if publish, let value = try? observation(of: configuration, for: timelineID) {
            sessionConfigUpdated?(timelineID, value)
        }
    }

    private func confirmConfiguration(
        _ options: [ACPValue]?, for timelineID: UUID, at position: UInt64, setterAfter: UInt64? = nil
    ) async throws {
        guard let id = sessionIDs[timelineID], let cwd = sessionCwds[timelineID] else { throw SessionConfigError.unavailable }
        let resume = resumingOptions[timelineID]
        let early = options == nil ? resume?.snapshot : nil
        // After restart the first update establishes the generation for
        // this resume. Its confirming reply belongs to that same generation.
        var confirmed = early ?? configuration(
            options, for: timelineID, at: position, generation: resume?.snapshot?.generation
        )
        if let update = resume?.snapshot, options != nil {
            confirmed.preserveMetadata(from: update)
        } else if let setterAfter, let update = sessionConfigurations[timelineID],
                  update.position > setterAfter, update.position < position {
            // The setter reply can beat the notification pages to stdout.
            // Carry only matching metadata observed during this request.
            confirmed.preserveMetadata(from: update)
        }
        let supplied = options != nil || early != nil
        if sessionStates[timelineID] == .ambiguous || pendingConfigSetups[timelineID] != nil || supplied {
            let values = early != nil ? resume?.values :
                (confirmed.needsRefresh ? nil : options.flatMap(TimelineJournalSessionProjection.values(in:)))
            // An omitted field preserves prior knowledge. An explicit but
            // unusable snapshot invalidates it, even when replayed later.
            let recorder = supplied && values == nil
                ? timelineJournalRecorder?.withSessionOptions(.unavailable) : timelineJournalRecorder
            try await recorder?.appendSessionTransition(
                timelineID: timelineID, sessionID: id, runtimeInstanceID: identity.id, state: .live,
                projectKind: sessionProjectKinds[timelineID], cwd: cwd, unused: unusedSessionTimelineIDs.contains(timelineID),
                effectiveOptions: values
            )
            sessionStates[timelineID] = .live
            pendingConfigSetups[timelineID] = nil
        }
        // Resume may report the options only through a notification. An
        // omitted field carries no new choices, while an explicit [] does.
        // A successful empty refresh also ends uncertainty about the
        // resume itself. The Runtime may send the choices after its reply.
        if supplied || sessionConfigurations[timelineID]?.needsRefresh != false {
            // A Workspace refresh has no editor response of its own.
            // Publish the confirmed choices to any existing listeners.
            acceptConfiguration(confirmed, for: timelineID, publish: resume != nil && supplied)
        }
    }

    private func markConfigSetup(_ pending: TimelineJournalSessionSetup?, for timelineID: UUID) async throws {
        try await timelineJournalRecorder?.recordSessionSetup(pending, for: timelineID)
        pendingConfigSetups[timelineID] = pending
    }

    /// Never clear an existing hold and then write it back. A crash
    /// between those two records would make an uncertain request retryable.
    private func clearIfQuiet(_ id: UUID) async throws -> Bool {
        let clear = ACPSetupClear()
        setupClears[id] = clear
        defer {
            setupClears[id] = nil
            waitingForClear.removeValue(forKey: id)?.resume()
        }
#if DEBUG
        try await testDuringSetupClear?()
#endif
        let cleared: Bool
        if let recorder = timelineJournalRecorder {
            cleared = try await recorder.clearSessionSetup(for: id, ifCurrent: clear.admit)
        } else {
            cleared = clear.admit()
        }
        if cleared { pendingConfigSetups[id] = nil }
        return cleared
    }

    // The single reader either prevents the journal append or processes
    // the next frame after it. Never add a frame to an already sealed drain.
    private func orderBeforeClearOrWait(_ id: UUID) async {
        if let clear = setupClears[id], !clear.interrupt() {
            await withCheckedContinuation { waitingForClear[id] = $0 }
        }
    }

    private func receiveResumeEvidence(_ requestID: ACPRequestId) async throws {
        // A response can outlive its protocol waiter. Only the most recent
        // retryable attempt per bound Timeline needs correlation.
        if let (id, attempt) = resumingOptions.first(where: { $0.value.requestID == requestID }) {
            attempt.receivedOptions = true
            await orderBeforeClearOrWait(id)
        }
        guard let id = retryableUnusedResumes.first(where: { $0.value == requestID })?.key else { return }
        try await endUnusedRetry(id)
    }

    private func endUnusedRetry(_ id: UUID) async throws {
        guard retryableUnusedResumes.removeValue(forKey: id) != nil else { return }
        pendingConfigSetups[id] = .resume
        try await timelineJournalRecorder?.recordSessionSetup(.resume, for: id)
    }

    /// A refusal before enqueue is distinct from a failure to confirm a write.
    private struct SetterRefusal: Error {
        let reason: SessionConfigError
    }

    private func configurationRequest<Request: Encodable & Sendable, Response: Decodable & Sendable>(
        _ method: String, _ request: Request, for timelineID: UUID, using connection: ACPProtocolLayer,
        setter: ACPConfigOrder.Setter? = nil
    ) async throws -> (Response, UInt64) {
        let response: Response = try await connection.sendOrderedRequest(
            method: method, params: request,
            willSend: { [configOrder] in configOrder.begin($0, for: timelineID, setter: setter) }
        )
#if DEBUG
        try await testAfterConfigResponse?()
#endif
        guard let position = configOrder.responsePosition(for: timelineID) else { throw SessionConfigError.outcomeUnknown }
        return (response, position)
    }

    /// Invalidate before releasing the next update waiting behind this reply.
    private func invalidateUnconfirmedOptions(for timelineID: UUID, sessionID: String) async {
        let position = configOrder.responsePosition(for: timelineID) ?? configOrder.notification()
        acceptConfiguration(.init(uncertainAt: position), for: timelineID)
        do {
            try await timelineJournalRecorder?.discardSessionOptions(
                timelineID: timelineID, sessionID: sessionID
            )
        } catch {
            // Quarantine can prevent this write too. It cannot
            // make an uncertain operation a definite refusal.
            diagnosticOutput.warn(
                "Could not record unavailable Session choices for Timeline \(timelineID.uuidString).",
                component: "acp.backend"
            )
        }
    }

    private func finishConfigurationRequest(for timelineID: UUID) {
        configOrder.finish(timelineID)
        waitingConfigUpdate.removeValue(forKey: timelineID)?.resume()
    }

    private func resumeSession(
        _ request: ACPResumeSessionRequest, for timelineID: UUID, using connection: ACPProtocolLayer,
        configuring: Bool = false, allowUnusedRetry: Bool = false
    ) async throws {
        let retrying = retryableUnusedResumes[timelineID] != nil
        if configuring { try await markConfigSetup(.resume, for: timelineID) }
        let attempt = ResumeOptions()
        attempt.retry = retrying
        resumingOptions[timelineID] = attempt
        defer {
            resumingOptions[timelineID] = nil
            finishConfigurationRequest(for: timelineID)
        }
        do {
#if DEBUG
            if retrying { try await testBeforeConfigDispatch?() }
#endif
            let (response, position): (ACPResumeSessionResponse, UInt64) = try await configurationRequest(
                ACPv2Protocol.AgentMethod.sessionResume, request, for: timelineID, using: connection
            )
            try await confirmConfiguration(response.configOptions, for: timelineID, at: position)
        } catch ACPTransportError.timeout where allowUnusedRetry {
            let timeline = try await timelineJournalRecorder?.timelineProjection(for: timelineID)
#if DEBUG
            try await testBeforeResumeClear?()
#endif
            guard let requestID = attempt.requestID, !attempt.receivedOptions, attempt.snapshot == nil,
                  timeline?.latestSession?.hasConfigurationEvidence != true,
                  try await clearIfQuiet(timelineID) else { throw Self.resumeUnknown }
            retryableUnusedResumes[timelineID] = requestID
            throw ACPTransportError.timeout
        } catch {
            if Self.isRefusal(error) {
                if configuring { try await markConfigSetup(nil, for: timelineID) }
            } else if activeSessionIDs.contains(timelineID),
                      resumingOptions[timelineID]?.snapshot != nil || sessionConfigurations[timelineID]?.hasNoOptions == false {
                // A timed-out refresh can have changed the Runtime even if
                // no response arrived. Retire the editor's generation before
                // a fallback with the old Workspace tools can admit a prompt.
                await invalidateUnconfirmedOptions(for: timelineID, sessionID: request.sessionId)
            }
            throw error
        }
    }

    /// Returns the Session to prompt or configure. Runs inside the Timeline's Session setup.
    private func requireSession(
        for timelineID: UUID, connection: ACPProtocolLayer, configuring: Bool = false, existingOnly: Bool = false
    ) async throws -> String {
        // An unconfirmed replacement can still have a previous, unused
        // Session ID. Its presence cannot justify repeating session/new.
        if pendingConfigSetups[timelineID] == .open {
            throw AscendantBackendError.terminal(.init(
                code: "acpSessionOpenUnknown", message: "The Runtime did not confirm creation of the Session."
            ))
        }
        // The Turn path shares the configuration hold. Otherwise a prompt
        // after restart could repeat a resume whose reply never arrived.
        if pendingConfigSetups[timelineID] == .resume { throw Self.resumeUnknown }
        if sessionStates[timelineID] == .ambiguous {
            throw AscendantBackendError.terminal(.init(
                code: "acpSessionRecoveryAmbiguous",
                message: "The ACP Runtime could not confirm whether the previous Session survived. This Timeline is blocked to avoid losing or duplicating Runtime context."
            ))
        }
        let project = projects[timelineID] ?? .scratch
        let desired = try resolvedProject(for: timelineID, project: project)

        if let sessionID = sessionIDs[timelineID],
           sessionCwds[timelineID] == desired.cwd {
            if sessionProjectKinds[timelineID] != desired.kind || sessionStartedAt[timelineID] == nil {
                sessionProjectKinds[timelineID] = desired.kind
                sessionStartedAt[timelineID] = sessionStartedAt[timelineID] ?? Date()
                try persistSessionMap()
            }
            if activeSessionIDs.contains(timelineID) {
                return try await refreshTools(
                    for: timelineID, sessionID: sessionID, project: desired, connection: connection,
                    configuring: configuring, existingOnly: existingOnly
                )
            }
            if unusedSessionTimelineIDs.contains(timelineID) {
                return try await reopenUnusedSession(
                    sessionID, for: timelineID, project: desired, connection: connection,
                    configuring: configuring, existingOnly: existingOnly
                )
            }
            guard sessionCapabilities?.supportsResume == true else {
                throw AscendantBackendError.terminal(.init(
                    code: "acpSessionResumeUnavailable",
                    message: "The ACP agent cannot resume the session for Timeline \(timelineID.uuidString)."
                ))
            }
            let mcpServers = try mcpServers(for: timelineID)
            let resumeRequest = ACPResumeSessionRequest(
                sessionId: sessionID,
                cwd: desired.cwd,
                mcpServers: mcpServers
            )
            // Commit uncertainty before dispatch. If the Node exits after the
            // Runtime receives this request but before its response arrives,
            // recovery must not retry the operation or issue a new prompt.
            try await recordSessionState(.ambiguous, sessionID: sessionID, timelineID: timelineID, project: desired)
            do {
                try await resumeSession(resumeRequest, for: timelineID, using: connection)
            } catch {
                // ACP v2 does not define a missing-session error. No failed
                // resume response proves that the Runtime lost this Session.
                throw AscendantBackendError.terminal(.init(
                    code: "acpSessionRecoveryAmbiguous",
                    message: "The ACP Runtime could not confirm whether the previous Session survived. This Timeline is blocked to avoid losing or duplicating Runtime context."
                ))
            }
            activeSessionIDs.insert(timelineID)
            try persistSessionMap()
            return sessionID
        }

        guard !existingOnly else { throw SessionConfigError.unavailable }
        if sessionIDs[timelineID] != nil {
            try await closeAndRetireSession(for: timelineID, using: connection)
        }
        return try await createSession(for: timelineID, project: desired, using: connection, configuring: configuring)
    }

    /// Resumes a Session that accepted no prompt, or opens a new one if the
    /// Runtime refuses. Codex always refuses, because it stores a Session only
    /// after the first prompt.
    ///
    /// The Session has no context to lose or duplicate, so the journal needs no
    /// `ambiguous` before the request and no `lost` after a refusal.
    private func reopenUnusedSession(
        _ sessionID: String, for timelineID: UUID, project: ResolvedProject, connection: ACPProtocolLayer,
        configuring: Bool, existingOnly: Bool
    ) async throws -> String {
        if sessionCapabilities?.supportsResume == true {
            // The first evidence of choices can arrive during this resume.
            // Record the hold before dispatch, even for a native prompt.
            do {
                try await resumeSession(ACPResumeSessionRequest(
                    sessionId: sessionID, cwd: project.cwd, mcpServers: try mcpServers(for: timelineID)
                ), for: timelineID, using: connection, configuring: true, allowUnusedRetry: !configuring)
                activeSessionIDs.insert(timelineID)
                try persistSessionMap()
                return sessionID
            } catch ACPTransportError.timeout {
                if configuring { throw SessionConfigError.outcomeUnknown }
                throw AscendantBackendError.terminal(.init(
                    code: "acpSessionResumeTimedOut",
                    message: "The ACP Runtime did not answer the request to resume the Session in time. Send the Turn again."
                ))
            } catch let ACPError.custom(code, _, _) {
                guard !existingOnly else { throw SessionConfigError.unavailable }
                diagnosticOutput.warn(
                    "The ACP Runtime refused to resume the unused Session of Timeline \(timelineID.uuidString) (code \(code)). "
                        + "Gnostic opens a new Session. No context is lost.",
                    component: "acp.backend"
                )
            }
        }
        guard !existingOnly else { throw SessionConfigError.unavailable }
        // Without a scratch root, a failure here does not discard the Timeline's folder.
        return try await createSession(
            for: timelineID, project: ResolvedProject(kind: project.kind, cwd: project.cwd), using: connection, configuring: configuring
        )
    }

    /// Whether the Runtime answered a request with an error, so the request had no effect.
    private nonisolated static func isRefusal(_ error: any Error) -> Bool {
        if case ACPError.custom = error { return true }
        return false
    }

    /// Commits whether a prompt may have reached the Session of a Timeline.
    private func recordSessionUse(_ used: Bool, sessionID: String, timelineID: UUID) async throws {
        guard sessionIDs[timelineID]?.sessionKey == sessionID.sessionKey, let cwd = sessionCwds[timelineID] else { return }
        try await timelineJournalRecorder?.appendSessionTransition(
            timelineID: timelineID,
            sessionID: sessionID,
            runtimeInstanceID: identity.id,
            state: .live,
            projectKind: sessionProjectKinds[timelineID],
            cwd: cwd,
            unused: !used
        )
        // The Timeline can have another Session after the write.
        guard sessionIDs[timelineID]?.sessionKey == sessionID.sessionKey else { return }
        pendingConfigSetups[timelineID] = nil
        if used {
            unusedSessionTimelineIDs.remove(timelineID)
        } else {
            unusedSessionTimelineIDs.insert(timelineID)
        }
    }

    /// Runtimes that ignore the MCP servers of a `session/resume` while the
    /// Session is active, although ACP v2 says the request replaces them. They
    /// keep a closed Session, so a close before the resume is safe. Checked with
    /// `codex-acp` 2.5.0 (#753). Do not add a Runtime without checking both.
    private nonisolated static let runtimesNeedingCloseToReplaceServers: Set<String> = ["@agentclientprotocol/codex-acp"]

    /// Makes the Runtime connect to the Workspace gateway again when the tools
    /// changed after it listed them. Many Runtimes list tools only then.
    ///
    /// The Session stays live. A durable resume hold prevents recovery
    /// from repeating a request while its outcome is unknown.
    ///
    /// - Returns: The active Session to prompt.
    private func refreshTools(
        for timelineID: UUID, sessionID: String, project: ResolvedProject, connection: ACPProtocolLayer,
        configuring: Bool, existingOnly: Bool
    ) async throws -> String {
        guard sessionCapabilities?.supportsResume == true, !unconfirmedToolRefreshes.contains(timelineID),
              let gateway = workspaceGateways[timelineID], await gateway.offerChangedTools() else { return sessionID }
        let close = ACPCloseSessionRequest(sessionId: sessionID)
        do {
            if runtimeNeedsCloseToReplaceServers {
                if unusedSessionTimelineIDs.contains(timelineID) {
                    // Codex cannot resume a Session that accepted no prompt.
                    // The editor may have seen choices only in a live update.
                    // Refuse before session/new can discard that generation.
                    if existingOnly || (!configuring && observedUnusedOptions.contains(timelineID)) {
                        throw AscendantBackendError.terminal(.init(
                            code: "acpSessionRefreshRequired",
                            message: "Workspace tools changed. Resume the Session and check its options before prompting."
                        ))
                    }
                    // Keep routing the old ID through close, even after its
                    // choices retire. Refusal or ID reuse keeps the binding.
                    defer {
                        if sessionIDs[timelineID]?.sessionKey != sessionID.sessionKey, timelineIDsBySessionID[sessionID.sessionKey] == timelineID {
                            timelineIDsBySessionID.removeValue(forKey: sessionID.sessionKey)
                        }
                    }
                    let replacement = try await createSession(
                        for: timelineID, project: ResolvedProject(kind: project.kind, cwd: project.cwd),
                        using: connection, configuring: configuring, keepPreviousRouteUntilClose: true
                    )
                    if !replacement.utf8.elementsEqual(sessionID.utf8) { _ = try? await connection.closeSession(request: close) }
                    return replacement
                }
                // Codex also cannot resume a Session that saw only commands which
                // codex-acp answers itself, and does not list it. Keep that Session
                // and offer the tools again on the next Turn.
                guard try await listedSessionIDs(using: connection).contains(sessionID.sessionKey) else {
                    gateway.withdrawOffer()
                    warnToolsNotTaken(timelineID, reason: "Session not stored yet")
                    return sessionID
                }
                // Codex forgets the active Session even when it answers the close
                // with an error, and resuming an active Session is harmless.
                activeSessionIDs.remove(timelineID)
                do { _ = try await connection.closeSession(request: close) }
                catch let error as ACPError { warnToolsNotTaken(timelineID, reason: "close code \(error.toJSONRPCError().code)") }
            }
            try await resumeSession(ACPResumeSessionRequest(
                sessionId: sessionID, cwd: project.cwd, mcpServers: try mcpServers(for: timelineID)
            ), for: timelineID, using: connection, configuring: true)
            activeSessionIDs.insert(timelineID)
            return sessionID
        } catch let error as ACPError where activeSessionIDs.contains(timelineID) {
            // A Turn with the old tools is better than a refused Turn.
            warnToolsNotTaken(timelineID, reason: "code \(error.toJSONRPCError().code)")
            return sessionID
        } catch ACPTransportError.timeout where !runtimeNeedsCloseToReplaceServers {
            // Keep the old tools only when this Session has no choices.
            // A provisional update also makes the options uncertain.
            guard sessionConfigurations[timelineID]?.hasNoOptions == true else { throw Self.resumeUnknown }
            // Keep late choices provisional for this binding. Clearing the
            // durable hold allows old-tool prompts, not another refresh.
            unconfirmedToolRefreshes.insert(timelineID)
            try await markConfigSetup(nil, for: timelineID)
            warnToolsNotTaken(timelineID, reason: "timeout")
            return sessionID
        } catch {
            gateway.withdrawOffer()
            throw error
        }
    }

    private func warnToolsNotTaken(_ timelineID: UUID, reason: String) {
        diagnosticOutput.warn(
            "The ACP Runtime may not have the changed Workspace tools of Timeline \(timelineID.uuidString) (\(reason)).",
            component: "acp.backend"
        )
    }

    private func recordSessionState(
        _ state: TimelineJournalSessionState,
        sessionID: String,
        timelineID: UUID,
        project: ResolvedProject
    ) async throws {
        try await timelineJournalRecorder?.appendSessionTransition(
            timelineID: timelineID,
            sessionID: sessionID,
            runtimeInstanceID: identity.id,
            state: state,
            projectKind: project.kind,
            cwd: project.cwd
        )
        sessionStates[timelineID] = state
    }

    /// Logs once for each Session that a frame named a Session this backend does not know. A Runtime
    /// can send thousands of updates for the Session of a subagent.
    /// The message names no Runtime content, because the Session ID and the frame are the Runtime's.
    private func warnUnknownSession(_ sessionID: SessionKey) {
        guard reportedUnknownSessionIDs.count < Self.maximumReportedUnknownSessions,
              reportedUnknownSessionIDs.insert(sessionID).inserted else { return }
        diagnosticOutput.warn(
            "Ignored a session/update that names an unknown Session. Later ones for that Session are ignored without a warning.",
            component: "acp.backend"
        )
    }

    /// Capture the original destination before the actor hop and journal
    /// append. A later Turn cannot inherit this frame.
    nonisolated func receiveSessionUpdate(
        sessionID: String, update: ReceivedACPUpdate, through writes: UInt64
    ) async throws {
        let turn = updateRouter.turn(sessionID: sessionID, through: writes)
        // A correlated idle ends the Runtime's right to request or use
        // approval. Journaling and forwarding earlier updates may still
        // suspend, and must keep their original Turn and outcome.
        if let turn, case let .stateUpdate(state)? = update.update, state.isIdle {
            await turn.endPermissionRequests()
        }
        if try await recordRawSessionUpdate(sessionID: sessionID, update: update, turn: turn),
           let turn, let typed = update.update {
            updateRouter.enqueue(sessionID: sessionID, turn: turn, typed)
        }
    }

    /// Journals an update of a known Session, or keeps it until the Session that is being created is known.
    ///
    /// - Returns: Whether the update can go on to the Turn of its Session now.
    private func recordRawSessionUpdate(
        sessionID: String, update: ReceivedACPUpdate?, turn: ACPActiveTurn?
    ) async throws -> Bool {
        let configPosition = (update?.isConfigurationUpdate ?? true) ? configOrder.notification() : nil
        guard timelineJournalRecorder != nil || configPosition != nil else { return true }
        let key = sessionID.sessionKey
        let prior = bindingTimelineIDsBySessionID[key] ?? timelineIDsBySessionID[key]
        if let id = prior,
           setupClears[id] != nil, configPosition != nil || bindingTimelineIDsBySessionID[key] != nil {
            if configPosition != nil { updatingAfterClear.insert(id) }
            await orderBeforeClearOrWait(id)
        }
        defer { if let prior { updatingAfterClear.remove(prior) } }
        let isBound = bindingTimelineIDsBySessionID[key] != nil
        if isBound || (timelineIDsBySessionID[key] == nil && pendingSessionCreations > 0) {
            let queuedCount = isBound
                ? pendingSessionUpdates[key, default: []].count
                : pendingSessionUpdates.values.reduce(0) { $0 + $1.count }
            guard queuedCount < Self.maximumPendingSessionUpdates else {
                guard !isBound else {
                    throw TimelineJournalError.invalidPayload("Too many ACP updates arrived while a Session was being recorded")
                }
                // The updates can belong to a subagent. Only a new Session that lost one must fail.
                if sessionIDsWithLostUpdates.count < Self.maximumPendingSessionUpdates {
                    sessionIDsWithLostUpdates.insert(key)
                } else if !sessionIDsWithLostUpdates.contains(key) {
                    hasUnnamedLostUpdates = true
                }
                return false
            }
            pendingSessionUpdates[key, default: []].append((update, configPosition))
            return false
        }
        return try await recordBoundSessionUpdate(
            sessionID: sessionID, update: update, turn: turn, configPosition: configPosition, fromReader: true
        )
    }

    /// Forgets the updates that no Session creation claimed.
    private func dropUnclaimedSessionUpdates() {
        for sessionID in Set(pendingSessionUpdates.keys).union(sessionIDsWithLostUpdates) { warnUnknownSession(sessionID) }
        pendingSessionUpdates.removeAll()
        sessionIDsWithLostUpdates.removeAll()
        hasUnnamedLostUpdates = false
    }

    /// - Returns: `false` when the backend does not know the Session.
    private func recordBoundSessionUpdate(
        sessionID: String, update: ReceivedACPUpdate?, turn: ACPActiveTurn?, configPosition: UInt64?,
        confirmedPriorBinding: Bool = false, fromReader: Bool = false
    ) async throws -> Bool {
        let key = sessionID.sessionKey
        guard let timelineID = timelineIDsBySessionID[key] else {
            // The Runtime can have Sessions that Gnostic did not create, for example for a subagent.
            // Dropping the frame keeps it from ending every Session of this Runtime.
            warnUnknownSession(key)
            return false
        }
        var recorder = timelineJournalRecorder
        var snapshot: ACPSessionConfiguration?
        if update?.isConfigurationUpdate ?? true {
            // Before a reply the reader must keep going so the request can
            // complete. After receipt, wait for that reply's durable transition
            // even if the request task has yet to resume on the main actor.
            if let configPosition, let reply = configOrder.responsePosition(for: timelineID), reply < configPosition {
                await withCheckedContinuation { continuation in
                    waitingConfigUpdate[timelineID] = continuation
#if DEBUG
                    testConfigUpdatePending?()
#endif
                }
            }
            let checked: ACPSessionConfiguration
            let options: [ACPValue]?
            if case let .configOptionUpdate(config)? = update?.update {
                options = config.configOptions
                checked = configuration(config.configOptions, for: timelineID, at: configPosition ?? 0, meta: config.meta)
            } else {
                // A malformed replacement is not an omission. The old choices
                // must stay unavailable until the Runtime confirms a refresh.
                options = nil
                checked = ACPSessionConfiguration(uncertainAt: configPosition ?? 0)
            }
            if sessionIDs[timelineID]?.sessionKey == key, retryableUnusedResumes[timelineID] != nil {
                try await endUnusedRetry(timelineID)
            }
            let resume = resumingOptions[timelineID]
            if resume != nil || pendingConfigSetups[timelineID] == .resume || unconfirmedToolRefreshes.contains(timelineID) {
                // A notification cannot confirm resume, even if it arrives
                // after the request timed out. Only the reply can publish it.
                recorder = recorder?.withSessionOptions(.pendingResume)
                resume?.snapshot = checked
                resume?.values = checked.needsRefresh ? nil : options.flatMap(TimelineJournalSessionProjection.values(in:))
#if DEBUG
                testProvisionalReceived?()
#endif
            } else if configPosition == nil || sessionIDs[timelineID]?.sessionKey != key
                        || (pendingConfigSetups[timelineID] == .open && !confirmedPriorBinding) {
                // An unconfirmed replacement could have reused the old ID.
                // Keep the frame, but never publish it on the prior generation.
                recorder = recorder?.withSessionOptions(.superseded)
            } else {
                if !checked.needsRefresh { recorder = recorder?.withSessionOptions(.verified) }
                snapshot = checked
            }
        }
        if update == nil {
            // No safe ACP event exists. Only a current, non-provisional
            // replacement can withdraw the committed Session choices.
            if snapshot != nil {
                try await recorder?.discardSessionOptions(
                    timelineID: timelineID, sessionID: sessionID, confirmedPriorBinding: confirmedPriorBinding
                )
            }
        } else if let update, let timelineJournalRecorder = recorder, let activeTurn = turn, activeTurns[timelineID] === activeTurn {
            let terminalOutcome: TurnTerminalOutcome?
            if case let .stateUpdate(state)? = update.update, state.isIdle, !activeTurn.journaledIdle {
                terminalOutcome = .from(stopReason: state.idleStopReason)
            } else {
                terminalOutcome = nil
            }
            try await timelineJournalRecorder.appendTurnUpdate(
                sessionID: sessionID,
                update: TurnSessionUpdate(
                    timelineID: timelineID,
                    clientTurnID: activeTurn.clientTurnID,
                    sequence: activeTurn.nextTimelineUpdateSequence(),
                    receivedUpdate: update,
                    terminal: terminalOutcome != nil,
                    terminalOutcome: terminalOutcome
                )
            )
            if terminalOutcome != nil { activeTurn.journaledIdle = true }
        } else if let update, let timelineJournalRecorder = recorder {
            try await timelineJournalRecorder.appendRawACPUpdate(
                timelineID: timelineID,
                sessionID: sessionID,
                clientTurnID: nil,
                receivedUpdate: update
            )
        }
        // Both the Turn and idle paths must sync before the value can
        // become readable or a live notice can leave this Node.
        if let snapshot, sessionIDs[timelineID]?.sessionKey == key {
#if DEBUG
            testConfigUpdatePending?()
            try await testBeforeConfigPublication?()
#endif
            // Publish and admit the new generation in one actor turn.
            // A buffered frame must never release a newer reader's fence.
            if fromReader { transport?.endConfigurationUpdate() }
            updatingAfterClear.remove(timelineID)
            acceptConfiguration(snapshot, for: timelineID, publish: pendingConfigSetups[timelineID] == nil)
        }
        return true
    }

    private func resolvedProject(for timelineID: UUID, project: Project) throws -> ResolvedProject {
        if project.kind == .scratch,
           let storedCWD = sessionCwds[timelineID],
           sessionProjectKinds[timelineID] != .local,
           projectResolver.isUsableDirectory(storedCWD) {
            // A scratch Session keeps its directory across Runtime restarts.
            // Missing kind is an older record; preserve its original cwd once.
            return ResolvedProject(
                kind: .scratch,
                cwd: storedCWD,
                scratchRoot: projectResolver.isManagedScratchDirectory(storedCWD)
                    ? projectResolver.scratchRoot.standardizedFileURL.path
                    : nil
            )
        }
        if project.kind == .local, clientTimelineIDs.contains(timelineID),
           let cwd = try projectPolicy.admit(project, creatingMissing: false).localPath {
            // The operator can remove the folder from the list, and a link can
            // change, after the Timeline was created.
            return ResolvedProject(kind: .local, cwd: cwd)
        }
        return try projectResolver.resolve(project)
    }

    private func createSession(
        for timelineID: UUID,
        project: ResolvedProject,
        using connection: ACPProtocolLayer,
        configuring: Bool = false,
        keepPreviousRouteUntilClose: Bool = false
    ) async throws -> String {
        // An unused Session may be replaced with the same opaque ID.
        // Buffer its early frames until the new binding is committed.
        let replacing = sessionIDs[timelineID]
        // A replacement can leave the old binding intact on a lost reply.
        // Fence every replacement at dispatch, including Workspace refresh
        // on a native Turn, regardless of when choices arrived.
        let protectOpen = configuring || replacing != nil
        let previousKey = replacing?.sessionKey
        if let previousKey { bindingTimelineIDsBySessionID[previousKey] = timelineID }
        pendingSessionCreations += 1
        defer {
            if let previousKey {
                if pendingConfigSetups[timelineID] == .open { retireConfiguration(for: timelineID) }
                bindingTimelineIDsBySessionID.removeValue(forKey: previousKey)
                pendingSessionUpdates.removeValue(forKey: previousKey)
            }
            pendingSessionCreations -= 1
            if pendingSessionCreations == 0 { dropUnclaimedSessionUpdates() }
        }
        let response: ACPNewSessionResponse
        let configPosition: UInt64
        do {
            let request = ACPNewSessionRequest(cwd: project.cwd, mcpServers: try mcpServers(for: timelineID))
            if protectOpen { try await markConfigSetup(.open, for: timelineID) }
            defer { finishConfigurationRequest(for: timelineID) }
            (response, configPosition) = try await configurationRequest(
                ACPv2Protocol.AgentMethod.sessionNew, request,
                for: timelineID, using: connection
            )
        } catch {
            let refused = Self.isRefusal(error)
            let held = protectOpen && pendingConfigSetups[timelineID] == .open
            let previousPosition = sessionConfigurations[timelineID]?.position
            if held && refused, let replacing {
                repeat {
                    try await drainReplacementUpdates(for: replacing, confirmedPriorBinding: true, keepQueue: true)
                } while try await !clearIfQuiet(timelineID)
                bindingTimelineIDsBySessionID[replacing.sessionKey] = nil
                if let current = sessionConfigurations[timelineID], current.position != previousPosition,
                   let restored = try? observation(of: current, for: timelineID), restored.isCurrent() {
                    sessionConfigUpdated?(timelineID, restored)
                }
            } else if let replacing {
                try await drainReplacementUpdates(for: replacing, confirmedPriorBinding: refused)
            } else if held && refused {
                try await markConfigSetup(nil, for: timelineID)
            }
            if held {
                // A lost answer can leave a Runtime using this folder.
                guard refused else { throw error }
                if project.isManagedScratch { try? projectResolver.discard(project) }
                if configuring { throw SessionConfigError.openRefused }
                throw error
            }
            if project.isManagedScratch { try? projectResolver.discard(project) }
            throw error
        }
        let key = response.sessionId.sessionKey
        let reusedID = previousKey == key
        if let replacing, !reusedID {
            try await drainReplacementUpdates(for: replacing, confirmedPriorBinding: true)
        }
        if let existingTimelineID = timelineIDsBySessionID[key] ?? bindingTimelineIDsBySessionID[key],
           existingTimelineID != timelineID {
            // Closing the ambiguous ID could destroy the original Timeline's Session.
            if project.isManagedScratch { try? projectResolver.discard(project) }
            throw sessionCollision(existingTimelineID, timelineID)
        }
        bindingTimelineIDsBySessionID[key] = timelineID
        defer {
            bindingTimelineIDsBySessionID.removeValue(forKey: key)
            pendingSessionUpdates.removeValue(forKey: key)
        }
        // Bind the reply and its options atomically. Superseded frames
        // are still retained, even though they cannot change the projection.
        var opening = configuration(response.configOptions, for: timelineID, at: configPosition, generation: UUID())
        let early = pendingSessionUpdates[key]?.last {
            ($0.configPosition ?? .max) < configPosition
        }
        // With a reused ID we cannot attribute a pre-reply frame to the
        // new generation, even when the reply provides no choices.
        let updateOnly = !reusedID && response.configOptions == nil && early != nil
        if !reusedID, response.configOptions != nil,
           let early, let position = early.configPosition, case let .configOptionUpdate(config)? = early.update?.update {
            opening.preserveMetadata(from: configuration(
                config.configOptions, for: timelineID, at: position, meta: config.meta, generation: opening.generation
            ))
        }
        do {
            guard !hasUnnamedLostUpdates, !sessionIDsWithLostUpdates.contains(key) else {
                throw TimelineJournalError.invalidPayload("Too many ACP updates arrived before a Session binding")
            }
            let values = opening.needsRefresh ? nil : response.configOptions.flatMap(TimelineJournalSessionProjection.values(in:))
            // A valid reply may contain distinct UTF-8 IDs that a Swift
            // dictionary would merge. Preserve the evidence without the values.
            let disposition: SessionOptionDisposition = response.configOptions != nil && values == nil
                ? .newSessionOptionsUnavailable : .newSession
            try await timelineJournalRecorder?.withSessionOptions(disposition).appendSessionTransition(
                timelineID: timelineID,
                sessionID: response.sessionId,
                runtimeInstanceID: identity.id,
                state: .live,
                projectKind: project.kind,
                cwd: project.cwd,
                unused: true,
                effectiveOptions: values
            )
            pendingConfigSetups[timelineID] = nil
        } catch {
            // The Session is not used. What it still sends while it is closed must not end the connection.
            bindingTimelineIDsBySessionID.removeValue(forKey: key)
            pendingSessionUpdates.removeValue(forKey: key)
            if sessionCapabilities?.supportsClose == true {
                _ = try? await connection.closeSession(request: ACPCloseSessionRequest(sessionId: response.sessionId))
            }
            if project.isManagedScratch { try? projectResolver.discard(project) }
            throw error
        }
        removeSessionBinding(for: timelineID, keepJournalRoute: keepPreviousRouteUntilClose && !reusedID)
        sessionIDs[timelineID] = response.sessionId
        sessionStates[timelineID] = .live
        timelineIDsBySessionID[key] = timelineID
        sessionCwds[timelineID] = project.cwd
        sessionProjectKinds[timelineID] = project.kind
        sessionStartedAt[timelineID] = Date()
        activeSessionIDs.insert(timelineID)
        do {
            try persistSessionMap()
            unusedSessionTimelineIDs.insert(timelineID)
        } catch {
            // Do not retain an unrecorded Session mapping. The remote ACP
            // session may remain until process cleanup, but this Timeline will
            // not falsely resume it after a restart.
            removeSessionBinding(for: timelineID)
            sessionStates.removeValue(forKey: timelineID)
            sessionCwds.removeValue(forKey: timelineID)
            sessionProjectKinds.removeValue(forKey: timelineID)
            sessionStartedAt.removeValue(forKey: timelineID)
            activeSessionIDs.remove(timelineID)
            if project.isManagedScratch { try? projectResolver.discard(project) }
            throw error
        }
        if !updateOnly {
            acceptConfiguration(opening, for: timelineID, publish: replacing != nil)
        }
        // The transport can read adjacent response/update frames while this
        // actor awaits the durable transition. Drain those updates in order
        // before allowing new updates to bypass the binding queue.
        while let queued = pendingSessionUpdates.removeValue(forKey: key) {
            for entry in queued {
                // Preserve the raw frame without publishing superseded choices.
                let superseded = (reusedID || response.configOptions != nil) && (entry.configPosition ?? .max) < configPosition
                _ = try await recordBoundSessionUpdate(
                    sessionID: response.sessionId, update: entry.update, turn: nil,
                    configPosition: superseded ? nil : entry.configPosition
                )
            }
        }
        return response.sessionId
    }

    // Until session/new replies we cannot tell whether the old ID will
    // be reused. On refusal or a distinct new ID the queued frames still
    // belong to the established Session. Drain in receive order.
    private func drainReplacementUpdates(
        for sessionID: String, confirmedPriorBinding: Bool, keepQueue: Bool = false
    ) async throws {
        let key = sessionID.sessionKey
        while let queued = pendingSessionUpdates.removeValue(forKey: key) {
            for entry in queued {
                _ = try await recordBoundSessionUpdate(
                    sessionID: sessionID, update: entry.update, turn: nil, configPosition: entry.configPosition,
                    confirmedPriorBinding: confirmedPriorBinding
                )
            }
        }
        if !keepQueue { bindingTimelineIDsBySessionID.removeValue(forKey: key) }
    }

    private func mcpServers(for timelineID: UUID) throws -> [ACPMcpServer] {
        guard sessionCapabilities?.mcp?.http != nil,
              let workspaceService else { return [] }
        let gateway: WorkspaceMCPGateway
        if let existing = workspaceGateways[timelineID] {
            gateway = existing
        } else {
            gateway = WorkspaceMCPGateway(
                timelineID: timelineID,
                timelineRegistry: timelineRegistry,
                workspaceService: workspaceService,
                permissionService: permissionService,
                timelineJournalRecorder: timelineJournalRecorder,
                activeTurn: { [weak self] id in
                    guard let self, lifecycleFailure == nil, let turn = activeTurns[id], turn.acceptsPermissions else { return nil }
                    return (turn.clientTurnID, turn.sessionID)
                }
            )
            workspaceGateways[timelineID] = gateway
        }
        return [try gateway.start()]
    }

    private func closeAndRetireSession(for timelineID: UUID, using connection: ACPProtocolLayer) async throws {
        let gateway = workspaceGateways.removeValue(forKey: timelineID)
        gateway?.beginStopping()
        defer { await gateway?.stop() }
        var sessionClosed = false
        let sessionID = sessionIDs[timelineID]
        if let sessionID, sessionCapabilities?.supportsClose == true {
            do {
                _ = try await connection.closeSession(request: ACPCloseSessionRequest(sessionId: sessionID))
                sessionClosed = true
            }
            catch { /* A cwd transition is independent of best-effort close. */ }
        }
        // An unused Session has no context, so its replacement records no loss.
        if unusedSessionTimelineIDs.remove(timelineID) == nil, let sessionID, let cwd = sessionCwds[timelineID] {
            try await timelineJournalRecorder?.appendSessionTransition(
                timelineID: timelineID,
                sessionID: sessionID,
                runtimeInstanceID: identity.id,
                state: sessionClosed ? .lost : (sessionCapabilities?.supportsResume == true ? .resumable : .ambiguous),
                projectKind: sessionProjectKinds[timelineID],
                cwd: cwd
            )
            sessionStates[timelineID] = sessionClosed ? .lost : (sessionCapabilities?.supportsResume == true ? .resumable : .ambiguous)
        }
        let cwd = sessionCwds.removeValue(forKey: timelineID)
        let kind = sessionProjectKinds.removeValue(forKey: timelineID)
        removeSessionBinding(for: timelineID)
        sessionStartedAt.removeValue(forKey: timelineID)
        activeSessionIDs.remove(timelineID)
        if sessionClosed, let cwd, kind == .scratch {
            try? projectResolver.discard(.init(
                kind: .scratch,
                cwd: cwd,
                scratchRoot: projectResolver.scratchRoot.standardizedFileURL.path
            ))
        }
        try? persistSessionMap()
    }

    private func handlePermissionRequest(_ request: ACPJSONRPCRequest) async throws -> ACPJSONRPCResponse {
        guard let params = request.params,
              let data = try? JSONEncoder().encode(params),
              let permissionRequest = try? JSONDecoder().decode(ACPRequestPermissionRequest.self, from: data) else {
            Self.recordPermissionFailure("malformed request", requestID: String(describing: request.id))
            return try Self.permissionResponse(for: .cancelled, requestId: request.id)
        }

        let sessionID = permissionRequest.sessionId
        let detail: TurnPermissionDetail?
        let subjectID: String?
        switch permissionRequest.subject {
        case let .command(command, cwd, id, _, _):
            subjectID = id
            detail = TurnPermissionDetail(kind: .command, text: command, cwd: cwd)
        case let .toolCall(call):
            subjectID = call.toolCallId
            detail = try call.rawInput.map { try .json($0) }
        case let .other(type, fields):
            subjectID = nil
            detail = try .json(ACPRequestPermissionSubject.other(type: type, fields: fields), kind: .other)
        case nil:
            subjectID = nil
            detail = nil
        }
        let toolCallID = subjectID ?? "acp-\(request.id)"
        let title = permissionRequest.title
        guard let timelineID = sessionIDs.first(where: { $0.value.utf8.elementsEqual(sessionID.utf8) })?.key,
              let activeTurn = activeTurns[timelineID] else {
            Self.recordPermissionFailure(
                "request has no active Turn",
                requestID: String(describing: request.id),
                sessionID: sessionID,
                toolCallID: toolCallID
            )
            return try Self.permissionResponse(for: .cancelled, requestId: request.id)
        }
        guard lifecycleFailure == nil, activeTurn.acceptsPermissions else {
            return try Self.permissionResponse(for: .cancelled, requestId: request.id)
        }

        guard let selection = Self.permissionSelection(for: permissionRequest.options) else {
            Self.recordPermissionFailure(
                "unsupported permission options",
                requestID: String(describing: request.id),
                sessionID: sessionID,
                timelineID: timelineID,
                clientTurnID: activeTurn.clientTurnID,
                toolCallID: toolCallID,
                options: permissionRequest.options.map { "\($0.optionId):\($0.kind)" }
            )
            return try Self.permissionResponse(for: .cancelled, requestId: request.id)
        }

        let permissionService = self.permissionService
        // The default correlation ID is a new UUID. A JSON-RPC request ID is
        // unique only within one Runtime's connection.
        let backendPermissionRequest = BackendPermissionRequest(
            timelineID: timelineID,
            clientTurnID: activeTurn.clientTurnID,
            toolCallID: toolCallID,
            title: title,
            detail: detail
        )
        let decision = await activeTurn.requestPermission {
            await permissionService.requestApproval(for: backendPermissionRequest)
        }
        guard lifecycleFailure == nil, activeTurn.acceptsPermissions else {
            return try Self.permissionResponse(for: .cancelled, requestId: request.id)
        }
        let recordedDecision: String
        switch decision {
        case .approved: recordedDecision = "approved"
        case .denied: recordedDecision = "denied"
        case .unavailable: recordedDecision = "unavailable"
        }
        do {
            try await timelineJournalRecorder?.appendPermissionDecision(
                timelineID: timelineID, clientTurnID: activeTurn.clientTurnID,
                correlationID: backendPermissionRequest.correlationID,
                decision: recordedDecision, approved: decision.isApproved
            )
        } catch {
            return try Self.permissionResponse(for: .cancelled, requestId: request.id)
        }
        guard lifecycleFailure == nil, activeTurn.acceptsPermissions else {
            return try Self.permissionResponse(for: .cancelled, requestId: request.id)
        }
        switch decision {
        case .approved:
            return try Self.permissionResponse(for: .selected(selection.allow), requestId: request.id)
        case .denied:
            return try Self.permissionResponse(for: .selected(selection.reject), requestId: request.id)
        case let .unavailable(reason):
            Self.recordPermissionFailure(
                "permission mediation unavailable: \(reason)",
                requestID: String(describing: request.id),
                sessionID: sessionID,
                timelineID: timelineID,
                clientTurnID: activeTurn.clientTurnID,
                toolCallID: toolCallID
            )
            return try Self.permissionResponse(for: .cancelled, requestId: request.id)
        }
    }

    /// Picks the options that answer an approval and a denial.
    ///
    /// An approval is for one use, so it selects the first `allow_once` option,
    /// else the first `allow` option, and a denial selects the first
    /// `reject_once` option, else the first `reject` option. A Runtime may offer
    /// more: Gnostic never selects a persistent option (`allow_always`,
    /// `reject_always`) or a kind it does not know. The request fails closed when
    /// it offers no option for one of the two answers, or when two options have
    /// the same ID.
    private nonisolated static func permissionSelection(
        for options: [ACPPermissionOption]
    ) -> (allow: String, reject: String)? {
        guard Set(options.map(\.optionId)).count == options.count else { return nil }
        func first(_ kinds: String...) -> String? {
            kinds.lazy.compactMap { kind in options.first { $0.kind == kind }?.optionId }.first
        }
        guard let allow = first("allow_once", "allow"),
              let reject = first("reject_once", "reject") else { return nil }
        return (allow: allow, reject: reject)
    }

    private nonisolated static func permissionResponse(
        for outcome: ACPRequestPermissionOutcome,
        requestId: ACPRequestId
    ) throws -> ACPJSONRPCResponse {
        let data = try JSONEncoder().encode(ACPRequestPermissionResponse(outcome: outcome))
        let val = try JSONDecoder().decode(ACPValue.self, from: data)
        return ACPJSONRPCResponse(id: requestId, result: val)
    }

    private nonisolated static func recordPermissionFailure(
        _ reason: String,
        requestID: String,
        sessionID: String? = nil,
        timelineID: UUID? = nil,
        clientTurnID: String? = nil,
        toolCallID: String? = nil,
        options: [String] = []
    ) {
        let context = [
            "requestID=\(requestID)",
            sessionID.map { "sessionID=\($0)" },
            timelineID.map { "timelineID=\($0.uuidString)" },
            clientTurnID.map { "clientTurnID=\($0)" },
            toolCallID.map { "toolCallID=\($0)" },
            options.isEmpty ? nil : "options=[\(options.joined(separator: ","))]",
        ].compactMap { $0 }.joined(separator: " ")
        let message = "ACP permission request failed closed (\(reason)); \(context)\n"
        ACPDiagnosticOutput.shared.writeStderr(Data(message.utf8))
    }

    /// Opens the missing Sessions of configured Gnostic Timelines as an explicit
    /// startup-hydration step.
    ///
    /// Every Timeline of the Runtime depends on this step, so it opens no
    /// Session in a folder a client chose: a Runtime that refuses the folder, or
    /// stops in it, must fail only that Timeline's Turn. The Turn opens it.
    private func ensureSessions(for timelineIDs: [UUID], using connection: ACPProtocolLayer) async throws {
        for id in timelineIDs {
            // A quarantined Timeline runs no Turn, and its journal cannot take a
            // Session. This check comes first: it suspends, and a Turn can start then.
            if try await timelineJournalRecorder?.isQuarantined(id) == true { continue }
            // A Turn or a Project change takes care of this Session, and an attach
            // on another Timeline must not wait for it.
            if pendingConfigSetups[id] != nil { continue }
            if sessionSetups[id] != nil || activeTurns[id] != nil || !timelineRegistry.contains(id: id) { continue }
            let project = projects[id] ?? .scratch
            // Only an explicit Project change can replace an ambiguous Session
            // here. Resolving a missing scratch directory would invent a new cwd.
            let ambiguous = sessionStates[id] == .ambiguous
            if ambiguous {
                guard explicitProjectIDs.contains(id) else { continue }
                if project.kind == .scratch, sessionProjectKinds[id] != .local { continue }
            }
            let resolved: ResolvedProject
            do {
                resolved = try resolvedProject(for: id, project: project)
            } catch is ProjectSelectionError {
                continue
            }
            if sessionIDs[id] != nil, sessionCwds[id] == resolved.cwd {
                if sessionProjectKinds[id] != resolved.kind || sessionStartedAt[id] == nil {
                    sessionProjectKinds[id] = resolved.kind
                    sessionStartedAt[id] = sessionStartedAt[id] ?? Date()
                    try persistSessionMap()
                }
                continue
            }
            if project.kind == .local, clientTimelineIDs.contains(id) { continue }
            // No suspension point lies between the checks above and the setup, so no
            // Turn can start in between and lose its Session.
            try await withSessionSetup(of: id) { [self] in
                if ambiguous {
                    // Retire the old binding durably before best-effort close.
                    // A failed replacement must never make it resumable.
                    try await replaceProject(of: id, with: project)
                } else if sessionIDs[id] != nil {
                    try? await closeAndRetireSession(for: id, using: connection)
                }
                _ = try await createSession(for: id, project: resolved, using: connection)
            }
        }
    }

    private func restoreSessionBindingsFromJournal(for timelineIDs: [UUID]) async throws {
        guard !journalSessionBindingsRestored,
              let timelineJournalRecorder else { return }

        var restored: [(timelineID: UUID, projection: TimelineJournalSessionProjection)] = []
        var sessionOwners: [SessionKey: UUID] = [:]
        for timelineID in timelineIDs {
            guard let timeline = try await timelineJournalRecorder.timelineProjection(for: timelineID) else { continue }
            if !explicitProjectIDs.contains(timelineID), let project = timeline.project {
                projects[timelineID] = project
            }
            pendingConfigSetups[timelineID] = timeline.pendingSessionSetup
            guard let projection = timeline.latestSession else { continue }
            guard projection.runtimeInstanceID == identity.id else {
                throw Self.invalidConfiguration(
                    "The Timeline journal Session for \(timelineID.uuidString) belongs to another Runtime instance."
                )
            }
            guard projection.state != .lost else { continue }
            if let otherTimelineID = sessionOwners[projection.sessionID.sessionKey], otherTimelineID != timelineID {
                throw sessionCollision(otherTimelineID, timelineID)
            }
            sessionOwners[projection.sessionID.sessionKey] = timelineID
            restored.append((timelineID, projection))
        }

        for (timelineID, projection) in restored {
            sessionStates[timelineID] = projection.state
            sessionIDs[timelineID] = projection.sessionID
            timelineIDsBySessionID[projection.sessionID.sessionKey] = timelineID
            sessionCwds[timelineID] = projection.cwd
            sessionProjectKinds[timelineID] = projection.projectKind ?? (projects[timelineID] ?? .scratch).kind
            sessionStartedAt[timelineID] = projection.startedAt
            activeSessionIDs.remove(timelineID)
            if projection.isUnused, projection.state == .live { unusedSessionTimelineIDs.insert(timelineID) }
        }
        journalSessionBindingsRestored = true
    }

    /// Stops the Runtime process and its process group, then logs a warning
    /// when a bound expired before the leader or the group was gone.
    private func stopProcess(_ teardown: RuntimeProcessTeardown) async {
        let outcome = await teardown.stop()
        if let description = outcome.incompleteDescription {
            diagnosticOutput.warn(
                "Runtime process teardown reached its bound: \(description). Retirement continues.",
                component: "acp.backend"
            )
        }
    }

    private func map(_ error: any Error, context: String) -> AscendantBackendError {
        if let projectError = error as? ProjectPlacementError {
            return .terminal(.init(
                code: "projectUnavailable",
                message: launchSpec.redactingSecrets(in: projectError.localizedDescription)
            ))
        }
        if let selectionError = error as? ProjectSelectionError {
            return .terminal(.init(code: selectionError.reasonCode, message: selectionError.localizedDescription))
        }
        if let projectError = error as? ProjectValidationError {
            return .terminal(.init(
                code: "projectUnavailable",
                message: launchSpec.redactingSecrets(in: projectError.localizedDescription)
            ))
        }
        if let backendError = error as? AscendantBackendError {
            if case let .terminal(failure) = backendError {
                return .terminal(.init(code: failure.code, message: launchSpec.redactingSecrets(in: failure.message)))
            }
            return backendError
        }
        if let transportError = error as? ACPTransportError {
            switch transportError {
            case .transportClosed:
                let failure = AscendantBackendLifecycleFailure(
                    code: "acpTransportUnusable",
                    message: "The ACP connection closed while handling a request."
                )
                lifecycleFailure = failure
                return .lifecycleUnusable(failure)
            case .timeout:
                let failure = AscendantBackendLifecycleFailure(
                    code: "acpTransportUnusable",
                    message: "The ACP connection timed out while handling a request."
                )
                lifecycleFailure = failure
                return .lifecycleUnusable(failure)
            default:
                break
            }
        }
        if let process, !process.isRunning {
            let failure = AscendantBackendLifecycleFailure(
                code: "acpTransportUnusable",
                message: "The ACP agent process stopped while handling a request."
            )
            lifecycleFailure = failure
            return .lifecycleUnusable(failure)
        }
        return .terminal(.init(
            code: "acpAgentFailure",
            message: launchSpec.redactingSecrets(in: "\(context): \(Self.describe(error))")
        ))
    }

    private nonisolated static func isProtocolVersionNegotiationFailure(_ error: any Error) -> Bool {
        guard let error = error as? ACPError else { return false }
        switch error {
        case .unsupportedProtocolVersion:
            return true
        case let .invalidRequest(message), let .invalidParams(message):
            return message.localizedCaseInsensitiveContains("protocol version")
        case let .custom(code, message, _):
            return code == ACPv2Protocol.ErrorCode.unsupportedProtocolVersion
                || message.localizedCaseInsensitiveContains("protocol version")
        default:
            return false
        }
    }

    /// Describes a failed agent request for the operator.
    ///
    /// An ACP v2 agent reports a failed request with a JSON-RPC error whose
    /// message is generic and whose `data.details` field carries the agent's
    /// own text. The agent's text is the actionable part, so it belongs in the
    /// terminal failure message.
    private nonisolated static func describe(_ error: any Error) -> String {
        guard case let .custom(_, message, data) = error as? ACPError else {
            return error.localizedDescription
        }
        guard case let .object(fields) = data, case let .string(details)? = fields["details"] else {
            return message
        }
        return "\(message): \(details)"
    }

    private nonisolated static func childEnvironment(from launchSpec: ACPLaunchSpec) -> [String: String] {
        let inherited = ProcessInfo.processInfo.environment
        let inheritedAllowlist = ["PATH", "HOME", "TMPDIR", "LANG", "LC_ALL"]
        var environment = inheritedAllowlist.reduce(into: [String: String]()) { result, key in
            if let value = inherited[key] { result[key] = value }
        }
        for (key, value) in launchSpec.environment { environment[key] = value }
        return environment
    }

    private func stopStderrDrain() async {
        if let stderrDrainTask {
            stderrDrainTask.cancel()
            await stderrDrainTask.value
            self.stderrDrainTask = nil
        }
    }

    private nonisolated static func drainStderr(
        _ pipe: ACPProcessPipe,
        redacting secrets: [String],
        output: ACPDiagnosticOutput
    ) {
        let redactor = ACPStderrRedactor(secrets: secrets)
        while !Task.isCancelled {
            do {
                guard let chunk = try pipe.readChunk() else {
                    output.writeStderr(redactor.consume(Data(), finishing: true))
                    return
                }
                output.writeStderr(redactor.consume(chunk.data))
            } catch {
                // An interrupted read is not EOF. The retained suffix can
                // include bytes of a secret whose remainder was never read.
                return
            }
        }
    }

    private func resolvedExecutableURL(command: String, environment: [String: String]) throws -> URL {
        if command.contains("/") {
            let executable = URL(fileURLWithPath: command)
            guard FileManager.default.isExecutableFile(atPath: executable.path) else {
                throw CocoaError(.fileNoSuchFile)
            }
            return executable
        }
        let searchPath = environment["PATH"] ?? ""
        for directory in searchPath.split(separator: ":") {
            let candidate = URL(fileURLWithPath: String(directory), isDirectory: true)
                .appendingPathComponent(command)
            if FileManager.default.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }
        throw CocoaError(.fileNoSuchFile)
    }

    private func persistSessionMap() throws {
        guard timelineJournalRecorder == nil else { return }
        try FileManager.default.createDirectory(at: sessionMapURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let values = Dictionary(uniqueKeysWithValues: sessionIDs.map { id, sessionID in
            let timeline = timelineRegistry.projection(id: id)
            return (id.uuidString, ACPStoredTimelineSession(
                sessionID: sessionID,
                title: timeline?.title ?? "Timeline",
                createdAt: timeline?.createdAt ?? Date(),
                updatedAt: timeline?.updatedAt ?? Date(),
                isPrivate: timeline?.isPrivate ?? false,
                cwd: sessionCwds[id],
                projectKind: sessionProjectKinds[id],
                startedAt: sessionStartedAt[id]
            ))
        })
        let data = try JSONEncoder().encode(values)
        try data.write(to: sessionMapURL, options: .atomic)
    }

    private static func loadSessionMap(at url: URL) -> [UUID: ACPStoredTimelineSession] {
        guard let data = try? Data(contentsOf: url),
              let values = try? JSONDecoder().decode([String: ACPStoredTimelineSession].self, from: data) else { return [:] }
        return values.reduce(into: [:]) { result, entry in
            if let id = UUID(uuidString: entry.key) { result[id] = entry.value }
        }
    }

    private static func sessionMapURL(for ascendantID: UUID) -> URL {
        let environment = ProcessInfo.processInfo.environment
        let stateDirectory: URL
        if let configured = environment["GNOSTIC_STATE_HOME"], !configured.isEmpty {
            stateDirectory = URL(fileURLWithPath: configured, isDirectory: true)
        } else {
            #if os(macOS)
            stateDirectory = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/Gnostic/ACPBackend", isDirectory: true)
            #else
            let xdg = environment["XDG_STATE_HOME"].flatMap { $0.isEmpty ? nil : $0 }
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/state").path
            stateDirectory = URL(fileURLWithPath: xdg, isDirectory: true)
                .appendingPathComponent("gnostic/ACPBackend", isDirectory: true)
            #endif
        }
        return stateDirectory.appendingPathComponent("\(ascendantID.uuidString).json")
    }

    private static func parse(_ configuration: AscendantBackendConfiguration) throws -> ACPLaunchSpec {
        guard configuration.kind == kind else {
            throw invalidConfiguration("The ACP backend requires kind '\(kind)'.")
        }
        let acceptedSettings = Set(settingsSchema.settingNames)
        if let unknown = configuration.settings.keys.sorted().first(where: {
            !acceptedSettings.contains($0) && settingsSchema.dynamicFamily(matching: $0) == nil
        }) {
            throw invalidConfiguration("The ACP backend does not accept setting '\(unknown)'.")
        }
        guard let command = stringSetting("command", in: configuration.settings),
              !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !command.contains("\0") else {
            throw invalidConfiguration("The ACP backend requires a non-empty 'command' setting.")
        }

        let arguments: [String]
        if let encodedArguments = configuration.settings["args"] {
            guard case let .string(json) = encodedArguments,
                  let data = json.data(using: .utf8),
                  let decoded = try? JSONDecoder().decode([String].self, from: data) else {
                throw invalidConfiguration("The ACP backend setting 'args' must be a JSON array of strings.")
            }
            arguments = decoded
        } else {
            arguments = []
        }
        guard arguments.allSatisfy({ !$0.contains("\0") }) else {
            throw invalidConfiguration("The ACP backend setting 'args' cannot contain null characters.")
        }

        let workingDirectory = try optionalStringSetting("cwd", in: configuration.settings)
        let displayName = try optionalStringSetting("displayName", in: configuration.settings)
        var environment: [String: String]
        if let encodedEnvironment = configuration.settings["env"] {
            guard case let .string(json) = encodedEnvironment,
                  let data = json.data(using: .utf8),
                  let decoded = try? JSONDecoder().decode([String: String].self, from: data) else {
                throw invalidConfiguration("The ACP backend setting 'env' must be a JSON object of string values.")
            }
            environment = decoded
        } else {
            environment = [:]
        }
        guard environment.allSatisfy({ key, value in
            !key.isEmpty && !key.contains("=") && !key.contains("\0")
                && AscendantBackendSettingsSchema.isValidEnvironmentVariableName(key)
                && !value.contains("\0")
        }) else {
            throw invalidConfiguration("The ACP backend setting 'env' contains an invalid environment-variable name or value.")
        }

        try addDynamicEnvironmentValues(
            from: configuration.settings,
            expectsSecret: false,
            to: &environment
        )
        try addDynamicEnvironmentValues(
            from: configuration.secrets,
            expectsSecret: true,
            to: &environment
        )

        return ACPLaunchSpec(
            command: command,
            arguments: arguments,
            workingDirectory: workingDirectory,
            environment: environment,
            secretEnvironmentValues: configuration.secrets.values.compactMap(\.stringValue).sorted(),
            displayName: displayName
        )
    }

    private static func stringSetting(
        _ key: String,
        in settings: [String: ManifestJSONValue]
    ) -> String? {
        guard case let .string(value)? = settings[key] else { return nil }
        return value
    }

    private static func optionalStringSetting(
        _ key: String,
        in settings: [String: ManifestJSONValue]
    ) throws -> String? {
        guard let value = settings[key] else { return nil }
        guard case let .string(string) = value,
              !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !string.contains("\0") else {
            throw invalidConfiguration("The ACP backend setting '\(key)' must be a non-empty string when provided.")
        }
        return string
    }

    private static func addDynamicEnvironmentValues(
        from values: [String: ManifestJSONValue],
        expectsSecret: Bool,
        to environment: inout [String: String]
    ) throws {
        for key in values.keys.sorted() {
            guard let dynamic = settingsSchema.dynamicFamily(matching: key) else {
                if expectsSecret {
                    throw invalidConfiguration("The ACP backend does not accept secret setting '\(key)'.")
                }
                continue
            }
            guard dynamic.family.isSecret == expectsSecret else {
                throw invalidConfiguration("The ACP backend does not accept \(expectsSecret ? "secret" : "plain") setting '\(key)'.")
            }
            guard AscendantBackendSettingsSchema.isValidEnvironmentVariableName(dynamic.member) else {
                throw invalidConfiguration("The ACP backend setting '\(key)' must name a valid environment variable.")
            }
            guard case let .string(value) = values[key], !value.contains("\0") else {
                throw invalidConfiguration("The ACP backend setting '\(key)' must be a string without null characters.")
            }
            guard environment[dynamic.member] == nil else {
                throw invalidConfiguration("The ACP backend environment variable '\(dynamic.member)' is configured more than once.")
            }
            environment[dynamic.member] = value
        }
    }

    private func sessionCollision(_ first: UUID, _ second: UUID) -> AscendantBackendError {
        let failure = AscendantBackendLifecycleFailure(
            code: AscendantBackendLifecycleFailure.sessionCollisionCode,
            message: "Runtime \(identity.id) reused an ACP Session ID for Timelines \(first) and \(second)."
        )
        // Fence reuse before quarantine sends cleanup cancellations to sibling Turns.
        lifecycleFailure = failure
        return .lifecycleUnusable(failure)
    }

    private static func invalidConfiguration(_ message: String) -> AscendantBackendError {
        .invalidConfiguration(message)
    }

    private struct ForwardOutcome: Sendable {
        var text: String
        /// Whether the agent reported an idle state, which ends the Turn.
        ///
        /// An idle update ends the foreground work even when the agent
        /// reports no stop reason, so the idle and its stop reason are
        /// tracked separately.
        var idleReported: Bool
        var stopReason: ACPStopReason?
        var error: (any Error)?
    }

    private nonisolated static func forward(
        _ events: AsyncStream<ACPUpdateRouter.Delivery>,
        to sink: any AscendantBackendUpdateSink
    ) async -> ForwardOutcome {
        var assistantText = ACPAssistantTextFold()
        var appendError: (any Error)?
        var seenToolCalls: Set<String> = []
        for await (event, publish) in events {
            if case let .stateUpdate(state) = event, state.isIdle {
                return ForwardOutcome(
                    text: assistantText.text,
                    idleReported: true,
                    stopReason: state.idleStopReason,
                    error: appendError
                )
            }
            guard appendError == nil else { continue }
            // A cancellation request ends live forwarding. The Runtime can
            // still complete normally, so fold its reply through the first idle.
            assistantText.apply(event)
            guard publish, let update = backendUpdate(for: event, seenToolCalls: &seenToolCalls) else { continue }
            do {
                try await sink.append(update)
            } catch {
                appendError = error
            }
        }
        return ForwardOutcome(text: assistantText.text, idleReported: false, stopReason: nil, error: appendError)
    }

    private nonisolated static func backendUpdate(
        for event: ACPSessionUpdate,
        seenToolCalls: inout Set<String>
    ) -> AscendantBackendUpdate? {
        switch event {
        case .agentMessageChunk(let chunk):
            guard case let .text(text) = chunk.content else { return nil }
            return .init(kind: .assistantText, text: text.text)
        case .agentMessage(let message):
            // A whole-message update replaces the text of its message in the Turn
            // result. The live stream has no replace, so it gets the new text
            // after the old one (owner decision D43 on #551).
            let text = ACPAssistantTextFold.text(in: message.content ?? [])
            guard !text.isEmpty else { return nil }
            return .init(kind: .assistantText, text: text)
        case .agentThoughtChunk(let chunk):
            // A thought is never assistant text, so it stays out of `assistantText`,
            // which becomes the Turn's result. A whole-message `agent_thought` upsert
            // would replace earlier thought text; the Turn update has no replace, so
            // it stays in the journal only.
            guard case let .text(text) = chunk.content, !text.text.isEmpty else { return nil }
            return .init(kind: .thought, text: text.text)
        case .planUpdate(let update):
            // Only the `items` plan has entries a consumer can show. Another plan type
            // stays in the journal only.
            guard case let .items(planId, entries, _) = update.plan else { return nil }
            return .init(kind: .plan, plan: TurnPlan(
                planID: planId,
                entries: entries.map { TurnPlanEntry(content: $0.content, priority: $0.priority, status: $0.status) }
            ))
        case .toolCallUpdate(let toolCall):
            let isInitial = seenToolCalls.insert(toolCall.toolCallId).inserted
            return .init(
                kind: isInitial ? .toolCall : .toolState,
                toolState: .init(
                    toolCallID: toolCall.toolCallId,
                    title: toolCall.title ?? toolCall.name,
                    status: toolStatus(toolCall.status, fallback: isInitial ? .pending : .inProgress),
                    content: toolContent(toolCall.rawOutput)
                )
            )
        default:
            return nil
        }
    }

    private nonisolated static func toolStatus(
        _ status: String?,
        fallback: TurnToolStatus
    ) -> TurnToolStatus {
        switch status {
        case "pending": .pending
        case "inProgress", "in_progress": .inProgress
        case "completed": .completed
        case "failed": .failed
        default: fallback
        }
    }

    private nonisolated static func toolContent(_ value: ACPValue?) -> String? {
        guard let value,
              let data = try? JSONEncoder().encode(value) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

@MainActor
private final class ACPActiveTurn {
    let clientTurnID: String
    let sessionID: String
    let expectedSessionGeneration: UUID?
    private var timelineUpdateSequence = 0
    // Pending frames can include another idle after the one that ended live forwarding.
    var journaledIdle = false
    private(set) var acceptsPermissions = true
    var isTurnCancelled = false
    /// Where the Turn's `session/prompt` stands. It decides how a cancel is sent.
    enum Insertion {
        case notDispatched
        /// The prompt was sent and its response has not arrived.
        case pending(ACPRequestId)
        /// The Runtime answered the prompt with success.
        case inserted
    }
    var insertion = Insertion.notDispatched
    /// The deadline that ends a cancelled Turn the Runtime does not settle.
    var cancellationDeadline: Task<Void, Never>?
    /// A deadline, transport failure or Runtime retirement interrupted this Turn.
    var interruptionFailure: AscendantBackendLifecycleFailure?
    var isFinished = false
    private var sessionCancelSent = false
    private var hasExtendedBound = false
    private var permissionContinuations: [UUID: CheckedContinuation<AscendantPermissionDecision, Never>] = [:]
    private var permissionTasks: [UUID: Task<Void, Never>] = [:]
    /// The newest permission request. The next one waits for it.
    private var lastPermissionTask: Task<Void, Never>?
    weak var workspaceGateway: WorkspaceMCPGateway?

    init(clientTurnID: String, sessionID: String, expectedSessionGeneration: UUID?) {
        self.clientTurnID = clientTurnID
        self.sessionID = sessionID
        self.expectedSessionGeneration = expectedSessionGeneration
    }

    /// Records that the prompt request is on the wire. Returns whether a cancel
    /// is already waiting for the request ID, so the caller sends it now.
    func promptSent(_ requestID: ACPRequestId) -> Bool {
        guard case .notDispatched = insertion else { return false }
        insertion = .pending(requestID)
        return isTurnCancelled
    }

    /// Starts the Turn's cancellation. Returns the insertion state at that
    /// moment, or `nil` when the Turn is already cancelled.
    func beginCancellation() -> Insertion? {
        guard !isFinished, !isTurnCancelled else { return nil }
        let insertion = insertion
        cancelTurn()
        return insertion
    }

    /// Claims the one `session/cancel` a Turn sends.
    func claimSessionCancel() -> Bool {
        guard !sessionCancelSent else { return false }
        sessionCancelSent = true
        return true
    }

    /// Whether an expired bound may wait once more for `session/cancel` to go
    /// out. It may when none was sent yet and no earlier bound waited for it.
    func extendBoundForSessionCancel() -> Bool {
        guard !sessionCancelSent, !hasExtendedBound else { return false }
        hasExtendedBound = true
        return true
    }

    func nextTimelineUpdateSequence() -> Int {
        timelineUpdateSequence += 1
        return timelineUpdateSequence
    }

    func cancelTurn() {
        isTurnCancelled = true
        endPermissionRequests()
    }

    /// Answers the open permission requests as unavailable. An ended or
    /// cancelled Turn cannot use a decision.
    func endPermissionRequests() {
        guard acceptsPermissions else { return }
        acceptsPermissions = false
        workspaceGateway?.withdrawApproval()
        let continuations = permissionContinuations.values
        permissionContinuations.removeAll()
        let tasks = permissionTasks.values
        permissionTasks.removeAll()
        tasks.forEach { $0.cancel() }
        continuations.forEach { $0.resume(returning: .unavailable(reason: "turnCancelled")) }
    }

    /// Puts one permission request to the client.
    ///
    /// A client gets the requests of one Turn one at a time, each with its own
    /// time to answer. The requests of another Turn do not wait for them.
    func requestPermission(
        _ operation: @escaping @Sendable () async -> AscendantPermissionDecision
    ) async -> AscendantPermissionDecision {
        guard acceptsPermissions else { return .unavailable(reason: "turnCancelled") }
        let requestID = UUID()
        return await withCheckedContinuation { continuation in
            permissionContinuations[requestID] = continuation
            let previous = lastPermissionTask
            let task = Task { @MainActor [weak self] in
                await previous?.value
                guard !Task.isCancelled else { return }
                let decision = await operation()
                self?.resolvePermission(requestID, decision: decision)
            }
            permissionTasks[requestID] = task
            lastPermissionTask = task
        }
    }

    private func resolvePermission(_ requestID: UUID, decision: AscendantPermissionDecision) {
        permissionTasks.removeValue(forKey: requestID)
        permissionContinuations.removeValue(forKey: requestID)?.resume(returning: decision)
    }
}

private struct ACPStoredTimelineSession: Codable {
    let sessionID: String
    let title: String
    let createdAt: Date
    let updatedAt: Date
    let isPrivate: Bool
    /// Missing in pre-Project session maps.
    let cwd: String?
    /// Missing in pre-Project session maps.
    let projectKind: Project.Kind?
    /// Missing in pre-Project session maps.
    let startedAt: Date?
}



private final class ACPUpdateRouter: @unchecked Sendable { // SAFETY: All access to routes and their continuations is serialized by lock.
    typealias Delivery = (update: ACPSessionUpdate, publish: Bool)

    private struct Route {
        let turn: ACPActiveTurn
        var promptWrite: (key: ACPRequestId, sequence: UInt64)?
        let continuation: AsyncStream<Delivery>.Continuation
        enum State { case pending, answered, idleBeforeResponse }
        var state = State.pending
        var cancelled = false
    }

    private let lock = NSLock()
    private var routes: [SessionKey: Route] = [:]

    func beginTurn(sessionID: String, turn: ACPActiveTurn) -> AsyncStream<Delivery> {
        let (stream, continuation) = AsyncStream<Delivery>.makeStream()
        lock.lock()
        defer { lock.unlock() }
        routes.updateValue(Route(turn: turn, continuation: continuation), forKey: sessionID.sessionKey)?.continuation.finish()
        return stream
    }

    func promptWritten(sessionID: String, requestID: ACPRequestId, sequence: UInt64) {
        lock.withLock { routes[sessionID.sessionKey]?.promptWrite = (requestID, sequence) }
    }

    func turn(sessionID: String, through writes: UInt64) -> ACPActiveTurn? {
        lock.withLock {
            guard let route = routes[sessionID.sessionKey], let sent = route.promptWrite, sent.sequence <= writes else { return nil }
            return route.turn
        }
    }

    /// Match the protocol layer's request key in stdout order. Only the Turn task
    /// validates insertion and binds the message ID. This closes the attribution
    /// window even when that task has not yet resumed.
    @MainActor
    func received(_ response: ACPJSONRPCResponse, through writes: UInt64) {
        let refused: ACPActiveTurn? = lock.withLock {
            guard let (sessionKey, route) = routes.first(where: { $0.value.promptWrite?.key == response.id }),
                  let sent = route.promptWrite, sent.sequence <= writes, route.state != .answered else { return nil }
            if response.error != nil || route.state == .idleBeforeResponse {
                routes.removeValue(forKey: sessionKey)?.continuation.finish()
                return response.error == nil ? nil : route.turn
            }
            routes[sessionKey]?.state = .answered
            return nil
        }
        // Close eligibility in the same actor turn as the routing decision.
        // The transport must not hand off the refusal before withdrawal.
        refused?.endPermissionRequests()
    }

    /// Suppress live updates received after cancellation without discarding
    /// the assistant text needed for the final result.
    func cancelTurn(sessionID: String) {
        lock.lock()
        defer { lock.unlock() }
        routes[sessionID.sessionKey]?.cancelled = true
    }

    func enqueue(sessionID: String, turn: ACPActiveTurn, _ update: ACPSessionUpdate) {
        lock.lock()
        defer { lock.unlock() }
        guard let route = routes[sessionID.sessionKey], route.turn === turn, route.state != .idleBeforeResponse else { return }
        switch update {
        case let .stateUpdate(state) where state.isIdle:
            route.continuation.yield((update, false))
            // Stop forwarding immediately. Further updates still belong
            // to the pending Turn until the prompt response (ADR 0019 §2).
            if route.state == .pending {
                routes[sessionID.sessionKey]?.state = .idleBeforeResponse
            } else {
                routes.removeValue(forKey: sessionID.sessionKey)
            }
            route.continuation.finish()
        case .agentMessageChunk, .agentMessage:
            route.continuation.yield((update, !route.cancelled))
        default:
            if !route.cancelled { route.continuation.yield((update, true)) }
        }
    }

    /// Returns true only if the stream was still waiting for idle.
    @discardableResult
    func endTurn(sessionID: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let route = routes.removeValue(forKey: sessionID.sessionKey) else { return false }
        route.continuation.finish()
        return route.state != .idleBeforeResponse
    }
}
