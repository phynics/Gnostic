// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import Foundation
@_spi(RuntimeHost) @testable import GnosticCore
import GnosticProtocol
import Testing

extension BackendLifecycleTests {
    @Test("shutdown does not await a noncooperative backend reconstruction")
    @MainActor
    func shutdownDoesNotWaitForBlockedReconstruction() async throws {
        let runtimeInstanceID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000324")!
        let timelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000325")!
        let probe = LifecycleBackendProbe(blockSecondFactory: true)
        let runtime = try await NodeRuntime(
            plan: makeManifest(
                runtimeInstances: [.init(id: runtimeInstanceID, name: "First", defaultTimelineID: timelineID, kind: "lifecycle-fixture")],
                timelines: [.init(id: timelineID, title: "First", runtimeInstanceID: runtimeInstanceID)]
            ).compileLaunchPlan(),
            adapters: makeAdapters(probe: probe, outcomes: [runtimeInstanceID: [.lifecycle, .success]])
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
        #expect(await runtime.backendHealth(for: runtimeInstanceID) != .healthy)
    }

    @Test("shutdown is not held by a noncooperative backend retirement")
    @MainActor
    func shutdownDoesNotWaitForNoncooperativeBackendRetirement() async throws {
        let runtimeInstanceID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000338")!
        let timelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000339")!
        let backendProbe = LifecycleBackendProbe(blockFirstShutdown: true)
        let deadline = ManualShutdownDeadline()
        let runtime = try await NodeRuntime(
            plan: makeManifest(
                runtimeInstances: [.init(id: runtimeInstanceID, name: "First", defaultTimelineID: timelineID, kind: "lifecycle-fixture")],
                timelines: [.init(id: timelineID, title: "First", runtimeInstanceID: runtimeInstanceID)]
            ).compileLaunchPlan(),
            adapters: makeAdapters(probe: backendProbe, outcomes: [runtimeInstanceID: [.success]]),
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

        #expect(await runtime.backendHealth(for: runtimeInstanceID) != .healthy)
        await backendProbe.releaseFirstShutdown()
        await shutdown.value
        await concurrentShutdown.value
        try await withTestTimeout { await backendProbe.waitUntilShutdownCount(1) }
    }

    @Test("a Call during the stop gets no unsupported answer", .timeLimit(.minutes(1)))
    @MainActor
    func stoppingNodeRefusesNoOperation() async throws {
        let runtimeInstanceID = UUID()
        let timelineID = UUID()
        // The held retirement keeps the Node connected after its transport stopped.
        let backendProbe = LifecycleBackendProbe(blockFirstShutdown: true)
        let deadline = ManualShutdownDeadline()
        let manifest = makeManifest(
            runtimeInstances: [.init(id: runtimeInstanceID, name: "First", defaultTimelineID: timelineID, kind: "lifecycle-fixture")],
            timelines: [.init(id: timelineID, title: "First", runtimeInstanceID: runtimeInstanceID)]
        )
        let runtime = try await NodeRuntime(
            plan: manifest.compileLaunchPlan(),
            adapters: makeAdapters(probe: backendProbe, outcomes: [runtimeInstanceID: [.success]]),
            retirementPolicy: BackendRetirementPolicy(waitForBudget: { await deadline.wait() })
        )
        let peer = try CommunicationManager(
            identity: Identity(name: "raw-peer"),
            communicationOptions: CommunicationOptions(
                namespace: manifest.broker.namespace,
                mqttClientOptions: MQTTClientOptions(host: "127.0.0.1", port: 1883, autoReconnect: false)
            ),
            commonOptions: nil
        )
        defer { peer.stop() }
        let advertisements = try await peer.observeAdvertiseStream(withObjectType: GnosticObjectType.runtimeInstance)
        try await peer.startAndWaitUntilReady()
        try await runtime.start()
        let first = Task { () -> String? in
            for await advertisement in advertisements { return advertisement.sourceId }
            return nil
        }
        let limit = Task {
            try await Task.sleep(for: .seconds(10))
            first.cancel()
        }
        defer { limit.cancel() }
        let providerID = try #require(await first.value)
        func call(_ operation: String, timeout: Duration) async throws {
            _ = try await peer.call(
                operation: operation, parameters: #"{"protocolMajor":3}"#, context: .provider(providerID),
                timeout: timeout
            )
        }
        let refusal = await #expect(throws: RemoteCallFailure.self) {
            try await call("me.atkn.gnostic.test.unknown", timeout: .seconds(10))
        }
        #expect(refusal?.code == 501)

        let shutdown = Task { @MainActor in await runtime.shutdown() }
        // A failed check must not leave the retirement held.
        func release() async {
            await deadline.release()
            await backendProbe.releaseFirstShutdown()
        }
        do {
            try await withTestTimeout { await backendProbe.waitUntilFirstShutdownStarted() }
            // One name that no Node has, and one whose handler the stop removed.
            for operation in ["me.atkn.gnostic.test.unknown", TurnProvider.turnOperation] {
                let silence = await #expect(throws: AxolotyError.self, "\(operation)") {
                    try await call(operation, timeout: .seconds(2))
                }
                guard case let .runtime(code, _)? = silence else {
                    Issue.record("\(operation) did not time out: \(String(describing: silence))")
                    continue
                }
                #expect(code == .timedOut, "\(operation)")
            }
        } catch {
            await release()
            throw error
        }
        await release()
        try await withTestTimeout { await shutdown.value }
    }

    @Test("shutdown is not held by a noncooperative backend cancel")
    @MainActor
    func shutdownDoesNotWaitForNoncooperativeBackendCancel() async throws {
        let runtimeInstanceID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000340")!
        let timelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000341")!
        let backendProbe = LifecycleBackendProbe(blockFirstCancel: true)
        let deadline = ManualShutdownDeadline()
        let runtime = try await NodeRuntime(
            plan: makeManifest(
                runtimeInstances: [.init(id: runtimeInstanceID, name: "First", defaultTimelineID: timelineID, kind: "lifecycle-fixture")],
                timelines: [.init(id: timelineID, title: "First", runtimeInstanceID: runtimeInstanceID)]
            ).compileLaunchPlan(),
            adapters: makeAdapters(probe: backendProbe, outcomes: [runtimeInstanceID: [.success]]),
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
                        runtimeInstances: [
                            .init(id: firstID, name: "First", defaultTimelineID: firstTimelineID, kind: "lifecycle-fixture"),
                            .init(id: secondID, name: "Second", defaultTimelineID: secondTimelineID, kind: "lifecycle-fixture"),
                        ],
                        timelines: [
                            .init(id: firstTimelineID, title: "First", runtimeInstanceID: firstID),
                            .init(id: secondTimelineID, title: "Second", runtimeInstanceID: secondID),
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
        let runtimeInstanceID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000346")!
        let timelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000347")!
        let backendProbe = LifecycleBackendProbe(blockSecondFactory: true, blockSecondShutdown: true)
        let deadline = ManualShutdownDeadline()
        let runtime = try await NodeRuntime(
            plan: makeManifest(
                runtimeInstances: [.init(id: runtimeInstanceID, name: "First", defaultTimelineID: timelineID, kind: "lifecycle-fixture")],
                timelines: [.init(id: timelineID, title: "First", runtimeInstanceID: runtimeInstanceID)]
            ).compileLaunchPlan(),
            adapters: makeAdapters(probe: backendProbe, outcomes: [runtimeInstanceID: [.lifecycle, .success]]),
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
        let runtimeInstanceID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000326")!
        let timelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000327")!
        let probe = LifecycleBackendProbe(blockRun: true)
        let runtime = try await NodeRuntime(
            plan: makeManifest(
                runtimeInstances: [.init(id: runtimeInstanceID, name: "First", defaultTimelineID: timelineID, kind: "lifecycle-fixture")],
                timelines: [.init(id: timelineID, title: "First", runtimeInstanceID: runtimeInstanceID)]
            ).compileLaunchPlan(),
            adapters: makeAdapters(probe: probe, outcomes: [runtimeInstanceID: [.success]])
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

    @Test("late Timeline rename and create completions cannot project after shutdown")
    @MainActor
    func lateTimelineCompletionsAreFencedAfterShutdown() async throws {
        let runtimeInstanceID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000332")!
        let timelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000333")!
        let renameProbe = LifecycleBackendProbe(blockedOperation: "rename")
        let renameRuntime = try await NodeRuntime(
            plan: makeManifest(
                runtimeInstances: [.init(id: runtimeInstanceID, name: "First", defaultTimelineID: timelineID, kind: "lifecycle-fixture")],
                timelines: [.init(id: timelineID, title: "Before", runtimeInstanceID: runtimeInstanceID)]
            ).compileLaunchPlan(),
            adapters: makeAdapters(probe: renameProbe, outcomes: [runtimeInstanceID: [.success]])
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
                runtimeInstances: [.init(id: runtimeInstanceID, name: "First", defaultTimelineID: createTimelineID, kind: "lifecycle-fixture")],
                timelines: [.init(id: createTimelineID, title: "Before", runtimeInstanceID: runtimeInstanceID)]
            ).compileLaunchPlan(),
            adapters: makeAdapters(probe: createProbe, outcomes: [runtimeInstanceID: [.success]])
        )
        try await createRuntime.start()
        let create = Task { @MainActor in
            try? await createRuntime.createTimeline(title: "Late create", runtimeInstanceID: runtimeInstanceID)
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
        let runtimeInstanceID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000335")!
        let timelineID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000336")!
        let workspaceID = UUID(uuidString: "A21D0000-0000-4000-8000-000000000337")!
        let attachProbe = LifecycleBackendProbe(blockedOperation: "attach")
        let attachRuntime = try await NodeRuntime(
            plan: NodeManifest(
                broker: .init(host: "127.0.0.1", port: 1883, namespace: "late-workspace-attach-(UUID().uuidString.lowercased())"),
                node: .init(id: UUID()),
                runtimeInstances: [.init(id: runtimeInstanceID, name: "First", defaultTimelineID: timelineID, kind: "lifecycle-fixture")],
                timelines: [.init(id: timelineID, title: "Before", runtimeInstanceID: runtimeInstanceID)],
                workspaces: [.init(id: workspaceID, name: "Local", uri: "workspace://fixture", kind: "lifecycle-test-local")]
            ).compileLaunchPlan(),
            adapters: makeAdapters(probe: attachProbe, outcomes: [runtimeInstanceID: [.success]])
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
                runtimeInstances: [.init(id: runtimeInstanceID, name: "First", defaultTimelineID: timelineID, kind: "lifecycle-fixture")],
                timelines: [.init(id: timelineID, title: "Before", runtimeInstanceID: runtimeInstanceID, attachments: [.local(workspaceID)])],
                workspaces: [.init(id: workspaceID, name: "Local", uri: "workspace://fixture", kind: "lifecycle-test-local")]
            ).compileLaunchPlan(),
            adapters: makeAdapters(probe: detachProbe, outcomes: [runtimeInstanceID: [.success]])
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
}
