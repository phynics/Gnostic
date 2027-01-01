// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
@testable import GnosticACPRuntime
@_spi(RuntimeHost) import GnosticCore
@testable import GnosticCore
import GnosticProtocol
import Testing
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

extension ACPRuntimeBackendTests {
    private actor BackendFactoryCount {
        private(set) var value = 0

        func increment() { value += 1 }
    }

    @Test("concurrent first connections spawn only one ACP process")
    @MainActor
    func concurrentConnectionEstablishmentIsSingleFlight() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let processIDs = stateHome.url.appendingPathComponent("process-ids.txt")
        let startCount = stateHome.url.appendingPathComponent("start-count.txt")
        let backend = try backend(
            settings: fixtureSettings(
                stateHome: stateHome.url,
                processPIDFile: processIDs,
                startCountFile: startCount
            ),
            timelines: [.init(id: UUID(), title: "Concurrent startup")]
        )

        async let first = backend.operatedTimelines()
        async let second = backend.operatedTimelines()
        _ = try await (first, second)
        await backend.shutdown()

        let starts = try String(contentsOf: startCount, encoding: .utf8)
            .split(whereSeparator: \.isNewline)
        #expect(starts.count == 1, "Concurrent startup launched \(starts.count) ACP processes.")
        let launchedPIDs = try String(contentsOf: processIDs, encoding: .utf8)
            .split(whereSeparator: \.isNewline)
            .compactMap { Int32($0) }
        for pid in launchedPIDs { _ = kill(-pid, SIGKILL) }
    }

    @Test("shutdown waits for in-flight connection setup and leaves no process")
    @MainActor
    func shutdownDuringConnectionSetupCleansProcess() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let processIDs = stateHome.url.appendingPathComponent("process-ids.txt")
        let backend = try backend(settings: fixtureSettings(
            stateHome: stateHome.url,
            processPIDFile: processIDs,
            initializeDelayMilliseconds: 1_000
        ))
        let connection = Task { try await backend.operatedTimelines() }
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: processIDs.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(FileManager.default.fileExists(atPath: processIDs.path))

        await backend.shutdown()
        do {
            _ = try await connection.value
            Issue.record("Connection setup unexpectedly completed after shutdown.")
        } catch { /* Shutdown rejects or interrupts the in-flight connection. */ }

        let launchedPIDs = try String(contentsOf: processIDs, encoding: .utf8)
            .split(whereSeparator: \.isNewline)
            .compactMap { Int32($0) }
        for pid in launchedPIDs {
            #expect(kill(pid, 0) != 0, "ACP process \(pid) survived shutdown during connection setup")
        }
    }

    @Test("shutdown terminates the agent process group and reaps its descendants")
    @MainActor
    func shutdownCleansProcessTree() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let pidFile = stateHome.url.appendingPathComponent("descendant.pid")
        let backend = try backend(settings: fixtureSettings(stateHome: stateHome.url, descendantPIDFile: pidFile))
        _ = try await backend.operatedTimelines()
        let pidText = try String(contentsOf: pidFile, encoding: .utf8)
        let childPID = try #require(Int32(pidText))

        await backend.shutdown()

        try await requireDead(pid: childPID, message: "ACP child process \(childPID) survived backend shutdown")
    }

    @Test("shutdown cleans the agent process group after its leader exits")
    @MainActor
    func shutdownCleansProcessTreeAfterLeaderExit() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let pidFile = stateHome.url.appendingPathComponent("descendant.pid")
        let leaderPIDFile = stateHome.url.appendingPathComponent("leader.pid")
        let leaderExitFile = stateHome.url.appendingPathComponent("leader-exited")
        let timelineID = UUID()
        let backend = try backend(
            settings: fixtureSettings(
                stateHome: stateHome.url,
                descendantPIDFile: pidFile,
                processExitFile: leaderExitFile,
                exitAfterPromptMilliseconds: 25,
                processPIDFile: leaderPIDFile
            ),
            timelines: [.init(id: timelineID, title: "Leader exits before retirement")]
        )
        _ = try await backend.operatedTimelines()
        let childPID = try #require(Int32(String(contentsOf: pidFile, encoding: .utf8)))
        #expect(try await backend.runTurn(
            .init(timelineID: timelineID, message: "exit leader"),
            updates: RecordingUpdateSink()
        ) == "fixture reply: exit leader")
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: leaderExitFile.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(FileManager.default.fileExists(atPath: leaderExitFile.path), "Fixture leader must exit before backend retirement")
        let leaderPIDText = try String(contentsOf: leaderPIDFile, encoding: .utf8)
        let leaderPID = try #require(Int32(leaderPIDText.split(whereSeparator: \.isNewline).first ?? ""))
        let processGroupID = try #require(backend.testProcessGroupID)
        #expect(processGroupID == leaderPID)
        for _ in 0..<500 where backend.testLeaderIsRunning {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!backend.testLeaderIsRunning, "Foundation.Process must observe and reap the exited fixture leader before shutdown")
        #expect(kill(childPID, 0) == 0, "Fixture descendant must still be alive before backend retirement")
        #expect(getpgid(childPID) == processGroupID, "Fixture descendant must remain in the recorded process group")

        let started = ContinuousClock.now
        await backend.shutdown()
        #expect(ContinuousClock.now - started < .seconds(5), "Shutdown must finish before the inherited writers expire")

        try await requireDead(pid: childPID, message: "ACP descendant \(childPID) survived retirement after its leader exited")
        #expect(kill(-processGroupID, 0) != 0 && errno == ESRCH, "Recorded ACP process group survived backend retirement")
    }

    @Test("an ACP process crash during a prompt is insertionUnknown and makes the lifecycle unusable")
    @MainActor
    func crashIsLifecycleUnusable() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let secret = "crash-secret-\(UUID().uuidString)"
        let backend = try backend(
            settings: fixtureSettings(stateHome: stateHome.url, crashOnPrompt: true),
            secrets: ["env-secret.API_TOKEN": .string(secret)],
            timelines: [.init(id: timelineID, title: "Crash")]
        )

        do {
            _ = try await backend.runTurn(.init(timelineID: timelineID, message: "crash"), updates: RecordingUpdateSink())
            Issue.record("Expected a crashed ACP process to leave the prompt's insertion unknown.")
        } catch let RuntimeBackendError.insertionUnknown(failure) {
            // The prompt response was lost with the process, so the prompt may
            // have been inserted. The same failure retires the backend.
            #expect(failure?.code == "acpTransportUnusable")
            #expect(failure?.message.contains(secret) == false)
        }
        await backend.shutdown()
    }

    @Test("a reused ACP Session ID quarantines only its Runtime during startup", arguments: [false, true])
    @MainActor
    func sessionCollisionIsolatedAtStartup(recovering: Bool) async throws {
        let bad = try makeTemporaryStateHome()
        let good = try makeTemporaryStateHome()
        defer { bad.cleanup(); good.cleanup() }
        let nodeID = UUID(), badID = UUID(), goodID = UUID()
        let first = UUID(), second = UUID(), healthy = UUID()
        let manifest = NodeManifest(
            broker: .init(host: "127.0.0.1", port: 1883, namespace: "collision-\(UUID().uuidString.lowercased())"),
            node: .init(id: nodeID),
            runtimeInstances: [
                .init(id: badID, name: "Reusing", defaultTimelineID: first, backend: .init(
                    kind: ACPRuntimeBackend.kind, settings: try fixtureSettings(stateHome: bad.url, reuseID: true)
                )),
                .init(id: goodID, name: "Healthy", defaultTimelineID: healthy, backend: .init(
                    kind: ACPRuntimeBackend.kind, settings: try fixtureSettings(stateHome: good.url)
                )),
            ],
            timelines: [
                .init(id: first, title: "First", runtimeInstanceID: badID),
                .init(id: second, title: "Second", runtimeInstanceID: badID),
                .init(id: healthy, title: "Healthy", runtimeInstanceID: goodID),
            ]
        )
        var adapters = NodeRuntimeAdapters.default
        adapters.runtimeInstances.registerBackend(
            kind: ACPRuntimeBackend.kind, settings: ACPRuntimeBackend.settingsSchema
        ) { runtimeInstance, configuration, services, timelines in
            try ACPRuntimeBackend(
                runtimeInstance: runtimeInstance, configuration: configuration, services: services, timelines: timelines
            )
        }
        let directory = bad.url.appendingPathComponent("journals")
        if recovering {
            let journals = TimelineJournalStore(
                directoryURL: directory.appendingPathComponent(nodeID.uuidString.lowercased())
            )
            let recorder = TimelineJournalRecorder(journals: journals)
            for id in [first, second] {
                try await journals.ensureTimelineCreated(
                    timelineID: id, title: "Recovered", runtimeInstanceID: badID, attachments: []
                )
                try await recorder.appendSessionTransition(
                    timelineID: id, sessionID: "private-collision-id", runtimeInstanceID: badID,
                    state: .live, projectKind: .scratch, cwd: bad.url.path
                )
            }
        }
        let runtime = try await NodeRuntime(
            plan: manifest.compileLaunchPlan(), adapters: adapters,
            timelineJournalDirectory: directory
        )
        try await runtime.start()
        defer { Task { @MainActor in await runtime.shutdown() } }
        let snapshot = try await runtime.diagnosticsRuntimeInstanceSnapshot(badID)
        #expect(snapshot.runtimeInstance.quarantined)
        #expect(snapshot.runtimeInstance.health == .failed)
        #expect(Set(snapshot.timelines.map(\.id)) == [first, second])
        let reply = try await runtime.turn(.init(message: "hello", timelineID: healthy, clientTurnID: "healthy"))
        #expect(reply.text == "fixture reply: hello")
    }

    @Test("crashed process is quarantined and reconstructed once on the next Turn")
    @MainActor
    func crashQuarantinesAndReconstructsBackend() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let runtimeInstanceID = UUID()
        let timelineID = UUID()
        let crashMarker = stateHome.url.appendingPathComponent("crashed-once")
        let settings = try fixtureSettings(stateHome: stateHome.url, crashOnceMarker: crashMarker)
        let configuration = RuntimeBackendConfiguration(kind: ACPRuntimeBackend.kind, settings: settings)
        let manifest = NodeManifest(
            broker: .init(host: "127.0.0.1", port: 1883, namespace: "acp-crash-\(UUID().uuidString.lowercased())"),
            node: .init(id: UUID()),
            runtimeInstances: [.init(id: runtimeInstanceID, name: "Crash fixture", defaultTimelineID: timelineID, backend: configuration)],
            timelines: [.init(id: timelineID, title: "Crash recovery", runtimeInstanceID: runtimeInstanceID, project: .local(stateHome.url.path))]
        )
        let factoryCount = BackendFactoryCount()
        var adapters = NodeRuntimeAdapters.default
        adapters.runtimeInstances.registerBackend(
            kind: ACPRuntimeBackend.kind,
            settings: ACPRuntimeBackend.settingsSchema
        ) { runtimeInstance, backendConfiguration, services, timelines in
            await factoryCount.increment()
            return try ACPRuntimeBackend(
                runtimeInstance: runtimeInstance,
                configuration: backendConfiguration,
                services: services,
                timelines: timelines
            )
        }
        let journalDirectory = stateHome.url.appendingPathComponent("timeline-journals")
        let runtime = try await NodeRuntime(
            plan: manifest.compileLaunchPlan(), adapters: adapters, timelineJournalDirectory: journalDirectory
        )
        try await runtime.start()

        do {
            _ = try await runtime.turn(.init(message: "crash", timelineID: timelineID, clientTurnID: "crash-once"))
            Issue.record("Expected the first ACP Turn to end insertionUnknown.")
        } catch let TurnError.insertionUnknown(failedTimelineID, failedClientTurnID) {
            #expect(failedTimelineID == timelineID)
            #expect(failedClientTurnID == "crash-once")
        } catch {
            await runtime.shutdown()
            throw error
        }
        #expect(await runtime.backendHealth(for: runtimeInstanceID) == .failed)
        #expect(runtime.runtimeInstanceObject(for: runtimeInstanceID)?.health == .failed)

        let recovered = try await runtime.turn(.init(message: "recover", timelineID: timelineID, clientTurnID: "after-crash"))
        #expect(recovered.text == "fixture reply: recover")
        #expect(await factoryCount.value == 2)
        #expect(await runtime.backendHealth(for: runtimeInstanceID) == .healthy)
        #expect(runtime.runtimeInstanceObject(for: runtimeInstanceID)?.health == .healthy)
        await runtime.shutdown()
        let store = TimelineJournalStore(directoryURL: journalDirectory.appendingPathComponent(manifest.node.id.uuidString.lowercased()))
        let journal = try await store.journal(for: timelineID)
        #expect(await journal.timelineProjection()?.latestSession?.cwd == stateHome.url.standardizedFileURL.path)
        let records = try await journal.replay()
        #expect(records.contains { record in
            if case let .acpUpdate(_, update) = record.payload {
                return update.clientTurnID == "after-crash"
            }
            return false
        })
    }

    @Test("a Runtime that exits during a Turn ends it, and Timeline requests start the Runtime again or say that it does not start", arguments: [true, false])
    @MainActor
    func runtimeExitEndsTheTurn(restarts: Bool) async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let runtimeInstanceID = UUID(), timelineID = UUID()
        let configuration = RuntimeBackendConfiguration(
            kind: ACPRuntimeBackend.kind, settings: try fixtureSettings(stateHome: stateHome.url)
        )
        let manifest = NodeManifest(
            broker: .init(host: "127.0.0.1", port: 1883, namespace: "acp-exit-\(UUID().uuidString.lowercased())"),
            node: .init(id: UUID()),
            runtimeInstances: [.init(id: runtimeInstanceID, name: "Exit fixture", defaultTimelineID: timelineID, backend: configuration)],
            timelines: [.init(id: timelineID, title: "Exit", runtimeInstanceID: runtimeInstanceID)]
        )
        let factoryCount = BackendFactoryCount()
        var adapters = NodeRuntimeAdapters.default
        adapters.runtimeInstances.registerBackend(
            kind: ACPRuntimeBackend.kind, settings: ACPRuntimeBackend.settingsSchema
        ) { runtimeInstance, backendConfiguration, services, timelines in
            await factoryCount.increment()
            if await factoryCount.value > 1, !restarts {
                throw RuntimeBackendError.invalidConfiguration("private detail")
            }
            return try ACPRuntimeBackend(
                runtimeInstance: runtimeInstance, configuration: backendConfiguration, services: services, timelines: timelines
            )
        }
        let runtime = try await NodeRuntime(
            plan: manifest.compileLaunchPlan(), adapters: adapters,
            timelineJournalDirectory: stateHome.url.appendingPathComponent("journals")
        )
        try await runtime.start()
        let started = ContinuousClock.now
        do {
            _ = try await runtime.turn(.init(
                message: "[fixture:exit-after-insertion]", timelineID: timelineID, clientTurnID: "exits"
            ))
            Issue.record("The Turn of a Runtime that exited must fail.")
        } catch let error as TurnError {
            #expect(error.reasonCode == "backendLifecycleUnusable")
            #expect(error.statusCode == 503)
        }
        #expect(ContinuousClock.now - started < .seconds(30))
        #expect(await runtime.backendHealth(for: runtimeInstanceID) == .failed)
        if restarts {
            let created = try await runtime.createTimeline(title: "After", runtimeInstanceID: runtimeInstanceID)
            #expect(created.title == "After")
            #expect(await runtime.backendHealth(for: runtimeInstanceID) == .healthy)
        } else {
            do {
                _ = try await runtime.createTimeline(title: "After", runtimeInstanceID: runtimeInstanceID)
                Issue.record("A Timeline needs a Runtime that starts.")
            } catch let error as NodeRuntimeError {
                #expect(error.reasonCode == "runtimeInstanceUnavailable")
                #expect(error.statusCode == 503)
                #expect(!error.publicMessage.contains("private detail"))
            }
        }
        await runtime.shutdown()
    }

    @Test("a Node with a corrupt journal starts and serves its other Timelines", arguments: [true, false])
    @MainActor
    func corruptJournalDoesNotStopTheNode(hasSession: Bool) async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let runtimeInstanceID = UUID(), corrupt = UUID(), sound = UUID()
        let scratchRoot = stateHome.url.appendingPathComponent("scratch", isDirectory: true)
        var settings = try fixtureSettings(stateHome: stateHome.url)
        settings["scratchRoot"] = .string(scratchRoot.path)
        let manifest = NodeManifest(
            broker: .init(host: "127.0.0.1", port: 1883, namespace: "acp-corrupt-\(UUID().uuidString.lowercased())"),
            node: .init(id: UUID()),
            runtimeInstances: [.init(
                id: runtimeInstanceID, name: "Corrupt journal", defaultTimelineID: sound,
                backend: .init(kind: ACPRuntimeBackend.kind, settings: settings)
            )],
            timelines: [
                .init(id: sound, title: "Sound", runtimeInstanceID: runtimeInstanceID),
                .init(id: corrupt, title: "Corrupt", runtimeInstanceID: runtimeInstanceID),
            ]
        )
        let journals = stateHome.url.appendingPathComponent("journals")
        let directory = journals.appendingPathComponent(manifest.node.id.uuidString.lowercased())
        do {
            let store = TimelineJournalStore(directoryURL: directory)
            try await store.ensureTimelineCreated(
                timelineID: corrupt, title: "Corrupt", runtimeInstanceID: runtimeInstanceID, attachments: []
            )
            if hasSession {
                try await TimelineJournalRecorder(journals: store).appendSessionTransition(
                    timelineID: corrupt, sessionID: "old", runtimeInstanceID: runtimeInstanceID,
                    state: .live, projectKind: .scratch, cwd: stateHome.url.path
                )
            }
        }
        let handle = try FileHandle(forWritingTo: TimelineJournalStore.fileURL(for: corrupt, in: directory))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("0000000000000000 1700000000000 {}\n".utf8))
        try handle.close()
        var adapters = NodeRuntimeAdapters.default
        adapters.runtimeInstances.registerBackend(
            kind: ACPRuntimeBackend.kind, settings: ACPRuntimeBackend.settingsSchema
        ) { runtimeInstance, backendConfiguration, services, timelines in
            try ACPRuntimeBackend(
                runtimeInstance: runtimeInstance, configuration: backendConfiguration, services: services, timelines: timelines
            )
        }
        let runtime = try await NodeRuntime(
            plan: manifest.compileLaunchPlan(), adapters: adapters, timelineJournalDirectory: journals
        )
        try await runtime.start()
        let reply = try await runtime.turn(.init(message: "hello", timelineID: sound, clientTurnID: "sound"))
        #expect(reply.text == "fixture reply: hello")
        await #expect(throws: (any Error).self) {
            _ = try await runtime.turn(.init(message: "hello", timelineID: corrupt, clientTurnID: "corrupt"))
        }
        let folders = try FileManager.default.contentsOfDirectory(atPath: scratchRoot.path)
        #expect(folders.count == 1, "The read-only Timeline must get no scratch folder.")
        await runtime.shutdown()
    }

    @Test("runtime-created Timeline does not prevent NodeRuntime restart")
    @MainActor
    func runtimeTimelineDoesNotPreventRestart() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let runtimeInstanceID = UUID()
        let configuredTimelineID = UUID()
        let configuration = RuntimeBackendConfiguration(
            kind: ACPRuntimeBackend.kind,
            settings: try fixtureSettings(stateHome: stateHome.url, paginatedListMode: "later-page")
        )
        let manifest = NodeManifest(
            broker: .init(host: "127.0.0.1", port: 1883, namespace: "acp-restart-\(UUID().uuidString.lowercased())"),
            node: .init(id: UUID()),
            runtimeInstances: [.init(id: runtimeInstanceID, name: "Restart fixture", defaultTimelineID: configuredTimelineID, backend: configuration)],
            timelines: [.init(id: configuredTimelineID, title: "Configured identity", runtimeInstanceID: runtimeInstanceID)]
        )
        var adapters = NodeRuntimeAdapters.default
        adapters.runtimeInstances.registerBackend(
            kind: ACPRuntimeBackend.kind,
            settings: ACPRuntimeBackend.settingsSchema
        ) { runtimeInstance, backendConfiguration, services, timelines in
            try ACPRuntimeBackend(
                runtimeInstance: runtimeInstance,
                configuration: backendConfiguration,
                services: services,
                timelines: timelines
            )
        }

        let firstRuntime = try await NodeRuntime(plan: manifest.compileLaunchPlan(), adapters: adapters)
        try await firstRuntime.start()
        let runtimeInstance = try #require(firstRuntime.runtimeInstanceObject(for: runtimeInstanceID))
        #expect(runtimeInstance.runtimeInstanceID == runtimeInstanceID)
        #expect(runtimeInstance.nodeID == manifest.node.id)
        #expect(runtimeInstance.runtimeKind == "local-command")
        #expect(runtimeInstance.runtimeVersion == "1")
        #expect(runtimeInstance.health == .healthy)
        #expect(runtimeInstance.rawCapabilities["session"] != nil)
        let createdTimeline = try await firstRuntime.createTimeline(title: "Process-scoped", runtimeInstanceID: runtimeInstanceID)
        #expect(createdTimeline.timelineID != configuredTimelineID)
        await firstRuntime.shutdown()
        #expect(firstRuntime.runtimeInstanceObject(for: runtimeInstanceID) == nil)

        let restartedRuntime = try await NodeRuntime(plan: manifest.compileLaunchPlan(), adapters: adapters)
        try await restartedRuntime.start()
        let snapshot = await restartedRuntime.snapshot()
        #expect(snapshot.operatedTimelineIDs == [configuredTimelineID])
        #expect(await restartedRuntime.timeline(id: configuredTimelineID)?.title == "Configured identity")
        #expect(await restartedRuntime.timeline(id: createdTimeline.timelineID) == nil)
        let configuredTurn = try await restartedRuntime.turn(.init(
            message: "verify configured session survives restart",
            timelineID: configuredTimelineID,
            clientTurnID: "configured-session-restart"
        ))
        #expect(configuredTurn.text == "fixture reply: verify configured session survives restart")
        await restartedRuntime.shutdown()
    }

    private func requireDead(pid: pid_t, message: String) async throws {
        for _ in 0..<40 where kill(pid, 0) == 0 {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(kill(pid, 0) != 0, Comment(rawValue: message))
    }
}
