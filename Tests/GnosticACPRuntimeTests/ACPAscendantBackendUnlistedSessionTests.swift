// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
@testable import GnosticACPRuntime
@_spi(RuntimeHost) import GnosticCore
@testable import GnosticCore
import GnosticProtocol
import Testing

/// Sessions that Gnostic stored and the Runtime does not list (#845).
extension ACPAscendantBackendTests {
    /// A Node with one Runtime and two Timelines. The Runtime stops at the next
    /// prompt when ``armCrash()`` removed the marker.
    @MainActor
    private struct UnlistedSessionNode {
        let directory: URL
        let first = UUID(), second = UUID(), workspaceID = UUID()
        let manifest: NodeManifest
        let adapters: NodeRuntimeAdapters
        private var crashMarker: URL { directory.appendingPathComponent("crashed-once") }
        private var agentState: URL { directory.appendingPathComponent("agent-sessions.json") }

        init(directory: URL, settings: [String: ManifestJSONValue]) throws {
            self.directory = directory
            let runtimeID = UUID()
            var settings = settings
            settings["env.GNOSTIC_ACP_FIXTURE_CRASH_ONCE_FILE"] = .string(directory.appendingPathComponent("crashed-once").path)
            manifest = NodeManifest(
                broker: .init(host: "127.0.0.1", port: 1883, namespace: "acp-unlisted-\(UUID().uuidString.lowercased())"),
                node: .init(id: UUID()),
                ascendants: [.init(
                    id: runtimeID, name: "Runtime", defaultTimelineID: first,
                    backend: .init(kind: ACPAscendantBackend.kind, settings: settings)
                )],
                timelines: [
                    .init(id: first, title: "First", operatingAscendantID: runtimeID),
                    .init(id: second, title: "Second", operatingAscendantID: runtimeID),
                ],
                workspaces: [.init(id: workspaceID, name: "Search", uri: "workspace://search", kind: "unlisted-fixture")]
            )
            var adapters = NodeRuntimeAdapters.default
            adapters.ascendants.registerBackend(
                kind: ACPAscendantBackend.kind, settings: ACPAscendantBackend.settingsSchema
            ) { ascendant, configuration, services, timelines in
                try ACPAscendantBackend(
                    ascendant: ascendant, configuration: configuration, services: services, timelines: timelines
                )
            }
            adapters.workspaces.registerProduct(kind: "unlisted-fixture") { configuration in
                SearchWorkspace(reference: .init(
                    id: configuration.id, uri: configuration.uri, status: .available, tools: [SearchWorkspace.tool]
                ))
            }
            self.adapters = adapters
            try Data("ready".utf8).write(to: crashMarker)
        }

        func run(_ body: (NodeRuntime) async throws -> Void) async throws {
            let node = try await NodeRuntime(
                plan: manifest.compileLaunchPlan(), adapters: adapters,
                timelineJournalDirectory: directory.appendingPathComponent("journals", isDirectory: true)
            )
            do {
                try await node.start()
                try await body(node)
            } catch {
                await node.shutdown()
                throw error
            }
            await node.shutdown()
        }

        func turn(_ message: String, on timelineID: UUID, _ node: NodeRuntime) async throws -> String {
            try await node.turn(.init(message: message, timelineID: timelineID, clientTurnID: UUID().uuidString)).text
        }

        /// Stops the Runtime in a Turn, which is on the first Timeline by default.
        func crash(_ node: NodeRuntime, message: String = "crash", on timelineID: UUID? = nil) async throws {
            try FileManager.default.removeItem(at: crashMarker)
            await #expect(throws: TurnError.self) { _ = try await turn(message, on: timelineID ?? first, node) }
        }

        /// Reads a copy, because opening a journal appends a record, which would
        /// interfere with the running Node.
        func session(of timelineID: UUID) async throws -> TimelineJournalSessionProjection {
            let copy = directory.appendingPathComponent("journal-copy-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.copyItem(
                at: directory.appendingPathComponent("journals", isDirectory: true)
                    .appendingPathComponent(manifest.node.id.uuidString.lowercased(), isDirectory: true),
                to: copy
            )
            defer { try? FileManager.default.removeItem(at: copy) }
            let store = TimelineJournalStore(directoryURL: copy)
            return try #require(try await store.timelineProjection(for: timelineID)?.latestSession)
        }

        /// Makes the Runtime forget the Session of one Timeline.
        func forgetSession(of timelineID: UUID) async throws {
            let sessionID = try await session(of: timelineID).sessionID
            let data = try Data(contentsOf: agentState)
            var sessions = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(sessions.removeValue(forKey: sessionID) != nil)
            try JSONSerialization.data(withJSONObject: sessions).write(to: agentState)
        }
    }

    /// The part of the Timeline diagnostics that reports a replaced unused Session.
    private static let replacementNote = "A Session that accepted no prompt was replaced; it had no context."

    @MainActor
    private func unlistedSessionNode(
        in stateHome: URL, codex: Bool, extra: [String: ManifestJSONValue] = [:]
    ) throws -> UnlistedSessionNode {
        var settings = try fixtureSettings(stateHome: stateHome, mcpGateway: true).merging(extra) { $1 }
        if codex { settings["env.GNOSTIC_ACP_FIXTURE_TOOLS_ONCE"] = .string("codex") }
        return try UnlistedSessionNode(directory: stateHome, settings: settings)
    }

    @Test("a Session that the Runtime lost blocks only its own Timeline after a rebuild")
    @MainActor
    func lostSessionDoesNotBlockRebuild() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let fixture = try unlistedSessionNode(in: stateHome.url, codex: false)
        try await fixture.run { (node: NodeRuntime) async throws in
            _ = try await fixture.turn("one", on: fixture.first, node)
            _ = try await fixture.turn("two", on: fixture.second, node)
            try await fixture.forgetSession(of: fixture.second)
            try await fixture.crash(node)

            #expect(try await fixture.turn("again", on: fixture.first, node) == "fixture reply: again")
            await #expect(throws: TurnError.self) { _ = try await fixture.turn("lost", on: fixture.second, node) }
            let lost = try await node.diagnosticsTimelineSnapshot(fixture.second)
            #expect(lost.sessionRecovery?.state == .ambiguous)
            #expect(try await fixture.turn("still", on: fixture.first, node) == "fixture reply: still")
        }
    }

    @Test("a Codex Session that was never prompted works after a rebuild")
    @MainActor
    func unusedSessionSurvivesRebuild() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let fixture = try unlistedSessionNode(in: stateHome.url, codex: true)
        try await fixture.run { (node: NodeRuntime) async throws in
            _ = try await fixture.turn("one", on: fixture.first, node)
            try await fixture.crash(node)

            // The unused Timeline triggers the rebuild.
            #expect(try await fixture.turn("hello", on: fixture.second, node) == "fixture reply: hello")
            let recovery = try await node.diagnosticsTimelineSnapshot(fixture.second).sessionRecovery
            #expect(recovery?.state == .live)
            #expect(recovery?.contextWasLost == false, "An unused Session has no context to lose.")
            #expect(recovery?.message?.contains(Self.replacementNote) == true)
            let kept = try await node.diagnosticsTimelineSnapshot(fixture.first).sessionRecovery
            #expect(kept?.message?.contains(Self.replacementNote) == false)
            #expect(try await fixture.turn("again", on: fixture.first, node) == "fixture reply: again")
        }
    }

    @Test("a Codex Session that was never prompted accepts an attach and a Turn after a Node restart")
    @MainActor
    func unusedSessionSurvivesNodeRestart() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let fixture = try unlistedSessionNode(in: stateHome.url, codex: true)
        try await fixture.run { (node: NodeRuntime) async throws in _ = try await fixture.turn("one", on: fixture.first, node) }
        try await fixture.run { (node: NodeRuntime) async throws in
            let request = WorkspaceOpsRequest(workspaceID: fixture.workspaceID, timelineID: fixture.second)
            #expect(try await node.attachWorkspace(request))
            #expect(try await node.detachWorkspace(request))
            #expect(try await node.attachWorkspace(request))
            #expect(try await fixture.turn("hello", on: fixture.second, node) == "fixture reply: hello")
            let recovery = try await node.diagnosticsTimelineSnapshot(fixture.second).sessionRecovery
            #expect(recovery?.contextWasLost == false)
            #expect(recovery?.message?.contains(Self.replacementNote) == true)
        }
    }

    @Test("a Codex Session whose prompt was sent counts as used after a Node restart", arguments: ["one", "/status"])
    @MainActor
    func usedSessionIsNotReplaced(_ message: String) async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let fixture = try unlistedSessionNode(in: stateHome.url, codex: true)
        try await fixture.run { (node: NodeRuntime) async throws in _ = try await fixture.turn(message, on: fixture.second, node) }
        if message == "one" { try await fixture.forgetSession(of: fixture.second) }
        try await fixture.run { (node: NodeRuntime) async throws in
            await #expect(throws: TurnError.self) { _ = try await fixture.turn("next", on: fixture.second, node) }
            #expect(try await node.diagnosticsTimelineSnapshot(fixture.second).sessionRecovery?.state == .ambiguous)
        }
    }

    @Test("a Codex Session whose first prompt was refused still counts as unused after a Node restart")
    @MainActor
    func refusedFirstPromptKeepsSessionUnused() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        // Each start of the fixture refuses its first prompt.
        let fixture = try unlistedSessionNode(
            in: stateHome.url, codex: true, extra: ["env.GNOSTIC_ACP_FIXTURE_REJECT_FIRST_PROMPT": .string("1")]
        )
        for _ in 1...2 {
            try await fixture.run { (node: NodeRuntime) async throws in
                await #expect(throws: TurnError.self) { _ = try await fixture.turn("refused", on: fixture.second, node) }
            }
        }
        try await fixture.run { (node: NodeRuntime) async throws in
            await #expect(throws: TurnError.self) { _ = try await fixture.turn("refused", on: fixture.second, node) }
            #expect(try await fixture.turn("hello", on: fixture.second, node) == "fixture reply: hello")
            #expect(try await node.diagnosticsTimelineSnapshot(fixture.second).sessionRecovery?.contextWasLost == false)
        }
    }

    @Test("a Runtime that cannot list its Sessions keeps its Timelines", arguments: ["error", "malformed"])
    @MainActor
    func failedSessionListKeepsTimelines(_ mode: String) async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let backend = try backend(
            settings: fixtureSettings(stateHome: stateHome.url, paginatedListMode: mode),
            timelines: [.init(id: timelineID, title: "Configured")]
        )
        #expect(try await backend.operatedTimelines().map(\.id) == [timelineID])
        await backend.shutdown()
    }

    @Test("a Session whose first prompt ended in a crash counts as used and is not replaced")
    @MainActor
    func crashInFirstPromptCountsAsUsed() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let fixture = try unlistedSessionNode(in: stateHome.url, codex: true)
        try await fixture.run { (node: NodeRuntime) async throws in
            let session = try await fixture.session(of: fixture.second)
            #expect(session.isUnused)
            // Codex stores no Session for a command, so it refuses the resume after the crash.
            try await fixture.crash(node, message: "/crash", on: fixture.second)
            #expect(try await fixture.session(of: fixture.second).isUnused == false)

            await #expect(throws: TurnError.self) { _ = try await fixture.turn("next", on: fixture.second, node) }
            let blocked = try await fixture.session(of: fixture.second)
            #expect(blocked.state == .ambiguous)
            #expect(blocked.sessionID == session.sessionID, "The Session may have context, so it must not be replaced.")
        }
    }

    /// A backend with a Timeline journal, and the journal's view of one Timeline.
    @MainActor
    private struct JournaledBackend {
        let store: TimelineJournalStore
        let runtimeID = UUID()

        init(directory: URL) {
            store = TimelineJournalStore(directoryURL: directory.appendingPathComponent("journals"))
        }

        func projection(_ timelineID: UUID) async throws -> TimelineJournalTimelineProjection {
            try #require(try await store.timelineProjection(for: timelineID))
        }
    }

    @MainActor
    private func start(
        _ journaled: JournaledBackend, settings: [String: ManifestJSONValue], timelines: [NodeManifest.Timeline],
        protocolTimeoutSeconds: TimeInterval = 30
    ) async throws -> ACPAscendantBackend {
        for timeline in timelines {
            try await journaled.store.ensureTimelineCreated(
                timelineID: timeline.id, title: timeline.title, runtimeInstanceID: journaled.runtimeID, attachments: []
            )
        }
        let instance = try backend(
            settings: settings, timelines: timelines, ascendantID: journaled.runtimeID,
            optionalCapabilities: [TimelineJournalRecorder(journals: journaled.store)],
            protocolTimeoutSeconds: protocolTimeoutSeconds
        )
        #expect(try await instance.operatedTimelines().map(\.id) == timelines.map(\.id))
        return instance
    }

    private func waitForLine(in file: URL) async throws {
        for _ in 0..<1_000 where !FileManager.default.fileExists(atPath: file.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(FileManager.default.fileExists(atPath: file.path))
    }

    @Test("a resume of an unused Session that times out fails only its own Turn")
    @MainActor
    func timedOutUnusedResumeKeepsRuntime() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let busy = NodeManifest.Timeline(id: UUID(), title: "Busy"), unused = NodeManifest.Timeline(id: UUID(), title: "Unused")
        let journaled = JournaledBackend(directory: stateHome.url)
        var settings = try fixtureSettings(stateHome: stateHome.url)
        await (try start(journaled, settings: settings, timelines: [unused])).shutdown()

        let promptStarted = stateHome.url.appendingPathComponent("prompt-started")
        settings["env.GNOSTIC_ACP_FIXTURE_PROMPT_STARTED_FILE"] = .string(promptStarted.path)
        settings["env.GNOSTIC_ACP_FIXTURE_SLOW_REQUEST"] = .string("resume")
        settings["env.GNOSTIC_ACP_FIXTURE_SLOW_REQUEST_FILE"] = .string(stateHome.url.appendingPathComponent("slow").path)
        settings["env.GNOSTIC_ACP_FIXTURE_SLOW_REQUEST_MS"] = .string("30000")
        let instance = try await start(journaled, settings: settings, timelines: [busy, unused], protocolTimeoutSeconds: 4)
        let busyTurn = Task {
            try await instance.runTurn(
                .init(timelineID: busy.id, message: "[fixture:wait]", clientTurnID: "busy"), updates: RecordingUpdateSink()
            )
        }
        try await waitForLine(in: promptStarted)

        do {
            _ = try await instance.runTurn(
                .init(timelineID: unused.id, message: "hello", clientTurnID: "unused"), updates: RecordingUpdateSink()
            )
            Issue.record("The Turn did not report the timeout.")
        } catch let AscendantBackendError.terminal(failure) {
            // Only a lifecycle failure retires the Runtime.
            #expect(failure.code == "acpSessionResumeTimedOut")
        }
        let session = try #require(try await journaled.projection(unused.id).latestSession)
        #expect(session.isUnused && session.state == .live, "The next Turn can try again.")

        await instance.cancelTurn(timelineID: busy.id, clientTurnID: "busy")
        await #expect(throws: AscendantBackendError.cancelled) { try await busyTurn.value }
        await instance.shutdown()
    }

    @Test("an unused Session that a Project change replaces is not recorded as lost")
    @MainActor
    func replacedUnusedSessionIsNotLost() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let project = stateHome.url.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        var timeline = NodeManifest.Timeline(id: UUID(), title: "Moved")
        let journaled = JournaledBackend(directory: stateHome.url)
        let settings = try fixtureSettings(stateHome: stateHome.url)
        await (try start(journaled, settings: settings, timelines: [timeline])).shutdown()
        let first = try #require(try await journaled.projection(timeline.id).latestSession)

        timeline.project = .local(project.path)
        await (try start(journaled, settings: settings, timelines: [timeline])).shutdown()
        let moved = try await journaled.projection(timeline.id)
        #expect(moved.latestSession?.sessionID != first.sessionID)
        #expect(moved.latestSession?.isUnused == true)
        #expect(!moved.hasLostSession)
        #expect(moved.hasReplacedUnusedSession)
    }

    @Test("a first prompt that was cancelled before insertion keeps the Session unused", arguments: [true, false])
    @MainActor
    func cancelledFirstPromptKeepsSessionUnused(_ promptSent: Bool) async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let other = NodeManifest.Timeline(id: UUID(), title: "Other"), timeline = NodeManifest.Timeline(id: UUID(), title: "Cancelled")
        let journaled = JournaledBackend(directory: stateHome.url)
        let wireLog = stateHome.url.appendingPathComponent("wire.log"), slow = stateHome.url.appendingPathComponent("slow")
        var settings = try fixtureSettings(stateHome: stateHome.url, wireLogFile: wireLog)
        await (try start(journaled, settings: settings, timelines: [other, timeline])).shutdown()
        if !promptSent {
            settings["env.GNOSTIC_ACP_FIXTURE_SLOW_REQUEST"] = .string("resume")
            settings["env.GNOSTIC_ACP_FIXTURE_SLOW_REQUEST_FILE"] = .string(slow.path)
        }
        let instance = try await start(journaled, settings: settings, timelines: [other, timeline])
        let turn = Task {
            try await instance.runTurn(
                .init(timelineID: timeline.id, message: "[fixture:hold-before-insertion]", clientTurnID: "cancelled"),
                updates: RecordingUpdateSink()
            )
        }
        try await waitForLine(in: promptSent ? wireLog : slow)
        turn.cancel()
        await #expect(throws: AscendantBackendError.cancelled) { try await turn.value }
        #expect(wireEvents(wireLog).isEmpty == !promptSent)
        let session = try #require(try await journaled.projection(timeline.id).latestSession)
        #expect(session.isUnused && session.state == .live)
        await instance.shutdown()
    }

    @Test("a Project change that replaces an unused Session is reported, and a Turn it interrupts sends no prompt")
    @MainActor
    func projectChangeReplacesUnusedSession() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let project = stateHome.url.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let timeline = NodeManifest.Timeline(id: UUID(), title: "Moved")
        let journaled = JournaledBackend(directory: stateHome.url)
        let wireLog = stateHome.url.appendingPathComponent("wire.log"), slow = stateHome.url.appendingPathComponent("slow")
        var settings = try fixtureSettings(stateHome: stateHome.url, wireLogFile: wireLog)
        await (try start(journaled, settings: settings, timelines: [timeline])).shutdown()

        settings["env.GNOSTIC_ACP_FIXTURE_SLOW_REQUEST"] = .string("resume")
        settings["env.GNOSTIC_ACP_FIXTURE_SLOW_REQUEST_FILE"] = .string(slow.path)
        settings["env.GNOSTIC_ACP_FIXTURE_SLOW_REQUEST_MS"] = .string("3000")
        let instance = try await start(journaled, settings: settings, timelines: [timeline])
        let interrupted = Task {
            try await instance.runTurn(
                .init(timelineID: timeline.id, message: "one", clientTurnID: "one"), updates: RecordingUpdateSink()
            )
        }
        try await waitForLine(in: slow)
        try await instance.setProject(.local(project.path), for: timeline.id)
        do {
            _ = try await interrupted.value
            Issue.record("The interrupted Turn did not fail.")
        } catch let AscendantBackendError.terminal(failure) {
            #expect(failure.code == "acpSessionReplaced")
        }
        #expect(wireEvents(wireLog).isEmpty, "The prompt must not reach a Session that the Timeline no longer has.")

        let reply = try await instance.runTurn(
            .init(timelineID: timeline.id, message: "two", clientTurnID: "two"), updates: RecordingUpdateSink()
        )
        #expect(reply == "fixture reply: two")
        let projection = try await journaled.projection(timeline.id)
        #expect(projection.latestSession?.cwd == project.standardizedFileURL.path)
        #expect(!projection.hasLostSession)
        #expect(projection.hasReplacedUnusedSession)
        await instance.shutdown()
    }

    @Test("no prompt reaches the old Project if the Project changes while a Session opens")
    @MainActor
    func projectChangeDuringSessionSetupSendsNoPrompt() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let project = stateHome.url.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let timeline = NodeManifest.Timeline(id: UUID(), title: "Moved")
        let journaled = JournaledBackend(directory: stateHome.url)
        let wireLog = stateHome.url.appendingPathComponent("wire.log"), slow = stateHome.url.appendingPathComponent("slow")
        var settings = try fixtureSettings(stateHome: stateHome.url, wireLogFile: wireLog)
        settings["env.GNOSTIC_ACP_FIXTURE_TOOLS_ONCE"] = .string("codex")
        await (try start(journaled, settings: settings, timelines: [timeline])).shutdown()

        // Codex refuses to resume the unused Session, so the Turn opens a new one.
        settings["env.GNOSTIC_ACP_FIXTURE_SLOW_REQUEST"] = .string("resume")
        settings["env.GNOSTIC_ACP_FIXTURE_SLOW_REQUEST_FILE"] = .string(slow.path)
        settings["env.GNOSTIC_ACP_FIXTURE_SLOW_REQUEST_MS"] = .string("3000")
        let instance = try await start(journaled, settings: settings, timelines: [timeline])
        let interrupted = Task {
            try await instance.runTurn(
                .init(timelineID: timeline.id, message: "one", clientTurnID: "one"), updates: RecordingUpdateSink()
            )
        }
        try await waitForLine(in: slow)
        try await instance.setProject(.local(project.path), for: timeline.id)
        await expectFailure("acpSessionReplaced") { _ = try await interrupted.value }
        #expect(wireEvents(wireLog).isEmpty)

        _ = try await instance.runTurn(
            .init(timelineID: timeline.id, message: "two", clientTurnID: "two"), updates: RecordingUpdateSink()
        )
        #expect(instance.sessionBinding(for: timeline.id)?.cwd == project.standardizedFileURL.path)
        await instance.shutdown()
    }

    @Test("a Turn and a second Project change are refused while a Project change closes the Session")
    @MainActor
    func projectChangeInProgressIsExclusive() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let project = stateHome.url.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let timeline = NodeManifest.Timeline(id: UUID(), title: "Moved", project: .scratch)
        let wireLog = stateHome.url.appendingPathComponent("wire.log"), slow = stateHome.url.appendingPathComponent("slow")
        var settings = try fixtureSettings(stateHome: stateHome.url, wireLogFile: wireLog)
        settings["env.GNOSTIC_ACP_FIXTURE_SLOW_REQUEST"] = .string("close")
        settings["env.GNOSTIC_ACP_FIXTURE_SLOW_REQUEST_FILE"] = .string(slow.path)
        settings["env.GNOSTIC_ACP_FIXTURE_SLOW_REQUEST_MS"] = .string("3000")
        let instance = try await start(JournaledBackend(directory: stateHome.url), settings: settings, timelines: [timeline])

        let change = Task { try await instance.setProject(.local(project.path), for: timeline.id) }
        try await waitForLine(in: slow)
        await expectFailure("acpSessionReplaced") {
            _ = try await instance.runTurn(
                .init(timelineID: timeline.id, message: "one", clientTurnID: "one"), updates: RecordingUpdateSink()
            )
        }
        // The Timeline still has the scratch Project, but it is about to lose it.
        await expectFailure("projectChangeInProgress") { try await instance.setProject(.scratch, for: timeline.id) }
        try await change.value
        #expect(wireEvents(wireLog).isEmpty)
        await instance.shutdown()
    }

    @MainActor
    private func expectFailure(_ code: String, _ operation: () async throws -> Void) async {
        do {
            try await operation()
            Issue.record("The operation did not fail with \(code).")
        } catch let AscendantBackendError.terminal(failure) {
            #expect(failure.code == code)
        } catch {
            Issue.record("Expected \(code), got \(error).")
        }
    }

    @Test("a shutdown while the first Turn resumes its Session keeps the Session unused")
    @MainActor
    func shutdownDuringResumeKeepsSessionUnused() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timeline = NodeManifest.Timeline(id: UUID(), title: "Stopped")
        let journaled = JournaledBackend(directory: stateHome.url)
        let wireLog = stateHome.url.appendingPathComponent("wire.log"), slow = stateHome.url.appendingPathComponent("slow")
        var settings = try fixtureSettings(stateHome: stateHome.url, wireLogFile: wireLog)
        await (try start(journaled, settings: settings, timelines: [timeline])).shutdown()

        settings["env.GNOSTIC_ACP_FIXTURE_SLOW_REQUEST"] = .string("resume")
        settings["env.GNOSTIC_ACP_FIXTURE_SLOW_REQUEST_FILE"] = .string(slow.path)
        settings["env.GNOSTIC_ACP_FIXTURE_IGNORE_TERM"] = .string("1")
        let instance = try await start(journaled, settings: settings, timelines: [timeline])
        let turn = Task {
            try await instance.runTurn(
                .init(timelineID: timeline.id, message: "one", clientTurnID: "one"), updates: RecordingUpdateSink()
            )
        }
        try await waitForLine(in: slow)
        await instance.shutdown()
        do {
            _ = try await turn.value
            Issue.record("The Turn did not fail.")
        } catch let AscendantBackendError.lifecycleUnusable(failure) {
            // Proves that the Runtime answered the resume before it was killed.
            #expect(failure.code == "acpBackendShuttingDown")
        }
        #expect(wireEvents(wireLog).isEmpty)
        #expect(try await journaled.projection(timeline.id).latestSession?.isUnused == true)
    }
}
