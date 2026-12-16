// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
@_spi(RuntimeHost) @testable import GnosticCore
import GnosticClient
import GnosticProtocol
import GnosticWorkspaceTestSupport
import Logging
import Testing

@Suite("Ascendant backend lifecycle")
struct BackendLifecycleTests {
    @Test("startup construction failure shuts down already-created backends")
    @MainActor
    func startupConstructionFailureRollsBackAllCreatedBackends() async throws {
        let firstID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000301")!
        let secondID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000302")!
        let firstTimelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000303")!
        let secondTimelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000304")!
        let probe = LifecycleBackendProbe()
        var adapters = NodeRuntimeAdapters.default
        adapters.ascendants.registerBackend(kind: "lifecycle-fixture") { ascendant, _, _, timelines in
            let number = await probe.recordFactory(timelines: timelines)
            if number == 2 { throw InjectedLifecycleFailure() }
            return LifecycleFixtureBackend(ascendant: ascendant, timelines: timelines, probe: probe, outcome: .success)
        }
        let manifest = makeManifest(
            ascendants: [
                .init(id: firstID, name: "First", defaultTimelineID: firstTimelineID, kind: "lifecycle-fixture"),
                .init(id: secondID, name: "Second", defaultTimelineID: secondTimelineID, kind: "lifecycle-fixture"),
            ],
            timelines: [
                .init(id: firstTimelineID, title: "First", operatingAscendantID: firstID),
                .init(id: secondTimelineID, title: "Second", operatingAscendantID: secondID),
            ]
        )

        await #expect(throws: InjectedLifecycleFailure.self) {
            _ = try await NodeRuntime(plan: manifest.compileLaunchPlan(), adapters: adapters)
        }
        #expect(await probe.shutdownCount == 1)
    }

    @Test("operated timeline projection failure retires the created backend")
    @MainActor
    func operatedTimelineProjectionFailureRollsBackCreatedBackend() async throws {
        let ascendantID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000343")!
        let timelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000344")!
        let probe = LifecycleBackendProbe()
        var adapters = NodeRuntimeAdapters.default
        adapters.ascendants.registerBackend(kind: "timeline-projection-failure") { ascendant, _, _, timelines in
            _ = await probe.recordFactory(timelines: timelines)
            return LifecycleFixtureBackend(
                ascendant: ascendant,
                timelines: timelines,
                probe: probe,
                outcome: .success,
                throwsFromOperatedTimelines: true
            )
        }
        let manifest = makeManifest(
            ascendants: [.init(id: ascendantID, name: "Projection failure", defaultTimelineID: timelineID, kind: "timeline-projection-failure")],
            timelines: [.init(id: timelineID, title: "Default", operatingAscendantID: ascendantID)]
        )

        await #expect(throws: InjectedLifecycleFailure.self) {
            _ = try await NodeRuntime(plan: manifest.compileLaunchPlan(), adapters: adapters)
        }
        #expect(await probe.shutdownCount == 1)
    }

    @Test("one lifecycle failure is isolated and the next new Turn reconstructs only that Ascendant")
    @MainActor
    func lifecycleFailureIsolatedAndReconstructed() async throws {
        let firstID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000305")!
        let secondID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000306")!
        let firstTimelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000307")!
        let secondTimelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000308")!
        let probe = LifecycleBackendProbe()
        let adapters = makeAdapters(probe: probe, outcomes: [firstID: [.lifecycle, .success], secondID: [.success]])
        let runtime = try await NodeRuntime(
            plan: makeManifest(
                ascendants: [
                    .init(id: firstID, name: "First", defaultTimelineID: firstTimelineID, kind: "lifecycle-fixture"),
                    .init(id: secondID, name: "Second", defaultTimelineID: secondTimelineID, kind: "lifecycle-fixture"),
                ],
                timelines: [
                    .init(id: firstTimelineID, title: "First", operatingAscendantID: firstID),
                    .init(id: secondTimelineID, title: "Second", operatingAscendantID: secondID),
                ]
            ).compileLaunchPlan(),
            adapters: adapters
        )
        try await runtime.start()
        defer { Task { @MainActor in await runtime.shutdown() } }

        do {
            _ = try await runtime.turn(.init(message: "first", timelineID: firstTimelineID, clientTurnID: "failed"))
            Issue.record("The lifecycle failure unexpectedly succeeded.")
        } catch let error as TurnError {
            #expect(error == .lifecycleUnusable(timelineID: firstTimelineID, clientTurnID: "failed", detail: "backend lifecycle failed"))
        }
        #expect(await runtime.backendHealth(for: firstID) == .failed)
        #expect(await runtime.backendHealth(for: secondID) == .healthy)
        #expect(try await runtime.turn(.init(message: "unrelated", timelineID: secondTimelineID, clientTurnID: "unrelated")).text == "ok: unrelated")
        #expect(try await runtime.turn(.init(message: "recovered", timelineID: firstTimelineID, clientTurnID: "recovered")).text == "ok: recovered")
        #expect(await runtime.backendHealth(for: firstID) == .healthy)
        #expect(await probe.factoryCount == 3)
    }

    @Test("concurrent new Turns share one reconstruction flight")
    @MainActor
    func concurrentRecoveryIsSingleFlight() async throws {
        let ascendantID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000309")!
        let firstTimelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000310")!
        let secondTimelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000315")!
        let probe = LifecycleBackendProbe(blockSecondFactory: true)
        let runtime = try await NodeRuntime(
            plan: makeManifest(
                ascendants: [.init(id: ascendantID, name: "First", defaultTimelineID: firstTimelineID, kind: "lifecycle-fixture")],
                timelines: [
                    .init(id: firstTimelineID, title: "First", operatingAscendantID: ascendantID),
                    .init(id: secondTimelineID, title: "Second", operatingAscendantID: ascendantID),
                ]
            ).compileLaunchPlan(),
            adapters: makeAdapters(probe: probe, outcomes: [ascendantID: [.lifecycle, .success]])
        )
        try await runtime.start()
        defer { Task { @MainActor in await runtime.shutdown() } }

        do {
            _ = try await runtime.turn(.init(message: "fail", timelineID: firstTimelineID, clientTurnID: "fail"))
            Issue.record("The lifecycle failure unexpectedly succeeded.")
        } catch let error as TurnError {
            #expect(error == .lifecycleUnusable(timelineID: firstTimelineID, clientTurnID: "fail", detail: "backend lifecycle failed"))
        }
        let first = Task { @MainActor in
            try await runtime.turn(.init(message: "one", timelineID: firstTimelineID, clientTurnID: "one"))
        }
        try await withTestTimeout { await probe.waitUntilFactoryCount(2) }
        let second = Task { @MainActor in
            try await runtime.turn(.init(message: "two", timelineID: secondTimelineID, clientTurnID: "two"))
        }
        await probe.releaseSecondFactory()
        #expect(try await first.value.text == "ok: one")
        #expect(try await second.value.text == "ok: two")
        #expect(await probe.factoryCount == 2)
    }

    @Test("failed reconstruction returns unavailable without rerunning the Turn operation")
    @MainActor
    func failedReconstructionIsStructuredAndBounded() async throws {
        let ascendantID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000311")!
        let timelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000312")!
        let probe = LifecycleBackendProbe(reconstructionFails: true)
        let runtime = try await NodeRuntime(
            plan: makeManifest(
                ascendants: [.init(id: ascendantID, name: "First", defaultTimelineID: timelineID, kind: "lifecycle-fixture")],
                timelines: [.init(id: timelineID, title: "First", operatingAscendantID: ascendantID)]
            ).compileLaunchPlan(),
            adapters: makeAdapters(probe: probe, outcomes: [ascendantID: [.lifecycle]])
        )
        try await runtime.start()
        defer { Task { @MainActor in await runtime.shutdown() } }

        do {
            _ = try await runtime.turn(.init(message: "fail", timelineID: timelineID, clientTurnID: "fail"))
            Issue.record("The lifecycle failure unexpectedly succeeded.")
        } catch let error as TurnError {
            #expect(error == .lifecycleUnusable(timelineID: timelineID, clientTurnID: "fail", detail: "backend lifecycle failed"))
        }
        do {
            _ = try await runtime.turn(.init(message: "retry", timelineID: timelineID, clientTurnID: "retry"))
            Issue.record("The unavailable backend unexpectedly accepted a Turn.")
        } catch let error as TurnError {
            #expect(error == .backendUnavailable(timelineID: timelineID, clientTurnID: "retry", detail: "Backend reconstruction failed: reconstruction failed"))
        }
        #expect(await probe.factoryCount == 2)
        #expect(await probe.runCount == 1)
        #expect(await runtime.backendHealth(for: ascendantID) == .failed)
    }

    @Test("ordinary Turn failures do not quarantine the backend")
    @MainActor
    func ordinaryTurnFailureLeavesBackendHealthy() async throws {
        let ascendantID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000313")!
        let timelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000314")!
        let probe = LifecycleBackendProbe()
        let runtime = try await NodeRuntime(
            plan: makeManifest(
                ascendants: [.init(id: ascendantID, name: "First", defaultTimelineID: timelineID, kind: "lifecycle-fixture")],
                timelines: [.init(id: timelineID, title: "First", operatingAscendantID: ascendantID)]
            ).compileLaunchPlan(),
            adapters: makeAdapters(probe: probe, outcomes: [ascendantID: [.ordinary, .success]])
        )
        try await runtime.start()
        defer { Task { @MainActor in await runtime.shutdown() } }

        do {
            _ = try await runtime.turn(.init(message: "ordinary", timelineID: timelineID, clientTurnID: "ordinary"))
            Issue.record("The ordinary failure unexpectedly succeeded.")
        } catch let error as TurnError {
            #expect(error == .terminal(timelineID: timelineID, clientTurnID: "ordinary", code: "ordinaryFailure", detail: "ordinary failure", retryable: false))
        }
        #expect(await runtime.backendHealth(for: ascendantID) == .healthy)
        #expect(try await runtime.turn(.init(message: "next", timelineID: timelineID, clientTurnID: "next")).text == "ok: next")
        #expect(await probe.factoryCount == 1)
    }

    @Test("Timeline mutations quarantine a backend after lifecycle failure")
    @MainActor
    func timelineMutationQuarantinesFailedBackend() async throws {
        let ascendantID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000316")!
        let timelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000317")!
        let probe = LifecycleBackendProbe(failRename: true)
        let runtime = try await NodeRuntime(
            plan: makeManifest(
                ascendants: [.init(id: ascendantID, name: "First", defaultTimelineID: timelineID, kind: "lifecycle-fixture")],
                timelines: [.init(id: timelineID, title: "First", operatingAscendantID: ascendantID)]
            ).compileLaunchPlan(),
            adapters: makeAdapters(probe: probe, outcomes: [ascendantID: [.success]])
        )
        try await runtime.start()
        defer { Task { @MainActor in await runtime.shutdown() } }

        await #expect(throws: AscendantBackendError.lifecycleUnusable(.init(code: "timelineLifecycle", message: "timeline backend failed"))) {
            _ = try await runtime.renameTimeline(.init(timelineID: timelineID, title: "Rejected"))
        }
        #expect(await runtime.backendHealth(for: ascendantID) == .failed)
        #expect(await probe.renameCount == 1)
        await #expect(throws: NodeRuntimeError.unknownAscendant(ascendantID)) {
            _ = try await runtime.renameTimeline(.init(timelineID: timelineID, title: "Still rejected"))
        }
        #expect(await probe.renameCount == 1)
    }

    @Test("network Workspace resolution cannot install a descriptor across backend restart")
    @MainActor
    func networkWorkspaceResolutionRejectsStaleGenerationAfterToolQuery() async throws {
        let ascendantID = UUID()
        let timelineID = UUID()
        let workspaceID = UUID()
        let uri = "workspace://generation-fenced"
        let manifest = makeManifest(
            ascendants: [.init(id: ascendantID, name: "Owner", defaultTimelineID: timelineID, kind: "lifecycle-fixture")],
            timelines: [
                .init(
                    id: timelineID,
                    title: "Owner Timeline",
                    operatingAscendantID: ascendantID,
                    attachments: [.network(workspaceID, uri: uri)]
                ),
            ]
        )
        let plan = try manifest.compileLaunchPlan()
        let oldProbe = LifecycleBackendProbe()
        let replacementProbe = LifecycleBackendProbe()
        let provider = StubBackendSessionProvider(lifecycleGeneration: 1)
        let oldBackend = LifecycleFixtureBackend(
            ascendant: manifest.ascendants[0],
            timelines: manifest.timelines,
            probe: oldProbe,
            outcome: .success
        )
        _ = provider.install(oldBackend, for: ascendantID, generation: 1)
        let registry = try NodeRegistry(
            plan: plan,
            operatedTimelines: [RuntimeInstanceTimeline(
                id: timelineID,
                title: "Owner Timeline",
                attachedWorkspaceIDs: [workspaceID],
                runtimeInstanceID: ascendantID,
                isArchived: false,
                isPrivate: false,
                createdAt: Date(),
                updatedAt: Date()
            )]
        )
        await registry.setLifecycleGeneration(1)
        let gate = WorkspaceResolutionGate()
        defer { Task { await gate.releaseQuery() } }
        let discovery = SuspendedWorkspaceResolutionDiscovery(workspaceID: workspaceID, providerID: "peer", uri: uri, gate: gate)
        let service = WorkspaceService(
            plan: plan,
            registry: registry,
            discovery: discovery,
            localWorkspaces: [:],
            references: [:],
            backendProvider: provider,
            readvertiseTimeline: { _ in }
        )

        let resolution = Task { @MainActor in
            try await service.resolveAvailableNetworkWorkspace(workspaceID)
        }
        try await withTestTimeout { await gate.waitUntilQueryStarts() }

        provider.lifecycleGeneration = 2
        await registry.setLifecycleGeneration(2)
        let replacementBackend = LifecycleFixtureBackend(
            ascendant: manifest.ascendants[0],
            timelines: manifest.timelines,
            probe: replacementProbe,
            outcome: .success
        )
        _ = provider.install(replacementBackend, for: ascendantID, generation: 2)
        #expect(await registry.setWorkspaceStatus(id: workspaceID, status: .unavailable, generation: 2))
        await gate.releaseQuery()

        await #expect(throws: NodeRuntimeError.notRunning) {
            _ = try await resolution.value
        }
        #expect(await oldProbe.workspaceAttachCount == 0)
        #expect(await replacementProbe.workspaceAttachCount == 0)
        #expect(await registry.effectiveWorkspaceStatus(id: workspaceID) == .unavailable)
        #expect(await service.reference(id: workspaceID) == nil)
    }

    @Test("warm Workspace resolution still discovers and rejects a competing owner")
    @MainActor
    func warmNetworkWorkspaceResolutionRejectsNewCompetingOwner() async throws {
        let ascendantID = UUID()
        let timelineID = UUID()
        let workspaceID = UUID()
        let uri = "workspace://warm-ambiguous"
        let manifest = makeManifest(
            ascendants: [.init(id: ascendantID, name: "Owner", defaultTimelineID: timelineID, kind: "lifecycle-fixture")],
            timelines: [.init(
                id: timelineID,
                title: "Owner Timeline",
                operatingAscendantID: ascendantID,
                attachments: [.network(workspaceID, uri: uri)]
            )]
        )
        let plan = try manifest.compileLaunchPlan()
        let probe = LifecycleBackendProbe()
        let provider = StubBackendSessionProvider(lifecycleGeneration: 1)
        let backend = LifecycleFixtureBackend(
            ascendant: manifest.ascendants[0],
            timelines: manifest.timelines,
            probe: probe,
            outcome: .success
        )
        _ = provider.install(backend, for: ascendantID, generation: 1)
        let registry = try NodeRegistry(
            plan: plan,
            operatedTimelines: [RuntimeInstanceTimeline(
                id: timelineID,
                title: "Owner Timeline",
                attachedWorkspaceIDs: [workspaceID],
                runtimeInstanceID: ascendantID,
                isArchived: false,
                isPrivate: false,
                createdAt: Date(),
                updatedAt: Date()
            )]
        )
        await registry.setLifecycleGeneration(1)
        let discovery = WarmAmbiguousWorkspaceResolutionDiscovery(workspaceID: workspaceID, providerID: "peer", uri: uri)
        let service = WorkspaceService(
            plan: plan,
            registry: registry,
            discovery: discovery,
            localWorkspaces: [:],
            references: [:],
            backendProvider: provider,
            readvertiseTimeline: { _ in }
        )

        do {
            _ = try await service.resolveNetworkWorkspace(workspaceID: workspaceID)
            Issue.record("warm duplicate Workspace owner was accepted")
        } catch let error as DiscoveredWorkspaceAttachmentError {
            #expect(error == .unavailable(.ambiguous))
        }

        #expect(discovery.didDiscover)
        #expect(await probe.workspaceAttachCount == 0)
        #expect(await service.reference(id: workspaceID) == nil)
    }

    @Test("Workspace mutations quarantine a backend after lifecycle failure")
    @MainActor
    func workspaceMutationQuarantinesFailedBackend() async throws {
        let ascendantID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000318")!
        let timelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000319")!
        let workspaceID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000320")!
        let probe = LifecycleBackendProbe(failWorkspaceAttach: true)
        let runtime = try await NodeRuntime(
            plan: NodeManifest(
                broker: .init(host: "127.0.0.1", port: 1883, namespace: "backend-workspace-lifecycle-\(UUID().uuidString.lowercased())"),
                node: .init(id: UUID()),
                ascendants: [.init(id: ascendantID, name: "First", defaultTimelineID: timelineID, kind: "lifecycle-fixture")],
                timelines: [.init(id: timelineID, title: "First", operatingAscendantID: ascendantID)],
                workspaces: [.init(id: workspaceID, name: "Local", uri: "workspace://fixture", kind: "lifecycle-test-local")]
            ).compileLaunchPlan(),
            adapters: makeAdapters(probe: probe, outcomes: [ascendantID: [.success]])
        )
        try await runtime.start()
        defer { Task { @MainActor in await runtime.shutdown() } }

        await #expect(throws: AscendantBackendError.lifecycleUnusable(.init(code: "workspaceLifecycle", message: "workspace backend failed"))) {
            _ = try await runtime.attachWorkspace(.init(workspaceID: workspaceID, timelineID: timelineID))
        }
        #expect(await runtime.backendHealth(for: ascendantID) == .failed)
        #expect(await probe.workspaceAttachCount == 1)
        await #expect(throws: NodeRuntimeError.unknownAscendant(ascendantID)) {
            _ = try await runtime.attachWorkspace(.init(workspaceID: workspaceID, timelineID: timelineID))
        }
        #expect(await probe.workspaceAttachCount == 1)
    }

    @Test("an in-flight Timeline mutation is fenced by a same-instance backend replacement")
    @MainActor
    func inFlightTimelineMutationIsFencedByBackendReplacement() async throws {
        let ascendantID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000352")!
        let firstTimelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000353")!
        let secondTimelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000354")!
        let recoveryTimelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000355")!
        let probe = LifecycleBackendProbe(
            failRename: true,
            successfulRecovery: true,
            reuseBackendOnReconstruction: true,
            blockedOperation: "create"
        )
        let runtime = try await NodeRuntime(
            plan: makeManifest(
                ascendants: [.init(id: ascendantID, name: "First", defaultTimelineID: firstTimelineID, kind: "lifecycle-fixture")],
                timelines: [
                    .init(id: firstTimelineID, title: "First", operatingAscendantID: ascendantID),
                    .init(id: secondTimelineID, title: "Second", operatingAscendantID: ascendantID),
                    .init(id: recoveryTimelineID, title: "Recovery", operatingAscendantID: ascendantID),
                ]
            ).compileLaunchPlan(),
            adapters: makeAdapters(probe: probe, outcomes: [ascendantID: []])
        )
        try await runtime.start()
        defer { Task { @MainActor in await runtime.shutdown() } }

        let blocked = Task { @MainActor in
            try? await runtime.createTimeline(title: "blocked", ascendantID: ascendantID)
        }
        try await withTestTimeout { await probe.waitUntilBlockedOperationStarted("create") }

        do {
            _ = try await runtime.renameTimeline(.init(timelineID: secondTimelineID, title: "quarantine"))
            Issue.record("The lifecycle failure unexpectedly succeeded.")
        } catch {}
        #expect(await runtime.backendHealth(for: ascendantID) == .failed)
        do {
            _ = try await runtime.turn(.init(message: "recovery-reused", timelineID: recoveryTimelineID, clientTurnID: "recovery-reused"))
            Issue.record("A retired backend instance was accepted as a replacement.")
        } catch {}
        #expect(await runtime.backendHealth(for: ascendantID) == .failed)
        #expect(await probe.factoryCount == 2)
        #expect(await probe.reusedBackendCount == 1)
        #expect(await probe.shutdownCount == 1)
        #expect(try await runtime.turn(.init(message: "recovery", timelineID: recoveryTimelineID, clientTurnID: "recovery")).text == "ok: recovery")
        #expect(await probe.factoryCount == 3)
        await probe.releaseBlockedOperation()
        #expect(await blocked.value == nil)
        let blockedTimelineID = try #require(await probe.createdTimelineIDs.first)
        #expect(await probe.latestBackendContainsTimeline(blockedTimelineID) == false)
    }

    @Test("an in-flight Workspace mutation is fenced by a same-instance backend replacement")
    @MainActor
    func inFlightWorkspaceMutationIsFencedByBackendReplacement() async throws {
        let ascendantID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000356")!
        let firstTimelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000357")!
        let secondTimelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000358")!
        let recoveryTimelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000359")!
        let workspaceID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000360")!
        let probe = LifecycleBackendProbe(
            failWorkspaceAttach: true,
            successfulRecovery: true,
            reuseBackendOnReconstruction: true,
            blockedOperation: "detach"
        )
        let runtime = try await NodeRuntime(
            plan: NodeManifest(
                broker: .init(host: "127.0.0.1", port: 1883, namespace: "backend-ws-replacement-\(UUID().uuidString.lowercased())"),
                node: .init(id: UUID()),
                ascendants: [.init(id: ascendantID, name: "First", defaultTimelineID: firstTimelineID, kind: "lifecycle-fixture")],
                timelines: [
                    .init(id: firstTimelineID, title: "First", operatingAscendantID: ascendantID, attachments: [.local(workspaceID)]),
                    .init(id: secondTimelineID, title: "Second", operatingAscendantID: ascendantID),
                    .init(id: recoveryTimelineID, title: "Recovery", operatingAscendantID: ascendantID),
                ],
                workspaces: [.init(id: workspaceID, name: "Local", uri: "workspace://fixture", kind: "lifecycle-test-local")]
            ).compileLaunchPlan(),
            adapters: makeAdapters(probe: probe, outcomes: [ascendantID: []])
        )
        try await runtime.start()
        defer { Task { @MainActor in await runtime.shutdown() } }

        let blocked = Task { @MainActor in
            try? await runtime.detachWorkspace(.init(workspaceID: workspaceID, timelineID: firstTimelineID))
        }
        try await withTestTimeout { await probe.waitUntilBlockedOperationStarted("detach") }

        do {
            _ = try await runtime.attachWorkspace(.init(workspaceID: workspaceID, timelineID: secondTimelineID))
            Issue.record("The lifecycle failure unexpectedly succeeded.")
        } catch {}
        #expect(await runtime.backendHealth(for: ascendantID) == .failed)
        do {
            _ = try await runtime.turn(.init(message: "recovery-reused", timelineID: recoveryTimelineID, clientTurnID: "recovery-reused"))
            Issue.record("A retired backend instance was accepted as a replacement.")
        } catch {}
        #expect(await runtime.backendHealth(for: ascendantID) == .failed)
        #expect(await probe.factoryCount == 2)
        #expect(await probe.reusedBackendCount == 1)
        #expect(await probe.shutdownCount == 1)
        #expect(try await runtime.turn(.init(message: "recovery", timelineID: recoveryTimelineID, clientTurnID: "recovery")).text == "ok: recovery")
        #expect(await probe.factoryCount == 3)
        await probe.releaseBlockedOperation()
        #expect(await blocked.value == nil)
        #expect(await probe.latestBackendContainsWorkspace(workspaceID, on: firstTimelineID))
    }

    @Test("reconstruction rehydrates current registry Timelines and attachment intent")
    @MainActor
    func reconstructionUsesCurrentRegistryState() async throws {
        let ascendantID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000321")!
        let timelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000322")!
        let workspaceID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000323")!
        let probe = LifecycleBackendProbe()
        let runtime = try await NodeRuntime(
            plan: NodeManifest(
                broker: .init(host: "127.0.0.1", port: 1883, namespace: "backend-registry-state-\(UUID().uuidString.lowercased())"),
                node: .init(id: UUID()),
                ascendants: [.init(id: ascendantID, name: "First", defaultTimelineID: timelineID, kind: "lifecycle-fixture")],
                timelines: [.init(id: timelineID, title: "First", operatingAscendantID: ascendantID)],
                workspaces: [.init(id: workspaceID, name: "Local", uri: "workspace://fixture", kind: "lifecycle-test-local")]
            ).compileLaunchPlan(),
            adapters: makeAdapters(probe: probe, outcomes: [ascendantID: [.lifecycle, .success]])
        )
        try await runtime.start()
        defer { Task { @MainActor in await runtime.shutdown() } }

        let dynamic = try await runtime.createTimeline(title: "Dynamic", ascendantID: ascendantID)
        _ = try await runtime.attachWorkspace(.init(workspaceID: workspaceID, timelineID: dynamic.timelineID))
        do {
            _ = try await runtime.turn(.init(message: "fail", timelineID: timelineID, clientTurnID: "state-fail"))
            Issue.record("The lifecycle failure unexpectedly succeeded.")
        } catch let error as TurnError {
            #expect(error == .lifecycleUnusable(timelineID: timelineID, clientTurnID: "state-fail", detail: "backend lifecycle failed"))
        }

        _ = try await runtime.turn(.init(message: "recovered", timelineID: timelineID, clientTurnID: "state-recovered"))
        let factoryIndex = 1
        let allFactoryTimelineIDs = await probe.factoryTimelineIDs
        let allFactoryAttachmentIDs = await probe.factoryAttachmentIDs
        let timelineIDs = allFactoryTimelineIDs[factoryIndex]
        let attachmentIDs = allFactoryAttachmentIDs[factoryIndex]
        #expect(timelineIDs.contains(dynamic.timelineID))
        if let dynamicIndex = timelineIDs.firstIndex(of: dynamic.timelineID) {
            #expect(attachmentIDs[dynamicIndex] == [workspaceID])
        } else {
            Issue.record("The dynamic Timeline was not supplied to reconstruction.")
        }
    }

    @Test("shutdown does not await a noncooperative backend reconstruction")
    @MainActor
    func shutdownDoesNotWaitForBlockedReconstruction() async throws {
        let ascendantID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000324")!
        let timelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000325")!
        let probe = LifecycleBackendProbe(blockSecondFactory: true)
        let runtime = try await NodeRuntime(
            plan: makeManifest(
                ascendants: [.init(id: ascendantID, name: "First", defaultTimelineID: timelineID, kind: "lifecycle-fixture")],
                timelines: [.init(id: timelineID, title: "First", operatingAscendantID: ascendantID)]
            ).compileLaunchPlan(),
            adapters: makeAdapters(probe: probe, outcomes: [ascendantID: [.lifecycle, .success]])
        )
        try await runtime.start()

        do {
            _ = try await runtime.turn(.init(message: "fail", timelineID: timelineID, clientTurnID: "blocked-fail"))
            Issue.record("The lifecycle failure unexpectedly succeeded.")
        } catch {}
        let recovery = Task { @MainActor in
            try? await runtime.turn(.init(message: "recovery", timelineID: timelineID, clientTurnID: "blocked-recovery"))
        }
        try await withTestTimeout { await probe.waitUntilFactoryCount(2) }
        let shutdown = Task { @MainActor in
            await runtime.shutdown()
            await probe.markShutdownFinished()
        }
        try await withTestTimeout { await probe.waitUntilShutdownFinished() }
        await probe.releaseSecondFactory()
        _ = await recovery.value
        await shutdown.value
        #expect(await runtime.backendHealth(for: ascendantID) != .healthy)
    }

    @Test("shutdown is not held by a noncooperative backend retirement")
    @MainActor
    func shutdownDoesNotWaitForNoncooperativeBackendRetirement() async throws {
        let ascendantID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000338")!
        let timelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000339")!
        let backendProbe = LifecycleBackendProbe(blockFirstShutdown: true)
        let deadline = ManualShutdownDeadline()
        let runtime = try await NodeRuntime(
            plan: makeManifest(
                ascendants: [.init(id: ascendantID, name: "First", defaultTimelineID: timelineID, kind: "lifecycle-fixture")],
                timelines: [.init(id: timelineID, title: "First", operatingAscendantID: ascendantID)]
            ).compileLaunchPlan(),
            adapters: makeAdapters(probe: backendProbe, outcomes: [ascendantID: [.success]]),
            retirementPolicy: BackendRetirementPolicy(waitForBudget: { await deadline.wait() })
        )
        try await runtime.start()

        let shutdown = Task { @MainActor in
            await runtime.shutdown()
            await backendProbe.markShutdownFinished()
        }
        let concurrentShutdown = Task { @MainActor in
            await runtime.shutdown()
            await backendProbe.markShutdownFinished()
        }
        try await withTestTimeout { await backendProbe.waitUntilFirstShutdownStarted() }
        await deadline.release()
        try await withTestTimeout { await backendProbe.waitUntilShutdownFinished() }

        #expect(await runtime.backendHealth(for: ascendantID) != .healthy)
        await backendProbe.releaseFirstShutdown()
        await shutdown.value
        await concurrentShutdown.value
        try await withTestTimeout { await backendProbe.waitUntilShutdownCount(1) }
    }

    @Test("shutdown is not held by a noncooperative backend cancel")
    @MainActor
    func shutdownDoesNotWaitForNoncooperativeBackendCancel() async throws {
        let ascendantID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000340")!
        let timelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000341")!
        let backendProbe = LifecycleBackendProbe(blockFirstCancel: true)
        let deadline = ManualShutdownDeadline()
        let runtime = try await NodeRuntime(
            plan: makeManifest(
                ascendants: [.init(id: ascendantID, name: "First", defaultTimelineID: timelineID, kind: "lifecycle-fixture")],
                timelines: [.init(id: timelineID, title: "First", operatingAscendantID: ascendantID)]
            ).compileLaunchPlan(),
            adapters: makeAdapters(probe: backendProbe, outcomes: [ascendantID: [.success]]),
            retirementPolicy: BackendRetirementPolicy(waitForBudget: { await deadline.wait() })
        )
        try await runtime.start()

        let shutdown = Task { @MainActor in
            await runtime.shutdown()
            await backendProbe.markShutdownFinished()
        }
        try await withTestTimeout { await backendProbe.waitUntilFirstCancelStarted() }
        await deadline.release()
        try await withTestTimeout { await backendProbe.waitUntilShutdownFinished() }

        #expect(await backendProbe.shutdownCount == 1)
        await backendProbe.releaseFirstCancel()
        await shutdown.value
        try await withTestTimeout { await backendProbe.waitUntilShutdownCount(1) }
    }

    @Test("initialization rollback bounds noncooperative backend cancellation")
    @MainActor
    func initializationRollbackDoesNotWaitForNoncooperativeCancel() async throws {
        let firstID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000342")!
        let secondID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000343")!
        let firstTimelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000344")!
        let secondTimelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000345")!
        let backendProbe = LifecycleBackendProbe(blockFirstCancel: true, failSecondFactory: true)
        let deadline = ManualShutdownDeadline()
        let construction = Task { @MainActor in
            do {
                _ = try await NodeRuntime(
                    plan: makeManifest(
                        ascendants: [
                            .init(id: firstID, name: "First", defaultTimelineID: firstTimelineID, kind: "lifecycle-fixture"),
                            .init(id: secondID, name: "Second", defaultTimelineID: secondTimelineID, kind: "lifecycle-fixture"),
                        ],
                        timelines: [
                            .init(id: firstTimelineID, title: "First", operatingAscendantID: firstID),
                            .init(id: secondTimelineID, title: "Second", operatingAscendantID: secondID),
                        ]
                    ).compileLaunchPlan(),
                    adapters: makeAdapters(probe: backendProbe, outcomes: [firstID: [.success]]),
                    retirementPolicy: BackendRetirementPolicy(waitForBudget: { await deadline.wait() })
                )
                await backendProbe.markShutdownFinished()
                return false
            } catch {
                await backendProbe.markShutdownFinished()
                return true
            }
        }

        try await withTestTimeout { await backendProbe.waitUntilFirstCancelStarted() }
        await deadline.release()
        try await withTestTimeout { await backendProbe.waitUntilShutdownFinished() }
        #expect(await construction.value)
        // Timeout retirement launches shutdown independently of the bounded
        // construction rollback, so observe its eventual entry before checking
        // the call count.
        try await withTestTimeout { await backendProbe.waitUntilShutdownCount(1) }
        #expect(await backendProbe.shutdownCount == 1)

        await backendProbe.releaseFirstCancel()
        try await withTestTimeout { await backendProbe.waitUntilShutdownCount(1) }
    }

    @Test("discarded reconstruction candidate retirement is bounded")
    @MainActor
    func discardedReconstructionCandidateRetirementIsBounded() async throws {
        let ascendantID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000346")!
        let timelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000347")!
        let backendProbe = LifecycleBackendProbe(blockSecondFactory: true, blockSecondShutdown: true)
        let deadline = ManualShutdownDeadline()
        let runtime = try await NodeRuntime(
            plan: makeManifest(
                ascendants: [.init(id: ascendantID, name: "First", defaultTimelineID: timelineID, kind: "lifecycle-fixture")],
                timelines: [.init(id: timelineID, title: "First", operatingAscendantID: ascendantID)]
            ).compileLaunchPlan(),
            adapters: makeAdapters(probe: backendProbe, outcomes: [ascendantID: [.lifecycle, .success]]),
            retirementPolicy: BackendRetirementPolicy(waitForBudget: { await deadline.wait() })
        )
        try await runtime.start()
        do {
            _ = try await runtime.turn(.init(message: "fail", timelineID: timelineID, clientTurnID: "discarded-fail"))
            Issue.record("The lifecycle failure unexpectedly succeeded.")
        } catch {}

        let recovery = Task { @MainActor in
            try? await runtime.turn(.init(message: "recovery", timelineID: timelineID, clientTurnID: "discarded-recovery"))
        }
        try await withTestTimeout { await backendProbe.waitUntilFactoryCount(2) }
        let shutdown = Task { @MainActor in
            await runtime.shutdown()
            await backendProbe.markShutdownFinished()
        }
        // Shutdown must close the lifetime before the factory resumes. Otherwise
        // the candidate can pass every generation check, be installed, and be
        // retired by `retireAll`, which waits on the deadline that this test
        // releases only after shutdown finishes.
        try await withTestTimeout {
            while await runtime.isRunning, !Task.isCancelled { await Task.yield() }
        }
        await backendProbe.releaseSecondFactory()
        try await withTestTimeout { await backendProbe.waitUntilSecondShutdownStarted() }
        try await withTestTimeout { await backendProbe.waitUntilShutdownFinished() }
        await deadline.release()
        _ = await recovery.value
        await shutdown.value
        await backendProbe.releaseSecondShutdown()
        try await withTestTimeout { await backendProbe.waitUntilShutdownCount(2) }
    }

    @Test("an in-flight Turn cannot publish after shutdown")
    @MainActor
    func inFlightTurnIsFencedByShutdown() async throws {
        let ascendantID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000326")!
        let timelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000327")!
        let probe = LifecycleBackendProbe(blockRun: true)
        let runtime = try await NodeRuntime(
            plan: makeManifest(
                ascendants: [.init(id: ascendantID, name: "First", defaultTimelineID: timelineID, kind: "lifecycle-fixture")],
                timelines: [.init(id: timelineID, title: "First", operatingAscendantID: ascendantID)]
            ).compileLaunchPlan(),
            adapters: makeAdapters(probe: probe, outcomes: [ascendantID: [.success]])
        )
        try await runtime.start()

        let turn = Task { @MainActor in
            try? await runtime.turn(.init(message: "blocked", timelineID: timelineID, clientTurnID: "blocked"))
        }
        try await withTestTimeout { await probe.waitUntilRunStarted() }
        let shutdown = Task { @MainActor in
            await runtime.shutdown()
            await probe.markShutdownFinished()
        }
        try await withTestTimeout { await probe.waitUntilShutdownFinished() }
        await probe.releaseRun()

        #expect(await turn.value == nil)
        await shutdown.value
    }

    @Test("an in-flight Turn is fenced when its backend is replaced")
    @MainActor
    func inFlightTurnIsFencedByBackendReplacement() async throws {
        let ascendantID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000348")!
        let firstTimelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000349")!
        let secondTimelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000350")!
        let recoveryTimelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000351")!
        let probe = LifecycleBackendProbe(
            blockFirstRun: true,
            successfulRecovery: true,
            reuseBackendOnReconstruction: true
        )
        let runtime = try await NodeRuntime(
            plan: makeManifest(
                ascendants: [.init(id: ascendantID, name: "First", defaultTimelineID: firstTimelineID, kind: "lifecycle-fixture")],
                timelines: [
                    .init(id: firstTimelineID, title: "First", operatingAscendantID: ascendantID),
                    .init(id: secondTimelineID, title: "Second", operatingAscendantID: ascendantID),
                    .init(id: recoveryTimelineID, title: "Recovery", operatingAscendantID: ascendantID),
                ]
            ).compileLaunchPlan(),
            adapters: makeAdapters(probe: probe, outcomes: [ascendantID: [.success, .lifecycle]])
        )
        try await runtime.start()
        defer { Task { @MainActor in await runtime.shutdown() } }

        let blocked = Task { @MainActor in
            try? await runtime.turn(.init(message: "blocked", timelineID: firstTimelineID, clientTurnID: "blocked"))
        }
        try await withTestTimeout { await probe.waitUntilRunStarted() }

        do {
            _ = try await runtime.turn(.init(message: "quarantine", timelineID: secondTimelineID, clientTurnID: "quarantine"))
            Issue.record("The lifecycle failure unexpectedly succeeded.")
        } catch {}
        #expect(await runtime.backendHealth(for: ascendantID) == .failed)

        do {
            _ = try await runtime.turn(.init(message: "recovery-reused", timelineID: recoveryTimelineID, clientTurnID: "recovery-reused"))
            Issue.record("A retired backend instance was accepted as a replacement.")
        } catch {}
        #expect(await runtime.backendHealth(for: ascendantID) == .failed)
        #expect(await probe.factoryCount == 2)
        #expect(await probe.reusedBackendCount == 1)
        #expect(await probe.shutdownCount == 1)
        #expect(try await runtime.turn(.init(message: "recovery", timelineID: recoveryTimelineID, clientTurnID: "recovery")).text == "ok: recovery")
        #expect(await probe.factoryCount == 3)
        await probe.releaseRun()
        #expect(await blocked.value == nil)
    }

    @Test("a late lifecycle failure from an old backend cannot quarantine its replacement")
    @MainActor
    func lateFailureFromOldBackendCannotQuarantineReplacement() async throws {
        let ascendantID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000328")!
        let firstTimelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000329")!
        let secondTimelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000330")!
        let recoveryTimelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000331")!
        let probe = LifecycleBackendProbe(
            blockFirstShutdown: true,
            blockSecondLifecycle: true,
            successfulRecovery: true
        )
        let runtime = try await NodeRuntime(
            plan: makeManifest(
                ascendants: [.init(id: ascendantID, name: "First", defaultTimelineID: firstTimelineID, kind: "lifecycle-fixture")],
                timelines: [
                    .init(id: firstTimelineID, title: "First", operatingAscendantID: ascendantID),
                    .init(id: secondTimelineID, title: "Second", operatingAscendantID: ascendantID),
                    .init(id: recoveryTimelineID, title: "Recovery", operatingAscendantID: ascendantID),
                ]
            ).compileLaunchPlan(),
            adapters: makeAdapters(probe: probe, outcomes: [ascendantID: [.lifecycle, .lifecycle]])
        )
        try await runtime.start()
        defer { Task { @MainActor in await runtime.shutdown() } }

        let first = Task { @MainActor in
            try? await runtime.turn(.init(message: "first", timelineID: firstTimelineID, clientTurnID: "old-first"))
        }
        await probe.waitUntilRunCount(1)
        let second = Task { @MainActor in
            try? await runtime.turn(.init(message: "second", timelineID: secondTimelineID, clientTurnID: "old-second"))
        }
        await probe.waitUntilRunCount(2)
        await probe.waitUntilFirstShutdownStarted()

        let recovery = Task { @MainActor in
            try? await runtime.turn(.init(message: "recovery", timelineID: recoveryTimelineID, clientTurnID: "replacement"))
        }
        #expect(await recovery.value?.text == "ok: recovery")
        #expect(await runtime.backendHealth(for: ascendantID) == .healthy)

        await probe.releaseSecondLifecycle()
        await probe.releaseFirstShutdown()
        _ = await first.value
        _ = await second.value
        #expect(await runtime.backendHealth(for: ascendantID) == .healthy)
        #expect(try await runtime.turn(.init(message: "still healthy", timelineID: recoveryTimelineID, clientTurnID: "still-healthy")).text == "ok: still healthy")
    }

    @Test("late Timeline rename and create completions cannot project after shutdown")
    @MainActor
    func lateTimelineCompletionsAreFencedAfterShutdown() async throws {
        let ascendantID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000332")!
        let timelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000333")!
        let renameProbe = LifecycleBackendProbe(blockedOperation: "rename")
        let renameRuntime = try await NodeRuntime(
            plan: makeManifest(
                ascendants: [.init(id: ascendantID, name: "First", defaultTimelineID: timelineID, kind: "lifecycle-fixture")],
                timelines: [.init(id: timelineID, title: "Before", operatingAscendantID: ascendantID)]
            ).compileLaunchPlan(),
            adapters: makeAdapters(probe: renameProbe, outcomes: [ascendantID: [.success]])
        )
        try await renameRuntime.start()
        let rename = Task { @MainActor in
            try? await renameRuntime.renameTimeline(.init(timelineID: timelineID, title: "Late rename"))
        }
        await renameProbe.waitUntilBlockedOperationStarted("rename")
        await renameRuntime.shutdown()
        await renameProbe.releaseBlockedOperation()
        #expect(await rename.value == nil)
        #expect(await renameRuntime.timeline(id: timelineID)?.title == "Before")

        let createTimelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000334")!
        let createProbe = LifecycleBackendProbe(blockedOperation: "create")
        let createRuntime = try await NodeRuntime(
            plan: makeManifest(
                ascendants: [.init(id: ascendantID, name: "First", defaultTimelineID: createTimelineID, kind: "lifecycle-fixture")],
                timelines: [.init(id: createTimelineID, title: "Before", operatingAscendantID: ascendantID)]
            ).compileLaunchPlan(),
            adapters: makeAdapters(probe: createProbe, outcomes: [ascendantID: [.success]])
        )
        try await createRuntime.start()
        let create = Task { @MainActor in
            try? await createRuntime.createTimeline(title: "Late create", ascendantID: ascendantID)
        }
        await createProbe.waitUntilBlockedOperationStarted("create")
        await createRuntime.shutdown()
        await createProbe.releaseBlockedOperation()
        #expect(await create.value == nil)
        #expect(await createRuntime.snapshot().timelineIDs == [createTimelineID])
    }

    @Test("late Workspace attach and detach completions cannot project after shutdown")
    @MainActor
    func lateWorkspaceCompletionsAreFencedAfterShutdown() async throws {
        let ascendantID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000335")!
        let timelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000336")!
        let workspaceID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000337")!
        let attachProbe = LifecycleBackendProbe(blockedOperation: "attach")
        let attachRuntime = try await NodeRuntime(
            plan: NodeManifest(
                broker: .init(host: "127.0.0.1", port: 1883, namespace: "late-workspace-attach-(UUID().uuidString.lowercased())"),
                node: .init(id: UUID()),
                ascendants: [.init(id: ascendantID, name: "First", defaultTimelineID: timelineID, kind: "lifecycle-fixture")],
                timelines: [.init(id: timelineID, title: "Before", operatingAscendantID: ascendantID)],
                workspaces: [.init(id: workspaceID, name: "Local", uri: "workspace://fixture", kind: "lifecycle-test-local")]
            ).compileLaunchPlan(),
            adapters: makeAdapters(probe: attachProbe, outcomes: [ascendantID: [.success]])
        )
        try await attachRuntime.start()
        let attach = Task { @MainActor in
            try? await attachRuntime.attachWorkspace(.init(workspaceID: workspaceID, timelineID: timelineID))
        }
        await attachProbe.waitUntilBlockedOperationStarted("attach")
        await attachRuntime.shutdown()
        await attachProbe.releaseBlockedOperation()
        #expect(await attach.value == nil)
        #expect(await attachRuntime.timeline(id: timelineID)?.attachedWorkspaceIDs.isEmpty == true)

        let detachProbe = LifecycleBackendProbe(blockedOperation: "detach")
        let detachRuntime = try await NodeRuntime(
            plan: NodeManifest(
                broker: .init(host: "127.0.0.1", port: 1883, namespace: "late-workspace-detach-(UUID().uuidString.lowercased())"),
                node: .init(id: UUID()),
                ascendants: [.init(id: ascendantID, name: "First", defaultTimelineID: timelineID, kind: "lifecycle-fixture")],
                timelines: [.init(id: timelineID, title: "Before", operatingAscendantID: ascendantID, attachments: [.local(workspaceID)])],
                workspaces: [.init(id: workspaceID, name: "Local", uri: "workspace://fixture", kind: "lifecycle-test-local")]
            ).compileLaunchPlan(),
            adapters: makeAdapters(probe: detachProbe, outcomes: [ascendantID: [.success]])
        )
        try await detachRuntime.start()
        let detach = Task { @MainActor in
            try? await detachRuntime.detachWorkspace(.init(workspaceID: workspaceID, timelineID: timelineID))
        }
        await detachProbe.waitUntilBlockedOperationStarted("detach")
        await detachRuntime.shutdown()
        await detachProbe.releaseBlockedOperation()
        #expect(await detach.value == nil)
        #expect(await detachRuntime.timeline(id: timelineID)?.attachedWorkspaceIDs == [workspaceID])
    }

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

    @Test("a Node starts with a recovered attachment whose URI conflicts with its configured Workspace")
    @MainActor
    func nodeStartsWithConflictingRecoveredAttachment() async throws {
        let ascendantID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000375")!
        let timelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000376")!
        let recoveredTimelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000377")!
        let nodeID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000378")!
        let workspaceID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000379")!
        let stateDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("conflicting-recovered-attachment-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: stateDirectory) }
        let journals = TimelineJournalStore(
            directoryURL: stateDirectory.appendingPathComponent(nodeID.uuidString.lowercased(), isDirectory: true)
        )
        // A Runtime-created Timeline attached the Workspace under a URI the
        // manifest has since changed. The stored URI carries credentials.
        try await journals.ensureTimelineCreated(
            timelineID: recoveredTimelineID,
            title: "Recovered",
            runtimeInstanceID: ascendantID,
            attachments: [.network(workspaceID, uri: "workspace://user:s3cr3t@previous.example/repo?token=hunter2")]
        )
        let capturedServices = ServicesCapture()
        var adapters = NodeRuntimeAdapters.default
        adapters.ascendants.registerBackend(kind: "lifecycle-fixture") { ascendant, _, services, timelines in
            capturedServices.services = services
            return LifecycleFixtureBackend(ascendant: ascendant, timelines: timelines, probe: LifecycleBackendProbe(), outcome: .success)
        }
        let manifest = NodeManifest(
            broker: .init(host: "127.0.0.1", port: 1883, namespace: "conflicting-recovered-attachment"),
            node: .init(id: nodeID),
            ascendants: [.init(id: ascendantID, name: "First", defaultTimelineID: timelineID, kind: "lifecycle-fixture")],
            timelines: [.init(
                id: timelineID,
                title: "Configured",
                operatingAscendantID: ascendantID,
                attachments: [.network(workspaceID, uri: "workspace://current")]
            )]
        )
        let logHandler = RecordingLogHandler()
        let runtime = try await NodeRuntime(
            plan: manifest.compileLaunchPlan(),
            adapters: adapters,
            retirementPolicy: .live,
            timelineJournalDirectory: stateDirectory,
            workspaceLogger: Logger(label: "test.workspace") { _ in logHandler }
        )
        try await runtime.start()
        defer { Task { @MainActor in await runtime.shutdown() } }

        let snapshot = await runtime.snapshot()
        #expect(snapshot.timelineIDs.contains(recoveredTimelineID))
        #expect(snapshot.workspaceIDs.filter { $0 == workspaceID }.count == 1)
        let diagnostics = try await runtime.diagnosticsTimelineSnapshot(timelineID)
        #expect(diagnostics.workspaces.map(\.uri) == ["workspace://current"])

        // The emitted log record names the conflict and carries no credential.
        let warnings = logHandler.records.filter { $0.level == .warning }
        let record = try #require(warnings.first)
        #expect(warnings.count == 1)
        for expected in [workspaceID.uuidString, recoveredTimelineID.uuidString, "workspace://previous.example/repo", "workspace://current"] {
            #expect(record.message.contains(expected))
        }
        for secret in ["s3cr3t", "hunter2", "user:"] { #expect(!record.message.contains(secret)) }

        // The real assembly wired the conflict into Workspace invocation: the
        // conflicted Timeline is refused by name, and the configured one is not.
        let workspaceService = try #require(capturedServices.services?.workspace)
        do {
            _ = try await workspaceService.invoke(BackendWorkspaceInvocation(
                timelineID: recoveredTimelineID, permissionApproved: true, workspaceID: workspaceID, toolID: "search", arguments: [:]
            ))
            Issue.record("The conflicted attachment invoked the Workspace.")
        } catch {
            #expect(error.localizedDescription.contains(workspaceID.uuidString))
            #expect(error.localizedDescription.contains("attached but unavailable"))
        }
        do {
            _ = try await workspaceService.invoke(BackendWorkspaceInvocation(
                timelineID: timelineID, permissionApproved: true, workspaceID: workspaceID, toolID: "search", arguments: [:]
            ))
        } catch {
            #expect(!error.localizedDescription.contains("attached but unavailable"))
        }
    }

    @Test("a call through a conflicted recovered attachment fails with the Workspace named")
    @MainActor
    func conflictedAttachmentRejectsInvocation() async throws {
        let workspaceID = UUID()
        let timelineID = UUID()
        let service = GnosticWorkspaceBackendService(
            localWorkspaces: [:],
            references: [workspaceID: BackendWorkspaceReference(
                id: workspaceID,
                uri: "workspace://current",
                status: .available,
                tools: [BackendWorkspaceTool(
                    id: "search", name: "Search", description: "Search",
                    parametersSchema: .dictionary(["type": .string("object")]), requiresPermission: false
                )],
                location: .attached
            )],
            catalog: NetworkCatalog(),
            networkWorkspaceInvoker: nil
        )
        let conflict = NodeRegistry.WorkspaceAttachmentConflict(
            timelineID: timelineID, workspaceID: workspaceID,
            attachedURI: "workspace://previous", recordedURI: "workspace://current", recordedBy: .configuration
        )
        service.attachmentConflict = { conflictTimeline, conflictWorkspace in
            conflictTimeline == timelineID && conflictWorkspace == workspaceID ? conflict : nil
        }

        do {
            _ = try await service.invoke(BackendWorkspaceInvocation(
                timelineID: timelineID, permissionApproved: true, workspaceID: workspaceID, toolID: "search", arguments: [:]
            ))
            Issue.record("The conflicted attachment invoked the Workspace.")
        } catch {
            #expect(error.localizedDescription.contains(workspaceID.uuidString))
            #expect(error.localizedDescription.contains("attached but unavailable"))
        }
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

    @Test("diagnostics disclose a prior context loss once, whatever Session state follows it", arguments: [
        (TimelineJournalSessionState.live, "The journal records the Session as last confirmed live. Its current Runtime connection has not been verified. A prior Runtime Session was lost; its context was not reconstructed."),
        (.ambiguous, "The Runtime Session outcome is ambiguous. Gnostic blocks prompts and Session creation for this Timeline. A prior Runtime Session was lost; its context was not reconstructed."),
        (.resumable, "A prior Runtime Session was definitively lost. Gnostic did not reconstruct its context in a replacement Session."),
    ])
    @MainActor
    func diagnosticsDiscloseContextLossOnce(state: TimelineJournalSessionState, expectedMessage: String) async throws {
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
        try await journalRecorder.appendSessionTransition(
            timelineID: timelineID,
            sessionID: "lost-runtime-session",
            runtimeInstanceID: ascendantID,
            state: .lost,
            projectKind: nil,
            cwd: "/original/project"
        )
        try await journalRecorder.appendSessionTransition(
            timelineID: timelineID,
            sessionID: "previous-runtime-session",
            runtimeInstanceID: ascendantID,
            state: state,
            projectKind: nil,
            cwd: "/original/project"
        )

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
        #expect(timeline.sessionRecovery?.contextWasLost == true)
        #expect(timeline.sessionRecovery?.message == expectedMessage)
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
            broker: GnosticBrokerSettings(host: "127.0.0.1", port: 1883, namespace: namespace),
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

    private func makeAdapters(probe: LifecycleBackendProbe, outcomes: [UUID: [LifecycleFixtureBackend.Outcome]]) -> NodeRuntimeAdapters {
        var adapters = NodeRuntimeAdapters.default
        adapters.workspaces.registerProduct(kind: "lifecycle-test-local") { configuration in
            WorkspaceInvocationTestWorkspace(id: configuration.id, tools: [])
        }
        adapters.ascendants.registerBackend(kind: "lifecycle-fixture") { ascendant, _, _, timelines in
            let number = await probe.recordFactory(timelines: timelines)
            if probe.shouldFailSecondFactory && number == 2 {
                throw InjectedLifecycleFailure()
            }
            if probe.shouldFailReconstruction && number > 1 {
                throw InjectedReconstructionFailure()
            }
            if number == 2, probe.shouldBlockSecondFactory {
                await probe.waitForSecondFactoryRelease()
            }
            if number == 2, probe.shouldReuseBackendOnReconstruction,
               let backend = await probe.reusableBackend() {
                await probe.recordReusedBackend()
                await probe.recordCreatedBackend(backend)
                return backend
            }
            let sequence = number == 1
                ? (outcomes[ascendant.id] ?? [])
                : (probe.shouldUseSuccessfulRecovery ? [.success] : Array((outcomes[ascendant.id] ?? []).dropFirst()))
            let backend = LifecycleFixtureBackend(
                ascendant: ascendant,
                timelines: timelines,
                probe: probe,
                outcome: sequence.first ?? .success,
                outcomes: sequence,
                factoryNumber: number
            )
            if number == 1, probe.shouldReuseBackendOnReconstruction {
                await probe.retainReusableBackend(backend)
            }
            await probe.recordCreatedBackend(backend)
            return backend
        }
        return adapters
    }

    private func makeManifest(
        namespace: String = "backend-lifecycle-\(UUID().uuidString.lowercased())",
        ascendants: [NodeManifest.Ascendant],
        timelines: [NodeManifest.Timeline]
    ) -> NodeManifest {
        NodeManifest(
            broker: .init(host: "127.0.0.1", port: 1883, namespace: namespace),
            node: .init(id: UUID()),
            ascendants: ascendants,
            timelines: timelines
        )
    }
}
