// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
@_spi(RuntimeHost) @testable import GnosticCore
import GnosticProtocol
import GnosticWorkspaceTestSupport
import Logging
import Testing

@Suite("Runtime backend lifecycle")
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
        adapters.runtimeInstances.registerBackend(kind: "lifecycle-fixture") { runtimeInstance, _, _, timelines in
            let number = await probe.recordFactory(timelines: timelines)
            if number == 2 { throw InjectedLifecycleFailure() }
            return LifecycleFixtureBackend(runtimeInstance: runtimeInstance, timelines: timelines, probe: probe, outcome: .success)
        }
        let manifest = makeManifest(
            runtimeInstances: [
                .init(id: firstID, name: "First", defaultTimelineID: firstTimelineID, kind: "lifecycle-fixture"),
                .init(id: secondID, name: "Second", defaultTimelineID: secondTimelineID, kind: "lifecycle-fixture"),
            ],
            timelines: [
                .init(id: firstTimelineID, title: "First", runtimeInstanceID: firstID),
                .init(id: secondTimelineID, title: "Second", runtimeInstanceID: secondID),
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
        let runtimeInstanceID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000343")!
        let timelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000344")!
        let probe = LifecycleBackendProbe()
        var adapters = NodeRuntimeAdapters.default
        adapters.runtimeInstances.registerBackend(kind: "timeline-projection-failure") { runtimeInstance, _, _, timelines in
            _ = await probe.recordFactory(timelines: timelines)
            return LifecycleFixtureBackend(
                runtimeInstance: runtimeInstance,
                timelines: timelines,
                probe: probe,
                outcome: .success,
                throwsFromOperatedTimelines: true
            )
        }
        let manifest = makeManifest(
            runtimeInstances: [.init(id: runtimeInstanceID, name: "Projection failure", defaultTimelineID: timelineID, kind: "timeline-projection-failure")],
            timelines: [.init(id: timelineID, title: "Default", runtimeInstanceID: runtimeInstanceID)]
        )

        await #expect(throws: InjectedLifecycleFailure.self) {
            _ = try await NodeRuntime(plan: manifest.compileLaunchPlan(), adapters: adapters)
        }
        #expect(await probe.shutdownCount == 1)
    }

    @Test("one lifecycle failure is isolated and the next new Turn reconstructs only that Runtime instance")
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
                runtimeInstances: [
                    .init(id: firstID, name: "First", defaultTimelineID: firstTimelineID, kind: "lifecycle-fixture"),
                    .init(id: secondID, name: "Second", defaultTimelineID: secondTimelineID, kind: "lifecycle-fixture"),
                ],
                timelines: [
                    .init(id: firstTimelineID, title: "First", runtimeInstanceID: firstID),
                    .init(id: secondTimelineID, title: "Second", runtimeInstanceID: secondID),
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

    @Test("A running Node releases quarantined backends once retirement drains")
    @MainActor
    func releasesQuarantinedBackends() async throws {
        @MainActor final class Reference {
            weak var instance: LifecycleFixtureBackend?
        }
        let reference = Reference()
        let runtimeID = UUID()
        let timelineID = UUID()
        let probe = LifecycleBackendProbe()
        var adapters = NodeRuntimeAdapters.default
        adapters.runtimeInstances.registerBackend(kind: "lifecycle-fixture") { runtimeInstance, _, _, timelines in
            let backend = LifecycleFixtureBackend(
                runtimeInstance: runtimeInstance, timelines: timelines, probe: probe, outcome: .lifecycle
            )
            reference.instance = backend
            return backend
        }
        let runtime = try await NodeRuntime(
            plan: makeManifest(
                runtimeInstances: [.init(id: runtimeID, name: "Runtime", defaultTimelineID: timelineID, kind: "lifecycle-fixture")],
                timelines: [.init(id: timelineID, title: "Default", runtimeInstanceID: runtimeID)]
            ).compileLaunchPlan(),
            adapters: adapters
        )
        try await runtime.start()
        defer { Task { @MainActor in await runtime.shutdown() } }
        #expect(reference.instance != nil)
        for index in 1...3 {
            let turnID = "retire-\(index)"
            await #expect(throws: TurnError.lifecycleUnusable(
                timelineID: timelineID, clientTurnID: turnID, detail: "backend lifecycle failed"
            )) {
                _ = try await runtime.turn(.init(message: "fail", timelineID: timelineID, clientTurnID: turnID))
            }
            #expect(await probe.shutdownCount == index)
            // The cancelled deadline task may still hold the instance until its next hop.
            let deadline = ContinuousClock.now + .seconds(2)
            while reference.instance != nil && .now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(reference.instance == nil)
        }
    }

    @Test("concurrent new Turns share one reconstruction flight")
    @MainActor
    func concurrentRecoveryIsSingleFlight() async throws {
        let runtimeInstanceID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000309")!
        let firstTimelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000310")!
        let secondTimelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000315")!
        let probe = LifecycleBackendProbe(blockSecondFactory: true)
        let runtime = try await NodeRuntime(
            plan: makeManifest(
                runtimeInstances: [.init(id: runtimeInstanceID, name: "First", defaultTimelineID: firstTimelineID, kind: "lifecycle-fixture")],
                timelines: [
                    .init(id: firstTimelineID, title: "First", runtimeInstanceID: runtimeInstanceID),
                    .init(id: secondTimelineID, title: "Second", runtimeInstanceID: runtimeInstanceID),
                ]
            ).compileLaunchPlan(),
            adapters: makeAdapters(probe: probe, outcomes: [runtimeInstanceID: [.lifecycle, .success]])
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
        let runtimeInstanceID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000311")!
        let timelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000312")!
        let probe = LifecycleBackendProbe(reconstructionFails: true)
        let runtime = try await NodeRuntime(
            plan: makeManifest(
                runtimeInstances: [.init(id: runtimeInstanceID, name: "First", defaultTimelineID: timelineID, kind: "lifecycle-fixture")],
                timelines: [.init(id: timelineID, title: "First", runtimeInstanceID: runtimeInstanceID)]
            ).compileLaunchPlan(),
            adapters: makeAdapters(probe: probe, outcomes: [runtimeInstanceID: [.lifecycle]])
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
        #expect(await runtime.backendHealth(for: runtimeInstanceID) == .failed)
    }

    @Test("ordinary Turn failures do not quarantine the backend")
    @MainActor
    func ordinaryTurnFailureLeavesBackendHealthy() async throws {
        let runtimeInstanceID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000313")!
        let timelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000314")!
        let probe = LifecycleBackendProbe()
        let runtime = try await NodeRuntime(
            plan: makeManifest(
                runtimeInstances: [.init(id: runtimeInstanceID, name: "First", defaultTimelineID: timelineID, kind: "lifecycle-fixture")],
                timelines: [.init(id: timelineID, title: "First", runtimeInstanceID: runtimeInstanceID)]
            ).compileLaunchPlan(),
            adapters: makeAdapters(probe: probe, outcomes: [runtimeInstanceID: [.ordinary, .success]])
        )
        try await runtime.start()
        defer { Task { @MainActor in await runtime.shutdown() } }

        do {
            _ = try await runtime.turn(.init(message: "ordinary", timelineID: timelineID, clientTurnID: "ordinary"))
            Issue.record("The ordinary failure unexpectedly succeeded.")
        } catch let error as TurnError {
            #expect(error == .terminal(timelineID: timelineID, clientTurnID: "ordinary", code: "ordinaryFailure", detail: "ordinary failure", retryable: false))
        }
        #expect(await runtime.backendHealth(for: runtimeInstanceID) == .healthy)
        #expect(try await runtime.turn(.init(message: "next", timelineID: timelineID, clientTurnID: "next")).text == "ok: next")
        #expect(await probe.factoryCount == 1)
    }

    @Test("a Timeline change after a lifecycle failure uses a new backend, never the failed one")
    @MainActor
    func timelineMutationQuarantinesFailedBackend() async throws {
        let runtimeInstanceID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000316")!
        let timelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000317")!
        let probe = LifecycleBackendProbe(failRename: true)
        let runtime = try await NodeRuntime(
            plan: makeManifest(
                runtimeInstances: [.init(id: runtimeInstanceID, name: "First", defaultTimelineID: timelineID, kind: "lifecycle-fixture")],
                timelines: [.init(id: timelineID, title: "First", runtimeInstanceID: runtimeInstanceID)]
            ).compileLaunchPlan(),
            adapters: makeAdapters(probe: probe, outcomes: [runtimeInstanceID: [.success]])
        )
        try await runtime.start()
        defer { Task { @MainActor in await runtime.shutdown() } }

        await #expect(throws: RuntimeBackendError.lifecycleUnusable(.init(code: "timelineLifecycle", message: "timeline backend failed"))) {
            _ = try await runtime.renameTimeline(.init(timelineID: timelineID, title: "Rejected"))
        }
        #expect(await runtime.backendHealth(for: runtimeInstanceID) == .failed)
        #expect(await probe.renameCount == 1)
        #expect(await probe.factoryCount == 1)
        await #expect(throws: RuntimeBackendError.self) {
            _ = try await runtime.renameTimeline(.init(timelineID: timelineID, title: "Rejected by the new backend"))
        }
        #expect(await probe.renameCount == 2)
        #expect(await probe.factoryCount == 2)
    }

    @Test("network Workspace resolution cannot install a descriptor across backend restart")
    @MainActor
    func networkWorkspaceResolutionRejectsStaleGenerationAfterToolQuery() async throws {
        let runtimeInstanceID = UUID()
        let timelineID = UUID()
        let workspaceID = UUID()
        let uri = "workspace://generation-fenced"
        let manifest = makeManifest(
            runtimeInstances: [.init(id: runtimeInstanceID, name: "Owner", defaultTimelineID: timelineID, kind: "lifecycle-fixture")],
            timelines: [
                .init(
                    id: timelineID,
                    title: "Owner Timeline",
                    runtimeInstanceID: runtimeInstanceID,
                    attachments: [.network(workspaceID, uri: uri)]
                ),
            ]
        )
        let plan = try manifest.compileLaunchPlan()
        let oldProbe = LifecycleBackendProbe()
        let replacementProbe = LifecycleBackendProbe()
        let provider = StubBackendSessionProvider(lifecycleGeneration: 1)
        let oldBackend = LifecycleFixtureBackend(
            runtimeInstance: manifest.runtimeInstances[0],
            timelines: manifest.timelines,
            probe: oldProbe,
            outcome: .success
        )
        _ = provider.install(oldBackend, for: runtimeInstanceID, generation: 1)
        let registry = try NodeRegistry(
            plan: plan,
            operatedTimelines: [RuntimeInstanceTimeline(
                id: timelineID,
                title: "Owner Timeline",
                attachedWorkspaceIDs: [workspaceID],
                runtimeInstanceID: runtimeInstanceID,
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
            runtimeInstance: manifest.runtimeInstances[0],
            timelines: manifest.timelines,
            probe: replacementProbe,
            outcome: .success
        )
        _ = provider.install(replacementBackend, for: runtimeInstanceID, generation: 2)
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
        let runtimeInstanceID = UUID()
        let timelineID = UUID()
        let workspaceID = UUID()
        let uri = "workspace://warm-ambiguous"
        let manifest = makeManifest(
            runtimeInstances: [.init(id: runtimeInstanceID, name: "Owner", defaultTimelineID: timelineID, kind: "lifecycle-fixture")],
            timelines: [.init(
                id: timelineID,
                title: "Owner Timeline",
                runtimeInstanceID: runtimeInstanceID,
                attachments: [.network(workspaceID, uri: uri)]
            )]
        )
        let plan = try manifest.compileLaunchPlan()
        let probe = LifecycleBackendProbe()
        let provider = StubBackendSessionProvider(lifecycleGeneration: 1)
        let backend = LifecycleFixtureBackend(
            runtimeInstance: manifest.runtimeInstances[0],
            timelines: manifest.timelines,
            probe: probe,
            outcome: .success
        )
        _ = provider.install(backend, for: runtimeInstanceID, generation: 1)
        let registry = try NodeRegistry(
            plan: plan,
            operatedTimelines: [RuntimeInstanceTimeline(
                id: timelineID,
                title: "Owner Timeline",
                attachedWorkspaceIDs: [workspaceID],
                runtimeInstanceID: runtimeInstanceID,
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

    @Test("only a client's attach replaces the recorded URI of a Workspace")
    @MainActor
    func onlyAClientAttachReplacesTheRecordedURI() async throws {
        let fixture = try await AttachAgainFixture(advertisedURI: "workspace://new")

        await #expect(throws: DiscoveredWorkspaceAttachmentError.unavailable(.malformed)) {
            try await fixture.service.attachFromBackend(
                workspaceID: fixture.workspaceID, timelineID: fixture.timelineID,
                runtimeInstanceID: fixture.runtimeInstanceID, backendLease: fixture.session.lease
            )
        }
        #expect(await fixture.registry.workspace(id: fixture.workspaceID)?.uri == "workspace://old")

        #expect(try await fixture.service.attach(fixture.request))
        #expect(await fixture.registry.workspace(id: fixture.workspaceID)?.uri == "workspace://new")
        #expect(await fixture.registry.attachmentIntent(for: fixture.timelineID) == [.network(fixture.workspaceID, uri: "workspace://new")])
        #expect(await fixture.registry.recoveredAttachmentConflicts().map(\.timelineID) == [fixture.otherTimelineID])
        #expect(await fixture.service.reference(id: fixture.workspaceID)?.uri == "workspace://new")
    }

    /// Swift calls the two strings equal. On Linux they name two folders.
    @Test("another spelling of a configured folder does not pass as that folder")
    @MainActor
    func aConfiguredFolderIsComparedByItsBytes() async throws {
        let configured = "/work/caf\u{00E9}"
        let fixture = try await AttachAgainFixture(configuredURI: configured, advertisedURI: "/work/cafe\u{0301}")

        await #expect(throws: DiscoveredWorkspaceAttachmentError.unavailable(.malformed)) {
            _ = try await fixture.service.attach(fixture.request)
        }
        let recorded = try #require(await fixture.registry.workspace(id: fixture.workspaceID))
        #expect(Array(recorded.uri.utf8) == Array(configured.utf8))
        #expect(await fixture.registry.attachmentIntent(for: fixture.timelineID).isEmpty)
    }

    @Test("a Node that stops during an attach keeps the earlier URI and marks no conflict")
    @MainActor
    func aStopDuringAnAttachPublishesNothing() async throws {
        let fixture = try await AttachAgainFixture(advertisedURI: "workspace://new", blockedOperation: "attach")
        let probe = fixture.probe
        let attach = Task { @MainActor in try await fixture.service.attach(fixture.request) }
        defer { Task { await probe.releaseBlockedOperation() } }
        try await withTestTimeout { await probe.waitUntilBlockedOperationStarted("attach") }

        fixture.provider.isRunning = false
        await fixture.registry.fenceBackendLeases(at: 2)
        await probe.releaseBlockedOperation()
        try await withTestTimeout { _ = await attach.result }

        await #expect(throws: NodeRuntimeError.notRunning) { _ = try await attach.value }
        #expect(await fixture.registry.workspace(id: fixture.workspaceID)?.uri == "workspace://old")
        #expect(await fixture.registry.attachmentIntent(for: fixture.timelineID).isEmpty)
        #expect(await fixture.registry.attachmentIntent(for: fixture.otherTimelineID) == [.network(fixture.workspaceID, uri: "workspace://old")])
        #expect(await fixture.registry.recoveredAttachmentConflicts().isEmpty)
    }

    @Test(
        "an attach stops when the final Workspace descriptor is not available",
        arguments: [GnosticWorkspaceEffectiveStatus.unavailable, .unsupported]
    )
    @MainActor
    func attachResolutionChecksTheFinalDescriptor(finalStatus: GnosticWorkspaceEffectiveStatus) async throws {
        let fixture = try await StatusChangeFixture(finalStatus: finalStatus)
        let refusal: WorkspaceAttachmentStatus = finalStatus == .unavailable ? .unavailable : .unsupported

        await #expect(throws: DiscoveredWorkspaceAttachmentError.unavailable(refusal)) {
            _ = try await fixture.service.resolveNetworkWorkspace(workspaceID: fixture.workspaceID)
        }

        await fixture.expectUnresolved(as: finalStatus)
    }

    @Test(
        "a refresh stops when the final Workspace descriptor is not available",
        arguments: [GnosticWorkspaceEffectiveStatus.unavailable, .unsupported]
    )
    @MainActor
    func refreshResolutionChecksTheFinalDescriptor(finalStatus: GnosticWorkspaceEffectiveStatus) async throws {
        let fixture = try await StatusChangeFixture(finalStatus: finalStatus)

        let reference = try await fixture.service.resolveAvailableNetworkWorkspace(fixture.workspaceID)

        #expect(reference == nil)
        await fixture.expectUnresolved(as: finalStatus)
    }

    @Test("a Workspace change after a lifecycle failure uses a new backend, never the failed one")
    @MainActor
    func workspaceMutationQuarantinesFailedBackend() async throws {
        let runtimeInstanceID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000318")!
        let timelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000319")!
        let workspaceID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000320")!
        let probe = LifecycleBackendProbe(failWorkspaceAttach: true)
        let runtime = try await NodeRuntime(
            plan: NodeManifest(
                broker: .init(host: "127.0.0.1", port: 1883, namespace: "backend-workspace-lifecycle-\(UUID().uuidString.lowercased())"),
                node: .init(id: UUID()),
                runtimeInstances: [.init(id: runtimeInstanceID, name: "First", defaultTimelineID: timelineID, kind: "lifecycle-fixture")],
                timelines: [.init(id: timelineID, title: "First", runtimeInstanceID: runtimeInstanceID)],
                workspaces: [.init(id: workspaceID, name: "Local", uri: "workspace://fixture", kind: "lifecycle-test-local")]
            ).compileLaunchPlan(),
            adapters: makeAdapters(probe: probe, outcomes: [runtimeInstanceID: [.success]])
        )
        try await runtime.start()
        defer { Task { @MainActor in await runtime.shutdown() } }

        await #expect(throws: RuntimeBackendError.lifecycleUnusable(.init(code: "workspaceLifecycle", message: "workspace backend failed"))) {
            _ = try await runtime.attachWorkspace(.init(workspaceID: workspaceID, timelineID: timelineID))
        }
        #expect(await runtime.backendHealth(for: runtimeInstanceID) == .failed)
        #expect(await probe.workspaceAttachCount == 1)
        #expect(await probe.factoryCount == 1)
        await #expect(throws: RuntimeBackendError.self) {
            _ = try await runtime.attachWorkspace(.init(workspaceID: workspaceID, timelineID: timelineID))
        }
        #expect(await probe.workspaceAttachCount == 2)
        #expect(await probe.factoryCount == 2)
    }

    @Test("an in-flight Timeline mutation is fenced by a same-instance backend replacement")
    @MainActor
    func inFlightTimelineMutationIsFencedByBackendReplacement() async throws {
        let runtimeInstanceID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000352")!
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
                runtimeInstances: [.init(id: runtimeInstanceID, name: "First", defaultTimelineID: firstTimelineID, kind: "lifecycle-fixture")],
                timelines: [
                    .init(id: firstTimelineID, title: "First", runtimeInstanceID: runtimeInstanceID),
                    .init(id: secondTimelineID, title: "Second", runtimeInstanceID: runtimeInstanceID),
                    .init(id: recoveryTimelineID, title: "Recovery", runtimeInstanceID: runtimeInstanceID),
                ]
            ).compileLaunchPlan(),
            adapters: makeAdapters(probe: probe, outcomes: [runtimeInstanceID: []])
        )
        try await runtime.start()
        defer { Task { @MainActor in await runtime.shutdown() } }

        let blocked = Task { @MainActor in
            try? await runtime.createTimeline(title: "blocked", runtimeInstanceID: runtimeInstanceID)
        }
        try await withTestTimeout { await probe.waitUntilBlockedOperationStarted("create") }

        do {
            _ = try await runtime.renameTimeline(.init(timelineID: secondTimelineID, title: "quarantine"))
            Issue.record("The lifecycle failure unexpectedly succeeded.")
        } catch {}
        #expect(await runtime.backendHealth(for: runtimeInstanceID) == .failed)
        do {
            _ = try await runtime.turn(.init(message: "recovery-reused", timelineID: recoveryTimelineID, clientTurnID: "recovery-reused"))
            Issue.record("A retired backend instance was accepted as a replacement.")
        } catch {}
        #expect(await runtime.backendHealth(for: runtimeInstanceID) == .failed)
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
        let runtimeInstanceID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000356")!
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
                runtimeInstances: [.init(id: runtimeInstanceID, name: "First", defaultTimelineID: firstTimelineID, kind: "lifecycle-fixture")],
                timelines: [
                    .init(id: firstTimelineID, title: "First", runtimeInstanceID: runtimeInstanceID, attachments: [.local(workspaceID)]),
                    .init(id: secondTimelineID, title: "Second", runtimeInstanceID: runtimeInstanceID),
                    .init(id: recoveryTimelineID, title: "Recovery", runtimeInstanceID: runtimeInstanceID),
                ],
                workspaces: [.init(id: workspaceID, name: "Local", uri: "workspace://fixture", kind: "lifecycle-test-local")]
            ).compileLaunchPlan(),
            adapters: makeAdapters(probe: probe, outcomes: [runtimeInstanceID: []])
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
        #expect(await runtime.backendHealth(for: runtimeInstanceID) == .failed)
        do {
            _ = try await runtime.turn(.init(message: "recovery-reused", timelineID: recoveryTimelineID, clientTurnID: "recovery-reused"))
            Issue.record("A retired backend instance was accepted as a replacement.")
        } catch {}
        #expect(await runtime.backendHealth(for: runtimeInstanceID) == .failed)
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
        let runtimeInstanceID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000321")!
        let timelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000322")!
        let workspaceID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000323")!
        let probe = LifecycleBackendProbe()
        let runtime = try await NodeRuntime(
            plan: NodeManifest(
                broker: .init(host: "127.0.0.1", port: 1883, namespace: "backend-registry-state-\(UUID().uuidString.lowercased())"),
                node: .init(id: UUID()),
                runtimeInstances: [.init(id: runtimeInstanceID, name: "First", defaultTimelineID: timelineID, kind: "lifecycle-fixture")],
                timelines: [.init(id: timelineID, title: "First", runtimeInstanceID: runtimeInstanceID)],
                workspaces: [.init(id: workspaceID, name: "Local", uri: "workspace://fixture", kind: "lifecycle-test-local")]
            ).compileLaunchPlan(),
            adapters: makeAdapters(probe: probe, outcomes: [runtimeInstanceID: [.lifecycle, .success]])
        )
        try await runtime.start()
        defer { Task { @MainActor in await runtime.shutdown() } }

        let dynamic = try await runtime.createTimeline(title: "Dynamic", runtimeInstanceID: runtimeInstanceID)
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

    @Test("an in-flight Turn is fenced when its backend is replaced")
    @MainActor
    func inFlightTurnIsFencedByBackendReplacement() async throws {
        let runtimeInstanceID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000348")!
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
                runtimeInstances: [.init(id: runtimeInstanceID, name: "First", defaultTimelineID: firstTimelineID, kind: "lifecycle-fixture")],
                timelines: [
                    .init(id: firstTimelineID, title: "First", runtimeInstanceID: runtimeInstanceID),
                    .init(id: secondTimelineID, title: "Second", runtimeInstanceID: runtimeInstanceID),
                    .init(id: recoveryTimelineID, title: "Recovery", runtimeInstanceID: runtimeInstanceID),
                ]
            ).compileLaunchPlan(),
            adapters: makeAdapters(probe: probe, outcomes: [runtimeInstanceID: [.success, .lifecycle]])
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
        #expect(await runtime.backendHealth(for: runtimeInstanceID) == .failed)

        do {
            _ = try await runtime.turn(.init(message: "recovery-reused", timelineID: recoveryTimelineID, clientTurnID: "recovery-reused"))
            Issue.record("A retired backend instance was accepted as a replacement.")
        } catch {}
        #expect(await runtime.backendHealth(for: runtimeInstanceID) == .failed)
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
        let runtimeInstanceID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000328")!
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
                runtimeInstances: [.init(id: runtimeInstanceID, name: "First", defaultTimelineID: firstTimelineID, kind: "lifecycle-fixture")],
                timelines: [
                    .init(id: firstTimelineID, title: "First", runtimeInstanceID: runtimeInstanceID),
                    .init(id: secondTimelineID, title: "Second", runtimeInstanceID: runtimeInstanceID),
                    .init(id: recoveryTimelineID, title: "Recovery", runtimeInstanceID: runtimeInstanceID),
                ]
            ).compileLaunchPlan(),
            adapters: makeAdapters(probe: probe, outcomes: [runtimeInstanceID: [.lifecycle, .lifecycle]])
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
        #expect(await runtime.backendHealth(for: runtimeInstanceID) == .healthy)

        await probe.releaseSecondLifecycle()
        await probe.releaseFirstShutdown()
        _ = await first.value
        _ = await second.value
        #expect(await runtime.backendHealth(for: runtimeInstanceID) == .healthy)
        #expect(try await runtime.turn(.init(message: "still healthy", timelineID: recoveryTimelineID, clientTurnID: "still-healthy")).text == "ok: still healthy")
    }

    @Test("a Node starts with a recovered attachment whose URI conflicts with its configured Workspace")
    @MainActor
    func nodeStartsWithConflictingRecoveredAttachment() async throws {
        let runtimeInstanceID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000375")!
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
            runtimeInstanceID: runtimeInstanceID,
            attachments: [.network(workspaceID, uri: "workspace://user:s3cr3t@previous.example/repo?token=hunter2")]
        )
        let capturedServices = ServicesCapture()
        var adapters = NodeRuntimeAdapters.default
        adapters.runtimeInstances.registerBackend(kind: "lifecycle-fixture") { runtimeInstance, _, services, timelines in
            capturedServices.services = services
            return LifecycleFixtureBackend(runtimeInstance: runtimeInstance, timelines: timelines, probe: LifecycleBackendProbe(), outcome: .success)
        }
        let manifest = NodeManifest(
            broker: .init(host: "127.0.0.1", port: 1883, namespace: "conflicting-recovered-attachment"),
            node: .init(id: nodeID),
            runtimeInstances: [.init(id: runtimeInstanceID, name: "First", defaultTimelineID: timelineID, kind: "lifecycle-fixture")],
            timelines: [.init(
                id: timelineID,
                title: "Configured",
                runtimeInstanceID: runtimeInstanceID,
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

    func makeAdapters(probe: LifecycleBackendProbe, outcomes: [UUID: [LifecycleFixtureBackend.Outcome]]) -> NodeRuntimeAdapters {
        var adapters = NodeRuntimeAdapters.default
        adapters.workspaces.registerProduct(kind: "lifecycle-test-local") { configuration in
            WorkspaceInvocationTestWorkspace(id: configuration.id, tools: [])
        }
        adapters.runtimeInstances.registerBackend(kind: "lifecycle-fixture") { runtimeInstance, _, _, timelines in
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
                ? (outcomes[runtimeInstance.id] ?? [])
                : (probe.shouldUseSuccessfulRecovery ? [.success] : Array((outcomes[runtimeInstance.id] ?? []).dropFirst()))
            let backend = LifecycleFixtureBackend(
                runtimeInstance: runtimeInstance,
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

    func makeManifest(
        namespace: String = "backend-lifecycle-\(UUID().uuidString.lowercased())",
        runtimeInstances: [NodeManifest.RuntimeInstance],
        timelines: [NodeManifest.Timeline]
    ) -> NodeManifest {
        NodeManifest(
            broker: .init(host: "127.0.0.1", port: 1883, namespace: namespace),
            node: .init(id: UUID()),
            runtimeInstances: runtimeInstances,
            timelines: timelines
        )
    }

    @Test("a Timeline status does not name a Workspace whose attach is not committed")
    @MainActor
    func statusLeavesOutAnUncommittedAttachment() async throws {
        let runtimeInstanceID = UUID()
        let timelineID = UUID()
        let workspace = WorkspaceInvocationTestWorkspace(id: UUID(), tools: [])
        let workspaceID = workspace.reference.id
        var manifest = makeManifest(
            runtimeInstances: [.init(id: runtimeInstanceID, name: "Owner", defaultTimelineID: timelineID, kind: "lifecycle-fixture")],
            timelines: [.init(id: timelineID, title: "Owner Timeline", runtimeInstanceID: runtimeInstanceID)]
        )
        manifest.workspaces = [.init(id: workspaceID, name: "Fixture", uri: workspace.reference.uri)]
        let plan = try manifest.compileLaunchPlan()
        let probe = LifecycleBackendProbe(blockedOperation: "project")
        let provider = StubBackendSessionProvider(lifecycleGeneration: 1)
        let backend = LifecycleFixtureBackend(
            runtimeInstance: manifest.runtimeInstances[0],
            timelines: manifest.timelines,
            probe: probe,
            outcome: .success
        )
        let session = provider.install(backend, for: runtimeInstanceID, generation: 1)
        let registry = try NodeRegistry(
            plan: plan,
            operatedTimelines: [RuntimeInstanceTimeline(
                id: timelineID,
                title: "Owner Timeline",
                attachedWorkspaceIDs: [],
                runtimeInstanceID: runtimeInstanceID,
                isArchived: false,
                isPrivate: false,
                createdAt: Date(),
                updatedAt: Date()
            )]
        )
        await registry.setLifecycleGeneration(1)
        await registry.activateBackendLease(session.lease, for: runtimeInstanceID)
        let workspaces = WorkspaceService(
            plan: plan,
            registry: registry,
            discovery: StatusChangingWorkspaceDiscovery(
                workspaceID: workspaceID, uri: workspace.reference.uri, finalStatus: .available, registry: registry
            ),
            localWorkspaces: [workspaceID: workspace],
            references: [workspaceID: workspace.reference],
            backendProvider: provider,
            readvertiseTimeline: { _ in }
        )
        let timelines = TimelineService(
            runtimeInstanceIDs: [runtimeInstanceID], registry: registry, backendProvider: provider,
            advertise: { _, _ in }
        )

        let attach = Task { @MainActor in
            try await workspaces.attach(WorkspaceOpsRequest(workspaceID: workspaceID, timelineID: timelineID))
        }
        defer { Task { await probe.releaseBlockedOperation() } }
        try await withTestTimeout { await probe.waitUntilBlockedOperationStarted("project") }
        // The rename commits the projection of the backend, which has the Workspace.
        _ = try await timelines.rename(TimelineUpdateRequest(timelineID: timelineID, title: "Renamed"))

        #expect(try await timelines.status(for: timelineID).attachedWorkspaceIDs == [])

        await probe.releaseBlockedOperation()
        #expect(try await attach.value)
        #expect(try await timelines.status(for: timelineID).attachedWorkspaceIDs == [workspaceID])
    }

    @Test("an operation does not wait longer for the start of a Runtime than its client does")
    @MainActor
    func operationsBoundTheirWaitForARuntimeStart() async throws {
        #expect(RuntimeBackendSupervisor.operationStartLimit < .seconds(65), "The client waits 65 seconds.")
        let provider = StubBackendSessionProvider()
        provider.startDuration = .seconds(20)
        let id = UUID(), start = ContinuousClock.now
        await #expect {
            _ = try await provider.usableSession(for: id, within: .milliseconds(200))
        } throws: { ($0 as? NodeRuntimeError)?.reasonCode == "runtimeInstanceUnavailable" }
        #expect(ContinuousClock.now - start < .seconds(10))
    }
}

/// A Timeline with one network Workspace that changes between the two reads of
/// a resolution.
@MainActor
private struct StatusChangeFixture {
    let workspaceID = UUID()
    let service: WorkspaceService
    private let registry: NodeRegistry
    private let discovery: StatusChangingWorkspaceDiscovery
    private let probe = LifecycleBackendProbe()

    init(finalStatus: GnosticWorkspaceEffectiveStatus) async throws {
        let runtimeInstanceID = UUID()
        let timelineID = UUID()
        let uri = "workspace://status-change"
        let manifest = BackendLifecycleTests().makeManifest(
            runtimeInstances: [.init(id: runtimeInstanceID, name: "Owner", defaultTimelineID: timelineID, kind: "lifecycle-fixture")],
            timelines: [.init(
                id: timelineID,
                title: "Owner Timeline",
                runtimeInstanceID: runtimeInstanceID,
                attachments: [.network(workspaceID, uri: uri)]
            )]
        )
        let plan = try manifest.compileLaunchPlan()
        let provider = StubBackendSessionProvider(lifecycleGeneration: 1)
        let backend = LifecycleFixtureBackend(
            runtimeInstance: manifest.runtimeInstances[0],
            timelines: manifest.timelines,
            probe: probe,
            outcome: .success
        )
        _ = provider.install(backend, for: runtimeInstanceID, generation: 1)
        registry = try NodeRegistry(
            plan: plan,
            operatedTimelines: [RuntimeInstanceTimeline(
                id: timelineID,
                title: "Owner Timeline",
                attachedWorkspaceIDs: [workspaceID],
                runtimeInstanceID: runtimeInstanceID,
                isArchived: false,
                isPrivate: false,
                createdAt: Date(),
                updatedAt: Date()
            )]
        )
        await registry.setLifecycleGeneration(1)
        discovery = StatusChangingWorkspaceDiscovery(
            workspaceID: workspaceID, uri: uri, finalStatus: finalStatus, registry: registry
        )
        service = WorkspaceService(
            plan: plan,
            registry: registry,
            discovery: discovery,
            localWorkspaces: [:],
            references: [:],
            backendProvider: provider,
            readvertiseTimeline: { _ in }
        )
    }

    /// Nothing recorded `available`, nothing was installed, and a later refresh
    /// still looks at the Workspace.
    func expectUnresolved(as finalStatus: GnosticWorkspaceEffectiveStatus) async {
        #expect(!discovery.recordedAtDescriptorRead.isEmpty)
        #expect(!discovery.recordedAtDescriptorRead.contains(.available))
        #expect(await registry.effectiveWorkspaceStatus(id: workspaceID)?.rawValue == finalStatus.rawValue)
        #expect(await registry.unresolvedWorkspaceIDs() == [workspaceID])
        #expect(await probe.workspaceAttachCount == 0)
        #expect(await service.reference(id: workspaceID)?.status != .available)
    }
}

/// A Node with a recorded Workspace, and discovery that advertises another URI
/// for it. A second Timeline holds the recorded URI.
@MainActor
private struct AttachAgainFixture {
    let runtimeInstanceID = UUID()
    let timelineID = UUID()
    let otherTimelineID = UUID()
    let workspaceID = UUID()
    let registry: NodeRegistry
    let service: WorkspaceService
    let provider = StubBackendSessionProvider(lifecycleGeneration: 1)
    let session: RuntimeBackendSession
    let probe: LifecycleBackendProbe

    var request: WorkspaceOpsRequest { .init(workspaceID: workspaceID, timelineID: timelineID) }

    /// - Parameter configuredURI: The URI that the manifest gives the second
    ///   Timeline. Without one, that Timeline attached `workspace://old`.
    init(configuredURI: String? = nil, advertisedURI: String, blockedOperation: String? = nil) async throws {
        probe = LifecycleBackendProbe(blockedOperation: blockedOperation)
        // The closures below cannot capture `self` before every property has a value.
        let (timelineID, workspaceID) = (timelineID, workspaceID)
        let manifest = BackendLifecycleTests().makeManifest(
            runtimeInstances: [.init(id: runtimeInstanceID, name: "Owner", defaultTimelineID: timelineID, kind: "lifecycle-fixture")],
            timelines: [
                .init(id: timelineID, title: "Owner Timeline", runtimeInstanceID: runtimeInstanceID),
                .init(id: otherTimelineID, title: "Other", attachments: configuredURI.map { [.network(workspaceID, uri: $0)] } ?? []),
            ]
        )
        let plan = try manifest.compileLaunchPlan()
        let backend = LifecycleFixtureBackend(
            runtimeInstance: manifest.runtimeInstances[0],
            timelines: manifest.timelines.filter { $0.id == timelineID },
            probe: probe,
            outcome: .success
        )
        session = provider.install(backend, for: runtimeInstanceID, generation: 1)
        let registry = try NodeRegistry(
            plan: plan,
            operatedTimelines: [RuntimeInstanceTimeline(
                id: timelineID,
                title: "Owner Timeline",
                attachedWorkspaceIDs: [],
                runtimeInstanceID: runtimeInstanceID,
                isArchived: false,
                isPrivate: false,
                createdAt: Date(),
                updatedAt: Date()
            )]
        )
        self.registry = registry
        await registry.setLifecycleGeneration(1)
        await registry.activateBackendLease(session.lease, for: runtimeInstanceID)
        if configuredURI == nil {
            try await registry.resolveLazyWorkspace(id: workspaceID, uri: "workspace://old", toolIDs: [])
            try await registry.upsertAttachmentIntent(.network(workspaceID, uri: "workspace://old"), for: otherTimelineID)
        }
        let gate = WorkspaceResolutionGate()
        await gate.releaseQuery()
        service = WorkspaceService(
            plan: plan,
            registry: registry,
            discovery: SuspendedWorkspaceResolutionDiscovery(
                workspaceID: workspaceID, providerID: "peer", uri: advertisedURI, gate: gate
            ),
            localWorkspaces: [:],
            references: [:],
            backendProvider: provider,
            readvertiseTimeline: { _ in }
        )
    }
}
