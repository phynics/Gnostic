// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
@testable import GnosticCore
import GnosticProtocol
import Testing

/// The wire values of each Call operation and channel, as 0.6.0 writes them
/// (issue #1042).
///
/// `Tests/Fixtures/Wire/0.6.0/` holds one file for each request, answer and
/// channel. A channel file holds the Gnostic value of the event, not the Axoloty
/// envelope. The files never change. A later release adds a folder.
@Suite("Wire compatibility with 0.6.0")
struct WireCompatibilityTests {
    /// Keys that a release after 0.6.0 adds, by file, as dotted paths such as
    /// `entries.stateCode`. Name each new key here.
    private static let addedKeys: [String: [String]] = [:]

    private static let directory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/Wire/0.6.0")

    @Test("Each registered operation and channel has golden bytes")
    func everyOperationHasGoldenBytes() throws {
        func short(_ name: String) -> String { name.replacingOccurrences(of: "me.atkn.gnostic.", with: "") }
        let required = CommunicationManager.registeredCallOperations.flatMap {
            ["\(short($0)).request.json", "\(short($0)).response.json"]
        } + CommunicationManager.registeredChannelIdentifiers.map {
            "channel.\(short($0).replacingOccurrences(of: ".", with: "-")).json"
        }
        let files = Set((try? FileManager.default.contentsOfDirectory(atPath: Self.directory.path)) ?? [])

        #expect(Set(required).subtracting(files).sorted() == [])
        // A file without a sample would never be checked.
        #expect(files.sorted() == WireSample.all.map(\.file).sorted())
        // The Node writes the first answer by hand and no client reads it. The
        // decoder of the second is private to its invoker.
        #expect(WireSample.all.filter { $0.decode == nil }.map(\.file).sorted() == [
            "permission.respond.response.json", "workspace.invoke.response.json", "workspace.invoke.response.success.json",
        ])
    }

    @Test("The current encoder keeps the recorded keys and values", arguments: WireSample.all)
    func currentEncoderKeepsTheRecordedKeys(_ sample: WireSample) async throws {
        let recorded = try Self.recorded(sample.file)
        var current = try Self.json(try await sample.encode())
        for path in Self.addedKeys[sample.file] ?? [] {
            let keys = path.split(separator: ".")[...]
            // A listed key must be new, or the list could hide a changed key.
            #expect(Self.removing(keys, from: recorded) == recorded, "\(path) is in the 0.6.0 file")
            current = Self.removing(keys, from: current)
        }

        #expect(try Self.canonical(current) == Self.canonical(recorded))
    }

    @Test("The current decoder reads the recorded bytes", arguments: WireSample.all.filter { $0.decode != nil })
    func currentDecoderReadsTheRecordedBytes(_ sample: WireSample) throws {
        let decode = try #require(sample.decode)
        let recorded = try Self.recorded(sample.file)
        // Encoding the decoded value again shows that no recorded key was dropped.
        let reread = try Self.json(try decode(Data(Self.canonical(recorded).utf8)))

        #expect(try Self.canonical(reread) == Self.canonical(recorded))
    }

    @Test("The 0.6.0 decoders read what the current encoder writes")
    func release060DecoderReadsCurrentAnswers() async throws {
        func read<Value: Decodable>(_ type: Value.Type, _ file: String) async throws {
            let sample = try #require(WireSample.all.first { $0.file == file })
            let data = try await sample.encode()
            #expect(throws: Never.self, "\(file)") { try JSONDecoder().decode(type, from: data) }
        }
        try await read(Release060.TimelineHistoryPage.self, "timeline.history.response.json")
        try await read(Release060.TimelineStatus.self, "timeline.status.response.json")
        try await read(Release060.TimelineStatus.self, "timeline.create.response.json")
        try await read(Release060.TimelineStatus.self, "timeline.update.response.json")
        try await read(Release060.TimelineListResult.self, "timeline.list.response.json")
        try await read(Release060.TurnResult.self, "turn.response.json")
        try await read(Release060.TurnReplay.self, "turn.replay.response.json")
        try await read(Release060.TurnUpdateEvent.self, "channel.turn-update.json")
        try await read(Release060.DiagnosticsPage<Release060.NodeDiagnostics>.self, "diagnostics.node.response.json")
        try await read(
            Release060.DiagnosticsPage<Release060.RuntimeInstanceDiagnostics>.self,
            "diagnostics.runtimeInstance.response.json"
        )
        try await read(Release060.TimelineDiagnostics.self, "diagnostics.timeline.response.json")

        func advertisement<Value: Decodable>(_ type: Value.Type, _ object: some Encodable) throws {
            let data = try JSONEncoder().encode(object)
            #expect(throws: Never.self, "\(type)") { try JSONDecoder().decode(type, from: data) }
        }
        try advertisement(Release060.RuntimeInstanceAdvertisement.self, WireValues.runtimeInstanceObject())
        try advertisement(Release060.TimelineAdvertisement.self, WireValues.timelineObject())
        try advertisement(Release060.WorkspaceAdvertisement.self, WireValues.workspaceObject())
        try advertisement(Release060.WorkspaceToolAdvertisement.self, WireValues.workspaceToolObject())

        let update = try #require(WireSample.all.first { $0.file == "channel.turn-update.json" })
        let event = try JSONSerialization.jsonObject(with: try await update.encode())
        #expect(Release060.hasPermissionDetail(["privateData": event]))
    }

    private static func recorded(_ file: String) throws -> GnosticJSONValue {
        try json(try Data(contentsOf: directory.appendingPathComponent(file)))
    }

    private static func json(_ data: Data) throws -> GnosticJSONValue {
        try JSONDecoder().decode(GnosticJSONValue.self, from: data)
    }

    private static func canonical(_ value: GnosticJSONValue) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    /// Removes the key at the end of a path, in each element of an array on the way.
    private static func removing(_ path: ArraySlice<Substring>, from value: GnosticJSONValue) -> GnosticJSONValue {
        guard let head = path.first.map(String.init) else { return value }
        switch value {
        case let .array(elements):
            return .array(elements.map { removing(path, from: $0) })
        case var .dictionary(fields):
            if path.count == 1 {
                fields[head] = nil
            } else if let child = fields[head] {
                fields[head] = removing(path.dropFirst(), from: child)
            }
            return .dictionary(fields)
        default:
            return value
        }
    }
}

/// One golden file with the code that writes and reads its value today.
struct WireSample: Sendable, CustomTestStringConvertible {
    let file: String
    let encode: @Sendable () async throws -> Data
    /// Reads the bytes with the current decoder and encodes the value again.
    let decode: (@Sendable (Data) throws -> Data)?

    var testDescription: String { file }

    private static func value<Value: Codable & Sendable>(_ file: String, _ value: Value) -> Self {
        Self(
            file: file,
            encode: { try GnosticWirePayload.encode(value, context: file) },
            decode: { try GnosticWirePayload.encode(JSONDecoder().decode(Value.self, from: $0), context: file) }
        )
    }

    /// An answer that only a Call handler writes.
    private static func handled(_ file: String, _ handle: @escaping @Sendable () async throws -> CallHandlerResult) -> Self {
        Self(
            file: file,
            encode: {
                guard case let .success(result, _) = try await handle() else {
                    throw NodeRuntimeError.turnFailed("\(file): the handler did not answer")
                }
                return Data(result.utf8)
            },
            decode: nil
        )
    }

    static let all: [Self] = [
        value("workspace.invoke.request.json", WireValues.invocation),
        handled("workspace.invoke.response.json") {
            try await WireValues.invoke(returning: BackendWorkspaceResult(message: "No such file.", isSuccess: false))
        },
        handled("workspace.invoke.response.success.json") {
            try await WireValues.invoke(returning: .success("file contents"))
        },
        value("turn.request.json", WireValues.turnRequest),
        value("turn.response.json", TurnResult(clientTurnID: "turn-1", text: "Two files.", replayed: true)),
        value("turn.replay.request.json", TurnReplayRequest(
            timelineID: WireValues.timelineID, clientTurnID: "turn-1", message: "List the files.", afterSequence: 4
        )),
        value("turn.replay.response.json", TurnReplay(
            updates: [WireValues.update], compacted: true, terminal: true, conflict: true, nextSequence: 7
        )),
        value("turn.cancel.request.json", TurnCancellationRequest(timelineID: WireValues.timelineID, clientTurnID: "turn-1")),
        value("turn.cancel.response.json", TurnCancellationResult(cancelled: true)),
        value("permission.respond.request.json", WireValues.permissionResponse),
        handled("permission.respond.response.json") { try await WireValues.respondToPermission() },
        value("workspace.list.request.json", WorkspaceListRequest(offset: 16, limit: 8)),
        value("workspace.list.response.json", WorkspaceListResult(
            workspaces: [WorkspaceListing(id: WireValues.workspaceID, name: "notes", status: .unsupported)], nextOffset: 1
        )),
        value("workspace.attach.request.json", WireValues.workspaceOps),
        value("workspace.attach.response.json", WorkspaceMutationResult(accepted: true)),
        value("workspace.detach.request.json", WireValues.workspaceOps),
        value("workspace.detach.response.json", WorkspaceMutationResult(accepted: true)),
        // One request carries a change or names a page, never both.
        value("session.config.request.json", SessionConfigRequest(
            target: WireValues.sessionTarget, change: SessionConfigChange(configId: "model", value: "large")
        )),
        value("session.config.request.page.json", SessionConfigRequest(
            target: WireValues.sessionTarget, revision: 4, offset: SessionConfigPage.pageBytes
        )),
        value("session.config.response.json", SessionConfigPage(
            notice: WireValues.sessionNotice, offset: SessionConfigPage.pageBytes,
            bytes: Data(#"[{"configId":"model","currentValue":"large"}]"#.utf8).base64EncodedString(), more: true
        )),
        value("timeline.status.request.json", TimelineStatusRequest(timelineID: WireValues.timelineID)),
        value("timeline.status.response.json", WireValues.status),
        value("timeline.history.request.json", TimelineHistoryRequest(
            timelineID: WireValues.timelineID, anchor: .before(cursor: "cursor-start"), limit: 8
        )),
        value("timeline.history.response.json", WireValues.historyPage),
        value("timeline.create.request.json", TimelineCreateRequest(
            title: "Daily", runtimeInstanceID: WireValues.runtimeID, project: .local("/srv/project")
        )),
        value("timeline.create.response.json", WireValues.status),
        value("timeline.list.request.json", TimelineListRequest(offset: 16, limit: 8)),
        value("timeline.list.response.json", TimelineListResult(timelines: [WireValues.status], nextOffset: 17)),
        value("timeline.update.request.json", TimelineUpdateRequest(timelineID: WireValues.timelineID, title: "Weekly")),
        value("timeline.update.response.json", WireValues.status),
        value("timeline.project-roots.request.json", TimelineProjectRootsRequest(runtimeInstanceID: WireValues.runtimeID)),
        value("timeline.project-roots.response.json", TimelineProjectRootsResult(roots: ["/srv/projects", "/srv/other"])),
        // A Node request names no subject.
        value("diagnostics.node.request.json", DiagnosticsPageRequest(id: nil, cursor: WireValues.diagnosticsCursor)),
        value("diagnostics.node.response.json", DiagnosticsPage(
            snapshot: WireValues.nodeDiagnostics, totalItems: 4, nextCursor: WireValues.diagnosticsCursor
        )),
        value("diagnostics.runtimeInstance.request.json", DiagnosticsPageRequest(
            id: WireValues.runtimeID, cursor: WireValues.diagnosticsCursor
        )),
        value("diagnostics.runtimeInstance.response.json", DiagnosticsPage(
            snapshot: RuntimeInstanceDiagnostics(
                runtimeInstance: WireValues.runtimeSummary, description: "acp",
                timelines: [WireValues.timelineSummary]
            ),
            totalItems: 2, nextCursor: WireValues.diagnosticsCursor
        )),
        value("diagnostics.timeline.request.json", DiagnosticsTargetRequest(id: WireValues.timelineID)),
        value("diagnostics.timeline.response.json", TimelineDiagnostics(
            timeline: WireValues.timelineSummary,
            workspaces: [WireValues.workspaceSummary],
            sessionRecovery: DiagnosticsTimelineSessionRecovery(state: .ambiguous, contextWasLost: true, message: "The result is unknown."),
            journal: DiagnosticsTimelineJournal(state: .quarantined, message: "The journal is read-only.")
        )),
        value("channel.permission-response.json", WireValues.permissionResponse),
        value("channel.turn-update.json", TurnUpdateStore.Event(
            timelineID: WireValues.timelineID, clientTurnID: "turn-1", update: WireValues.update
        )),
        value("channel.session-config-update.json", WireValues.sessionNotice),
        // The answer of each operation that fails.
        value("failure.json", GnosticProtocolFailure(
            reasonCode: "turnConflict", message: "clientTurnID was already used with different content",
            statusCode: 409, retryable: true
        )),
    ]
}

/// The values in the golden files. Each optional field has a value, and a field
/// with a default has another one where the operation permits it.
private enum WireValues {
    static let timelineID = UUID(uuidString: "06000000-0000-4000-8000-000000000001")!
    static let workspaceID = UUID(uuidString: "06000000-0000-4000-8000-000000000002")!
    static let runtimeID = UUID(uuidString: "06000000-0000-4000-8000-000000000003")!
    static let nodeID = UUID(uuidString: "06000000-0000-4000-8000-000000000004")!
    static let providerID = "06000000-0000-4000-8000-000000000005"
    static let toolObjectID = "06000000-0000-4000-8000-000000000006"
    static let date = Date(timeIntervalSinceReferenceDate: 1000)
    static let diagnosticsCursor = "16:" + String(repeating: "0123456789abcdef", count: 4)

    static let invocation = WorkspaceInvocation(
        timelineID: timelineID, permissionApproved: true, workspaceID: workspaceID, providerID: providerID,
        toolID: "read", arguments: ["path": "notes/today.md", "limit": 20, "follow": true]
    )

    static let turnRequest: TurnRequest = {
        var request = TurnRequest(message: "List the files.", timelineID: timelineID, clientTurnID: "turn-1")
        request.expectedOptions = ["model": "large", "thinking": true]
        return request
    }()

    static let permissionResponse = TurnPermissionResponse(
        correlationID: "permission-1", timelineID: timelineID, clientTurnID: "turn-1", approved: false,
        targetProviderID: providerID, unavailableReason: "permissionUnanswered"
    )

    static let workspaceOps = WorkspaceOpsRequest(workspaceID: workspaceID, timelineID: timelineID)
    static let sessionTarget = SessionConfigTarget(timelineID: timelineID, runtimeID: runtimeID)
    static let sessionNotice = SessionConfigNotice(protocolMajor: 3, target: sessionTarget, revision: 4)

    static let status: TimelineStatus = {
        var status = TimelineStatus(
            timelineID: timelineID, title: "Daily", attachedWorkspaceIDs: [workspaceID], isArchived: true,
            isPrivate: true, runtimeInstanceID: runtimeID, project: .local("/srv/project")
        )
        status.activity = .waiting
        return status
    }()

    static let historyPage = TimelineHistoryPage(
        timelineID: timelineID,
        entries: [
            TimelineHistoryEntry(
                clientTurnID: "turn-1", turnSequence: 3, part: 0, kind: .prompt, text: "List the files.",
                timestamp: date, turnIsRunning: true
            ),
            TimelineHistoryEntry(
                clientTurnID: "turn-1", turnSequence: 3, part: 1, kind: .assistantText, text: "Two files.",
                timestamp: date
            ),
            TimelineHistoryEntry(
                clientTurnID: "turn-1", turnSequence: 3, part: 2, kind: .outcome, outcome: .cancelled, timestamp: date
            ),
        ],
        startCursor: "cursor-start", endCursor: "cursor-end", hasMore: true, journalState: .quarantined
    )

    private static let plan = TurnPlan(
        planID: "plan-1",
        entries: [TurnPlanEntry(content: "Read the files", priority: "high", status: "in_progress")],
        truncated: true
    )
    private static let tool = TurnToolState(toolCallID: "tool-1", title: "Read", status: .inProgress, content: "reading")

    static let update = TurnUpdate(
        sequence: 7,
        kind: .permissionState,
        text: "Waiting.",
        toolState: tool,
        toolStates: [tool],
        permissionState: TurnPermissionState(
            correlationID: "permission-1", toolCallID: "tool-1", title: "Run a command", status: "pending",
            detail: TurnPermissionDetail(kind: .command, text: "ls notes", cwd: "/srv/project", truncated: true),
            titleTruncated: true, detailUnavailable: true
        ),
        permissionStates: [TurnPermissionState(
            correlationID: "permission-0", toolCallID: "tool-0", title: "Read a file", status: .selected
        )],
        plan: plan,
        plans: [plan],
        terminal: true,
        reasonCode: "cancelled",
        statusCode: 499,
        retryable: true
    )

    static let runtimeSummary = DiagnosticsRuntimeInstanceSummary(
        id: runtimeID, name: "Reference Runtime", health: .failed, quarantined: true
    )
    static let timelineSummary = DiagnosticsTimelineSummary(id: timelineID, title: "Daily", runtimeInstanceID: runtimeID)
    static let workspaceSummary = DiagnosticsWorkspaceSummary(id: workspaceID, uri: "workspace://notes", status: .unavailable)

    static let nodeDiagnostics = NodeDiagnostics(
        nodeID: nodeID,
        label: "build host",
        runtimeInstances: [runtimeSummary],
        timelines: [timelineSummary],
        workspaces: [workspaceSummary],
        turns: DiagnosticsTurnCounters(inFlight: 1, completed: 2, observationPending: 3, observationClosed: true),
        observer: DiagnosticsObserverDrain(
            liveObservations: 1, cleanupFailures: 2, retainedInFlight: 3, retainedCompleted: 4, retainedTombstones: 5
        )
    )

    static func invoke(returning result: BackendWorkspaceResult) async throws -> CallHandlerResult {
        let workspace = await StubWorkspace(id: workspaceID, result: result)
        let provider = MultiplexedWorkspaceProvider(
            workspaces: [workspaceID: workspace],
            workspaceStatus: { _ in .available },
            setWorkspaceStatus: { _, _ in true },
            callerBoundAuthorization: { _, _, _ in true },
            admitInvocation: { _, _, _ in true },
            isAvailable: { true }
        )
        let payload = try GnosticWirePayload.encode(invocation, context: "workspace.invoke request")
        return try await provider.handle(parameters: String(decoding: payload, as: UTF8.self))
    }

    static func respondToPermission() async throws -> CallHandlerResult {
        let coordinator = PermissionCoordinator(updates: TurnUpdateStore())
        let request = BackendPermissionRequest(
            correlationID: permissionResponse.correlationID, timelineID: timelineID,
            clientTurnID: permissionResponse.clientTurnID, toolCallID: "tool-1", title: "Run a command"
        )
        let waiting = Task { await coordinator.requestApproval(for: request) }
        defer { waiting.cancel() }
        while await coordinator.pendingCount == 0 {
            try await Task.sleep(for: .milliseconds(1))
        }
        let payload = try GnosticWirePayload.encode(permissionResponse, context: "permission.respond request")
        return try await PermissionProvider(coordinator: coordinator)
            .handle(parameters: String(decoding: payload, as: UTF8.self))
    }

    // The advertisements have golden bytes in `ProjectionWireGoldenTests`.

    static func runtimeInstanceObject() -> GnosticRuntimeInstanceObject {
        GnosticRuntimeInstanceObject(
            id: runtimeID, name: "Reference Runtime", kind: "acp", nodeID: nodeID, version: "1.2.3",
            launchFingerprint: "fingerprint-1", health: .healthy, rawCapabilities: ["loadSession": true]
        )
    }

    static func timelineObject() -> GnosticTimelineObject {
        GnosticTimelineObject(
            id: timelineID, title: "Daily", attachedWorkspaceIDs: [workspaceID], runtimeInstanceID: runtimeID,
            isArchived: true, isPrivate: true, createdAt: date, updatedAt: date, nodeID: nodeID
        )
    }

    private static let toolDefinition = GnosticWorkspaceToolDefinition(
        id: "read", name: "Read", description: "Reads a file", parametersSchema: ["type": "object"],
        usageExample: "read path", requiresPermission: true
    )

    static func workspaceObject() -> GnosticWorkspaceObject {
        GnosticWorkspaceObject(workspace: GnosticWorkspaceReference(
            id: workspaceID, uri: "workspace://notes", trustLevel: .restricted, status: .active,
            tools: [toolDefinition], createdAt: date
        ))
    }

    static func workspaceToolObject() -> GnosticWorkspaceToolObject {
        let object = GnosticWorkspaceToolObject(workspaceID: workspaceID, definition: toolDefinition, page: 2)
        object.objectId = CoatyUUID(uuidString: toolObjectID)!
        return object
    }
}

@MainActor
private final class StubWorkspace: LocalWorkspace {
    let reference: BackendWorkspaceReference
    private let result: BackendWorkspaceResult

    init(id: UUID, result: BackendWorkspaceResult) {
        reference = BackendWorkspaceReference(id: id, uri: "workspace://notes", status: .available)
        self.result = result
    }

    func listTools() async throws -> [BackendWorkspaceTool] {
        [BackendWorkspaceTool(id: "read", name: "Read", description: "Reads a file")]
    }

    func executeTool(id _: String, parameters _: [String: GnosticJSONValue]) async throws -> BackendWorkspaceResult { result }
}
