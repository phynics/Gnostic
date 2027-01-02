// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
@_spi(RuntimeHost) @testable import GnosticCore
import GnosticProtocol

struct InjectedLifecycleFailure: Error, Sendable, Equatable {}
struct InjectedReconstructionFailure: Error, Sendable, Equatable, LocalizedError {
    var errorDescription: String? { "reconstruction failed" }
}

private struct TestWaitTimedOut: Error, Sendable {}

private actor TestWaitArbiter {
    private var result: Result<Void, TestWaitTimedOut>?
    private var waiter: CheckedContinuation<Result<Void, TestWaitTimedOut>, Never>?

    func wait() async -> Result<Void, TestWaitTimedOut> {
        if let result { return result }
        return await withCheckedContinuation { continuation in
            waiter = continuation
        }
    }

    func succeed() {
        resolve(.success(()))
    }

    func timeOut() {
        resolve(.failure(TestWaitTimedOut()))
    }

    private func resolve(_ result: Result<Void, TestWaitTimedOut>) {
        guard self.result == nil else { return }
        self.result = result
        waiter?.resume(returning: result)
        waiter = nil
    }
}

func withTestTimeout(
    _ duration: Duration = .seconds(5),
    operation: @escaping @Sendable () async -> Void
) async throws {
    let arbiter = TestWaitArbiter()
    let operationTask = Task {
        await operation()
        await arbiter.succeed()
    }
    let timeoutTask = Task {
        try? await Task.sleep(for: duration)
        guard !Task.isCancelled else { return }
        await arbiter.timeOut()
    }
    let result = await arbiter.wait()
    operationTask.cancel()
    timeoutTask.cancel()
    try result.get()
}

actor ManualShutdownDeadline {
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !released else { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func release() {
        released = true
        waiters.forEach { $0.resume() }
        waiters.removeAll()
    }
}

actor LifecycleBackendProbe {
    private(set) var factoryCount = 0
    private(set) var shutdownCount = 0
    private(set) var runCount = 0
    private(set) var renameCount = 0
    private(set) var workspaceAttachCount = 0
    private(set) var reusedBackendCount = 0
    private(set) var createdTimelineIDs: [UUID] = []
    private(set) var factoryTimelineIDs: [[UUID]] = []
    private(set) var factoryAttachmentIDs: [[[UUID]]] = []
    private(set) var shutdownFinished = false
    let shouldBlockSecondFactory: Bool
    let shouldFailReconstruction: Bool
    let shouldFailWorkspaceAttach: Bool
    let shouldFailRename: Bool
    let shouldBlockRun: Bool
    let shouldBlockFirstRun: Bool
    let shouldBlockFirstShutdown: Bool
    let shouldBlockSecondShutdown: Bool
    let shouldBlockFirstCancel: Bool
    let shouldFailSecondFactory: Bool
    let shouldBlockSecondLifecycle: Bool
    let shouldUseSuccessfulRecovery: Bool
    let shouldReuseBackendOnReconstruction: Bool
    private var retainedBackend: LifecycleFixtureBackend?
    private var latestBackend: LifecycleFixtureBackend?
    private var blockedOperation: String?
    private var blockedOperationStarted = false
    private var blockedOperationReleased = false
    private var secondFactoryReleased = false
    private var secondLifecycleReleased = false
    private var firstShutdownReleased = false
    private var secondShutdownReleased = false
    private var firstCancelReleased = false
    private var runStarted = false
    private var runReleased = false
    private var firstShutdownStarted = false
    private var secondShutdownStarted = false
    private var firstCancelStarted = false
    private var factoryWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    private var firstShutdownReleaseWaiters: [CheckedContinuation<Void, Never>] = []
    private var runWaiters: [CheckedContinuation<Void, Never>] = []
    private var runReleaseWaiters: [CheckedContinuation<Void, Never>] = []
    private var shutdownWaiters: [CheckedContinuation<Void, Never>] = []
    private var shutdownCountWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var runCountWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var secondLifecycleWaiters: [CheckedContinuation<Void, Never>] = []
    private var firstShutdownWaiters: [CheckedContinuation<Void, Never>] = []
    private var secondShutdownWaiters: [CheckedContinuation<Void, Never>] = []
    private var firstCancelWaiters: [CheckedContinuation<Void, Never>] = []
    private var firstCancelReleaseWaiters: [CheckedContinuation<Void, Never>] = []
    private var secondShutdownReleaseWaiters: [CheckedContinuation<Void, Never>] = []
    private var blockedOperationWaiters: [CheckedContinuation<Void, Never>] = []
    private var blockedOperationReleaseWaiters: [CheckedContinuation<Void, Never>] = []

    init(
        blockSecondFactory: Bool = false,
        reconstructionFails: Bool = false,
        failWorkspaceAttach: Bool = false,
        failRename: Bool = false,
        blockRun: Bool = false,
        blockFirstRun: Bool = false,
        blockFirstShutdown: Bool = false,
        blockSecondShutdown: Bool = false,
        blockFirstCancel: Bool = false,
        failSecondFactory: Bool = false,
        blockSecondLifecycle: Bool = false,
        successfulRecovery: Bool = false,
        reuseBackendOnReconstruction: Bool = false,
        blockedOperation: String? = nil
    ) {
        shouldBlockSecondFactory = blockSecondFactory
        shouldFailReconstruction = reconstructionFails
        shouldFailWorkspaceAttach = failWorkspaceAttach
        shouldFailRename = failRename
        shouldBlockRun = blockRun
        shouldBlockFirstRun = blockFirstRun
        shouldBlockFirstShutdown = blockFirstShutdown
        shouldBlockSecondShutdown = blockSecondShutdown
        shouldBlockFirstCancel = blockFirstCancel
        shouldFailSecondFactory = failSecondFactory
        shouldBlockSecondLifecycle = blockSecondLifecycle
        shouldUseSuccessfulRecovery = successfulRecovery
        shouldReuseBackendOnReconstruction = reuseBackendOnReconstruction
        self.blockedOperation = blockedOperation
    }

    func retainReusableBackend(_ backend: LifecycleFixtureBackend) {
        retainedBackend = backend
    }

    func reusableBackend() -> LifecycleFixtureBackend? {
        retainedBackend
    }

    func recordReusedBackend() {
        reusedBackendCount += 1
    }

    func recordCreatedBackend(_ backend: LifecycleFixtureBackend) {
        latestBackend = backend
    }

    func recordCreatedTimeline(_ id: UUID) {
        createdTimelineIDs.append(id)
    }

    func latestBackendContainsTimeline(_ id: UUID) async -> Bool {
        guard let latestBackend,
              let timelines = try? await latestBackend.operatedTimelines() else { return false }
        return timelines.contains { $0.id == id }
    }

    func latestBackendContainsWorkspace(_ workspaceID: UUID, on timelineID: UUID) async -> Bool {
        guard let latestBackend,
              let timelines = try? await latestBackend.operatedTimelines(),
              let timeline = timelines.first(where: { $0.id == timelineID }) else { return false }
        return timeline.attachedWorkspaceIDs.contains(workspaceID)
    }

    func recordFactory(timelines: [NodeManifest.Timeline] = []) -> Int {
        factoryCount += 1
        factoryTimelineIDs.append(timelines.map(\.id))
        factoryAttachmentIDs.append(timelines.map { $0.attachments.map(\.workspaceID) })
        if factoryCount >= 2 {
            factoryWaiters.forEach { $0.resume() }
            factoryWaiters.removeAll()
        }
        return factoryCount
    }

    func recordRun() {
        runCount += 1
        let ready = runCountWaiters.filter { $0.0 <= runCount }
        runCountWaiters.removeAll { $0.0 <= runCount }
        ready.forEach { $0.1.resume() }
    }
    func recordRename() { renameCount += 1 }
    func recordWorkspaceAttach() { workspaceAttachCount += 1 }
    func markShutdownFinished() {
        shutdownFinished = true
        shutdownWaiters.forEach { $0.resume() }
        shutdownWaiters.removeAll()
    }
    func recordShutdown() {
        shutdownCount += 1
        let ready = shutdownCountWaiters.filter { $0.0 <= shutdownCount }
        shutdownCountWaiters.removeAll { $0.0 <= shutdownCount }
        ready.forEach { $0.1.resume() }
    }

    func waitUntilShutdownCount(_ count: Int) async {
        guard shutdownCount < count else { return }
        await withCheckedContinuation { continuation in
            shutdownCountWaiters.append((count, continuation))
        }
    }

    func waitUntilFactoryCount(_ count: Int) async {
        guard factoryCount < count else { return }
        await withCheckedContinuation { continuation in
            factoryWaiters.append(continuation)
        }
    }

    func waitUntilRunCount(_ count: Int) async {
        guard runCount < count else { return }
        await withCheckedContinuation { continuation in
            runCountWaiters.append((count, continuation))
        }
    }

    func beginBlockedOperation(_ operation: String) {
        guard blockedOperation == operation else { return }
        blockedOperationStarted = true
        blockedOperationWaiters.forEach { $0.resume() }
        blockedOperationWaiters.removeAll()
    }

    func waitUntilBlockedOperationStarted(_ operation: String) async {
        guard blockedOperation == operation, !blockedOperationStarted else { return }
        await withCheckedContinuation { continuation in
            blockedOperationWaiters.append(continuation)
        }
    }

    func waitForBlockedOperationRelease(_ operation: String) async {
        guard blockedOperation == operation, !blockedOperationReleased else { return }
        await withCheckedContinuation { continuation in
            blockedOperationReleaseWaiters.append(continuation)
        }
    }

    func releaseBlockedOperation() {
        blockedOperationReleased = true
        blockedOperationReleaseWaiters.forEach { $0.resume() }
        blockedOperationReleaseWaiters.removeAll()
    }

    func waitForSecondFactoryRelease() async {
        guard !secondFactoryReleased else { return }
        await withCheckedContinuation { continuation in
            releaseWaiters.append(continuation)
        }
    }

    func waitForRunReleaseIfNeeded() async {
        guard (shouldBlockRun || (shouldBlockFirstRun && runCount == 1)), !runReleased else { return }
        runStarted = true
        runWaiters.forEach { $0.resume() }
        runWaiters.removeAll()
        await withCheckedContinuation { continuation in
            runReleaseWaiters.append(continuation)
        }
    }

    func waitForLifecycleReleaseIfNeeded(_ isLifecycleFailure: Bool) async {
        guard isLifecycleFailure, shouldBlockSecondLifecycle, runCount == 2, !secondLifecycleReleased else { return }
        await withCheckedContinuation { continuation in
            secondLifecycleWaiters.append(continuation)
        }
    }

    func waitUntilRunStarted() async {
        guard shouldBlockRun || shouldBlockFirstRun else { return }
        guard runStarted else {
            await withCheckedContinuation { continuation in
                runWaiters.append(continuation)
            }
            return
        }
    }

    func waitUntilShutdownFinished() async {
        guard !shutdownFinished else { return }
        await withCheckedContinuation { continuation in
            shutdownWaiters.append(continuation)
        }
    }

    func recordFirstShutdownStarted() {
        firstShutdownStarted = true
        firstShutdownWaiters.forEach { $0.resume() }
        firstShutdownWaiters.removeAll()
    }

    func recordShutdownStarted(_ factoryNumber: Int) {
        if factoryNumber == 1, shouldBlockFirstShutdown {
            recordFirstShutdownStarted()
        } else if factoryNumber == 2, shouldBlockSecondShutdown {
            secondShutdownStarted = true
            secondShutdownWaiters.forEach { $0.resume() }
            secondShutdownWaiters.removeAll()
        }
    }

    func waitUntilFirstShutdownStarted() async {
        guard !firstShutdownStarted else { return }
        await withCheckedContinuation { continuation in
            firstShutdownWaiters.append(continuation)
        }
    }

    func waitUntilSecondShutdownStarted() async {
        guard !secondShutdownStarted else { return }
        await withCheckedContinuation { continuation in
            secondShutdownWaiters.append(continuation)
        }
    }

    func recordFirstCancelStarted() {
        firstCancelStarted = true
        firstCancelWaiters.forEach { $0.resume() }
        firstCancelWaiters.removeAll()
    }

    func waitUntilFirstCancelStarted() async {
        guard !firstCancelStarted else { return }
        await withCheckedContinuation { continuation in
            firstCancelWaiters.append(continuation)
        }
    }

    func releaseRun() {
        runReleased = true
        runReleaseWaiters.forEach { $0.resume() }
        runReleaseWaiters.removeAll()
    }

    func releaseSecondLifecycle() {
        secondLifecycleReleased = true
        secondLifecycleWaiters.forEach { $0.resume() }
        secondLifecycleWaiters.removeAll()
    }

    func waitForFirstShutdownReleaseIfNeeded(_ factoryNumber: Int) async {
        guard shouldBlockFirstShutdown, factoryNumber == 1, !firstShutdownReleased else { return }
        await withCheckedContinuation { continuation in
            firstShutdownReleaseWaiters.append(continuation)
        }
    }

    func releaseFirstShutdown() {
        firstShutdownReleased = true
        firstShutdownReleaseWaiters.forEach { $0.resume() }
        firstShutdownReleaseWaiters.removeAll()
    }

    func releaseFirstCancel() {
        firstCancelReleased = true
        firstCancelReleaseWaiters.forEach { $0.resume() }
        firstCancelReleaseWaiters.removeAll()
    }

    func releaseSecondShutdown() {
        secondShutdownReleased = true
        secondShutdownReleaseWaiters.forEach { $0.resume() }
        secondShutdownReleaseWaiters.removeAll()
    }

    func waitForShutdownReleaseIfNeeded(_ factoryNumber: Int) async {
        if factoryNumber == 1 {
            await waitForFirstShutdownReleaseIfNeeded(factoryNumber)
        } else if factoryNumber == 2, shouldBlockSecondShutdown, !secondShutdownReleased {
            await withCheckedContinuation { continuation in
                secondShutdownReleaseWaiters.append(continuation)
            }
        }
    }

    func waitForFirstCancelReleaseIfNeeded() async {
        guard shouldBlockFirstCancel, !firstCancelReleased else { return }
        await withCheckedContinuation { continuation in
            firstCancelReleaseWaiters.append(continuation)
        }
    }

    func releaseSecondFactory() {
        secondFactoryReleased = true
        releaseWaiters.forEach { $0.resume() }
        releaseWaiters.removeAll()
    }
}

@MainActor
final class LifecycleFixtureBackend: RuntimeBackend, RuntimeBackendWorkspaceCapability {
    nonisolated var capabilities: RuntimeBackendOptionalSurfaces { .workspace }
    enum Outcome: Sendable, Equatable { case success, lifecycle, ordinary }

    let identity: RuntimeInstanceIdentity
    private var timelines: [RuntimeInstanceTimeline]
    private let probe: LifecycleBackendProbe
    private var outcomes: [Outcome]
    private let factoryNumber: Int
    private let throwsFromOperatedTimelines: Bool

    init(
        runtimeInstance: NodeManifest.RuntimeInstance,
        timelines: [NodeManifest.Timeline],
        probe: LifecycleBackendProbe,
        outcome: Outcome,
        outcomes: [Outcome] = [],
        factoryNumber: Int = 1,
        throwsFromOperatedTimelines: Bool = false
    ) {
        let now = Date()
        identity = .init(
            id: runtimeInstance.id,
            name: runtimeInstance.name,
            description: runtimeInstance.description,
            privateTimelineID: runtimeInstance.defaultTimelineID,
            primaryWorkspaceID: nil,
            lastActiveAt: now,
            createdAt: now,
            updatedAt: now,
            capabilities: .init(backendKind: "lifecycle-fixture")
        )
        self.timelines = timelines.map {
            .init(id: $0.id, title: $0.title, attachedWorkspaceIDs: $0.attachments.map(\.workspaceID), runtimeInstanceID: runtimeInstance.id, isArchived: false, isPrivate: false, createdAt: now, updatedAt: now)
        }
        self.probe = probe
        self.outcomes = outcomes.isEmpty ? [outcome] : outcomes
        self.factoryNumber = factoryNumber
        self.throwsFromOperatedTimelines = throwsFromOperatedTimelines
    }

    func validateConfiguration() throws {}
    func operatedTimelines() async throws -> [RuntimeInstanceTimeline] {
        if throwsFromOperatedTimelines { throw InjectedLifecycleFailure() }
        // A test can hold an attach here, after the backend has it and before it is committed.
        await probe.beginBlockedOperation("project")
        await probe.waitForBlockedOperationRelease("project")
        return timelines
    }
    func createTimeline(id: UUID, title: String) async throws -> RuntimeInstanceTimeline {
        await probe.recordCreatedTimeline(id)
        await probe.beginBlockedOperation("create")
        await probe.waitForBlockedOperationRelease("create")
        let now = Date()
        let timeline = RuntimeInstanceTimeline(
            id: id,
            title: title,
            attachedWorkspaceIDs: [],
            runtimeInstanceID: identity.id,
            isArchived: false,
            isPrivate: false,
            createdAt: now,
            updatedAt: now
        )
        timelines.append(timeline)
        return timeline
    }
    func removeTimeline(id: UUID) async { timelines.removeAll { $0.id == id } }
    func renameTimeline(id: UUID, title: String) async throws -> RuntimeInstanceTimeline {
        await probe.recordRename()
        await probe.beginBlockedOperation("rename")
        await probe.waitForBlockedOperationRelease("rename")
        if probe.shouldFailRename {
            throw RuntimeBackendError.lifecycleUnusable(.init(code: "timelineLifecycle", message: "timeline backend failed"))
        }
        guard let index = timelines.firstIndex(where: { $0.id == id }) else { throw NodeRuntimeError.missingTimeline(id) }
        let old = timelines[index]
        let renamed = RuntimeInstanceTimeline(
            id: old.id,
            title: title,
            attachedWorkspaceIDs: old.attachedWorkspaceIDs,
            runtimeInstanceID: old.runtimeInstanceID,
            isArchived: old.isArchived,
            isPrivate: old.isPrivate,
            createdAt: old.createdAt,
            updatedAt: Date()
        )
        timelines[index] = renamed
        return renamed
    }

    func attachWorkspace(_ reference: BackendWorkspaceReference, to timelineID: UUID) async throws {
        await probe.recordWorkspaceAttach()
        await probe.beginBlockedOperation("attach")
        await probe.waitForBlockedOperationRelease("attach")
        if probe.shouldFailWorkspaceAttach {
            throw RuntimeBackendError.lifecycleUnusable(.init(code: "workspaceLifecycle", message: "workspace backend failed"))
        }
        guard let index = timelines.firstIndex(where: { $0.id == timelineID }) else {
            throw NodeRuntimeError.missingTimeline(timelineID)
        }
        let old = timelines[index]
        let workspaceIDs = old.attachedWorkspaceIDs.contains(reference.id)
            ? old.attachedWorkspaceIDs
            : old.attachedWorkspaceIDs + [reference.id]
        timelines[index] = RuntimeInstanceTimeline(
            id: old.id,
            title: old.title,
            attachedWorkspaceIDs: workspaceIDs,
            runtimeInstanceID: old.runtimeInstanceID,
            isArchived: old.isArchived,
            isPrivate: old.isPrivate,
            createdAt: old.createdAt,
            updatedAt: Date()
        )
    }

    func detachWorkspace(_ workspaceID: UUID, from timelineID: UUID) async throws {
        await probe.beginBlockedOperation("detach")
        await probe.waitForBlockedOperationRelease("detach")
        guard let index = timelines.firstIndex(where: { $0.id == timelineID }) else {
            throw NodeRuntimeError.missingTimeline(timelineID)
        }
        let old = timelines[index]
        timelines[index] = RuntimeInstanceTimeline(
            id: old.id,
            title: old.title,
            attachedWorkspaceIDs: old.attachedWorkspaceIDs.filter { $0 != workspaceID },
            runtimeInstanceID: old.runtimeInstanceID,
            isArchived: old.isArchived,
            isPrivate: old.isPrivate,
            createdAt: old.createdAt,
            updatedAt: Date()
        )
    }

    func enabledToolIDs(for _: UUID) async -> [String] { [] }

    func runTurn(_ request: RuntimeBackendTurnRequest, updates _: any RuntimeBackendUpdateSink) async throws -> String {
        await probe.recordRun()
        let outcome = outcomes.isEmpty ? .success : outcomes.removeFirst()
        await probe.waitForRunReleaseIfNeeded()
        await probe.waitForLifecycleReleaseIfNeeded(outcome == .lifecycle)
        switch outcome {
        case .success: return "ok: \(request.message)"
        case .lifecycle: throw RuntimeBackendError.lifecycleUnusable(.init(message: "backend lifecycle failed"))
        case .ordinary: throw RuntimeBackendError.terminal(.init(code: "ordinaryFailure", message: "ordinary failure"))
        }
    }

    func cancel() async {
        if factoryNumber == 1, probe.shouldBlockFirstCancel {
            await probe.recordFirstCancelStarted()
            await probe.waitForFirstCancelReleaseIfNeeded()
        }
    }

    func shutdown() async {
        await probe.recordShutdown()
        await probe.recordShutdownStarted(factoryNumber)
        await probe.waitForShutdownReleaseIfNeeded(factoryNumber)
    }
}

@MainActor
final class SuspendedWorkspaceResolutionDiscovery: WorkspaceResolutionDiscovery {
    private let workspaceID: UUID
    private let providerID: String
    private let uri: String
    private let gate: WorkspaceResolutionGate
    private var toolsComplete = false

    init(workspaceID: UUID, providerID: String, uri: String, gate: WorkspaceResolutionGate) {
        self.workspaceID = workspaceID
        self.providerID = providerID
        self.uri = uri
        self.gate = gate
    }

    func discover(timeout _: Duration) async {}
    func discoverForResolution(workspaceID _: UUID, deadline _: ContinuousClock.Instant) async {}
    func objects() async -> [NetworkCatalogEntry] { [] }
    func attachmentStatus(id _: UUID) async -> WorkspaceAttachmentStatus { .available(providerID: providerID, uri: uri) }
    func queryTools(workspaceID _: UUID, timeout _: Duration) async {}

    func queryToolsForResolution(
        workspaceID _: UUID,
        providerID _: String,
        deadline _: ContinuousClock.Instant
    ) async -> Bool {
        await gate.suspendToolQuery()
        toolsComplete = true
        return true
    }

    func descriptor(workspaceID _: UUID, providerID _: String) async -> NetworkWorkspaceDescriptor? {
        NetworkWorkspaceDescriptor(
            id: workspaceID,
            uri: uri,
            isAvailable: true,
            tools: [GnosticWorkspaceTool(definition: GnosticWorkspaceToolDefinition(
                id: "search",
                name: "Search",
                description: "Search the peer Workspace.",
                parametersSchema: [:],
                requiresPermission: false
            ))],
            toolsComplete: toolsComplete
        )
    }
}

@MainActor
final class WarmAmbiguousWorkspaceResolutionDiscovery: WorkspaceResolutionDiscovery {
    private let workspaceID: UUID
    private let providerID: String
    private let uri: String
    private var status: WorkspaceAttachmentStatus
    private(set) var didDiscover = false

    init(workspaceID: UUID, providerID: String, uri: String) {
        self.workspaceID = workspaceID
        self.providerID = providerID
        self.uri = uri
        status = .available(providerID: providerID, uri: uri)
    }

    func discover(timeout _: Duration) async {}

    func discoverForResolution(workspaceID _: UUID, deadline _: ContinuousClock.Instant) async {
        didDiscover = true
        status = .ambiguous
    }

    func objects() async -> [NetworkCatalogEntry] { [] }
    func attachmentStatus(id _: UUID) async -> WorkspaceAttachmentStatus { status }
    func queryTools(workspaceID _: UUID, timeout _: Duration) async {}

    func queryToolsForResolution(
        workspaceID _: UUID,
        providerID _: String,
        deadline _: ContinuousClock.Instant
    ) async -> Bool { false }

    func descriptor(workspaceID _: UUID, providerID _: String) async -> NetworkWorkspaceDescriptor? {
        NetworkWorkspaceDescriptor(id: workspaceID, uri: uri, isAvailable: true, tools: [], toolsComplete: true)
    }
}

/// Reports an available Workspace, and then a final descriptor that says
/// otherwise, as when a provider readvertises between the two reads.
@MainActor
final class StatusChangingWorkspaceDiscovery: WorkspaceDiscovery {
    private let workspaceID: UUID
    private let uri: String
    private let finalStatus: GnosticWorkspaceEffectiveStatus
    private let registry: NodeRegistry
    /// What the registry had recorded each time the descriptor was read.
    private(set) var recordedAtDescriptorRead: [NodeRegistry.WorkspaceEffectiveStatus?] = []

    init(workspaceID: UUID, uri: String, finalStatus: GnosticWorkspaceEffectiveStatus, registry: NodeRegistry) {
        self.workspaceID = workspaceID
        self.uri = uri
        self.finalStatus = finalStatus
        self.registry = registry
    }

    func discover(timeout _: Duration) async {}
    func objects() async -> [NetworkCatalogEntry] { [] }
    func attachmentStatus(id _: UUID) async -> WorkspaceAttachmentStatus { .available(providerID: "peer", uri: uri) }
    func queryTools(workspaceID _: UUID, timeout _: Duration) async {}

    func descriptor(workspaceID _: UUID, providerID _: String) async -> NetworkWorkspaceDescriptor? {
        recordedAtDescriptorRead.append(await registry.effectiveWorkspaceStatus(id: workspaceID))
        return NetworkWorkspaceDescriptor(
            id: workspaceID, uri: uri, isAvailable: false, effectiveStatus: finalStatus, tools: [], toolsComplete: true
        )
    }
}

actor WorkspaceResolutionGate {
    private var started = false
    private var released = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    func suspendToolQuery() async {
        started = true
        let waiters = startWaiters
        startWaiters.removeAll()
        waiters.forEach { $0.resume() }
        if released { return }
        await withCheckedContinuation { releaseWaiter = $0 }
    }

    func waitUntilQueryStarts() async {
        if started { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func releaseQuery() {
        released = true
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}

/// Keeps the services a test backend factory received from the real assembly.
@MainActor
final class ServicesCapture {
    var services: RuntimeBackendServices?
}
