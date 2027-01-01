// Disposable experiment for phynics/axoloty#1384. Not for merge.

@testable import Axoloty
import AxolotyProtocol
import AxolotyWire
import Foundation
@testable import GnosticCore
import GnosticProtocol
import Synchronization
import Testing

/// Virtual time with any number of sleepers.
final class TrialTime: Sendable {
    private struct State {
        var now: UInt64 = 1_000_000
        var nextID = 0
        var sleepers: [Int: (deadline: UInt64, wake: CheckedContinuation<Void, Never>)] = [:]
        var activity = 0
    }
    private let state = Mutex(State())
    var now: UInt64 { state.withLock { $0.now } }
    var activity: Int { state.withLock { $0.activity } }
    var sleeperCount: Int { state.withLock { $0.sleepers.count } }
    var nextDeadline: UInt64? { state.withLock { $0.sleepers.values.map(\.deadline).min() } }
    func touch() { state.withLock { $0.activity += 1 } }

    func sleep(until deadline: UInt64) async {
        let id = state.withLock { $0.nextID += 1; return $0.nextID }
        await withTaskCancellationHandler {
            await withCheckedContinuation { wake in
                let waits = state.withLock { state in
                    state.activity += 1
                    guard deadline > state.now, !Task.isCancelled else { return false }
                    state.sleepers[id] = (deadline, wake)
                    return true
                }
                if !waits { wake.resume() }
            }
        } onCancel: {
            state.withLock { $0.sleepers.removeValue(forKey: id) }?.wake.resume()
        }
    }

    func advance(to time: UInt64) {
        let due = state.withLock { state in
            state.now = max(state.now, time)
            let ids = state.sleepers.filter { $0.value.deadline <= state.now }.sorted { $0.value.deadline < $1.value.deadline }
            for (id, _) in ids { state.sleepers[id] = nil }
            return ids.map(\.value.wake)
        }
        for wake in due { wake.resume() }
    }
}

/// Records what the runtime sends. The trace supplies all input.
final class TrialTransport: AxolotyRuntimeTransport {
    struct Callbacks: Sendable {
        var failed: (@Sendable (RuntimeTransportFailure) -> Void)?
        var recovered: (@Sendable () -> Void)?
    }
    let capabilities: RuntimeTransportCapabilities = [.recoveryNotifications]
    let wireProfile = WireProfile.axoloty1CBOR
    let maximumPayloadBytes = GnosticWirePayload.maximumBytes
    private let callbacks = Mutex(Callbacks())
    let discovers = Mutex<[UUID16]>([])

    func start(receive _: @escaping @Sendable (RuntimeInboundFrame) -> Void, lastWill _: RuntimeTransportLastWill?) async throws(AxolotyError) {}
    func setFailureHandler(_ handler: @escaping @Sendable (RuntimeTransportFailure) -> Void) async { callbacks.withLock { $0.failed = handler } }
    func setRecoveryHandler(_ handler: @escaping @Sendable () -> Void) async { callbacks.withLock { $0.recovered = handler } }
    func stop() async {}
    func perform(_ effect: RuntimeTransportEffect) async throws(AxolotyError) {
        guard case let .publish(message) = effect else { return }
        let parts = message.route.split(separator: "/")
        if parts.contains(where: { $0.hasPrefix("DSC") }), let id = parts.last.flatMap({ UUID16(parsing: String($0)) }) {
            discovers.withLock { $0.append(id) }
        }
    }
    func fail() { callbacks.withLock { $0.failed }?(.init(code: .brokerUnavailable, detail: "trace")) }
    func recover() { callbacks.withLock { $0.recovered }?() }
}

struct TrialObject: Hashable, Sendable {
    let source: UUID, id: UUID
    var type = GnosticObjectType.timeline
    /// The first refresh. Later ones follow every 10 seconds.
    var refresh: UInt64 = 5_010
    /// Delays the first advertisement.
    var delay: UInt64 = 0
}

struct TrialPeer: Sendable {
    var objects: [TrialObject]
    var joinsAt: UInt64 = 0
    /// No frame leaves the peer from this time on.
    var lostAt: UInt64 = .max
    var answers = true
}

enum TrialArm: String, CaseIterable, Sendable {
    case released
    /// The released adapter without Gnostic's full-table sample.
    case releasedNoSample
#if ORDERED_READER
    case reader
    /// The reader with one loop and a timed read instead of a second task.
    case readerTimed
#endif

    var usesReader: Bool {
#if ORDERED_READER
        self == .reader || self == .readerTimed
#else
        false
#endif
    }

    /// `TRIAL_ARMS=reader,released` limits a run.
    static let selected: [TrialArm] = {
        guard let names = ProcessInfo.processInfo.environment["TRIAL_ARMS"], !names.isEmpty else { return allCases }
        return names.split(separator: ",").map { name in
            guard let arm = TrialArm(rawValue: String(name)) else { fatalError("unknown arm \(name)") }
            return arm
        }
    }()
}

@MainActor
final class Trial {
    typealias Step = @MainActor (Trial) async throws -> Void

    let time = TrialTime()
    let transport = TrialTransport()
    let catalog = NetworkCatalog()
    let manager: CommunicationManager
    let arm: TrialArm
    let start: UInt64
    var peers: [TrialPeer] = []
    /// Time between two answers to one Discover. Zero sends them back to back.
    var answerSpacing: UInt64 = 0
    private var queue: [(at: UInt64, order: Int, step: Step)] = []
    private var order = 0
    private var subscription: GnosticSubscription?
    private var seenDiscovers = 0
    private var rows: Set<TrialKey> = []
    private var changeCount = 0
    private var changeTask: Task<Void, Never>?
    private let changes = Mutex(0)
    private(set) var log: [(at: Int, shown: Bool, key: TrialKey)] = []
    private(set) var frames = 0
    private(set) var peakTasksSleeping = 0
    /// Runs instead of the peers' normal answers.
    var onDiscover: (@MainActor (Trial, UUID16) -> Void)?
#if ORDERED_READER
    var feed: OrderedCatalogueFeed?
    var options = OrderedCatalogueFeed.Options()
#endif

    struct TrialKey: Hashable { let source: String, id: UUID }

    init(_ arm: TrialArm, slots: Int = 256) throws {
        self.arm = arm
        let time = time, transport = transport
        TrialHooks.active.withLock {
            $0 = TrialHooks(nowMS: { time.now }, sleepUntilMS: { await time.sleep(until: $0) }, samplesTable: arm != .releasedNoSample) { definition, transport in
                AxolotyRuntime(definition: definition, transport: transport, presence: RuntimePresenceEnvironment(
                    clock: RuntimePresenceClock(nowMS: { time.now }, sleepUntilMS: { await time.sleep(until: $0) }), ownerEpoch: 7
                ))
            }
        }
        manager = try CommunicationManager(
            identity: Identity(name: "observer"), namespace: "trial", zenohObjectCapacity: slots
        ) { transport }
        start = time.now + 25
    }

    var elapsed: Int { Int(time.now) - Int(start) }

    func at(_ ms: UInt64, _ step: @escaping Step) {
        order += 1
        queue.append((start + ms, order, step))
    }

    // MARK: Trace frames

    func send(_ capability: ProtocolCapability, from source: UUID, _ envelope: [String: Any], correlation: UUID16? = nil) async throws {
        let family: RuntimeEventFamily = capability == .advertise ? .advertise : capability == .resolve ? .resolve : .deadvertise
        let route = try CoatyRoute.route(
            for: ProtocolRoutingKey(capability: capability, sourceID: UUID16(bytes: source.uuid), correlationID: correlation),
            namespace: "trial", eventTypeFilter: capability == .advertise ? Array("CoatyObject".utf8) : nil, profile: .axoloty1CBOR
        )
        frames += 1
        let frame = RuntimeInboundFrame.profile(
            route: route, payload: try manager.codec.encode(envelope, family: family), nowMS: UInt32(truncatingIfNeeded: time.now)
        )
        if held != nil { held?.append(frame); return }
        let receipt = await manager.runtime.receive(frame)
        if receipt != .accepted { refused["\(capability) \(receipt)", default: 0] += 1 }
    }
    private var held: [RuntimeInboundFrame]?

    /// Delivers all frames of `body` while the main actor, and so every
    /// catalogue feed, is blocked.
    func stalled(_ body: () async throws -> Void) async throws {
        held = []
        try await body()
        let frames = held ?? [], runtime = manager.runtime
        held = nil
        let sent = DispatchSemaphore(value: 0)
        Task.detached {
            for frame in frames { _ = await runtime.receive(frame) }
            try? await Task.sleep(for: .milliseconds(5))
            sent.signal()
        }
        Self.block(until: sent)
    }
    private nonisolated static func block(until sent: DispatchSemaphore) { sent.wait() }
    private(set) var refused: [String: Int] = [:]

    static func body(_ object: TrialObject, revision: Int = 1) -> [String: Any] {
        var body: [String: Any] = [
            "objectId": object.id.uuidString.lowercased(), "coreType": "CoatyObject", "objectType": object.type,
            "name": "revision \(revision)", "protocolMajor": 3,
        ]
        if object.type == GnosticObjectType.workspace { body["uri"] = "workspace://trial" }
        return body
    }

    func advertise(_ object: TrialObject, revision: Int = 1) async throws {
        try await send(.advertise, from: object.source, [
            "object": Self.body(object, revision: revision), "leaseMs": 45_000, "ownerEpoch": revision,
        ])
    }
    func withdraw(_ ids: [UUID], from source: UUID) async throws {
        try await send(.deadvertise, from: source, ["objectIds": ids.map { $0.uuidString.lowercased() }])
    }
    func answer(_ object: TrialObject, to correlation: UUID16, revision: Int = 1) async throws {
        try await send(.resolve, from: object.source, ["object": Self.body(object, revision: revision)], correlation: correlation)
    }
    func advertiseLocal() {
        manager.publishAdvertise(CoatyObject(coreType: .coatyObject, objectType: "trial.Local", objectId: .init(), name: "local"))
    }

    // MARK: Run

    func attach() async throws {
#if ORDERED_READER
        if arm.usesReader {
            options.readsWithDeadline = arm == .readerTimed
            let feed = OrderedCatalogueFeed(catalog: catalog, manager: manager, options: options)
            feed.start()
            self.feed = feed
            return
        }
#endif
        let subscription = GnosticSubscription(catalog: catalog, communicationManager: manager)
        try await subscription.start()
        self.subscription = subscription
    }

    /// - Parameter attachAt: When the catalogue starts to listen. `nil` is
    ///   before the first frame.
    func run(until end: UInt64, attachAt: UInt64? = nil) async throws {
        let stream = await catalog.changes()
        changeTask = Task.detached { [weak self] in
            for await _ in stream { self?.changes.withLock { $0 += 1 }; self?.time.touch() }
        }
        for peer in peers {
            for object in peer.objects {
                if peer.joinsAt < peer.lostAt { at(peer.joinsAt + object.delay) { try await $0.advertise(object) } }
                var next = peer.joinsAt + object.refresh
                while next < min(peer.lostAt, end) {
                    at(next) { try await $0.advertise(object) }
                    next += 10_000
                }
            }
        }
        try await manager.startAndWaitUntilReady()
        if let attachAt { at(attachAt) { try await $0.attach() } } else { try await attach() }
        await settle()
        while true {
            queue.sort { ($0.at, $0.order) < ($1.at, $1.order) }
            let next = min(queue.first?.at ?? .max, time.nextDeadline ?? .max, start + end)
            time.advance(to: next)
            while let first = queue.first, first.at <= time.now {
                queue.removeFirst()
                try await first.step(self)
            }
            await settle()
            await sample()
            if time.now >= start + end { break }
        }
    }

    /// A poll takes 300 real microseconds or more. Raise `TRIAL_QUIET_POLLS`
    /// on a busy host, when a sample could be taken before all work is done.
    private static let quietPolls = ProcessInfo.processInfo.environment["TRIAL_QUIET_POLLS"].flatMap(Int.init) ?? 3

    /// Waits until no task makes progress at this virtual time.
    func settle() async {
        var quiet = 0, last = -1
        while quiet < Self.quietPolls {
            try? await Task.sleep(for: .microseconds(300))
            serveDiscovers()
#if ORDERED_READER
            let applied = feed?.applied ?? 0
#else
            let applied = 0
#endif
            let now = time.activity + changes.withLock { $0 } + applied
            quiet = now == last ? quiet + 1 : 0
            last = now
        }
        peakTasksSleeping = max(peakTasksSleeping, time.sleeperCount)
    }

    /// The manager polls its connection state in real time.
    func settleConnection() async {
        let deadline = ContinuousClock.now + .milliseconds(500)
        while ContinuousClock.now < deadline { await settle() }
    }

    private func serveDiscovers() {
        let all = transport.discovers.withLock { $0 }
        while seenDiscovers < all.count {
            let id = all[seenDiscovers]
            seenDiscovers += 1
            time.touch()
            if let onDiscover { onDiscover(self, id); continue }
            let now = UInt64(max(0, elapsed)) + 20
            if answerSpacing > 0 {
                let answering = peers.filter { $0.answers && $0.joinsAt <= now && now < $0.lostAt }.flatMap(\.objects)
                for (index, object) in answering.enumerated() {
                    at(now + UInt64(index) * answerSpacing) { try await $0.answer(object, to: id) }
                }
                continue
            }
            at(now) { trial in
                for peer in trial.peers where peer.answers && peer.joinsAt <= now && now < peer.lostAt {
                    for object in peer.objects where object.type != "coaty.Identity" { try await trial.answer(object, to: id) }
                }
            }
        }
    }
    var discoverCount: Int { transport.discovers.withLock { $0.count } }

    func sample() async {
        let count = changes.withLock { $0 }
        guard count != changeCount else { return }
        changeCount = count
        let current = Set(await catalog.networkObjects(includeIncompatible: true).map { TrialKey(source: $0.providerID, id: $0.objectID) })
        for key in rows.subtracting(current) { log.append((elapsed, false, key)) }
        for key in current.subtracting(rows) { log.append((elapsed, true, key)) }
        rows = current
    }

    func stop() async {
#if ORDERED_READER
        await feed?.stop()
#endif
        await subscription?.stopAndWait()
        await manager.stopAndWait()
        changeTask?.cancel()
        TrialHooks.active.withLock { $0 = nil }
    }

    // MARK: Results

    /// `shown@20 hidden@45975 ...` for one object.
    func history(_ object: TrialObject) -> String {
        let mine = log.filter { $0.key.id == object.id && $0.key.source == object.source.uuidString.lowercased() }
        return mine.isEmpty ? "never shown" : mine.map { "\($0.shown ? "shown" : "hidden")@\($0.at)" }.joined(separator: " ")
    }
    private func events(_ object: TrialObject) -> [(at: Int, shown: Bool)] {
        log.filter { $0.key.id == object.id && $0.key.source == object.source.uuidString.lowercased() }.map { ($0.at, $0.shown) }
    }
    func hides(_ object: TrialObject) -> [Int] { events(object).filter { !$0.shown }.map(\.at) }
    func shows(_ object: TrialObject) -> [Int] { events(object).filter(\.shown).map(\.at) }
    /// The reader never had to start again. True for the released adapter.
    var hadNoReset: Bool {
#if ORDERED_READER
        (feed?.attachments ?? 1) == 1 && (feed?.gaps.isEmpty ?? true)
#else
        true
#endif
    }
    func isShown(_ object: TrialObject) -> Bool { rows.contains(TrialKey(source: object.source.uuidString.lowercased(), id: object.id)) }
    var shownCount: Int { rows.count }

    var cost: String {
        var text = "discovers=\(discoverCount) frames=\(frames) refused=\(refused)"
#if ORDERED_READER
        if let feed { text += " attachments=\(feed.attachments) gaps=\(Dictionary(grouping: feed.gaps) { "\($0)" }.mapValues(\.count)) peakKeys=\(feed.peakEvidence) refusedRounds=\(feed.refusedRounds)" }
#endif
        return text
    }
}

func trialUUID(_ group: Int, _ index: Int) -> UUID {
    UUID(uuidString: String(format: "%08x-1111-4111-8111-%012x", group, index))!
}

/// Prints one line of evidence. `passed` applies the expected result of
/// phynics/axoloty#1384; the test itself passes when the trace completes.
func report(_ name: String, _ arm: TrialArm, _ passed: Bool, _ text: String) {
    print("TRIAL | \(passed ? "PASS" : "FAIL") | \(name) | \(arm.rawValue) | \(text)")
}
