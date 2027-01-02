// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import Foundation
import GnosticProtocol

/// Owns bounded Axoloty advertisement subscriptions for Gnostic object types.
@MainActor
public final class GnosticSubscription {
    /// The exact object types observed by this subscription.
    public static let objectTypes = [
        GnosticObjectType.runtimeInstance,
        GnosticObjectType.timeline,
        GnosticObjectType.workspace,
    ]

    private let catalog: NetworkCatalog
    private let observe: @MainActor @Sendable (String) async throws -> AsyncStream<AdvertiseEventSnapshot>
    private let observeDeadvertise: @MainActor @Sendable () async -> AsyncStream<DeadvertiseEventSnapshot>
    private var communicationManager: CommunicationManager?
    /// Set before ``start()``: the transport states to follow in place of a new
    /// observation, and the call after each was handled. A loss is then handled,
    /// so the catalog is cleared, before `handled` hears of it.
    package var transportFollower: (
        states: AsyncStream<CommunicationState>, handled: @MainActor @Sendable (CommunicationState) -> Void
    )?
    private var scope: RuntimeEffectScope

    private enum LifecycleState {
        case stopped
        case starting
        case running
        case stopping
    }

    private var lifecycleState = LifecycleState.stopped
    private var lifecycleGeneration: UInt64 = 0
    private var startTask: Task<Void, Error>?
    private var stopTask: Task<Void, Never>?
    private var handles: [RuntimeEffectHandle] = []

    /// Creates a subscription owner using a scoped Axoloty observation operation.
    public init(
        catalog: NetworkCatalog,
        observe: @escaping @MainActor @Sendable (String) async throws -> AsyncStream<AdvertiseEventSnapshot>,
        observeDeadvertise: @escaping @MainActor @Sendable () async -> AsyncStream<DeadvertiseEventSnapshot>
    ) {
        self.catalog = catalog
        self.observe = observe
        self.observeDeadvertise = observeDeadvertise
        scope = try! RuntimeEffectScope(name: "gnostic-subscription")
    }

    /// Creates a subscription owner backed by an Axoloty communication manager.
    public convenience init(catalog: NetworkCatalog, communicationManager: CommunicationManager) {
        self.init(catalog: catalog, observe: { objectType in
            try await communicationManager.observeAdvertiseStream(withObjectType: objectType)
        }, observeDeadvertise: {
            await communicationManager.observeDeadvertiseStream()
        })
        self.communicationManager = communicationManager
    }

    /// Starts one scoped subscription for each canonical Gnostic object type.
    public func start() async throws {
        switch lifecycleState {
        case .running:
            return
        case .starting:
            if let startTask { try await awaitStart(startTask) }
            return
        case .stopping:
            if let stopTask { await stopTask.value }
            try await start()
            return
        case .stopped:
            // A finished stop clears `stopTask` and `lifecycleState` in the
            // same isolated step, so `.stopped` never carries a pending stop.
            break
        }

        lifecycleState = .starting
        lifecycleGeneration &+= 1
        let generation = lifecycleGeneration
        let task = Task { @MainActor [self] in
            do {
                let acquired = try await self.performStart(in: self.scope)
                guard self.lifecycleState == .starting,
                      self.lifecycleGeneration == generation else {
                    for handle in acquired { _ = await handle.dispose() }
                    throw NodeRuntimeError.notRunning
                }
                self.handles = acquired
                self.lifecycleState = .running
            } catch {
                if self.lifecycleState == .starting,
                   self.lifecycleGeneration == generation {
                    self.lifecycleState = .stopped
                }
                throw error
            }
        }
        startTask = task
        // Only the originating caller forwards cancellation: a caller that
        // joined an in-flight start from the `.starting` branch must not
        // cancel work it did not initiate.
        try await withTaskCancellationHandler {
            try await awaitStart(task)
        } onCancel: {
            task.cancel()
        }
    }

    private func awaitStart(_ task: Task<Void, Error>) async throws {
        do {
            try await task.value
        } catch let error as RuntimeEffectScopeError {
            switch error {
            case .acquisitionClosed, .registrationRejected:
                throw NodeRuntimeError.notRunning
            case .invalidName, .invalidLabel, .invalidAdoption:
                throw error
            }
        }
    }

    private func performStart(in scope: RuntimeEffectScope) async throws -> [RuntimeEffectHandle] {
        let observe = self.observe
        let observeDeadvertise = self.observeDeadvertise
        let catalog = self.catalog
        let objectTypes = Self.objectTypes
        let communicationManager = self.communicationManager
        let usesZenoh = communicationManager?.usesZenoh == true
        let follower = transportFollower
        return try await scope.withAcquisition { [self] owner in
            var acquired: [RuntimeEffectHandle] = []
            if let communicationManager {
                let changes = await communicationManager.observePresenceStream()
                acquired.append(try await owner.task(label: "observe-presence") {
                    for await change in changes {
                        switch change {
                        case let .advertised(event, receivedAt):
                            guard objectTypes.contains(event.object.objectType) else { continue }
                            if usesZenoh {
                                await catalog.ingestLeasedAdvertisement(event, receivedAt: receivedAt)
                            } else {
                                await catalog.ingest(event)
                            }
                        case let .withdrawn(event):
                            await catalog.ingest(event)
                        case let .expired(event, renewed):
                            await catalog.ingestLeaseExpiry(event, preserving: renewed)
                        }
                    }
                })
            } else {
                let runtimeInstance = try await observe(GnosticObjectType.runtimeInstance)
                acquired.append(try await owner.task(label: "observe-runtime-instance") {
                    for await event in runtimeInstance {
                        await catalog.ingest(event)
                    }
                })

                let timeline = try await observe(GnosticObjectType.timeline)
                acquired.append(try await owner.task(label: "observe-timeline") {
                    for await event in timeline {
                        await catalog.ingest(event)
                    }
                })

                let workspace = try await observe(GnosticObjectType.workspace)
                acquired.append(try await owner.task(label: "observe-workspace") {
                    for await event in workspace {
                        await catalog.ingest(event)
                    }
                })

                let deadvertise = await observeDeadvertise()
                acquired.append(try await owner.task(label: "observe-deadvertise") {
                    for await event in deadvertise { await catalog.ingest(event) }
                })
            }
            if let communicationManager {
                let states: AsyncStream<CommunicationState>
                if let follower { states = follower.states }
                else { states = await communicationManager.observeCommunicationStateStream() }
                acquired.append(try await owner.task(label: "observe-transport-state") { [weak self] in
                    var refresh = usesZenoh ? self?.repeatDiscovery(using: communicationManager) : nil
                    for await state in states {
                        switch state {
                        case .offline:
                            refresh?.cancel()
                            await refresh?.value
                            refresh = nil
                            await catalog.invalidateRemotePresence()
                        case .online:
                            // Never in this loop: the next loss must not wait
                            // for the discovery, and then clear what came after it.
                            if usesZenoh {
                                if refresh == nil { refresh = self?.repeatDiscovery(using: communicationManager) }
                            } else {
                                refresh?.cancel()
                                await refresh?.value
                                refresh = self?.discoverOnce(using: communicationManager)
                            }
                        }
                        await follower?.handled(state)
                    }
                    refresh?.cancel()
                    await refresh?.value
                })
            }
            return acquired
        }
    }

    /// The one discovery after an MQTT reconnect, which the next loss cancels.
    private nonisolated func discoverOnce(using manager: CommunicationManager) -> Task<Void, Never> {
        Task { @MainActor [weak self] in
            await self?.discover(using: manager, timeout: .seconds(3))
        }
    }

    /// A peer may finish recovering after our first Discover. Axoloty does not
    /// deliver the unchanged refresh of an object that it tracks, so retry while
    /// online.
    private nonisolated func repeatDiscovery(using manager: CommunicationManager) -> Task<Void, Never> {
        Task { @MainActor [weak self, catalog] in
            while self != nil, !Task.isCancelled {
                await self?.discover(using: manager, timeout: .seconds(3))
                // Check often: a lost peer must not wait for the next Discover.
                for _ in 0 ..< 7 {
                    let full = await manager.isObjectTableFull()
                    guard !Task.isCancelled else { return }
                    await catalog.expireZenohResolutions(tableFull: full)
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                }
            }
        }
    }

    /// Publishes one active discover request and ingests its correlated
    /// Resolve responses for a bounded window.
    ///
    /// The response stream remains open for the lifetime of the request, so
    /// the deadline task ends collection explicitly. Every response is
    /// retained through the same catalog path as an advertisement.
    public func discover(
        using communicationManager: CommunicationManager,
        timeout: Duration = .seconds(5)
    ) async {
        await discover(
            using: communicationManager,
            deadline: ContinuousClock.now.advanced(by: timeout)
        )
    }

    func discover(
        using communicationManager: CommunicationManager,
        deadline: ContinuousClock.Instant
    ) async {
        let advertisementSnapshot = await catalog.workspaceAdvertisementSnapshot()
        guard let remaining = Self.remaining(until: deadline) else { return }
        let usesZenoh = communicationManager.usesZenoh
        let timeoutMS = usesZenoh
            ? UInt32(clamping: min(remaining.components.seconds, 300) * 1_000
                + remaining.components.attoseconds / 1_000_000_000_000_000 + 1)
            : nil
        let stream = await communicationManager.publishDiscover(
            DiscoverEvent.with(objectTypes: Self.objectTypes), timeoutMS: timeoutMS
        )
        await withTaskGroup(of: Void.self) { group in
            group.addTask { [catalog] in
                for await response in stream {
                    await catalog.ingestResolutionResponse(
                        response, startedAt: advertisementSnapshot, trackZenohPresence: usesZenoh
                    )
                }
                // A refused Discover ends its stream at once. Advertisements
                // can still arrive, so the window stays open.
                try? await Task.sleep(for: remaining)
            }
            group.addTask {
                try? await Task.sleep(for: remaining)
            }
            _ = await group.next()
            group.cancelAll()
        }
    }

    /// Resolves an attachment from a correlated discovery stream. Discovery
    /// has no terminal event, so an available result must use the bounded
    /// collection window to rule out a competing owner. Ambiguity is already
    /// terminal and can return immediately; all other paths honor the shared
    /// deadline and leave its remaining budget for tool pages.
    func discoverForResolution(
        using communicationManager: CommunicationManager,
        workspaceID: UUID,
        deadline: ContinuousClock.Instant
    ) async {
        let advertisementSnapshot = await catalog.workspaceAdvertisementSnapshot()
        let usesZenoh = communicationManager.usesZenoh
        let stream = await communicationManager.publishDiscover(
            DiscoverEvent.with(objectTypes: [GnosticObjectType.workspace])
        )
        guard let remaining = Self.remaining(until: deadline) else { return }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { [catalog] in
                for await response in stream {
                    await catalog.ingestResolutionResponse(
                        response, startedAt: advertisementSnapshot, trackZenohPresence: usesZenoh
                    )
                    if case .ambiguous = await catalog.workspaceAttachmentStatus(id: workspaceID) { return }
                }
                try? await Task.sleep(for: remaining)
            }
            group.addTask {
                try? await Task.sleep(for: remaining)
            }
            _ = await group.next()
            group.cancelAll()
        }
    }

    /// Retrieves one public Workspace tool object per bounded query page.
    /// Querying stops at the owning provider's explicit empty page, at a page
    /// nobody answers within `timeout`, or at the fixed page ceiling; no
    /// response contains an unbounded collection.
    public func queryTools(
        using communicationManager: CommunicationManager,
        workspaceID: UUID,
        timeout: Duration = .seconds(5)
    ) async {
        _ = await queryTools(
            using: communicationManager,
            workspaceID: workspaceID,
            providerID: nil,
            timeout: timeout
        )
    }

    /// Retrieves the complete tool catalog for one resolved provider within
    /// one total deadline. Each page receives only the budget that remains.
    func queryTools(
        using communicationManager: CommunicationManager,
        workspaceID: UUID,
        providerID: String?,
        timeout: Duration
    ) async -> Bool {
        await queryTools(
            using: communicationManager,
            workspaceID: workspaceID,
            providerID: providerID,
            deadline: ContinuousClock.now.advanced(by: timeout)
        )
    }

    func queryTools(
        using communicationManager: CommunicationManager,
        workspaceID: UUID,
        providerID: String?,
        deadline: ContinuousClock.Instant
    ) async -> Bool {
        let generations = await catalog.workspaceToolCatalogGenerations(id: workspaceID)
        for page in 0..<64 {
            guard let remaining = Self.remaining(until: deadline) else { return false }
            let stream = await communicationManager.publishQuery(
                QueryEvent.with(
                    objectTypes: [GnosticObjectType.workspaceTool],
                    objectFilter: GnosticWorkspaceToolQuery.filter(workspaceID: workspaceID, page: page)
                ),
                timeout: remaining
            )
            guard let remaining = Self.remaining(until: deadline) else { return false }
            switch await receiveOne(
                from: stream,
                workspaceID: workspaceID,
                providerID: providerID,
                generations: generations,
                timeout: remaining
            ) {
            case .objects:
                continue
            case let .empty(owner, generation):
                return await catalog.markWorkspaceToolCatalogComplete(
                    id: workspaceID,
                    providerID: owner,
                    generation: generation
                )
            case .stale:
                return false
            case .timedOut:
                return false
            }
        }
        return false
    }

    private enum WorkspaceToolPageResult: Sendable {
        case objects
        case empty(providerID: String, generation: UInt64)
        case stale
        case timedOut
    }

    private func receiveOne(
        from stream: AsyncStream<ResponseEventSnapshot>,
        workspaceID: UUID,
        providerID: String?,
        generations: [String: UInt64],
        timeout: Duration
    ) async -> WorkspaceToolPageResult {
        await withTaskGroup(of: WorkspaceToolPageResult.self) { group in
            group.addTask { [catalog] in
                for await response in stream {
                    guard let sourceID = response.sourceId,
                          let generation = generations[sourceID.lowercased()] else { continue }
                    if let providerID,
                       sourceID.caseInsensitiveCompare(providerID) != .orderedSame { continue }
                    guard await catalog.ingestWorkspaceToolQueryResponse(
                        response,
                        workspaceID: workspaceID,
                        providerID: sourceID,
                        generation: generation
                    ) else { return .stale }
                    let objects = response.objects ?? response.object.map { [$0] } ?? []
                    return objects.isEmpty ? .empty(providerID: sourceID, generation: generation) : .objects
                }
                return .timedOut
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return .timedOut
            }
            let result = await group.next() ?? .timedOut
            group.cancelAll()
            return result
        }
    }

    private static func remaining(until deadline: ContinuousClock.Instant) -> Duration? {
        let remaining = ContinuousClock.now.duration(to: deadline)
        return remaining > .zero ? remaining : nil
    }

    /// Cancels active subscription loops and waits for their scope cleanup,
    /// including the cleanup owned by a start that this stop cancelled, so
    /// no observation effect is live once it returns. The scope itself stays
    /// stable for restart. Concurrent callers join the same stop task. This is
    /// the deterministic ordering boundary for host shutdown; final scope
    /// disposal happens via ``disposeScope()``.
    public func stopAndWait() async {
        switch lifecycleState {
        case .stopped:
            if let stopTask { await stopTask.value }
            return
        case .stopping:
            if let stopTask { await stopTask.value }
            return
        case .starting, .running:
            break
        }

        lifecycleState = .stopping
        lifecycleGeneration &+= 1
        // Capture and clear synchronously: a fenced start that completes
        // after this point disposes its own newly acquired handles instead
        // of publishing them, so there is no double-dispose.
        let pendingStart = startTask
        pendingStart?.cancel()
        let toDispose = handles
        handles = []
        let task = Task { @MainActor [self] in
            // Await the cancelled start before reporting completion: it owns
            // disposal of anything it acquired past the generation fence, so
            // stop only means quiescence once it has settled. An `observe`
            // operation that ignores cancellation holds stop open, which is
            // the same contract violation TerminalTurnObserving documents.
            if let pendingStart { _ = await pendingStart.result }
            for handle in toDispose { _ = await handle.dispose() }
            if self.startTask == pendingStart { self.startTask = nil }
            // Clearing both in one isolated step keeps `.stopped` free of a
            // pending stop task for the `start()` fast path.
            if self.lifecycleState == .stopping {
                self.lifecycleState = .stopped
            }
            self.stopTask = nil
        }
        stopTask = task
        await task.value
    }

    /// Disposes the underlying scope after shutdown. Call only during final
    /// host cleanup; scope is not replaced after this point.
    public func disposeScope() async {
        if let stopTask { await stopTask.value }
        handles = []
        _ = await scope.dispose()
    }

    /// Gives a host scope one structural owner for this subscription's effects.
    /// The scope remains stable across stop/start cycles and is only disposed
    /// during host shutdown via ``disposeScope()``.
    func adopt(into parent: RuntimeEffectScope) async throws {
        _ = try await parent.adopt(scope, label: "subscription")
    }

    /// Returns local, safe ownership diagnostics. This is not a wire or
    /// ``NodeRuntime`` API.
    func effectSnapshot() async -> RuntimeEffectSnapshot {
        await scope.snapshot()
    }
}
