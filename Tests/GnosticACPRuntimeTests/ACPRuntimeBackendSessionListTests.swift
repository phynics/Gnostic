// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
@testable import GnosticACPRuntime
@_spi(RuntimeHost) import GnosticCore
@testable import GnosticCore
import Testing

extension ACPRuntimeBackendTests {
    @Test("session list stops when an agent repeats its cursor")
    @MainActor
    func sessionListStopsOnRepeatedCursor() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let requestFile = stateHome.url.appendingPathComponent("list-requests.txt")
        let backend = try backend(
            settings: fixtureSettings(
                stateHome: stateHome.url,
                paginatedListMode: "repeating-cursor",
                listRequestFile: requestFile
            ),
            timelines: [.init(id: timelineID, title: "Configured")]
        )
        _ = try await backend.createTimeline(id: timelineID, title: "Configured")

        #expect(try await backend.operatedTimelines().map(\.id) == [timelineID])
        let requests = try String(contentsOf: requestFile, encoding: .utf8)
            .split(whereSeparator: \.isNewline)
        #expect(requests == ["first", "fixture-repeat"])
        await backend.shutdown()
    }

    @Test("session list stops at the maximum page count")
    @MainActor
    func sessionListStopsAtMaximumPageCount() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let requestFile = stateHome.url.appendingPathComponent("list-requests.txt")
        let backend = try backend(
            settings: fixtureSettings(
                stateHome: stateHome.url,
                paginatedListMode: "unbounded",
                listRequestFile: requestFile
            )
        )

        #expect(try await backend.operatedTimelines().isEmpty)
        let requests = try String(contentsOf: requestFile, encoding: .utf8)
            .split(whereSeparator: \.isNewline)
        #expect(requests.count == 100)
        await backend.shutdown()
    }

    @Test("an agent that exits during session pagination fails cleanly and a fresh backend recovers")
    @MainActor
    func paginationAgentExitIsBoundedAndRecoverable() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let configuredTimelineID = UUID()

        // The faulted agent answers page one with a cursor and exits on page two.
        let faulted = try backend(
            settings: fixtureSettings(
                stateHome: stateHome.url,
                paginatedListMode: "later-page",
                listExitAfter: 2
            ),
            timelines: [.init(id: configuredTimelineID, title: "Configured")]
        )
        do {
            _ = try await faulted.operatedTimelines()
            Issue.record("Exiting during session pagination did not surface as a failure.")
        } catch let error as RuntimeBackendError {
            guard case .lifecycleUnusable = error else {
                Issue.record("Expected lifecycleUnusable from a dead pagination agent, got \(error).")
                await faulted.shutdown()
                return
            }
        }
        await faulted.shutdown()

        // A backend without the fault serves the same configured Timeline.
        let healthy = try backend(
            settings: fixtureSettings(stateHome: stateHome.url, paginatedListMode: "later-page"),
            timelines: [.init(id: configuredTimelineID, title: "Configured")]
        )
        #expect(try await healthy.operatedTimelines().map(\.id) == [configuredTimelineID])
        let response = try await healthy.runTurn(
            .init(timelineID: configuredTimelineID, message: "after pagination exit"),
            updates: RecordingUpdateSink()
        )
        #expect(response == "fixture reply: after pagination exit")
        await healthy.shutdown()
    }

    @Test("Node startup fails cleanly when the agent exits during pagination and a restart recovers")
    @MainActor
    func nodeStartupSurvivesPaginationExit() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let runtimeInstanceID = UUID()
        let timelineID = UUID()

        func makeRuntime(listExitAfter: Int?) async throws -> NodeRuntime {
            let manifest = NodeManifest(
                broker: .init(host: "127.0.0.1", port: 1883, namespace: "acp-pagination-\(UUID().uuidString.lowercased())"),
                node: .init(id: UUID()),
                runtimeInstances: [.init(
                    id: runtimeInstanceID,
                    name: "Pagination fixture",
                    defaultTimelineID: timelineID,
                    backend: .init(
                        kind: ACPRuntimeBackend.kind,
                        settings: try fixtureSettings(
                            stateHome: stateHome.url,
                            paginatedListMode: "later-page",
                            listExitAfter: listExitAfter
                        )
                    )
                )],
                timelines: [.init(id: timelineID, title: "Configured", runtimeInstanceID: runtimeInstanceID)]
            )
            var adapters = NodeRuntimeAdapters.default
            adapters.runtimeInstances.registerBackend(
                kind: ACPRuntimeBackend.kind,
                settings: ACPRuntimeBackend.settingsSchema
            ) { runtimeInstance, configuration, services, timelines in
                try ACPRuntimeBackend(
                    runtimeInstance: runtimeInstance,
                    configuration: configuration,
                    services: services,
                    timelines: timelines
                )
            }
            let runtime = try await NodeRuntime(plan: manifest.compileLaunchPlan(), adapters: adapters)
            try await runtime.start()
            return runtime
        }

        do {
            _ = try await makeRuntime(listExitAfter: 2)
            Issue.record("Node startup succeeded while the agent exited during session pagination.")
        } catch {
            // Startup must fail rather than hang or crash the process.
        }

        let restarted = try await makeRuntime(listExitAfter: nil)
        let turn = try await restarted.turn(.init(
            message: "restarted after pagination exit",
            timelineID: timelineID,
            clientTurnID: "pagination-restart"
        ))
        #expect(turn.text == "fixture reply: restarted after pagination exit")
        await restarted.shutdown()
    }

    @Test("Timeline operations are idempotent and unknown removals are ignored")
    @MainActor
    func timelineOperationsAreIdempotent() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let configuredID = UUID()
        let timeline = NodeManifest.Timeline(id: configuredID, title: "Configured")
        let backend = try fixtureBackend(timelines: [timeline], stateHome: stateHome.url)

        _ = try await backend.createTimeline(id: configuredID, title: timeline.title)
        #expect(try await backend.operatedTimelines().map(\.id) == [configuredID])
        let created = try await backend.createTimeline(id: UUID(), title: "Runtime")
        let createdAgain = try await backend.createTimeline(id: created.id, title: "Ignored")
        #expect(createdAgain.id == created.id)
        #expect(try await backend.operatedTimelines().count == 2)
        let renamed = try await backend.renameTimeline(id: created.id, title: "Renamed")
        #expect(renamed.title == "Renamed")
        await backend.removeTimeline(id: created.id)
        await backend.removeTimeline(id: created.id)
        #expect(try await backend.operatedTimelines().map(\.id) == [configuredID])
        await backend.shutdown()
    }

    @Test("runtime Timeline session mappings are discarded after backend restart")
    @MainActor
    func runtimeTimelineMappingIsDiscardedAfterRestart() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let runtimeInstanceID = UUID()
        let timelineID = UUID()
        let timeline = NodeManifest.Timeline(id: timelineID, title: "Runtime")
        let settings = try fixtureSettings(stateHome: stateHome.url)
        let first = try backend(settings: settings, timelines: [], runtimeInstanceID: runtimeInstanceID)
        _ = try await first.createTimeline(id: timelineID, title: timeline.title)
        _ = try await first.runTurn(
            .init(timelineID: timelineID, message: "create the durable session"),
            updates: RecordingUpdateSink()
        )
        await first.shutdown()

        let restarted = try backend(settings: settings, timelines: [], runtimeInstanceID: runtimeInstanceID)
        let storedSessionMap = try Data(contentsOf: stateHome.url.appendingPathComponent("\(runtimeInstanceID.uuidString).json"))
        let storedSessions = try #require(JSONSerialization.jsonObject(with: storedSessionMap) as? [String: Any])
        #expect(storedSessions.isEmpty)
        let firstList = try await restarted.operatedTimelines()
        let secondList = try await restarted.operatedTimelines()
        #expect(firstList.isEmpty)
        #expect(secondList.isEmpty)
        await #expect(throws: RuntimeBackendError.timelineNotFound(timelineID)) {
            try await restarted.runTurn(
                .init(timelineID: timelineID, message: "runtime Timelines do not survive restart"),
                updates: RecordingUpdateSink()
            )
        }
        await restarted.removeTimeline(id: UUID())
        #expect(try await restarted.operatedTimelines().isEmpty)
        await restarted.shutdown()
    }

    @Test("session list omission falls back to local Gnostic Timeline projections")
    @MainActor
    func sessionListCapabilityIsOptional() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let timeline = NodeManifest.Timeline(id: timelineID, title: "Configured")
        let backend = try backend(
            settings: fixtureSettings(stateHome: stateHome.url, supportsList: false),
            timelines: [timeline]
        )

        #expect(try await backend.operatedTimelines().map(\.id) == [timelineID])
        await backend.shutdown()
    }

    @Test("failed best-effort session close does not poison the backend")
    @MainActor
    func failedSessionCloseDoesNotPoisonBackend() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let initialID = UUID()
        let backend = try backend(
            settings: fixtureSettings(stateHome: stateHome.url, failClose: true),
            timelines: [.init(id: initialID, title: "Initial")]
        )

        _ = try await backend.createTimeline(id: initialID, title: "Initial")
        await backend.removeTimeline(id: initialID)
        let replacementID = UUID()
        _ = try await backend.createTimeline(id: replacementID, title: "Replacement")
        let response = try await backend.runTurn(
            .init(timelineID: replacementID, message: "backend remains usable"),
            updates: RecordingUpdateSink()
        )
        #expect(response == "fixture reply: backend remains usable")
        await backend.shutdown()
    }
}
