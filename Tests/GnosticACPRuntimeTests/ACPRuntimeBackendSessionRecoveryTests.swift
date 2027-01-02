// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
@testable import GnosticACPRuntime
@_spi(RuntimeHost) import GnosticCore
@testable import GnosticCore
import GnosticProtocol
import Testing

extension ACPRuntimeBackendTests {
    @Test("local Project cwd is passed to ACP session/new")
    @MainActor
    func localProjectCWDIsUsedForSession() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let projectURL = stateHome.url.appendingPathComponent("repository", isDirectory: true)
        try FileManager.default.createDirectory(at: projectURL, withIntermediateDirectories: false)
        let timelineID = UUID()
        let timeline = NodeManifest.Timeline(
            id: timelineID,
            title: "Local repository",
            project: .local(projectURL.path)
        )
        let backend = try fixtureBackend(timelines: [timeline], stateHome: stateHome.url)
        defer { Task { await backend.shutdown() } }

        _ = try await backend.runTurn(.init(timelineID: timelineID, message: "inspect repository"), updates: RecordingUpdateSink())
        let binding = try #require(backend.sessionBinding(for: timelineID))
        #expect(binding.timelineID == timelineID)
        #expect(binding.projectKind == .local)
        #expect(binding.cwd == projectURL.standardizedFileURL.path)
        #expect(!binding.contextContinuityGuaranteed)

        let remoteData = try Data(contentsOf: stateHome.url.appendingPathComponent("agent-sessions.json"))
        let remoteSessions = try #require(JSONSerialization.jsonObject(with: remoteData) as? [String: [String: String]])
        #expect(remoteSessions[binding.sessionID]?["cwd"] == projectURL.standardizedFileURL.path)
        await backend.shutdown()
    }

    @Test("scratch Project is isolated and a cwd transition opens a new Session on the same Timeline")
    @MainActor
    func scratchProjectTransitionsToLocalSession() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let scratchRoot = stateHome.url.appendingPathComponent("scratch", isDirectory: true)
        let projectURL = stateHome.url.appendingPathComponent("checkout", isDirectory: true)
        try FileManager.default.createDirectory(at: projectURL, withIntermediateDirectories: false)
        let timelineID = UUID()
        let timeline = NodeManifest.Timeline(id: timelineID, title: "Transition", project: .scratch)
        var settings = try fixtureSettings(stateHome: stateHome.url)
        settings["scratchRoot"] = .string(scratchRoot.path)
        let backend = try backend(settings: settings, timelines: [timeline])
        defer { Task { await backend.shutdown() } }

        _ = try await backend.runTurn(.init(timelineID: timelineID, message: "start in scratch"), updates: RecordingUpdateSink())
        let scratchBinding = try #require(backend.sessionBinding(for: timelineID))
        #expect(scratchBinding.projectKind == .scratch)
        #expect(FileManager.default.fileExists(atPath: scratchBinding.cwd))
        #expect(scratchBinding.cwd.hasPrefix(scratchRoot.path + "/"))

        try await backend.setProject(.local(projectURL.path), for: timelineID)
        #expect(backend.sessionBinding(for: timelineID) == nil)
        #expect(!FileManager.default.fileExists(atPath: scratchBinding.cwd))

        _ = try await backend.runTurn(.init(timelineID: timelineID, message: "continue in checkout"), updates: RecordingUpdateSink())
        let localBinding = try #require(backend.sessionBinding(for: timelineID))
        #expect(localBinding.timelineID == timelineID)
        #expect(localBinding.projectKind == .local)
        #expect(localBinding.cwd == projectURL.standardizedFileURL.path)
        #expect(localBinding.sessionID != scratchBinding.sessionID)
        #expect(!localBinding.contextContinuityGuaranteed)
        await backend.shutdown()
    }

    @Test("changing a configured Project cwd across restart replaces the Session on the same Timeline")
    @MainActor
    func configuredProjectCWDChangeCreatesSessionAfterRestart() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let firstDirectory = stateHome.url.appendingPathComponent("first", isDirectory: true)
        let nextDirectory = stateHome.url.appendingPathComponent("next", isDirectory: true)
        try FileManager.default.createDirectory(at: firstDirectory, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: nextDirectory, withIntermediateDirectories: false)
        let timelineID = UUID()
        let runtimeInstanceID = UUID()
        let firstTimeline = NodeManifest.Timeline(id: timelineID, title: "Restart", project: .local(firstDirectory.path))
        let firstBackend = try backend(
            settings: fixtureSettings(stateHome: stateHome.url),
            timelines: [firstTimeline],
            runtimeInstanceID: runtimeInstanceID
        )
        _ = try await firstBackend.runTurn(.init(timelineID: timelineID, message: "before change"), updates: RecordingUpdateSink())
        let previousBinding = try #require(firstBackend.sessionBinding(for: timelineID))
        await firstBackend.shutdown()

        let nextTimeline = NodeManifest.Timeline(id: timelineID, title: "Restart", project: .local(nextDirectory.path))
        let nextBackend = try backend(
            settings: fixtureSettings(stateHome: stateHome.url),
            timelines: [nextTimeline],
            runtimeInstanceID: runtimeInstanceID
        )
        _ = try await nextBackend.operatedTimelines()
        let nextBinding = try #require(nextBackend.sessionBinding(for: timelineID))
        #expect(nextBinding.timelineID == timelineID)
        #expect(nextBinding.startedAt != previousBinding.startedAt)
        #expect(nextBinding.cwd == nextDirectory.standardizedFileURL.path)
        #expect(nextBinding.projectKind == .local)
        await nextBackend.shutdown()
    }

    @Test("journal recovery respects a changed configured Project")
    @MainActor
    func journalRecoveryRespectsConfiguredProject() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let first = stateHome.url.appendingPathComponent("first")
        let next = stateHome.url.appendingPathComponent("next")
        try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: next, withIntermediateDirectories: true)
        let timelineID = UUID()
        let runtimeID = UUID()
        let configuration = RuntimeBackendConfiguration(
            kind: ACPRuntimeBackend.kind, settings: try fixtureSettings(stateHome: stateHome.url)
        )
        var manifest = NodeManifest(
            broker: .init(host: "127.0.0.1", port: 1883, namespace: "project-journal-\(UUID().uuidString)"),
            node: .init(id: UUID()),
            runtimeInstances: [.init(id: runtimeID, name: "Project fixture", defaultTimelineID: timelineID, backend: configuration)],
            timelines: [.init(id: timelineID, title: "Project", runtimeInstanceID: runtimeID, project: .local(first.path))]
        )
        var adapters = NodeRuntimeAdapters.default
        adapters.runtimeInstances.registerBackend(kind: ACPRuntimeBackend.kind, settings: ACPRuntimeBackend.settingsSchema) {
            runtimeInstance, configuration, services, timelines in
            try ACPRuntimeBackend(runtimeInstance: runtimeInstance, configuration: configuration, services: services, timelines: timelines)
        }
        let directory = stateHome.url.appendingPathComponent("journals")
        let runtime = try await NodeRuntime(plan: manifest.compileLaunchPlan(), adapters: adapters, timelineJournalDirectory: directory)
        try await runtime.start()
        _ = try await runtime.turn(.init(message: "first", timelineID: timelineID, clientTurnID: "first"))
        await runtime.shutdown()
        manifest.timelines[0].project = .local(next.path)
        let restarted = try await NodeRuntime(plan: manifest.compileLaunchPlan(), adapters: adapters, timelineJournalDirectory: directory)
        try await restarted.start()
        _ = try await restarted.turn(.init(message: "next", timelineID: timelineID, clientTurnID: "next"))
        await restarted.shutdown()
        let store = TimelineJournalStore(directoryURL: directory.appendingPathComponent(manifest.node.id.uuidString.lowercased()))
        let projection = try #require(try await store.timelineProjection(for: timelineID))
        #expect(projection.latestSession?.cwd == next.standardizedFileURL.path)
    }

    @Test("a Project change retires the journal binding before the next Turn")
    @MainActor
    func projectChangeRetiresJournalBinding() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let runtimeID = UUID()
        let store = TimelineJournalStore(directoryURL: stateHome.url.appendingPathComponent("journals"))
        try await store.ensureTimelineCreated(timelineID: timelineID, title: "Project", runtimeInstanceID: runtimeID, attachments: [])
        let timeline = NodeManifest.Timeline(id: timelineID, title: "Project")
        let instance = try backend(
            settings: fixtureSettings(stateHome: stateHome.url), timelines: [timeline], runtimeInstanceID: runtimeID,
            optionalCapabilities: [TimelineJournalRecorder(journals: store)]
        )
        _ = try await instance.runTurn(.init(timelineID: timelineID, message: "first", clientTurnID: "first"), updates: RecordingUpdateSink())
        #expect(try await store.timelineProjection(for: timelineID)?.latestSession != nil)
        let next = stateHome.url.appendingPathComponent("next")
        try FileManager.default.createDirectory(at: next, withIntermediateDirectories: true)
        try await instance.setProject(.local(next.path), for: timelineID)
        #expect(try await store.timelineProjection(for: timelineID)?.latestSession == nil)
        #expect(try await store.timelineProjection(for: timelineID)?.project == .local(next.path))
        await instance.shutdown()
        let restarted = try backend(
            settings: fixtureSettings(stateHome: stateHome.url), timelines: [timeline], runtimeInstanceID: runtimeID,
            optionalCapabilities: [TimelineJournalRecorder(journals: store)]
        )
        _ = try await restarted.operatedTimelines()
        #expect(restarted.sessionBinding(for: timelineID)?.cwd == next.standardizedFileURL.path)
        await restarted.shutdown()
    }

    @Test("an update adjacent to a new Session response is committed after its binding", arguments: ["before", "after"])
    @MainActor
    func immediateSessionUpdateWaitsForBinding(_ order: String) async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let runtimeID = UUID()
        let store = TimelineJournalStore(directoryURL: stateHome.url.appendingPathComponent("journals"))
        try await store.ensureTimelineCreated(timelineID: timelineID, title: "Immediate", runtimeInstanceID: runtimeID, attachments: [])
        var settings = try fixtureSettings(stateHome: stateHome.url)
        settings["env.GNOSTIC_ACP_FIXTURE_ADJACENT_SESSION_UPDATE"] = .string(order)
        let instance = try backend(
            settings: settings, timelines: [.init(id: timelineID, title: "Immediate")], runtimeInstanceID: runtimeID,
            optionalCapabilities: [TimelineJournalRecorder(journals: store)]
        )
        _ = try await instance.operatedTimelines()
        let journal = try await store.journal(for: timelineID)
        let records = try await journal.replay()
        let transition = try #require(records.firstIndex { if case .sessionTransition = $0.payload { return true }; return false })
        let update = try #require(records.firstIndex {
            if case let .rawACPUpdate(_, _, update) = $0.payload,
               case .other(sessionUpdate: "fixture_session_opened", fields: _)? = update.update { return true }
            return false
        })
        #expect(transition < update)
        _ = try await instance.runTurn(.init(timelineID: timelineID, message: "still healthy", clientTurnID: "healthy"), updates: RecordingUpdateSink())
        await instance.shutdown()
    }

    /// The first new Session sends more updates than Gnostic keeps, and one more while Gnostic closes it.
    @Test("a new Session that lost one of its own updates fails alone, and the connection stays")
    @MainActor
    func newSessionThatLostAnUpdateFailsAlone() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let runtimeID = UUID()
        let store = TimelineJournalStore(directoryURL: stateHome.url.appendingPathComponent("journals"))
        try await store.ensureTimelineCreated(timelineID: timelineID, title: "Lost", runtimeInstanceID: runtimeID, attachments: [])
        var settings = try fixtureSettings(stateHome: stateHome.url)
        settings["env.GNOSTIC_ACP_FIXTURE_FLOOD_FIRST_SESSION"] = .string("1100")
        let instance = try backend(
            settings: settings, timelines: [.init(id: timelineID, title: "Lost")], runtimeInstanceID: runtimeID,
            optionalCapabilities: [TimelineJournalRecorder(journals: store)]
        )
        do {
            _ = try await instance.operatedTimelines()
            Issue.record("a Session that lost an update was used")
        } catch let RuntimeBackendError.terminal(failure) {
            #expect(failure.message.contains("Too many ACP updates arrived before a Session binding"))
        }
        #expect(try await store.timelineProjection(for: timelineID)?.latestSession == nil)
        // A second Session on the same connection works.
        _ = try await instance.runTurn(.init(timelineID: timelineID, message: "again", clientTurnID: "again"), updates: RecordingUpdateSink())
        #expect(try await store.timelineProjection(for: timelineID)?.latestSession != nil)
        await instance.shutdown()
    }

    @Test("Timeline journal restores the ACP Session when the backend session map is missing")
    @MainActor
    func journalRestoresSessionWithoutBackendMap() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let runtimeInstanceID = UUID()
        let timeline = NodeManifest.Timeline(id: timelineID, title: "Journal recovery")
        let firstBackend = try fixtureBackend(
            timelines: [timeline],
            runtimeInstanceID: runtimeInstanceID,
            stateHome: stateHome.url
        )
        _ = try await firstBackend.runTurn(
            .init(timelineID: timelineID, message: "before restart"),
            updates: RecordingUpdateSink()
        )
        let previousBinding = try #require(firstBackend.sessionBinding(for: timelineID))
        await firstBackend.shutdown()

        let journalStore = TimelineJournalStore(directoryURL: stateHome.url.appendingPathComponent("timeline-journals"))
        try await journalStore.ensureTimelineCreated(
            timelineID: timelineID,
            title: timeline.title,
            runtimeInstanceID: runtimeInstanceID,
            attachments: []
        )
        let journal = try await journalStore.journal(for: timelineID)
        try await journal.append(.sessionTransition(
            sessionID: previousBinding.sessionID,
            runtimeInstanceID: runtimeInstanceID,
            state: .live,
            projectKind: previousBinding.projectKind,
            cwd: previousBinding.cwd
        ))
        let journalRecorder = TimelineJournalRecorder(journals: journalStore)
        let journalSession = try #require(try await journalRecorder.sessionProjection(for: timelineID))

        let sessionMapURL = stateHome.url.appendingPathComponent("\(runtimeInstanceID.uuidString).json")
        try FileManager.default.removeItem(at: sessionMapURL)
        let restartedBackend = try backend(
            settings: fixtureSettings(stateHome: stateHome.url),
            timelines: [timeline],
            runtimeInstanceID: runtimeInstanceID,
            optionalCapabilities: [journalRecorder]
        )
        defer { Task { await restartedBackend.shutdown() } }

        _ = try await restartedBackend.operatedTimelines()
        let recoveredBinding = try #require(restartedBackend.sessionBinding(for: timelineID))
        #expect(recoveredBinding.sessionID == previousBinding.sessionID)
        #expect(recoveredBinding.cwd == previousBinding.cwd)
        #expect(recoveredBinding.startedAt == journalSession.startedAt)
        await restartedBackend.shutdown()
    }

    @Test("a restored ACP Session resumes with its original Runtime, session ID, and cwd")
    @MainActor
    func restoredSessionResumesNativelyWithOriginalIdentity() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let runtimeID = UUID()
        let timeline = NodeManifest.Timeline(id: timelineID, title: "Native resume")
        let store = TimelineJournalStore(directoryURL: stateHome.url.appendingPathComponent("journals"))
        try await store.ensureTimelineCreated(timelineID: timelineID, title: timeline.title, runtimeInstanceID: runtimeID, attachments: [])
        let resumeRequests = stateHome.url.appendingPathComponent("resume-requests.jsonl")
        let newSessions = stateHome.url.appendingPathComponent("new-sessions.txt")
        let prompts = stateHome.url.appendingPathComponent("prompts.txt")
        var settings = try fixtureSettings(stateHome: stateHome.url)
        settings["env.GNOSTIC_ACP_FIXTURE_RESUME_REQUEST_FILE"] = .string(resumeRequests.path)
        settings["env.GNOSTIC_ACP_FIXTURE_NEW_SESSION_FILE"] = .string(newSessions.path)
        settings["env.GNOSTIC_ACP_FIXTURE_PROMPT_REQUEST_FILE"] = .string(prompts.path)
        let recorder = TimelineJournalRecorder(journals: store)
        let firstBackend = try backend(settings: settings, timelines: [timeline], runtimeInstanceID: runtimeID, optionalCapabilities: [recorder])
        _ = try await firstBackend.runTurn(.init(timelineID: timelineID, message: "first", clientTurnID: "first"), updates: RecordingUpdateSink())
        let previous = try #require(firstBackend.sessionBinding(for: timelineID))
        await firstBackend.shutdown()

        let restartedBackend = try backend(settings: settings, timelines: [timeline], runtimeInstanceID: runtimeID, optionalCapabilities: [recorder])
        _ = try await restartedBackend.operatedTimelines()
        #expect(try await store.timelineProjection(for: timelineID)?.latestSession?.state == .live)
        _ = try await restartedBackend.runTurn(.init(timelineID: timelineID, message: "continue", clientTurnID: "continue"), updates: RecordingUpdateSink())
        await restartedBackend.shutdown()

        let requestData = try Data(contentsOf: resumeRequests)
        let request = try #require(try JSONSerialization.jsonObject(with: requestData) as? [String: Any])
        #expect(request["sessionId"] as? String == previous.sessionID)
        #expect(request["cwd"] as? String == previous.cwd)
        #expect(try String(contentsOf: newSessions, encoding: .utf8).split(whereSeparator: \.isNewline).count == 1)
        #expect(try String(contentsOf: prompts, encoding: .utf8).split(whereSeparator: \.isNewline).count == 2)
        #expect(try await store.timelineProjection(for: timelineID)?.latestSession?.runtimeInstanceID == runtimeID)
        let transitions = try await store.journal(for: timelineID).replay().compactMap { record -> TimelineJournalSessionState? in
            // A dispatch record repeats the state of the Session before each prompt.
            guard case let .sessionTransition(sessionID, _, state, _, _, _, _, dispatched) = record.payload,
                  dispatched == nil, sessionID == previous.sessionID else { return nil }
            return state
        }
        #expect(transitions.suffix(2) == [.ambiguous, .live])
    }

    @Test("a quarantined journal prevents native resume dispatch")
    @MainActor
    func quarantinedResumeJournalBlocksDispatch() async throws {
        let stateHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("gnostic-acp-resume-journal-failure-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: stateHome, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: stateHome) }
        let timelineID = UUID()
        let runtimeID = UUID()
        let timeline = NodeManifest.Timeline(
            id: timelineID,
            title: "Resume journal failure",
            project: .local(stateHome.path)
        )
        let journalDirectory = stateHome.appendingPathComponent("journals")
        let store = TimelineJournalStore(directoryURL: journalDirectory)
        try await store.ensureTimelineCreated(timelineID: timelineID, title: timeline.title, runtimeInstanceID: runtimeID, attachments: [])
        let recorder = TimelineJournalRecorder(journals: store)
        let sessionID = "journal-write-failure-session"
        try await recorder.appendSessionTransition(
            timelineID: timelineID,
            sessionID: sessionID,
            runtimeInstanceID: runtimeID,
            state: .live,
            projectKind: .local,
            cwd: stateHome.path
        )

        let resumeRequests = stateHome.appendingPathComponent("resume-requests.jsonl")
        let newSessions = stateHome.appendingPathComponent("new-sessions.txt")
        let prompts = stateHome.appendingPathComponent("prompts.txt")
        var settings = try fixtureSettings(stateHome: stateHome)
        settings["env.GNOSTIC_ACP_FIXTURE_RESUME_REQUEST_FILE"] = .string(resumeRequests.path)
        settings["env.GNOSTIC_ACP_FIXTURE_NEW_SESSION_FILE"] = .string(newSessions.path)
        settings["env.GNOSTIC_ACP_FIXTURE_PROMPT_REQUEST_FILE"] = .string(prompts.path)

        let journalURL = TimelineJournalStore.fileURL(for: timelineID, in: journalDirectory)
        let journalFile = try FileHandle(forWritingTo: journalURL)
        try journalFile.seekToEnd()
        try journalFile.write(contentsOf: Data("not-json\n".utf8))
        try journalFile.close()

        let reopenedStore = TimelineJournalStore(directoryURL: journalDirectory)
        let restartedBackend = try backend(
            settings: settings,
            timelines: [timeline],
            runtimeInstanceID: runtimeID,
            optionalCapabilities: [TimelineJournalRecorder(journals: reopenedStore)]
        )
        defer { Task { await restartedBackend.shutdown() } }
        _ = try await restartedBackend.operatedTimelines()
        #expect(restartedBackend.sessionBinding(for: timelineID)?.sessionID == sessionID)
        let reopenedJournal = try await reopenedStore.journal(for: timelineID)
        if case .quarantined = await reopenedJournal.status() {
            // The committed prefix still supplies the native Session binding.
        } else {
            Issue.record("the corrupt committed tail must quarantine the journal")
        }
        #expect(try await reopenedStore.timelineProjection(for: timelineID)?.latestSession?.state == .live)
        do {
            _ = try await restartedBackend.runTurn(
                .init(timelineID: timelineID, message: "journal write must block resume"),
                updates: RecordingUpdateSink()
            )
            Issue.record("a failed ambiguity journal append must prevent native resume")
        } catch let RuntimeBackendError.terminal(failure) {
            #expect(failure.code == "acpAgentFailure")
            #expect(failure.message.contains("journal is read-only because it is quarantined"))
        } catch {
            Issue.record("expected the quarantined journal append to fail before ACP dispatch; got \(error)")
        }
        await restartedBackend.shutdown()
        #expect(!FileManager.default.fileExists(atPath: resumeRequests.path))
        #expect(!FileManager.default.fileExists(atPath: newSessions.path))
        #expect(!FileManager.default.fileExists(atPath: prompts.path))
    }

    @Test("a failed resume is durably ambiguous before dispatch and blocks Sessions and prompts while it keeps failing", arguments: [
        "transport", "server-error", "invalid-params", "missing-scratch", "changed-project"
    ])
    @MainActor
    func uncertainResumeBlocksCreationAndPromptAfterRestart(_ failureKind: String) async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let runtimeID = UUID()
        // Refuse creation in a stable local Project for the replacement test.
        // A new scratch Session gets a different, freshly allocated directory.
        let timeline = NodeManifest.Timeline(
            id: timelineID, title: "Uncertain resume",
            project: ["server-error", "changed-project"].contains(failureKind) ? .local(stateHome.url.path) : .scratch
        )
        let journalDirectory = stateHome.url.appendingPathComponent("journals")
        let store = TimelineJournalStore(directoryURL: journalDirectory)
        try await store.ensureTimelineCreated(timelineID: timelineID, title: timeline.title, runtimeInstanceID: runtimeID, attachments: [])
        let resumeRequests = stateHome.url.appendingPathComponent("resume-requests.jsonl")
        let newSessions = stateHome.url.appendingPathComponent("new-sessions.txt")
        let prompts = stateHome.url.appendingPathComponent("prompts.txt")
        let ambiguousAtDispatch = stateHome.url.appendingPathComponent("ambiguous-at-dispatch.txt")
        let recorder = TimelineJournalRecorder(journals: store)
        let scratch = stateHome.url.appendingPathComponent("scratch", isDirectory: true)
        var initialSettings = try fixtureSettings(stateHome: stateHome.url)
        initialSettings["scratchRoot"] = .string(scratch.path)
        initialSettings["env.GNOSTIC_ACP_FIXTURE_NEW_SESSION_FILE"] = .string(newSessions.path)
        initialSettings["env.GNOSTIC_ACP_FIXTURE_PROMPT_REQUEST_FILE"] = .string(prompts.path)
        let firstBackend = try backend(settings: initialSettings, timelines: [timeline], runtimeInstanceID: runtimeID, optionalCapabilities: [recorder])
        _ = try await firstBackend.runTurn(.init(timelineID: timelineID, message: "first", clientTurnID: "first"), updates: RecordingUpdateSink())
        let previous = try #require(firstBackend.sessionBinding(for: timelineID))
        await firstBackend.shutdown()

        var exitingSettings = initialSettings
        if failureKind == "transport" {
            exitingSettings["env.GNOSTIC_ACP_FIXTURE_EXIT_ON_RESUME"] = .string("1")
        } else if failureKind == "invalid-params" {
            exitingSettings["env.GNOSTIC_ACP_FIXTURE_REJECT_RESUME"] = .string("1")
        } else {
            exitingSettings["env.GNOSTIC_ACP_FIXTURE_INTERNAL_RESUME_ERROR"] = .string("1")
        }
        exitingSettings["env.GNOSTIC_ACP_FIXTURE_RESUME_REQUEST_FILE"] = .string(resumeRequests.path)
        exitingSettings["env.GNOSTIC_ACP_FIXTURE_ASSERT_AMBIGUOUS_JOURNAL_FILE"] = .string(ambiguousAtDispatch.path)
        exitingSettings["env.GNOSTIC_ACP_FIXTURE_TIMELINE_JOURNAL_FILE"] = .string(TimelineJournalStore.fileURL(for: timelineID, in: journalDirectory).path)
        let uncertainBackend = try backend(settings: exitingSettings, timelines: [timeline], runtimeInstanceID: runtimeID, optionalCapabilities: [recorder])
        _ = try await uncertainBackend.operatedTimelines()
        do {
            _ = try await uncertainBackend.runTurn(.init(timelineID: timelineID, message: "uncertain", clientTurnID: "uncertain"), updates: RecordingUpdateSink())
            Issue.record("an uncertain resume must fail closed")
        } catch { }
        await uncertainBackend.shutdown()
        #expect(try await recorder.sessionProjection(for: timelineID)?.state == .ambiguous)
        #expect(try String(contentsOf: ambiguousAtDispatch, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) == "ambiguous")

        if failureKind == "changed-project" {
            let next = stateHome.url.appendingPathComponent("next")
            try FileManager.default.createDirectory(at: next, withIntermediateDirectories: true)
            let changed = NodeManifest.Timeline(id: timelineID, title: timeline.title, project: .local(next.path))
            var settings = initialSettings
            settings["env.GNOSTIC_ACP_FIXTURE_CLOSE_ERROR"] = .string("1")
            settings["env.GNOSTIC_ACP_FIXTURE_REFUSE_CWD"] = .string(next.path)
            let failed = try backend(settings: settings, timelines: [changed], runtimeInstanceID: runtimeID, optionalCapabilities: [recorder])
            await #expect(throws: (any Error).self) { _ = try await failed.operatedTimelines() }
            await failed.shutdown()
            let projection = try #require(try await store.timelineProjection(for: timelineID))
            #expect(projection.project == .local(next.path))
            #expect(projection.latestSession == nil)

            // Rolling back the manifest cannot revive the retired binding.
            initialSettings["env.GNOSTIC_ACP_FIXTURE_RESUME_REQUEST_FILE"] = .string(resumeRequests.path)
            let restored = TimelineJournalRecorder(journals: TimelineJournalStore(directoryURL: journalDirectory))
            let rollback = try backend(settings: initialSettings, timelines: [timeline], runtimeInstanceID: runtimeID, optionalCapabilities: [restored])
            _ = try await rollback.operatedTimelines()
            _ = try await rollback.runTurn(
                .init(timelineID: timelineID, message: "new", clientTurnID: "new"), updates: RecordingUpdateSink()
            )
            await rollback.shutdown()
            #expect(rollback.sessionBinding(for: timelineID)?.sessionID != previous.sessionID)
            #expect(try String(contentsOf: resumeRequests, encoding: .utf8).split(whereSeparator: \.isNewline).count == 1)
            return
        }

        // The fault stays, so the Turn after the restart gets no confirmation either.
        var restartSettings = exitingSettings
        if failureKind == "missing-scratch" {
            try FileManager.default.moveItem(atPath: previous.cwd, toPath: stateHome.url.appendingPathComponent("moved").path)
            restartSettings["env.GNOSTIC_ACP_FIXTURE_CLOSE_ERROR"] = .string("1")
        }
        try FileManager.default.removeItem(at: ambiguousAtDispatch)
        let restartedBackend = try backend(settings: restartSettings, timelines: [timeline], runtimeInstanceID: runtimeID, optionalCapabilities: [recorder])
        _ = try await restartedBackend.operatedTimelines()
        do {
            _ = try await restartedBackend.runTurn(.init(timelineID: timelineID, message: "must remain blocked", clientTurnID: "blocked"), updates: RecordingUpdateSink())
            Issue.record("a resume that still fails must block the prompt")
        } catch { }
        await restartedBackend.shutdown()

        if failureKind == "missing-scratch" {
            #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.path).isEmpty)
        }
        #expect(try await recorder.sessionProjection(for: timelineID)?.state == .ambiguous)
        #expect(restartedBackend.sessionBinding(for: timelineID)?.sessionID == previous.sessionID)
        #expect(try String(contentsOf: newSessions, encoding: .utf8).split(whereSeparator: \.isNewline).count == 1)
        #expect(try String(contentsOf: prompts, encoding: .utf8).split(whereSeparator: \.isNewline).count == 1)
        // The next Turn sends the resume again. Without the folder of the Session there is none to send.
        let sent = failureKind == "missing-scratch" ? 1 : 2
        #expect(try String(contentsOf: resumeRequests, encoding: .utf8).split(whereSeparator: \.isNewline).count == sent)
        if sent == 2 {
            #expect(try String(contentsOf: ambiguousAtDispatch, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) == "ambiguous")
        }

        if ["transport", "invalid-params"].contains(failureKind) {
            var healthy = initialSettings
            healthy["env.GNOSTIC_ACP_FIXTURE_RESUME_REQUEST_FILE"] = .string(resumeRequests.path)
            let resumedBackend = try backend(settings: healthy, timelines: [timeline], runtimeInstanceID: runtimeID, optionalCapabilities: [recorder])
            _ = try await resumedBackend.operatedTimelines()
            _ = try await resumedBackend.runTurn(.init(timelineID: timelineID, message: "resumed", clientTurnID: "resumed"), updates: RecordingUpdateSink())
            await resumedBackend.shutdown()
            #expect(try await recorder.sessionProjection(for: timelineID)?.state == .live)
            #expect(resumedBackend.sessionBinding(for: timelineID)?.sessionID == previous.sessionID)
            #expect(try String(contentsOf: newSessions, encoding: .utf8).split(whereSeparator: \.isNewline).count == 1)
            #expect(try String(contentsOf: prompts, encoding: .utf8).split(whereSeparator: \.isNewline).count == 2)
            #expect(try String(contentsOf: resumeRequests, encoding: .utf8).split(whereSeparator: \.isNewline).count == 3)
            return
        }

        // The explicit operator decision survives a failed replacement and a
        // restart. No old Turn is submitted to the new Session.
        guard failureKind == "server-error" else { return }
        let session = try #require(try await recorder.sessionProjection(for: timelineID))
        let journal = try await store.journal(for: timelineID)
        try await journal.append(.sessionTransition(
            sessionID: session.sessionID, runtimeInstanceID: runtimeID, state: .lost,
            projectKind: session.projectKind, cwd: session.cwd, operatorAbandoned: true
        ))
        var refusing = initialSettings
        refusing["env.GNOSTIC_ACP_FIXTURE_REFUSE_CWD"] = .string(session.cwd)
        let failed = try backend(settings: refusing, timelines: [timeline], runtimeInstanceID: runtimeID, optionalCapabilities: [recorder])
        await #expect(throws: (any Error).self) { _ = try await failed.operatedTimelines() }
        await failed.shutdown()
        #expect(try await recorder.sessionProjection(for: timelineID)?.state == .lost)

        let recovered = TimelineJournalRecorder(journals: TimelineJournalStore(directoryURL: journalDirectory))
        let replacement = try backend(
            settings: initialSettings, timelines: [timeline], runtimeInstanceID: runtimeID, optionalCapabilities: [recovered]
        )
        _ = try await replacement.operatedTimelines()
        let binding = try #require(replacement.sessionBinding(for: timelineID))
        #expect(binding.sessionID != previous.sessionID)
        #expect(binding.cwd == previous.cwd)
        #expect(try String(contentsOf: prompts, encoding: .utf8).split(whereSeparator: \.isNewline).count == 1)
        _ = try await replacement.runTurn(
            .init(timelineID: timelineID, message: "fresh", clientTurnID: "fresh"), updates: RecordingUpdateSink()
        )
        await replacement.shutdown()
        #expect(try String(contentsOf: prompts, encoding: .utf8).split(whereSeparator: \.isNewline).count == 2)
        #expect(try String(contentsOf: newSessions, encoding: .utf8).split(whereSeparator: \.isNewline).count == 2)
    }

    @Test("a resume that was not answered in time is sent again by the next Turn")
    @MainActor
    func lateResumeIsRepeatedByTheNextTurn() async throws {
        try await withUnconfirmedResume(fault: "hang", protocolTimeoutSeconds: 5) { node in
            await expectUnconfirmedResume { try await node.turn("first") }
            #expect(try await node.session()?.state == .ambiguous)

            try node.repair()
            #expect(try await node.turn("second") == "fixture reply: second")

            #expect(node.resumes == 2)
            #expect(node.prompts == 1)
            #expect(node.newSessions == 1)
            let session = try await node.session()
            #expect(session?.state == .live)
            #expect(session?.sessionID == node.sessionID)
        }
    }

    @Test("a resume that keeps failing is sent once for each Turn, and no prompt follows")
    @MainActor
    func failingResumeIsSentOncePerTurn() async throws {
        try await withUnconfirmedResume(fault: "refuse") { node in
            for turn in 1...3 {
                // The last prompt has chosen options. It waits for one resume, not for a second read.
                let options: [String: GnosticJSONValue]? = turn == 3 ? ["model": .string("deep")] : nil
                await expectUnconfirmedResume { try await node.turn("turn \(turn)", options: options) }
                #expect(node.resumes == turn)
            }
            #expect(node.prompts == 0)
            #expect(node.newSessions == 1)
            let session = try await node.session()
            #expect(session?.state == .ambiguous)
            #expect(session?.sessionID == node.sessionID)
        }
    }

    @Test("reading the Session options does not repeat an unconfirmed resume")
    @MainActor
    func optionsReadDoesNotRepeatResume() async throws {
        try await withUnconfirmedResume(fault: "refuse") { node in
            await expectUnconfirmedResume { try await node.turn("first") }
            // The Runtime would answer now, so only a Turn may ask it.
            try node.repair()
            await expectUnconfirmedResume {
                _ = try await node.backend.sessionConfig(timelineID: node.timelineID, change: nil)
            }
            #expect(node.resumes == 1)
            #expect(try await node.session()?.state == .ambiguous)

            #expect(try await node.turn("second") == "fixture reply: second")
            _ = try await node.backend.sessionConfig(timelineID: node.timelineID, change: nil)
            #expect(node.resumes == 2)
        }
    }

    @Test("the late answer to the first resume is not taken for the answer to the second")
    @MainActor
    func lateAnswerToFirstResumeIsIgnored() async throws {
        try await withUnconfirmedResume(fault: "late-error", protocolTimeoutSeconds: 5) { node in
            await expectUnconfirmedResume { try await node.turn("first") }
            // The fixture refuses the first resume when the second arrives, and answers the second after that.
            try node.repair()
            #expect(try await node.turn("second") == "fixture reply: second")
            #expect(node.heldAnswers == ["held_resume late-error"])
            #expect(node.resumes == 2)
            #expect(node.prompts == 1)
            #expect(try await node.session()?.state == .live)
        }
    }

    @Test("a late success of the first resume does not confirm a second one that fails")
    @MainActor
    func lateSuccessOfFirstResumeIsIgnored() async throws {
        try await withUnconfirmedResume(fault: "late-success", protocolTimeoutSeconds: 5) { node in
            await expectUnconfirmedResume { try await node.turn("first") }
            // The first resume succeeds when the second arrives, and the second is refused after that.
            try node.fail(with: "refuse")
            await expectUnconfirmedResume { try await node.turn("second") }
            #expect(node.heldAnswers == ["held_resume late-success"])
            #expect(node.resumes == 2)
            #expect(node.prompts == 0)
            #expect(node.newSessions == 1)
            let session = try await node.session()
            #expect(session?.state == .ambiguous)
            #expect(session?.sessionID == node.sessionID)
        }
    }

    /// A Node that restarted with a used Session, and whose Runtime does not confirm
    /// `session/resume` until `repair()`. The counts of resumes and prompts start at the restart.
    @MainActor
    private struct UnconfirmedResume {
        let backend: ACPRuntimeBackend
        let recorder: TimelineJournalRecorder
        let timelineID: UUID
        let sessionID: String
        let directory: URL

        var resumes: Int { lines(in: "resume-requests.jsonl") }
        var prompts: Int { lines(in: "prompts.txt") }
        var newSessions: Int { lines(in: "new-sessions.txt") }
        /// The resumes whose answer the fixture held and then sent.
        var heldAnswers: [String] {
            let text = try? String(contentsOf: directory.appendingPathComponent("wire.log"), encoding: .utf8)
            return text?.split(whereSeparator: \.isNewline).map(String.init).filter { $0.hasPrefix("held_resume") } ?? []
        }

        func fail(with fault: String) throws {
            try Data(fault.utf8).write(to: directory.appendingPathComponent("resume-fault"))
        }

        func repair() throws {
            try FileManager.default.removeItem(at: directory.appendingPathComponent("resume-fault"))
        }

        @discardableResult
        func turn(_ message: String, options: [String: GnosticJSONValue]? = nil) async throws -> String {
            var request = RuntimeBackendTurnRequest(timelineID: timelineID, message: message, clientTurnID: message)
            request.expectedOptions = options
            return try await backend.runTurn(request, updates: RecordingUpdateSink())
        }

        func session() async throws -> TimelineJournalSessionProjection? {
            try await recorder.sessionProjection(for: timelineID)
        }

        private func lines(in name: String) -> Int {
            let text = try? String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8)
            return text?.split(whereSeparator: \.isNewline).count ?? 0
        }
    }

    @MainActor
    private func withUnconfirmedResume(
        fault: String,
        protocolTimeoutSeconds: TimeInterval = 30,
        _ body: (UnconfirmedResume) async throws -> Void
    ) async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID(), runtimeID = UUID()
        let timeline = NodeManifest.Timeline(id: timelineID, title: "Unconfirmed resume")
        let store = TimelineJournalStore(directoryURL: stateHome.url.appendingPathComponent("journals"))
        try await store.ensureTimelineCreated(timelineID: timelineID, title: timeline.title, runtimeInstanceID: runtimeID, attachments: [])
        let recorder = TimelineJournalRecorder(journals: store)
        var settings = try fixtureSettings(stateHome: stateHome.url)
        settings["env.GNOSTIC_ACP_FIXTURE_NEW_SESSION_FILE"] = .string(stateHome.url.appendingPathComponent("new-sessions.txt").path)
        let first = try backend(settings: settings, timelines: [timeline], runtimeInstanceID: runtimeID, optionalCapabilities: [recorder])
        _ = try await first.runTurn(.init(timelineID: timelineID, message: "before", clientTurnID: "before"), updates: RecordingUpdateSink())
        let previous = try #require(first.sessionBinding(for: timelineID))
        await first.shutdown()

        let faultFile = stateHome.url.appendingPathComponent("resume-fault")
        try Data(fault.utf8).write(to: faultFile)
        settings["env.GNOSTIC_ACP_FIXTURE_RESUME_FAULT_FILE"] = .string(faultFile.path)
        settings["env.GNOSTIC_ACP_FIXTURE_RESUME_REQUEST_FILE"] = .string(stateHome.url.appendingPathComponent("resume-requests.jsonl").path)
        settings["env.GNOSTIC_ACP_FIXTURE_PROMPT_REQUEST_FILE"] = .string(stateHome.url.appendingPathComponent("prompts.txt").path)
        settings["env.GNOSTIC_ACP_FIXTURE_WIRE_LOG_FILE"] = .string(stateHome.url.appendingPathComponent("wire.log").path)
        let restarted = try backend(
            settings: settings, timelines: [timeline], runtimeInstanceID: runtimeID, optionalCapabilities: [recorder],
            protocolTimeoutSeconds: protocolTimeoutSeconds
        )
        do {
            _ = try await restarted.operatedTimelines()
            try await body(UnconfirmedResume(
                backend: restarted, recorder: recorder, timelineID: timelineID,
                sessionID: previous.sessionID, directory: stateHome.url
            ))
        } catch {
            await restarted.shutdown()
            throw error
        }
        await restarted.shutdown()
    }

    /// Expects the failure of a resume that a later Turn sends again.
    @MainActor
    private func expectUnconfirmedResume(_ operation: () async throws -> Void) async {
        do {
            try await operation()
            Issue.record("an unconfirmed resume must fail")
        } catch let RuntimeBackendError.terminal(failure) {
            #expect(failure.code == "acpSessionRecoveryAmbiguous")
            #expect(failure.message.contains("next prompt"))
            #expect(failure.message.contains("gnostic abandon-session"))
        } catch {
            Issue.record("expected acpSessionRecoveryAmbiguous; got \(error)")
        }
    }
}
