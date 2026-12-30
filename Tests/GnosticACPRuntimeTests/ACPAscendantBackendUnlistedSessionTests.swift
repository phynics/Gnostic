// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticACPWire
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
        let runtimeID: UUID

        init(directory: URL, runtimeID: UUID = UUID()) {
            self.runtimeID = runtimeID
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

    @Test("a lost configuration open response blocks another open across recovery")
    @MainActor
    func configRecoveryLostOpen() async throws {
        let home = try makeTemporaryStateHome()
        defer { home.cleanup() }
        let timeline = NodeManifest.Timeline(id: UUID(), title: "Lost reply")
        let journaled = JournaledBackend(directory: home.url)
        let opened = home.url.appendingPathComponent("opened")
        var settings = try fixtureSettings(stateHome: home.url)
        settings["env.GNOSTIC_ACP_FIXTURE_NEW_SESSION_FILE"] = .string(opened.path)
        settings["env.GNOSTIC_ACP_FIXTURE_MALFORMED_OPEN"] = .string("1")
        let instance = try backend(
            settings: settings, timelines: [timeline], ascendantID: journaled.runtimeID,
            optionalCapabilities: [TimelineJournalRecorder(journals: journaled.store)]
        )
        try await journaled.store.ensureTimelineCreated(
            timelineID: timeline.id, title: timeline.title, runtimeInstanceID: journaled.runtimeID, attachments: []
        )
        await #expect(throws: (any Error).self) { try await instance.sessionConfig(timelineID: timeline.id, change: nil) }
        await instance.shutdown()
        let restarted = try await start(journaled, settings: settings, timelines: [timeline])
        await #expect(throws: SessionConfigError.self) {
            try await restarted.sessionConfig(timelineID: timeline.id, change: nil)
        }
        #expect(restarted.sessionBinding(for: timeline.id) == nil)
        await restarted.shutdown()
        #expect(try String(contentsOf: opened, encoding: .utf8).split(separator: "\n").count == 1)
    }

    @Test("an unused Session resume timeout cannot dispatch a second configuration resume")
    @MainActor
    func configRecoveryTimeout() async throws {
        let home = try makeTemporaryStateHome()
        defer { home.cleanup() }
        let timeline = NodeManifest.Timeline(id: UUID(), title: "Unused")
        let journaled = JournaledBackend(directory: home.url)
        var settings = try fixtureSettings(stateHome: home.url)
        await (try start(journaled, settings: settings, timelines: [timeline])).shutdown()
        let slow = home.url.appendingPathComponent("slow")
        settings["env.GNOSTIC_ACP_FIXTURE_SLOW_REQUEST"] = .string("resume")
        settings["env.GNOSTIC_ACP_FIXTURE_SLOW_REQUEST_FILE"] = .string(slow.path)
        settings["env.GNOSTIC_ACP_FIXTURE_SLOW_REQUEST_MS"] = .string("30000")
        let instance = try await start(journaled, settings: settings, timelines: [timeline], protocolTimeoutSeconds: 2)
        for _ in 0..<2 {
            await #expect(throws: (any Error).self) { try await instance.sessionConfig(timelineID: timeline.id, change: nil) }
        }
        await instance.shutdown()
        let restarted = try await start(journaled, settings: settings, timelines: [timeline], protocolTimeoutSeconds: 2)
        await #expect(throws: SessionConfigError.self) {
            try await restarted.sessionConfig(timelineID: timeline.id, change: nil)
        }
        do {
            _ = try await restarted.runTurn(
                .init(timelineID: timeline.id, message: "hello", clientTurnID: "after-timeout"),
                updates: RecordingUpdateSink()
            )
            Issue.record("A prompt bypassed the uncertain configuration resume.")
        } catch let AscendantBackendError.terminal(failure) {
            #expect(failure.code == "acpSessionResumeUnknown")
        }
        await restarted.shutdown()
        #expect(try String(contentsOf: slow, encoding: .utf8).split(separator: "\n").count == 1)
    }

    @Test("a native resume of a configured unused Session cannot be repeated by editor recovery",
          arguments: ["ordinary", "setter", "open", "oversizedLive", "discardedLive", "earlyResume", "lateResume", "retryGap", "clearGap", "duringClear", "lateReply"])
    @MainActor
    func configRecheckNativeResumeTimeout(_ source: String) async throws {
        let home = try makeTemporaryStateHome()
        defer { home.cleanup() }
        let timeline = NodeManifest.Timeline(id: UUID(), title: "Configured")
        let journaled = JournaledBackend(directory: home.url)
        var settings = try fixtureSettings(stateHome: home.url)
        settings["env.GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS"] = .string("1")
        settings["env.GNOSTIC_ACP_FIXTURE_DISTINCT_IDS"] = .string(source)
        let trigger = home.url.appendingPathComponent("large")
        let live = source == "oversizedLive" || source == "discardedLive"
        let late = ["lateResume", "retryGap", "clearGap", "duringClear", "lateReply"].contains(source)
        if live || source == "earlyResume" || late {
            settings["env.GNOSTIC_ACP_FIXTURE_OMIT_OPEN_OPTIONS"] = .string("1")
        }
        if live {
            settings["env.GNOSTIC_ACP_FIXTURE_CONFIG_TRIGGER"] = .string(trigger.path)
            if source == "discardedLive" {
                settings["env.GNOSTIC_ACP_FIXTURE_DEEP_CONFIG"] = .string("1")
            } else {
                settings["env.GNOSTIC_ACP_FIXTURE_LARGE_CONFIG_FILE"] = .string(trigger.path)
            }
        }
        let editor = try await start(journaled, settings: settings, timelines: [timeline])
        let original = try await editor.sessionConfig(timelineID: timeline.id, change: nil)
        if live {
            try #require(original.options == nil)
            var received = false
            editor.testConfigUpdatePending = { received = true }
            try Data().write(to: trigger)
            let deadline = ContinuousClock.now + .seconds(5)
            while !received && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            try #require(received)
            try FileManager.default.removeItem(at: trigger)
        } else if source == "earlyResume" || late {
            try #require(original.options == nil)
        } else if source != "open" {
            _ = try await editor.sessionConfig(
                timelineID: timeline.id,
                change: .init(configId: "model-choice", value: .string("deep"), generation: original.generation)
            )
        }
        await editor.shutdown()
        if source != "ordinary" {
            let configured = try await journaled.projection(timeline.id)
            #expect(configured.latestSession?.effectiveOptions == nil)
        }
        let prompts = home.url.appendingPathComponent("prompts")
        settings["env.GNOSTIC_ACP_FIXTURE_PROMPT_REQUEST_FILE"] = .string(prompts.path)
        let attempts = home.url.appendingPathComponent("attempts")
        settings["env.GNOSTIC_ACP_FIXTURE_RESUME_REQUEST_FILE"] = .string(attempts.path)
        if source == "earlyResume" {
            settings["env.GNOSTIC_ACP_FIXTURE_CONFIG_EARLY_RESUME"] = .string("timeout")
        } else {
            settings["env.GNOSTIC_ACP_FIXTURE_SLOW_REQUEST"] = .string("resume")
            settings["env.GNOSTIC_ACP_FIXTURE_SLOW_REQUEST_FILE"] = .string(home.url.appendingPathComponent("delay").path)
            settings["env.GNOSTIC_ACP_FIXTURE_SLOW_REQUEST_MS"] = .string("30000")
        }
        if source == "lateReply" { settings["env.GNOSTIC_ACP_FIXTURE_SLOW_REQUEST_MS"] = .string("2600") }
        let native = try await start(journaled, settings: settings, timelines: [timeline], protocolTimeoutSeconds: 2)
        let binding = try #require(native.sessionBinding(for: timeline.id))
        let update = ReceivedACPUpdate(.configOptionUpdate(.init(configOptions: [])))
        let advertise: @MainActor () async throws -> Void = { [weak native] in
            try await native?.receiveSessionUpdate(sessionID: binding.sessionID, update: update, through: 0)
        }
        if source == "clearGap" { native.testBeforeResumeClear = advertise }
        var arrived = false
        var delivery: Task<Void, Error>?
        if source == "duringClear" {
            native.testProvisionalReceived = { arrived = true }
            native.testDuringSetupClear = {
                delivery = Task { try await advertise() }
                let deadline = ContinuousClock.now + .seconds(5)
                while !arrived && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
                try #require(arrived)
            }
        }
        do {
            _ = try await native.runTurn(
                .init(timelineID: timeline.id, message: "hello", clientTurnID: "native"), updates: RecordingUpdateSink()
            )
            Issue.record("An uncertain resume admitted a native prompt")
        } catch let AscendantBackendError.terminal(failure) {
            #expect(failure.code == (late && source != "clearGap" && source != "duringClear" ? "acpSessionResumeTimedOut" : "acpSessionResumeUnknown"))
        }
        if late {
            var published = false
            native.sessionConfigUpdated = { _, value in published = value.isCurrent() }
            if source == "retryGap" {
                native.testBeforeConfigDispatch = advertise
                await #expect(throws: (any Error).self) {
                    try await native.sessionConfig(timelineID: timeline.id, change: nil, existingOnly: true)
                }
            } else if source == "lateReply" {
                native.testReplyReceived = { arrived = true }
                let deadline = ContinuousClock.now + .seconds(5)
                while !arrived && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
                try #require(arrived)
            } else if source == "clearGap" || source == "duringClear" {
                try await delivery?.value
                let journal = try await journaled.store.journal(for: timeline.id)
                var fields = TimelineJournalFields()
                var sawProvisional = false
                for record in try await journal.replay() {
                    fields.add(record)
                    if source == "duringClear" { #expect(record.payload != .sessionSetup(pending: nil)) }
                    if record.sessionOptions == .pendingResume { sawProvisional = true }
                    if sawProvisional { #expect(fields.projection(of: timeline.id)?.pendingSessionSetup == .resume) }
                }
                #expect(sawProvisional)
            } else {
                try await advertise()
            }
            #expect(!published)
            #expect(try await journaled.projection(timeline.id).pendingSessionSetup == .resume)
        }
        await native.shutdown()
        let recovered = JournaledBackend(directory: home.url, runtimeID: journaled.runtimeID)
        let projection = try await recovered.projection(timeline.id)
        #expect(projection.pendingSessionSetup == .resume)
        #expect(projection.latestSession?.effectiveOptions == nil)
        let restarted = try await start(recovered, settings: settings, timelines: [timeline], protocolTimeoutSeconds: 2)
        do {
            _ = try await restarted.sessionConfig(timelineID: timeline.id, change: nil, existingOnly: true)
            Issue.record("Editor recovery repeated the native resume")
        } catch SessionConfigError.outcomeUnknown {}
        await restarted.shutdown()
        #expect(!FileManager.default.fileExists(atPath: prompts.path))
        #expect(try String(contentsOf: attempts, encoding: .utf8).split(separator: "\n").count == 1)
    }

    @Test("a native replacement of a configured Session cannot reopen after losing the reply")
    @MainActor
    func configRecheckLostReplacement() async throws {
        let home = try makeTemporaryStateHome()
        defer { home.cleanup() }
        let timeline = NodeManifest.Timeline(id: UUID(), title: "Lost replacement")
        let journaled = JournaledBackend(directory: home.url)
        var settings = try fixtureSettings(stateHome: home.url)
        settings["env.GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS"] = .string("1")
        let editor = try await start(journaled, settings: settings, timelines: [timeline])
        _ = try await editor.sessionConfig(timelineID: timeline.id, change: nil)
        await editor.shutdown()

        let opened = home.url.appendingPathComponent("replacement")
        settings["env.GNOSTIC_ACP_FIXTURE_REJECT_RESUME"] = .string("1")
        settings["env.GNOSTIC_ACP_FIXTURE_NEW_SESSION_FILE"] = .string(opened.path)
        settings["env.GNOSTIC_ACP_FIXTURE_MALFORMED_OPEN"] = .string("1")
        let native = try await start(journaled, settings: settings, timelines: [timeline], protocolTimeoutSeconds: 2)
        await #expect(throws: (any Error).self) {
            try await native.runTurn(
                .init(timelineID: timeline.id, message: "hello", clientTurnID: "native"), updates: RecordingUpdateSink()
            )
        }
        await native.shutdown()
        let projection = try await journaled.projection(timeline.id)
        #expect(projection.pendingSessionSetup == .open)

        settings["env.GNOSTIC_ACP_FIXTURE_MALFORMED_OPEN"] = nil
        let restarted = try await start(journaled, settings: settings, timelines: [timeline])
        do {
            _ = try await restarted.sessionConfig(timelineID: timeline.id, change: nil)
            Issue.record("Editor recovery reopened the replacement")
        } catch SessionConfigError.outcomeUnknown {}
        await restarted.shutdown()
        #expect(try String(contentsOf: opened, encoding: .utf8).split(separator: "\n").count == 1)
    }

    @Test("a choice for the former Project cannot configure its replacement", arguments: [false, true])
    @MainActor
    func configRecoveryReplacement(_ reuseID: Bool) async throws {
        let home = try makeTemporaryStateHome()
        defer { home.cleanup() }
        let timeline = NodeManifest.Timeline(id: UUID(), title: "Replacement")
        let journaled = JournaledBackend(directory: home.url)
        var settings = try fixtureSettings(stateHome: home.url)
        settings["env.GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS"] = .string("1")
        if reuseID {
            settings["env.GNOSTIC_ACP_FIXTURE_REUSE_ID"] = .string("1")
            settings["env.GNOSTIC_ACP_FIXTURE_CONFIG_BEFORE_NEW"] = .string("1")
        }
        let instance = try await start(journaled, settings: settings, timelines: [timeline])
        let original = try await instance.sessionConfig(timelineID: timeline.id, change: nil)
        let change = SessionConfigChange(configId: "model-choice", value: .string("deep"), generation: original.generation)
        try await instance.setProject(.local(home.url.path), for: timeline.id)
        let replacement = try await instance.sessionConfig(timelineID: timeline.id, change: nil)
        #expect(replacement.generation != original.generation)
        if reuseID {
            let journal = try await journaled.store.journal(for: timeline.id)
            let records = try await journal.replay()
            let start = try #require(records.lastIndex { if case .projectChanged = $0.payload { true } else { false } })
            let order = records.suffix(from: start).compactMap { record -> String? in
                switch record.payload {
                case .sessionTransition: "transition"
                case .rawACPUpdate: "update"
                default: nil
                }
            }
            // The binding itself commits the reply. A second transition
            // after the superseded raw frame would leave a crash window.
            #expect(order == ["transition", "update"])
        }
        await #expect(throws: SessionConfigError.self) { try await instance.sessionConfig(timelineID: timeline.id, change: change) }
        await instance.shutdown()
    }

    @Test("reply-only Runtime options enter Session transitions without fake updates")
    @MainActor
    func configRecoveryReplyOnly() async throws {
        let home = try makeTemporaryStateHome()
        defer { home.cleanup() }
        let timeline = NodeManifest.Timeline(id: UUID(), title: "Choices")
        let journaled = JournaledBackend(directory: home.url)
        var settings = try fixtureSettings(stateHome: home.url)
        settings["env.GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS"] = .string("1")
        settings["env.GNOSTIC_ACP_FIXTURE_REPLY_ONLY"] = .string("1")
        let instance = try await start(journaled, settings: settings, timelines: [timeline])
        let original = try await instance.sessionConfig(timelineID: timeline.id, change: nil)
        let change = SessionConfigChange(configId: "model-choice", value: .string("deep"), generation: original.generation)
        _ = try await instance.sessionConfig(timelineID: timeline.id, change: change)
        await instance.shutdown()
        let restarted = try await start(journaled, settings: settings, timelines: [timeline])
        _ = try await restarted.sessionConfig(timelineID: timeline.id, change: nil)
        await restarted.shutdown()
        let journal = try await journaled.store.journal(for: timeline.id)
        let records = try await journal.replay()
        let transitions = records.compactMap { record -> GnosticJSONValue? in
            if case .rawACPUpdate = record.payload { Issue.record("A reply is not an update") }
            guard case let .sessionTransition(_, _, _, _, _, _, _, options) = record.payload else { return nil }
            return options?["model-choice"]
        }
        #expect(transitions == [.string("compact"), .string("deep"), .string("deep")])
        let reopened = try TimelineJournal(fileURL: await journal.fileURL, timelineID: timeline.id)
        let projection = try #require(await reopened.timelineProjection()?.latestSession)
        #expect(projection.isUnused)
        #expect(projection.effectiveOptions == [
            "model-choice": .string("deep"), "effort-choice": .string("low"), "auto-summary": .boolean(false),
        ])
    }

    @Test("a matching resume reply preserves the early update metadata after restart")
    @MainActor
    func configRecoveryMatchingResumeAfterRestart() async throws {
        let home = try makeTemporaryStateHome()
        defer { home.cleanup() }
        let timeline = NodeManifest.Timeline(id: UUID(), title: "Restarted choices")
        let journaled = JournaledBackend(directory: home.url)
        var settings = try fixtureSettings(stateHome: home.url)
        settings["env.GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS"] = .string("1")
        settings["env.GNOSTIC_ACP_FIXTURE_CONFIG_EARLY_RESUME"] = .string("match")
        let first = try await start(journaled, settings: settings, timelines: [timeline])
        let original = try await first.sessionConfig(timelineID: timeline.id, change: nil)
        await first.shutdown()
        let restarted = try await start(journaled, settings: settings, timelines: [timeline])
        let resumed = try await restarted.sessionConfig(timelineID: timeline.id, change: nil)
        await restarted.shutdown()
        #expect(resumed.generation != original.generation)
        #expect(resumed.meta?["origin"] == .string("early"))
    }

    @Test("a provisional editor cannot replace a confirmed unused Session after restart")
    @MainActor
    func configRecoveryExistingOnlyRefusal() async throws {
        let home = try makeTemporaryStateHome()
        defer { home.cleanup() }
        let timeline = NodeManifest.Timeline(id: UUID(), title: "Existing only")
        let journaled = JournaledBackend(directory: home.url)
        let opens = home.url.appendingPathComponent("opens")
        var settings = try fixtureSettings(stateHome: home.url)
        settings["env.GNOSTIC_ACP_FIXTURE_NEW_SESSION_FILE"] = .string(opens.path)
        settings["env.GNOSTIC_ACP_FIXTURE_REJECT_RESUME"] = .string("1")
        let original = try await start(journaled, settings: settings, timelines: [timeline])
        _ = try await original.sessionConfig(timelineID: timeline.id, change: nil)
        await original.shutdown()
        let restarted = try await start(journaled, settings: settings, timelines: [timeline])
        do {
            _ = try await restarted.sessionConfig(timelineID: timeline.id, change: nil, existingOnly: true)
            Issue.record("Provisional recovery opened a replacement")
        } catch SessionConfigError.unavailable {}
        await restarted.shutdown()
        #expect(try String(contentsOf: opens, encoding: .utf8).split(separator: "\n").count == 1)
    }

    private func currentValue(_ id: String, in observation: SessionConfigObservation) -> GnosticJSONValue? {
        for case let .dictionary(fields) in observation.options ?? [] where fields["configId"] == .string(id) {
            return fields["currentValue"]
        }
        return nil
    }

    @Test("a replacement reusing a refused Session ID does not inherit its choices on replay")
    @MainActor
    func configRecoveryReusedIDAfterRefusal() async throws {
        let home = try makeTemporaryStateHome()
        defer { home.cleanup() }
        let timeline = NodeManifest.Timeline(id: UUID(), title: "Replacement")
        let journaled = JournaledBackend(directory: home.url)
        var settings = try fixtureSettings(stateHome: home.url)
        settings["env.GNOSTIC_ACP_FIXTURE_REUSE_ID"] = .string("1")
        settings["env.GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS"] = .string("1")
        let original = try await start(journaled, settings: settings, timelines: [timeline])
        let first = try await original.sessionConfig(timelineID: timeline.id, change: nil)
        await original.shutdown()
        let prior = try #require(try await journaled.projection(timeline.id).latestSession)
        try #require(prior.effectiveOptions != nil)
        settings["env.GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS"] = nil
        settings["env.GNOSTIC_ACP_FIXTURE_REJECT_RESUME"] = .string("1")
        let replacement = try await start(journaled, settings: settings, timelines: [timeline])
        let live = try await replacement.sessionConfig(timelineID: timeline.id, change: nil)
        await replacement.shutdown()
        #expect(live.generation != first.generation)
        #expect(live.options == nil)
        let journal = try await journaled.store.journal(for: timeline.id)
        let reopened = try TimelineJournal(fileURL: await journal.fileURL, timelineID: timeline.id)
        let projection = try #require(await reopened.timelineProjection())
        let current = try #require(projection.latestSession)
        #expect(current.sessionID == prior.sessionID)
        #expect(current.startedAt > prior.startedAt)
        #expect(current.effectiveOptions == nil)
        #expect(projection.hasReplacedUnusedSession)
        #expect(!projection.hasLostSession)
    }

    @Test("a Session open reply supersedes an earlier raw option update live and on replay")
    @MainActor
    func configRecoveryBeforeNewReply() async throws {
        let home = try makeTemporaryStateHome()
        defer { home.cleanup() }
        let timeline = NodeManifest.Timeline(id: UUID(), title: "Opening")
        let journaled = JournaledBackend(directory: home.url)
        var settings = try fixtureSettings(stateHome: home.url)
        settings["env.GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS"] = .string("1")
        settings["env.GNOSTIC_ACP_FIXTURE_CONFIG_BEFORE_NEW"] = .string("1")
        let instance = try await start(journaled, settings: settings, timelines: [timeline])
        let live = try await instance.sessionConfig(timelineID: timeline.id, change: nil)
        await instance.shutdown()
        let model = currentValue("model-choice", in: live)
        #expect(model == .string("compact"))
        let journal = try await journaled.store.journal(for: timeline.id)
        let reopened = try TimelineJournal(fileURL: await journal.fileURL, timelineID: timeline.id)
        let projection = try #require(await reopened.timelineProjection()?.latestSession)
        #expect(projection.effectiveOptions?["model-choice"] == model)
        let records = try await reopened.replay()
        // Recover a crash immediately after the earlier frame reached disk.
        let index = try #require(records.firstIndex { record in
            if case .rawACPUpdate = record.payload { return true }
            return false
        })
        let lines = try String(contentsOf: await journal.fileURL, encoding: .utf8).split(separator: "\n")
        let prefix = home.url.appendingPathComponent("interrupted.jsonl")
        try (lines.prefix(index + 1).joined(separator: "\n") + "\n").write(to: prefix, atomically: true, encoding: .utf8)
        let interrupted = try TimelineJournal(fileURL: prefix, timelineID: timeline.id)
        #expect(await interrupted.timelineProjection()?.latestSession?.effectiveOptions?["model-choice"] == model)
        let updates = records.compactMap { record -> ReceivedACPUpdate? in
            guard case let .rawACPUpdate(id, nil, update) = record.payload, id == projection.sessionID else { return nil }
            return update
        }
        #expect(updates.count == 1)
        let raw = try #require(updates.first)
        #expect(raw.frame?.contains("before-new") == true)
        guard case let .configOptionUpdate(config)? = raw.update else {
            Issue.record("Missing the original configuration update")
            return
        }
        #expect(TimelineJournalSessionProjection.values(in: config.configOptions)?["model-choice"] == .string("deep"))
    }

#if DEBUG
    @Test("a setter reply and its following update commit in receipt order on a bound Session",
          arguments: [false, true])
    @MainActor
    func configRecoveryAfterSetterReply(_ failedConfirmation: Bool) async throws {
        let home = try makeTemporaryStateHome()
        defer { home.cleanup() }
        let timeline = NodeManifest.Timeline(id: UUID(), title: "Adjacent")
        let journaled = JournaledBackend(directory: home.url)
        var settings = try fixtureSettings(stateHome: home.url)
        settings["env.GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS"] = .string("1")
        settings["env.GNOSTIC_ACP_FIXTURE_CONFIG_AFTER_REPLY"] = .string("1")
        let instance = try await start(journaled, settings: settings, timelines: [timeline])
        defer { Task { await instance.shutdown() } }
        let original = try await instance.sessionConfig(timelineID: timeline.id, change: nil)
        let change = SessionConfigChange(configId: "model-choice", value: .string("deep"), generation: original.generation)
        // Hold the reply until stdout has either queued the update behind it
        // or synced the update. Keep publication suspended across confirmation.
        var pending = false
        @MainActor final class Confirmation { var received = false }
        let confirmation = Confirmation()
        var notice: SessionConfigObservation?
        instance.testConfigUpdatePending = { pending = true }
        instance.testAfterConfigResponse = {
            let deadline = ContinuousClock.now + .seconds(5)
            while !pending && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            try #require(pending)
            // Model a failure processing the stamped response while a later
            // notification is waiting. The setter outcome is still unknown.
            if failedConfirmation { throw SessionConfigError.outcomeUnknown }
        }
        instance.testBeforeConfigPublication = {
            let deadline = ContinuousClock.now + .seconds(5)
            while !confirmation.received && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            try #require(confirmation.received)
        }
        var retired = false
        instance.sessionConfigUpdated = { _, update in
            if update.isCurrent() {
                notice = update
            } else {
                #expect(!retired && update.generation == original.generation)
                retired = true
            }
        }
        var replyRevision = original.revision
        do {
            let reply = try await instance.sessionConfig(timelineID: timeline.id, change: change)
            #expect(!failedConfirmation)
            #expect(currentValue("effort-choice", in: reply) == .string("low"))
            replyRevision = reply.revision
        } catch SessionConfigError.outcomeUnknown {
            #expect(failedConfirmation)
        }
        confirmation.received = true
        let deadline = ContinuousClock.now + .seconds(5)
        while notice == nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        let update = try #require(notice)
        let live = try await instance.sessionConfig(timelineID: timeline.id, change: nil)
        #expect(retired == failedConfirmation)
        #expect((update.generation != original.generation) == failedConfirmation)
        #expect(update.revision > replyRevision)
        #expect(live.revision == update.revision)
        #expect(live.meta?["origin"] == .string("after-reply"))
        #expect(currentValue("effort-choice", in: live) == .string("high"))
        let journal = try await journaled.store.journal(for: timeline.id)
        let reopened = try TimelineJournal(fileURL: await journal.fileURL, timelineID: timeline.id)
        let projection = try #require(await reopened.timelineProjection()?.latestSession)
        #expect(projection.effectiveOptions?["effort-choice"] == currentValue("effort-choice", in: live))
        let events = try await reopened.replay().compactMap { record -> String? in
            switch record.payload {
            case let .sessionTransition(_, _, _, _, _, _, _, options) where options?["model-choice"] == .string("deep"):
                return "reply"
            case let .rawACPUpdate(_, _, raw) where raw.frame?.contains("after-reply") == true:
                return "update"
            default:
                return nil
            }
        }
        #expect(events == (failedConfirmation ? ["update"] : ["reply", "update"]))
    }
#endif

    @Test("successful options and live updates cannot publish or project known credentials",
          arguments: ["reply", "gateway", "meta", "id", "value"])
    @MainActor
    func configRecoveryCredentials(_ echo: String) async throws {
        let home = try makeTemporaryStateHome()
        defer { home.cleanup() }
        let timeline = NodeManifest.Timeline(id: UUID(), title: "Credentials")
        let journaled = JournaledBackend(directory: home.url)
        let secret = "fixture-/\u{22}-\(UUID())"
        var settings = try fixtureSettings(stateHome: home.url, mcpGateway: true)
        settings["env.GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS"] = .string("1")
        settings["env.GNOSTIC_ACP_FIXTURE_CONFIG_ECHO"] = .string(echo)
        try await journaled.store.ensureTimelineCreated(
            timelineID: timeline.id, title: timeline.title, runtimeInstanceID: journaled.runtimeID, attachments: []
        )
        let instance = try backend(
            settings: settings, secrets: ["env-secret.API_TOKEN": .string(secret), "env-secret.EMPTY": .string("")],
            timelines: [timeline], ascendantID: journaled.runtimeID,
            workspace: GatewayWorkspaceService(workspaceReference: .init(
                id: UUID(), uri: "workspace://config", status: .available, tools: []
            )),
            optionalCapabilities: [TimelineJournalRecorder(journals: journaled.store)]
        )
        defer { Task { await instance.shutdown() } }
        _ = try await instance.operatedTimelines()
        let original = try await instance.sessionConfig(timelineID: timeline.id, change: nil)
        let change = SessionConfigChange(configId: "model-choice", value: .string("deep"), generation: original.generation)
        var retirements = 0
        instance.sessionConfigUpdated = { _, update in
            #expect(update.options == nil && update.meta == nil)
            #expect(update.generation == original.generation && !update.isCurrent())
            retirements += 1
        }
        let isReply = echo == "reply" || echo == "gateway"
        do {
            _ = try await instance.sessionConfig(timelineID: timeline.id, change: change)
            Issue.record("Returned a credential in successful options")
        } catch SessionConfigError.unavailable {
            #expect(isReply)
        } catch SessionConfigError.rejected {
            #expect(!isReply)
        }
        let journal = try await journaled.store.journal(for: timeline.id)
        let reopened = try TimelineJournal(fileURL: await journal.fileURL, timelineID: timeline.id)
        let records = try await reopened.replay()
        let frames = records.compactMap { record -> String? in
            guard case let .rawACPUpdate(_, _, raw) = record.payload else { return nil }
            return raw.frame
        }
        #expect(retirements == 1)
        #expect(!original.isCurrent())
        if isReply {
            #expect(frames.isEmpty)
            let recorded = records.contains { record in
                guard case let .sessionTransition(_, _, _, _, _, _, _, options) = record.payload else { return false }
                return options?["model-choice"] == .string("deep")
            }
            #expect(!recorded)
            #expect(await reopened.timelineProjection()?.latestSession?.effectiveOptions == nil)
        } else {
            #expect(frames.count == 1)
            let retained = frames.first?.contains(echo == "id" ? "fixture-" : "Bearer ") == true
            #expect(retained)
            let projected = await reopened.timelineProjection()?.latestSession?.effectiveOptions != nil
            #expect(!projected)
        }
    }

    @Test("updates around an empty resume reply restore options without replaying an uncertain change",
          arguments: ["before", "after"])
    @MainActor
    func configRecoveryUpdateOnlyResume(_ order: String) async throws {
        let home = try makeTemporaryStateHome()
        defer { home.cleanup() }
        let timeline = NodeManifest.Timeline(id: UUID(), title: "Refresh")
        let journaled = JournaledBackend(directory: home.url)
        let wire = home.url.appendingPathComponent("wire")
        let resumes = home.url.appendingPathComponent("resumes")
        var settings = try fixtureSettings(stateHome: home.url, wireLogFile: wire)
        settings["env.GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS"] = .string("1")
        settings["env.GNOSTIC_ACP_FIXTURE_MALFORMED_CONFIG_RESPONSE"] = .string("once")
        settings["env.GNOSTIC_ACP_FIXTURE_CONFIG_ON_RESUME_UPDATE_ONLY"] = .string(order)
        settings["env.GNOSTIC_ACP_FIXTURE_RESUME_REQUEST_FILE"] = .string(resumes.path)
        let instance = try await start(journaled, settings: settings, timelines: [timeline])
        let original = try await instance.sessionConfig(timelineID: timeline.id, change: nil)
        let change = SessionConfigChange(configId: "model-choice", value: .string("deep"), generation: original.generation)
        do {
            _ = try await instance.sessionConfig(timelineID: timeline.id, change: change)
            Issue.record("A malformed response confirmed a change")
        } catch SessionConfigError.outcomeUnknown {}
        defer { await instance.shutdown() }
        var notice: SessionConfigObservation?
        instance.sessionConfigUpdated = { [weak instance] _, update in
            // An editor can immediately use the generation it just received.
            if order == "after", notice == nil, update.isCurrent() { #expect(instance?.testHasPendingConfiguration == false) }
            notice = update
        }
        let response = try await instance.sessionConfig(timelineID: timeline.id, change: nil)
        if order == "after" && response.options == nil {
            let deadline = ContinuousClock.now + .seconds(5)
            while notice == nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            try #require(notice != nil)
        }
        let refreshed = notice ?? response
        #expect(refreshed.generation != original.generation)
        #expect(!original.isCurrent())
        #expect(currentValue("model-choice", in: refreshed) == .string("deep"))
        #expect(wireEvents(wire) == ["set_config_option"])
        let next = SessionConfigChange(configId: "effort-choice", value: .string("high"), generation: refreshed.generation)
        do {
            let updated = try await instance.sessionConfig(timelineID: timeline.id, change: next)
            #expect(currentValue("effort-choice", in: updated) == .string("high"))
        } catch {
            Issue.record("The recovered choices could not be used: \(error)")
        }
        #expect(wireEvents(wire) == ["set_config_option", "set_config_option"])
        #expect(wireEvents(resumes).count == 1)
    }

    @Test("a known quarantine prevents a setter and a later write failure leaves its outcome unknown", arguments: [true, false])
    @MainActor
    func configRecoverySetterQuarantine(_ quarantinedBeforeSend: Bool) async throws {
        try await checkSetterQuarantine(quarantinedBeforeSend: quarantinedBeforeSend) { _, journal in
            if quarantinedBeforeSend { try await Self.failRename(journal) }
        }
    }

#if DEBUG
    @Test("a failed rename after the setter's initial journal check prevents dispatch")
    @MainActor
    func configRecoverySetterQuarantineBeforeDispatch() async throws {
        var renameFailed = false
        try await checkSetterQuarantine(quarantinedBeforeSend: true) { instance, journal in
            instance.testBeforeConfigDispatch = {
                try #require(await journal.status() == .writable)
                try await Self.failRename(journal)
                renameFailed = true
            }
        }
        #expect(renameFailed)
    }
#endif

    private static func failRename(_ journal: TimelineJournal) async throws {
        do {
            try await journal.append(.timelineRenamed(title: "Force quarantine"))
            Issue.record("The journal accepted a write to a directory")
        } catch TimelineJournalError.writeFailed {}
        try #require(await journal.status() != .writable)
    }

    @MainActor
    private func checkSetterQuarantine(
        quarantinedBeforeSend: Bool, prepare: @MainActor (ACPAscendantBackend, TimelineJournal) async throws -> Void
    ) async throws {
        let home = try makeTemporaryStateHome()
        defer { home.cleanup() }
        let timeline = NodeManifest.Timeline(id: UUID(), title: "Read only")
        let journaled = JournaledBackend(directory: home.url)
        let wire = home.url.appendingPathComponent("wire")
        var settings = try fixtureSettings(stateHome: home.url, wireLogFile: wire)
        settings["env.GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS"] = .string("1")
        settings["env.GNOSTIC_ACP_FIXTURE_REPLY_ONLY"] = .string("1")
        let instance = try await start(journaled, settings: settings, timelines: [timeline])
        let original = try await instance.sessionConfig(timelineID: timeline.id, change: nil)
        let change = SessionConfigChange(configId: "model-choice", value: .string("deep"), generation: original.generation)
        let journal = try await journaled.store.journal(for: timeline.id)
        let file = await journal.fileURL
        try FileManager.default.moveItem(at: file, to: file.appendingPathExtension("saved"))
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        try await prepare(instance, journal)
        do {
            _ = try await instance.sessionConfig(timelineID: timeline.id, change: change)
            Issue.record("The change succeeded without a writable journal")
        } catch SessionConfigError.unavailable {
            #expect(quarantinedBeforeSend)
        } catch SessionConfigError.outcomeUnknown {
            #expect(!quarantinedBeforeSend)
        }
        await instance.shutdown()
        #expect(wireEvents(wire) == (quarantinedBeforeSend ? [] : ["set_config_option"]))
    }

    @Test("a failed journal append cannot publish a live configuration")
    @MainActor
    func configRecoveryAppendFailure() async throws {
        let home = try makeTemporaryStateHome()
        defer { home.cleanup() }
        let timeline = NodeManifest.Timeline(id: UUID(), title: "Append")
        let journaled = JournaledBackend(directory: home.url)
        let instance = try await start(journaled, settings: fixtureSettings(stateHome: home.url), timelines: [timeline])
        let id = try #require(instance.sessionBinding(for: timeline.id)?.sessionID)
        let journal = try await journaled.store.journal(for: timeline.id)
        let file = await journal.fileURL
        try FileManager.default.moveItem(at: file, to: file.appendingPathExtension("saved"))
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        instance.sessionConfigUpdated = { _, _ in Issue.record("Published before sync") }
        let frame = ReceivedACPUpdate(.configOptionUpdate(.init(configOptions: [])))
        await #expect(throws: (any Error).self) {
            try await instance.receiveSessionUpdate(sessionID: id, update: frame, through: 0)
        }
        await instance.shutdown()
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
        let projection = try await journaled.projection(unused.id)
        let session = try #require(projection.latestSession)
        #expect(projection.pendingSessionSetup == nil)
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
