// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
@_spi(RuntimeHost) @testable import GnosticCore
import GnosticClient
import GnosticProtocol
import Testing

extension BackendLifecycleTests {
    @Test("diagnostics read live payload-free state without mutating it")
    @MainActor
    func diagnosticsReadLiveStateWithoutMutation() async throws {
        let ascendantID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000361")!
        let timelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000362")!
        let probe = LifecycleBackendProbe()
        let runtime = try await NodeRuntime(
            plan: makeManifest(
                ascendants: [.init(id: ascendantID, name: "First", defaultTimelineID: timelineID, kind: "lifecycle-fixture")],
                timelines: [.init(id: timelineID, title: "First", operatingAscendantID: ascendantID)]
            ).compileLaunchPlan(),
            adapters: makeAdapters(probe: probe, outcomes: [ascendantID: [.success]])
        )
        try await runtime.start()
        defer { Task { @MainActor in await runtime.shutdown() } }

        let node = await runtime.diagnosticsNodeSnapshot()
        #expect(node.runtimeInstances.contains { $0.id == ascendantID && !$0.quarantined })
        #expect(node.timelines.contains { $0.id == timelineID && $0.runtimeInstanceID == ascendantID })
        #expect(node.turns.inFlight == 0)

        let ascendant = try await runtime.diagnosticsAscendantSnapshot(ascendantID)
        #expect(ascendant.runtimeInstance.id == ascendantID)

        let timeline = try await runtime.diagnosticsTimelineSnapshot(timelineID)
        #expect(timeline.timeline.id == timelineID)

        // Reading diagnostics does not change canonical state.
        #expect(await runtime.snapshot().timelineIDs == [timelineID])
        #expect(await runtime.backendHealth(for: ascendantID) == .healthy)

        let unknownAscendant = UUID()
        await #expect(throws: NodeRuntimeError.unknownAscendant(unknownAscendant)) {
            _ = try await runtime.diagnosticsAscendantSnapshot(unknownAscendant)
        }
        let unknownTimeline = UUID()
        await #expect(throws: NodeRuntimeError.missingTimeline(unknownTimeline)) {
            _ = try await runtime.diagnosticsTimelineSnapshot(unknownTimeline)
        }
    }

    @Test("diagnostics describe a journaled live Session as last confirmed, not currently connected")
    @MainActor
    func diagnosticsDescribeJournaledLiveSessionTruthfully() async throws {
        let ascendantID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000365")!
        let timelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000366")!
        let nodeID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000367")!
        let stateDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("journaled-live-diagnostics-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: stateDirectory) }
        let nodeJournalDirectory = stateDirectory.appendingPathComponent(nodeID.uuidString.lowercased(), isDirectory: true)
        let journals = TimelineJournalStore(directoryURL: nodeJournalDirectory)
        let journalRecorder = TimelineJournalRecorder(journals: journals)
        try await journals.ensureTimelineCreated(
            timelineID: timelineID,
            title: "Journaled live Session",
            runtimeInstanceID: ascendantID,
            attachments: []
        )
        try await journalRecorder.appendSessionTransition(
            timelineID: timelineID,
            sessionID: "previous-runtime-session",
            runtimeInstanceID: ascendantID,
            state: .live,
            projectKind: nil,
            cwd: "/original/project"
        )

        let probe = LifecycleBackendProbe()
        var adapters = NodeRuntimeAdapters.default
        adapters.ascendants.registerBackend(kind: "lifecycle-fixture") { ascendant, _, _, timelines in
            LifecycleFixtureBackend(ascendant: ascendant, timelines: timelines, probe: probe, outcome: .success)
        }
        let manifest = NodeManifest(
            broker: .init(host: "127.0.0.1", port: 1883, namespace: "journaled-live-diagnostics"),
            node: .init(id: nodeID),
            ascendants: [.init(id: ascendantID, name: "First", defaultTimelineID: timelineID, kind: "lifecycle-fixture")],
            timelines: [.init(id: timelineID, title: "Journaled live Session", operatingAscendantID: ascendantID)]
        )
        let runtime = try await NodeRuntime(
            plan: manifest.compileLaunchPlan(),
            adapters: adapters,
            timelineJournalDirectory: stateDirectory
        )
        try await runtime.start()
        defer { Task { @MainActor in await runtime.shutdown() } }

        let timeline = try await runtime.diagnosticsTimelineSnapshot(timelineID)
        #expect(timeline.sessionRecovery?.state == .live)
        #expect(timeline.sessionRecovery?.message == "The journal records the Session as last confirmed live. Its current Runtime connection has not been verified.")
    }

    @Test("Node and Timeline diagnostics redact credentials without changing Workspace identity")
    @MainActor
    func diagnosticsRedactWorkspaceCredentials() async throws {
        let runtimeID = UUID(), timelineID = UUID(), workspaceID = UUID()
        let uri = "workspace://user:secret@host.example:8443/repo?token=private#fragment"
        let manifest = NodeManifest(
            broker: .init(host: "127.0.0.1", port: 1883, namespace: "diagnostics-\(UUID().uuidString.lowercased())"),
            node: .init(id: UUID()),
            ascendants: [.init(id: runtimeID, name: "First", defaultTimelineID: timelineID, kind: "lifecycle-fixture")],
            timelines: [.init(
                id: timelineID, title: "Configured", operatingAscendantID: runtimeID,
                attachments: [.network(workspaceID, uri: uri)]
            )]
        )
        let runtime = try await NodeRuntime(
            plan: manifest.compileLaunchPlan(),
            adapters: makeAdapters(probe: LifecycleBackendProbe(), outcomes: [runtimeID: [.success]])
        )
        try await runtime.start()
        defer { Task { @MainActor in await runtime.shutdown() } }
        let node = await runtime.diagnosticsNodeSnapshot()
        let timeline = try await runtime.diagnosticsTimelineSnapshot(timelineID)
        for summaries in [node.workspaces, timeline.workspaces] {
            #expect(summaries.map(\.id) == [workspaceID])
            #expect(summaries.map(\.uri) == ["workspace://host.example:8443/repo"])
        }
        #expect(await runtime.workspaceReference(id: workspaceID)?.uri == uri)
    }

    @Test("diagnostics report a quarantined Timeline journal as read-only without a path or frame")
    @MainActor
    func diagnosticsReportQuarantinedJournal() async throws {
        let ascendantID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000375")!
        let timelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000376")!
        let nodeID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000377")!
        let stateDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("quarantined-diagnostics-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: stateDirectory) }
        let nodeJournalDirectory = stateDirectory.appendingPathComponent(nodeID.uuidString.lowercased(), isDirectory: true)
        let journals = TimelineJournalStore(directoryURL: nodeJournalDirectory)
        try await journals.ensureTimelineCreated(
            timelineID: timelineID,
            title: "Quarantined",
            runtimeInstanceID: ascendantID,
            attachments: []
        )
        let url = TimelineJournalStore.fileURL(for: timelineID, in: nodeJournalDirectory)
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("0000000000000000 1700000000000 {\"invalid\":true}\n".utf8))
        try handle.close()

        var adapters = NodeRuntimeAdapters.default
        adapters.ascendants.registerBackend(kind: "lifecycle-fixture") { ascendant, _, _, timelines in
            LifecycleFixtureBackend(ascendant: ascendant, timelines: timelines, probe: LifecycleBackendProbe(), outcome: .success)
        }
        let manifest = NodeManifest(
            broker: .init(host: "127.0.0.1", port: 1883, namespace: "quarantined-diagnostics"),
            node: .init(id: nodeID),
            ascendants: [.init(id: ascendantID, name: "First", defaultTimelineID: timelineID, kind: "lifecycle-fixture")],
            timelines: [.init(id: timelineID, title: "Quarantined", operatingAscendantID: ascendantID)]
        )
        let runtime = try await NodeRuntime(
            plan: manifest.compileLaunchPlan(),
            adapters: adapters,
            timelineJournalDirectory: stateDirectory
        )
        try await runtime.start()
        defer { Task { @MainActor in await runtime.shutdown() } }

        let timeline = try await runtime.diagnosticsTimelineSnapshot(timelineID)
        #expect(timeline.journal?.state == .quarantined)
        let message = try #require(timeline.journal?.message)
        #expect(message.contains("quarantined"))
        #expect(message.contains("read-only"))
        for leak in [stateDirectory.path, "timeline-", ".jsonl", "checksum", "0000000000000000"] {
            #expect(!message.contains(leak), "The diagnostic message leaks \(leak).")
        }
    }

    enum ContextLoss: Sendable {
        case none, confirmed, abandoned, both
    }

    @Test("diagnostics disclose a prior context loss once, whatever Session state follows it", arguments: [
        (TimelineJournalSessionState.live, ContextLoss.confirmed, "The journal records the Session as last confirmed live. Its current Runtime connection has not been verified. A prior Runtime Session was lost; its context was not reconstructed."),
        (.ambiguous, .confirmed, "The Runtime Session outcome is ambiguous. Gnostic blocks prompts and Session creation for this Timeline. A prior Runtime Session was lost; its context was not reconstructed."),
        (.resumable, .confirmed, "A prior Runtime Session was definitively lost. Gnostic did not reconstruct its context in a replacement Session."),
        (.resumable, .none, ""),
        (.ambiguous, .both, "The Runtime Session outcome is ambiguous. Gnostic blocks prompts and Session creation for this Timeline. An operator abandoned a Session with unknown outcome. Another was lost."),
        (.lost, .abandoned, "An operator abandoned a Session. Its execution outcome remains unknown."),
        (.resumable, .abandoned, "An operator abandoned a Session. Its execution outcome remains unknown."),
        (.live, .abandoned, "The journal records the Session as last confirmed live. Its current Runtime connection has not been verified. An operator abandoned a Session. Its execution outcome remains unknown."),
    ], [false, true])
    @MainActor
    func diagnosticsDiscloseContextLossOnce(
        _ expectation: (state: TimelineJournalSessionState, loss: ContextLoss, message: String), replacedUnusedSession: Bool
    ) async throws {
        let state = expectation.state
        // The whole message must fit the bounded label of the wire format.
        let replacement = replacedUnusedSession ? "A Session that accepted no prompt was replaced; it had no context." : ""
        let expectedMessage = [expectation.message, replacement].filter { !$0.isEmpty }.joined(separator: " ")
        let ascendantID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000375")!
        let timelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000376")!
        let nodeID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000377")!
        let stateDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("journaled-lost-then-live-diagnostics-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: stateDirectory) }
        let nodeJournalDirectory = stateDirectory.appendingPathComponent(nodeID.uuidString.lowercased(), isDirectory: true)
        let journals = TimelineJournalStore(directoryURL: nodeJournalDirectory)
        let journalRecorder = TimelineJournalRecorder(journals: journals)
        try await journals.ensureTimelineCreated(
            timelineID: timelineID,
            title: "Lost then live Session",
            runtimeInstanceID: ascendantID,
            attachments: []
        )
        if replacedUnusedSession {
            try await journalRecorder.appendSessionTransition(
                timelineID: timelineID,
                sessionID: "unused-runtime-session",
                runtimeInstanceID: ascendantID,
                state: .live,
                projectKind: nil,
                cwd: "/original/project",
                unused: true
            )
        }
        if expectation.loss == .abandoned || expectation.loss == .both {
            let journal = try await journals.journal(for: timelineID)
            try await journal.append(.sessionTransition(
                sessionID: "abandoned", runtimeInstanceID: ascendantID, state: .lost,
                projectKind: .local, cwd: "/original/project", operatorAbandoned: true
            ))
        }
        if expectation.loss == .confirmed || expectation.loss == .both {
            try await journalRecorder.appendSessionTransition(
                timelineID: timelineID,
                sessionID: "lost-runtime-session",
                runtimeInstanceID: ascendantID,
                state: .lost,
                projectKind: nil,
                cwd: "/original/project"
            )
        }
        if state != .lost {
            try await journalRecorder.appendSessionTransition(
                timelineID: timelineID,
                sessionID: "previous-runtime-session",
                runtimeInstanceID: ascendantID,
                state: state,
                projectKind: nil,
                cwd: "/original/project"
            )
        }

        let probe = LifecycleBackendProbe()
        var adapters = NodeRuntimeAdapters.default
        adapters.ascendants.registerBackend(kind: "lifecycle-fixture") { ascendant, _, _, timelines in
            LifecycleFixtureBackend(ascendant: ascendant, timelines: timelines, probe: probe, outcome: .success)
        }
        let manifest = NodeManifest(
            broker: .init(host: "127.0.0.1", port: 1883, namespace: "journaled-lost-then-live-diagnostics"),
            node: .init(id: nodeID),
            ascendants: [.init(id: ascendantID, name: "First", defaultTimelineID: timelineID, kind: "lifecycle-fixture")],
            timelines: [.init(id: timelineID, title: "Lost then live Session", operatingAscendantID: ascendantID)]
        )
        let runtime = try await NodeRuntime(
            plan: manifest.compileLaunchPlan(),
            adapters: adapters,
            timelineJournalDirectory: stateDirectory
        )
        try await runtime.start()
        defer { Task { @MainActor in await runtime.shutdown() } }

        let timeline = try await runtime.diagnosticsTimelineSnapshot(timelineID)
        #expect(timeline.sessionRecovery?.contextWasLost == (expectation.loss != .none))
        #expect(timeline.sessionRecovery?.message == (expectedMessage.isEmpty ? nil : expectedMessage))
    }

    @Test("a running Node serves capability-gated diagnostics to a consumer")
    @MainActor
    func runningNodeServesDiagnosticsToConsumer() async throws {
        let ascendantID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000363")!
        let timelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000364")!
        let namespace = "diagnostics-e2e-\(UUID().uuidString.lowercased())"
        let probe = LifecycleBackendProbe()
        let runtime = try await NodeRuntime(
            plan: makeManifest(
                namespace: namespace,
                ascendants: [.init(id: ascendantID, name: "First", defaultTimelineID: timelineID, kind: "lifecycle-fixture")],
                timelines: [.init(id: timelineID, title: "First", operatingAscendantID: ascendantID)]
            ).compileLaunchPlan(),
            adapters: makeAdapters(probe: probe, outcomes: [ascendantID: [.success]])
        )
        try await runtime.start()
        defer { Task { @MainActor in await runtime.shutdown() } }

        let session = try GnosticConsumerSession(
            broker: GnosticBrokerSettings(host: "127.0.0.1", port: 1883, namespace: namespace, transport: .mqtt),
            connectTimeout: .seconds(3),
            discoverTimeout: .seconds(2)
        )
        do {
            try await session.start()
            try await session.discover()
            let client = try session.diagnosticsClient(timeout: .seconds(2))

            let node = try await client.node()
            #expect(node.runtimeInstances.contains { $0.id == ascendantID })
            #expect(node.timelines.contains { $0.id == timelineID })

            let ascendant = try await client.runtimeInstance(ascendantID)
            #expect(ascendant.runtimeInstance.id == ascendantID)

            let timeline = try await client.timeline(timelineID)
            #expect(timeline.timeline.id == timelineID)
        } catch {
            await session.stop()
            throw error
        }
        await session.stop()
    }
}
