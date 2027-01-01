// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
@_spi(RuntimeHost) import GnosticCore
import Testing

// An in-process echo fixture for generic lifecycle coverage. Production
// Runtime integrations use ACP over stdio; this fixture is not a Runtime kind.

/// A test-only adapter fixture that echoes the prompt back.
///
/// It implements the mandatory contract and nothing else: no Workspace
/// consumption, no permission mediation, no optional capabilities.
@MainActor
final class EchoRuntimeBackend: RuntimeBackend {
    nonisolated var capabilities: RuntimeBackendOptionalSurfaces { [] }
    let identity: RuntimeInstanceIdentity
    private var timelines: [RuntimeInstanceTimeline]
    private var cancelled = false
    /// Runs before the backend answers a Turn.
    var onTurn: (@MainActor (_ timelineID: UUID) async -> Void)?
    /// Runs after the sink took the completion and before the Turn returns.
    var onCompletion: (@MainActor () async -> Void)?

    init(runtimeInstance: NodeManifest.RuntimeInstance, timelines: [NodeManifest.Timeline]) {
        let now = Date()
        identity = RuntimeInstanceIdentity(
            id: runtimeInstance.id,
            name: runtimeInstance.name,
            description: runtimeInstance.description,
            privateTimelineID: runtimeInstance.defaultTimelineID,
            primaryWorkspaceID: nil,
            lastActiveAt: now,
            createdAt: now,
            updatedAt: now,
            capabilities: RuntimeInstanceCapabilities(backendKind: "example-echo")
        )
        self.timelines = timelines.map {
            RuntimeInstanceTimeline(
                id: $0.id, title: $0.title, attachedWorkspaceIDs: [],
                runtimeInstanceID: runtimeInstance.id, isArchived: false, isPrivate: false,
                createdAt: now, updatedAt: now
            )
        }
    }

    /// Semantic checks the host cannot make. The envelope shape is already
    /// validated by `RuntimeBackendConfigurationValidator`.
    func validateConfiguration() throws {}

    func operatedTimelines() async throws -> [RuntimeInstanceTimeline] { timelines }

    func createTimeline(id: UUID, title: String) async throws -> RuntimeInstanceTimeline {
        let now = Date()
        let timeline = RuntimeInstanceTimeline(
            id: id, title: title, attachedWorkspaceIDs: [], runtimeInstanceID: identity.id,
            isArchived: false, isPrivate: false, createdAt: now, updatedAt: now
        )
        timelines.append(timeline)
        return timeline
    }

    func removeTimeline(id: UUID) async { timelines.removeAll { $0.id == id } }

    func renameTimeline(id: UUID, title: String) async throws -> RuntimeInstanceTimeline {
        guard let index = timelines.firstIndex(where: { $0.id == id }) else {
            throw RuntimeBackendError.timelineNotFound(id)
        }
        let current = timelines[index]
        let renamed = RuntimeInstanceTimeline(
            id: current.id, title: title, attachedWorkspaceIDs: current.attachedWorkspaceIDs,
            runtimeInstanceID: current.runtimeInstanceID, isArchived: current.isArchived,
            isPrivate: current.isPrivate, createdAt: current.createdAt, updatedAt: Date()
        )
        timelines[index] = renamed
        return renamed
    }

    /// Streams incremental output to `updates` and returns the final text.
    ///
    /// Both are required: a client watching the live stream sees the sink, and
    /// a caller that only awaits the result reads the return value.
    func runTurn(
        _ request: RuntimeBackendTurnRequest,
        updates: any RuntimeBackendUpdateSink
    ) async throws -> String {
        guard timelines.contains(where: { $0.id == request.timelineID }) else {
            throw RuntimeBackendError.timelineNotFound(request.timelineID)
        }
        cancelled = false
        await onTurn?(request.timelineID)

        let reply = "echo: \(request.message)"
        try await updates.append(
            RuntimeBackendUpdate(kind: .assistantText, text: reply)
        )
        if cancelled { throw RuntimeBackendError.cancelled }
        try await updates.append(
            RuntimeBackendUpdate(kind: .completion, terminal: true)
        )
        await onCompletion?()
        return reply
    }

    func cancel() async { cancelled = true }

    func shutdown() async {}
}

@Suite("In-process adapter fixture")
struct ExampleBackendTests {
    @Test("the fixture satisfies the adapter contract")
    @MainActor
    func exampleBackendRunsATurn() async throws {
        let runtimeInstanceID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000901")!
        let timelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000902")!
        let runtimeInstance = NodeManifest.RuntimeInstance(
            id: runtimeInstanceID, name: "Example", defaultTimelineID: timelineID,
            backend: .init(kind: "example-echo")
        )
        let backend = EchoRuntimeBackend(
            runtimeInstance: runtimeInstance,
            timelines: [.init(id: timelineID, title: "Default", runtimeInstanceID: runtimeInstanceID)]
        )

        try backend.validateConfiguration()
        #expect(try await backend.operatedTimelines().count == 1)

        let sink = RecordingUpdateSink()
        let result = try await backend.runTurn(
            RuntimeBackendTurnRequest(timelineID: timelineID, message: "hello"),
            updates: sink
        )

        #expect(result == "echo: hello")
        let kinds = await sink.kinds
        #expect(kinds == ["assistant_text", "completion"])
        #expect(await sink.terminalCount == 1)
    }

    @Test("the fixture registers through host SPI")
    @MainActor
    func exampleBackendIsRegisterable() {
        var registry = RuntimeAdapterRegistry()
        registry.registerBackend(kind: "example-echo") { runtimeInstance, _, _, timelines in
            EchoRuntimeBackend(runtimeInstance: runtimeInstance, timelines: timelines)
        }
        #expect(registry.registeredKinds.contains("example-echo"))
    }

    @Test("an unknown Timeline is rejected rather than silently served")
    @MainActor
    func unknownTimelineIsRejected() async throws {
        let runtimeInstanceID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000903")!
        let timelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000904")!
        let backend = EchoRuntimeBackend(
            runtimeInstance: .init(id: runtimeInstanceID, name: "Example", defaultTimelineID: timelineID, backend: .init(kind: "example-echo")),
            timelines: [.init(id: timelineID, title: "Default", runtimeInstanceID: runtimeInstanceID)]
        )

        await #expect(throws: RuntimeBackendError.self) {
            _ = try await backend.runTurn(
                RuntimeBackendTurnRequest(timelineID: UUID(), message: "hello"),
                updates: RecordingUpdateSink()
            )
        }
    }
}

/// Collects backend updates so a test can assert what a client would observe.
private actor RecordingUpdateSink: RuntimeBackendUpdateSink {
    private(set) var kinds: [String] = []
    private(set) var terminalCount = 0

    func append(_ update: RuntimeBackendUpdate) async throws {
        kinds.append(update.kind.rawValue)
        if update.terminal { terminalCount += 1 }
    }
}
