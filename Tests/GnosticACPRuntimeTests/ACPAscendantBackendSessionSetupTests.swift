// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import Testing

@testable import GnosticACPRuntime
@testable import GnosticCore

extension TimelineJournal {
    /// Keeps the journal busy, like a slow disk, until `release` is signalled.
    fileprivate func hold(until release: DispatchSemaphore, started: @Sendable () -> Void) {
        started()
        _ = release.wait(timeout: .now() + 60)
    }
}

extension ACPAscendantBackendTests {
    /// Only one operation at a time opens, replaces or retires the Session of a Timeline (#851).
    ///
    /// The fixture answers one kind of request slowly, so a second operation starts while the first one waits.
    @MainActor
    private struct SlowRuntime {
        let tests: ACPAscendantBackendTests
        let stateHome: URL, project: URL, journals: URL
        let store: TimelineJournalStore
        let runtimeID = UUID()
        let first = NodeManifest.Timeline(id: UUID(), title: "First")
        let slow: URL, newSessions: URL, wireLog: URL

        init(_ tests: ACPAscendantBackendTests, _ stateHome: URL) throws {
            self.tests = tests
            self.stateHome = stateHome
            project = stateHome.appendingPathComponent("project", isDirectory: true)
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
            journals = stateHome.appendingPathComponent("journals")
            store = TimelineJournalStore(directoryURL: journals)
            slow = stateHome.appendingPathComponent("slow")
            newSessions = stateHome.appendingPathComponent("new-sessions")
            wireLog = stateHome.appendingPathComponent("wire.log")
        }

        /// Starts a backend with the first Timeline, whose Session it opens.
        func start(
            slowRequest: String? = nil, slowMilliseconds: Int = 3_000, extra: [String: ManifestJSONValue] = [:],
            workspace: (any AscendantBackendWorkspaceService)? = nil
        ) async throws -> ACPAscendantBackend {
            var settings = try tests.fixtureSettings(stateHome: stateHome, wireLogFile: wireLog).merging(extra) { $1 }
            settings["env.GNOSTIC_ACP_FIXTURE_NEW_SESSION_FILE"] = .string(newSessions.path)
            if let slowRequest {
                settings["env.GNOSTIC_ACP_FIXTURE_SLOW_REQUEST"] = .string(slowRequest)
                settings["env.GNOSTIC_ACP_FIXTURE_SLOW_REQUEST_FILE"] = .string(slow.path)
                settings["env.GNOSTIC_ACP_FIXTURE_SLOW_REQUEST_MS"] = .string(String(slowMilliseconds))
            }
            try await admit(first.id, first.title)
            let instance = try tests.backend(
                settings: settings, timelines: [first], ascendantID: runtimeID, workspace: workspace,
                optionalCapabilities: [TimelineJournalRecorder(journals: store)]
            )
            _ = try await instance.operatedTimelines()
            return instance
        }

        func admit(_ id: UUID, _ title: String) async throws {
            try await store.ensureTimelineCreated(timelineID: id, title: title, runtimeInstanceID: runtimeID, attachments: [])
        }

        func turn(_ message: String, on id: UUID, _ instance: ACPAscendantBackend) async throws -> String {
            try await instance.runTurn(
                .init(timelineID: id, message: message, clientTurnID: message), updates: RecordingUpdateSink()
            )
        }

        func waitForSlowRequest() async throws {
            for _ in 0..<1_000 where !FileManager.default.fileExists(atPath: slow.path) {
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(FileManager.default.fileExists(atPath: slow.path))
        }

        /// Makes the next append to an open journal fail. The next open drops the partial line.
        func breakJournal(of id: UUID) throws {
            let file = try FileHandle(forWritingTo: TimelineJournalStore.fileURL(for: id, in: journals))
            try file.seekToEnd()
            try file.write(contentsOf: Data("x".utf8))
            try file.close()
        }

        var openedSessions: Int { (try? String(contentsOf: newSessions, encoding: .utf8))?.split(separator: "\n").count ?? 0 }
    }

    @Test("an attach and a first Turn at the same time open one Session", arguments: [true, false])
    @MainActor
    func attachDuringFirstTurnOpensOneSession(_ turnFirst: Bool) async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let runtime = try SlowRuntime(self, stateHome.url)
        let instance = try await runtime.start(slowRequest: "new")
        let created = UUID()
        try await runtime.admit(created, "Created")
        _ = try await instance.createTimeline(id: created, title: "Created")

        // Each attach asks the backend for its Timelines.
        let turn: Task<String, Error>, attach: Task<Void, Error>
        if turnFirst {
            turn = Task { try await runtime.turn("one", on: created, instance) }
            try await runtime.waitForSlowRequest()
            attach = Task { _ = try await instance.operatedTimelines() }
        } else {
            attach = Task { _ = try await instance.operatedTimelines() }
            try await runtime.waitForSlowRequest()
            turn = Task { try await runtime.turn("one", on: created, instance) }
        }
        #expect(try await turn.value == "fixture reply: one")
        let prompted = instance.sessionBinding(for: created)?.sessionID
        try await attach.value

        #expect(try await runtime.turn("two", on: created, instance) == "fixture reply: two")
        #expect(instance.sessionBinding(for: created)?.sessionID == prompted, "The second Turn must keep the context.")
        #expect(runtime.openedSessions == 2, "One Session per Timeline.")
        await instance.shutdown()
    }

    @Test("a first Turn keeps its Session, whatever step of an attach it meets")
    @MainActor
    func firstTurnMeetsEachStepOfAnAttach() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let runtime = try SlowRuntime(self, stateHome.url)
        let instance = try await runtime.start()
        let before = runtime.openedSessions
        let rounds = 40
        for round in 0..<rounds {
            let created = UUID()
            try await runtime.admit(created, "Created")
            _ = try await instance.createTimeline(id: created, title: "Created")
            let attach = Task { _ = try await instance.operatedTimelines() }
            // Each round starts the Turn a little later in the attach.
            for _ in 0..<round { await Task.yield() }
            #expect(try await runtime.turn("one", on: created, instance) == "fixture reply: one")
            try await attach.value
            // The next attach has the same number of steps.
            await instance.removeTimeline(id: created)
        }
        #expect(runtime.openedSessions - before == rounds, "One Session per Timeline.")
        await instance.shutdown()
    }

    @Test("an attach during the resume of a Session keeps that Session")
    @MainActor
    func attachDuringResumeKeepsTheSession() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let runtime = try SlowRuntime(self, stateHome.url)
        let original = try await runtime.start()
        _ = try await runtime.turn("one", on: runtime.first.id, original)
        let prompted = original.sessionBinding(for: runtime.first.id)?.sessionID
        await original.shutdown()

        let instance = try await runtime.start(slowRequest: "resume")
        let turn = Task { try await runtime.turn("two", on: runtime.first.id, instance) }
        try await runtime.waitForSlowRequest()
        _ = try await instance.operatedTimelines()
        #expect(try await turn.value == "fixture reply: two")
        #expect(instance.sessionBinding(for: runtime.first.id)?.sessionID == prompted)
        #expect(runtime.openedSessions == 1)
        await instance.shutdown()
    }

    @Test("a slow Session of one Timeline does not delay a Turn on another one")
    @MainActor
    func slowSetupBlocksOnlyItsTimeline() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let runtime = try SlowRuntime(self, stateHome.url)
        let instance = try await runtime.start(slowRequest: "new")
        let created = UUID()
        try await runtime.admit(created, "Created")
        _ = try await instance.createTimeline(id: created, title: "Created")

        let slowTurn = Task { try await runtime.turn("slow", on: created, instance) }
        try await runtime.waitForSlowRequest()
        _ = try await instance.operatedTimelines()
        #expect(try await runtime.turn("fast", on: runtime.first.id, instance) == "fixture reply: fast")
        #expect(runtime.openedSessions == 1, "The other Session must still be opening.")
        #expect(try await slowTurn.value == "fixture reply: slow")
        await instance.shutdown()
    }

    @Test("a Project change waits for the Session of a starting Turn, and the Turn then refuses it", arguments: ["new", "resume"])
    @MainActor
    func projectChangeWaitsForStartingTurn(_ request: String) async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let runtime = try SlowRuntime(self, stateHome.url)
        var target = runtime.first.id
        if request == "resume" { await (try runtime.start()).shutdown() }
        let instance = try await runtime.start(slowRequest: request)
        if request == "new" {
            target = UUID()
            try await runtime.admit(target, "Created")
            _ = try await instance.createTimeline(id: target, title: "Created")
        }

        let timelineID = target
        let turn = Task { try await runtime.turn("one", on: timelineID, instance) }
        try await runtime.waitForSlowRequest()
        do {
            try await instance.setProject(.local(runtime.project.path), for: timelineID)
            Issue.record("The Project changed during a Turn.")
        } catch let AscendantBackendError.terminal(failure) {
            #expect(failure.code == "projectChangeDuringActiveTurn")
        }
        #expect(try await turn.value == "fixture reply: one")
        #expect(instance.sessionBinding(for: timelineID)?.projectKind == .scratch)

        try await instance.setProject(.local(runtime.project.path), for: timelineID)
        #expect(try await runtime.turn("two", on: timelineID, instance) == "fixture reply: two")
        #expect(instance.sessionBinding(for: timelineID)?.cwd == runtime.project.standardizedFileURL.path)
        await instance.shutdown()
    }

    @Test("a Turn that arrives during a Project change runs in the new Project, and the replacement is reported")
    @MainActor
    func turnWaitsForProjectChange() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let runtime = try SlowRuntime(self, stateHome.url)
        let instance = try await runtime.start(slowRequest: "close")

        let change = Task { try await instance.setProject(.local(runtime.project.path), for: runtime.first.id) }
        try await runtime.waitForSlowRequest()
        #expect(try await runtime.turn("one", on: runtime.first.id, instance) == "fixture reply: one")
        try await change.value
        #expect(instance.sessionBinding(for: runtime.first.id)?.cwd == runtime.project.standardizedFileURL.path)

        let projection = try #require(try await runtime.store.timelineProjection(for: runtime.first.id))
        #expect(projection.latestSession?.cwd == runtime.project.standardizedFileURL.path)
        #expect(!projection.hasLostSession)
        #expect(projection.hasReplacedUnusedSession)
        await instance.shutdown()
    }

    @Test("a Turn that is cancelled while it waits for a Project change opens no Session")
    @MainActor
    func cancelledTurnDuringProjectChangeOpensNoSession() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let runtime = try SlowRuntime(self, stateHome.url)
        let instance = try await runtime.start(slowRequest: "close")

        let change = Task { try await instance.setProject(.local(runtime.project.path), for: runtime.first.id) }
        try await runtime.waitForSlowRequest()
        let turn = Task { try await runtime.turn("one", on: runtime.first.id, instance) }
        try await Task.sleep(for: .milliseconds(100))
        turn.cancel()
        await #expect(throws: AscendantBackendError.cancelled) { try await turn.value }
        try await change.value
        #expect(runtime.openedSessions == 1, "Only the Session from the start.")

        #expect(try await runtime.turn("two", on: runtime.first.id, instance) == "fixture reply: two")
        #expect(runtime.openedSessions == 2)
        await instance.shutdown()
    }

    @Test("a Turn that waits for the removal of its Timeline opens no Session")
    @MainActor
    func turnDuringRemovalOpensNoSession() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let runtime = try SlowRuntime(self, stateHome.url)
        let instance = try await runtime.start(slowRequest: "close")

        // The Turn passes its first check, and then waits for the Project change with the removal behind it.
        let change = Task { try await instance.setProject(.local(runtime.project.path), for: runtime.first.id) }
        try await runtime.waitForSlowRequest()
        let turn = Task { try await runtime.turn("one", on: runtime.first.id, instance) }
        try await Task.sleep(for: .milliseconds(100))
        let removal = Task { await instance.removeTimeline(id: runtime.first.id) }
        await #expect(throws: AscendantBackendError.timelineNotFound(runtime.first.id)) { try await turn.value }
        try await change.value
        await removal.value
        #expect(runtime.openedSessions == 1, "Only the Session from the start.")
        #expect(instance.sessionBinding(for: runtime.first.id) == nil)
        await instance.shutdown()
    }

    @Test("a Project change unblocks a Timeline whose Session is ambiguous")
    @MainActor
    func projectChangeClearsAmbiguousSession() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let runtime = try SlowRuntime(self, stateHome.url)
        let original = try await runtime.start()
        _ = try await runtime.turn("one", on: runtime.first.id, original)
        await original.shutdown()

        let instance = try await runtime.start(extra: ["env.GNOSTIC_ACP_FIXTURE_REJECT_RESUME": .string("1")])
        await #expect(throws: AscendantBackendError.self) {
            _ = try await runtime.turn("blocked", on: runtime.first.id, instance)
        }
        try await instance.setProject(.local(runtime.project.path), for: runtime.first.id)
        #expect(try await runtime.turn("two", on: runtime.first.id, instance) == "fixture reply: two")
        await instance.shutdown()
    }

    @Test("a Session replacement that meets a shutdown starts no gateway")
    @MainActor
    func shutdownDuringReplacementStartsNoGateway() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let runtime = try SlowRuntime(self, stateHome.url)
        let log = stateHome.url.appendingPathComponent("gateways")
        // The Runtime answers the close after the shutdown began, and then still accepts requests.
        let instance = try await runtime.start(slowRequest: "close", slowMilliseconds: 300, extra: [
            "env.GNOSTIC_ACP_FIXTURE_MCP": .string("1"),
            "env.GNOSTIC_ACP_FIXTURE_GATEWAY_URLS": .string(log.path),
            "env.GNOSTIC_ACP_FIXTURE_IGNORE_TERM": .string("1"),
        ], workspace: GatewayWorkspaceService(workspaceReference: .init(
            id: UUID(), uri: "workspace://replacement", status: .available, tools: []
        )))
        _ = try await runtime.turn("one", on: runtime.first.id, instance)
        // Without its scratch folder, the Session is replaced before the next prompt.
        try FileManager.default.removeItem(atPath: try #require(instance.sessionBinding(for: runtime.first.id)).cwd)

        let turn = Task { try await runtime.turn("two", on: runtime.first.id, instance) }
        try await runtime.waitForSlowRequest()
        let first = Task { await instance.shutdown() }
        let second = Task { await instance.shutdown() }
        for shutdown in [first, second] { await shutdown.value }
        await #expect(throws: AscendantBackendError.self) { try await turn.value }

        let gateways = try String(contentsOf: log, encoding: .utf8).split(separator: "\n")
        #expect(gateways.count == 1, "Only the gateway from before the shutdown.")
        try await expectClosedGateway(try #require(URL(string: String(gateways[0]))))
    }

    @Test("a new Session with more updates than its queue holds fails alone", arguments: [true, false])
    @MainActor
    func fullQueueFailsOnlyTheNewSession(_ journalAccepts: Bool) async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let runtime = try SlowRuntime(self, stateHome.url)
        let instance = try await runtime.start(extra: [
            "env.GNOSTIC_ACP_FIXTURE_HISTORY_AFTER_LATER_SESSION": .string("1100"),
        ])
        let created = UUID()
        try await runtime.admit(created, "Created")
        _ = try await instance.createTimeline(id: created, title: "Created")
        let journal = try await runtime.store.journal(for: created)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        await withCheckedContinuation { held in
            Task.detached { await journal.hold(until: release) { held.resume() } }
        }

        // The journal cannot record the new Session while its updates arrive. The
        // Runtime sends an update of the first Session after them.
        let turn = Task { try await runtime.turn("one", on: created, instance) }
        let first = try await runtime.store.journal(for: runtime.first.id)
        func sawLastUpdate() async throws -> Bool {
            try await first.replay().contains {
                guard case let .rawACPUpdate(_, _, update) = $0.payload, case .stateUpdate(.requiresAction)? = update.update else { return false }
                return true
            }
        }
        for _ in 0..<200 {
            if try await sawLastUpdate() { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        if !journalAccepts { try runtime.breakJournal(of: created) }
        release.signal()

        do {
            _ = try await turn.value
            Issue.record("A Session that lost an update was used.")
        } catch let AscendantBackendError.terminal(failure) {
            #expect(failure.message.contains(journalAccepts ? "Too many ACP updates arrived" : "could not commit"))
        }
        #expect(try await runtime.turn("two", on: runtime.first.id, instance) == "fixture reply: two")
        if journalAccepts {
            #expect(try await runtime.turn("three", on: created, instance) == "fixture reply: three")
        }
        await instance.shutdown()
    }

    @Test("a failed Project change at startup leaves no scratch folder behind")
    @MainActor
    func failedStartupReplacementLeavesNoScratch() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let runtime = try SlowRuntime(self, stateHome.url)
        let timeline = NodeManifest.Timeline(id: runtime.first.id, title: "First", project: .scratch)
        let scratch = stateHome.url.appendingPathComponent("scratch", isDirectory: true)
        let kept = ProjectDirectoryResolver.scratchDirectoryPrefix + "kept"
        try FileManager.default.createDirectory(
            at: scratch.appendingPathComponent(kept), withIntermediateDirectories: true
        )
        try await runtime.admit(timeline.id, timeline.title)
        try await TimelineJournalRecorder(journals: runtime.store).appendSessionTransition(
            timelineID: timeline.id, sessionID: "ambiguous", runtimeInstanceID: runtime.runtimeID,
            state: .ambiguous, projectKind: .local, cwd: runtime.project.path
        )
        var settings = try fixtureSettings(stateHome: stateHome.url)
        settings["scratchRoot"] = .string(scratch.path)
        settings["env.GNOSTIC_ACP_FIXTURE_NEW_SESSION_FILE"] = .string(runtime.newSessions.path)
        // One file for every request that must not be sent.
        let requests = stateHome.url.appendingPathComponent("requests")
        settings["env.GNOSTIC_ACP_FIXTURE_RESUME_REQUEST_FILE"] = .string(requests.path)
        settings["env.GNOSTIC_ACP_FIXTURE_PROMPT_REQUEST_FILE"] = .string(requests.path)
        settings["env.GNOSTIC_ACP_FIXTURE_SLOW_REQUEST"] = .string("close")
        settings["env.GNOSTIC_ACP_FIXTURE_SLOW_REQUEST_FILE"] = .string(requests.path)

        for attempt in 1...3 {
            // Each attempt is a new start of the Node, which opens the journal again.
            let store = TimelineJournalStore(directoryURL: runtime.journals)
            #expect(try await store.timelineProjection(for: timeline.id)?.latestSession?.state == .ambiguous)
            if attempt < 3 { try runtime.breakJournal(of: timeline.id) }
            let instance = try backend(
                settings: settings, timelines: [timeline], ascendantID: runtime.runtimeID,
                optionalCapabilities: [TimelineJournalRecorder(journals: store)]
            )
            if attempt < 3 {
                do {
                    _ = try await instance.operatedTimelines()
                    Issue.record("The Project change was not recorded.")
                } catch let AscendantBackendError.terminal(failure) {
                    #expect(failure.message.contains("something else changed the event log"))
                }
                #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.path) == [kept])
                #expect(runtime.openedSessions == 0)
                #expect(!FileManager.default.fileExists(atPath: requests.path))
            } else {
                _ = try await instance.operatedTimelines()
                let cwd = try #require(instance.sessionBinding(for: timeline.id)).cwd
                #expect(FileManager.default.fileExists(atPath: cwd))
                #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.path).count == 2)
            }
            await instance.shutdown()
        }
    }

    @Test("a Turn that cannot record the end of its old Session leaves no scratch folder behind")
    @MainActor
    func failedRetirementLeavesNoScratch() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let runtime = try SlowRuntime(self, stateHome.url)
        let scratch = stateHome.url.appendingPathComponent("scratch", isDirectory: true)
        let instance = try await runtime.start(extra: ["scratchRoot": .string(scratch.path)])
        _ = try await runtime.turn("one", on: runtime.first.id, instance)
        try FileManager.default.removeItem(atPath: try #require(instance.sessionBinding(for: runtime.first.id)).cwd)
        try runtime.breakJournal(of: runtime.first.id)
        for _ in 1...2 {
            await #expect(throws: AscendantBackendError.self) {
                _ = try await runtime.turn("two", on: runtime.first.id, instance)
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.path).isEmpty)
        }
        #expect(runtime.openedSessions == 1)
        await instance.shutdown()
    }
}
