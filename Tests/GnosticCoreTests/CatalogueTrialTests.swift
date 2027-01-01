// Disposable experiment for phynics/axoloty#1384. Not for merge.
// These tests print evidence. They pass when the trace has run, not when the
// catalogue is right: read the TRIAL lines.

import AxolotyWire
import Foundation
@testable import GnosticCore
import GnosticProtocol
import Synchronization
import Testing
#if ORDERED_READER
@_spi(AxolotyExperimental) import Axoloty
#endif

@Suite("catalogueTrial", .serialized)
@MainActor
struct CatalogueTrialTests {
    private let x = TrialObject(source: trialUUID(1, 0), id: trialUUID(1, 1))

    private func with(_ arm: TrialArm, slots: Int = 256, _ body: (Trial) async throws -> Void) async throws {
        let trial = try Trial(arm, slots: slots)
        do { try await body(trial) } catch { await trial.stop(); throw error }
        await trial.stop()
    }

    // MARK: 1. Provider loss

    struct Loss: Sendable, CustomTestStringConvertible {
        var healthy: Bool, late: Bool, fullFromStart: Bool, answers = true
        var testDescription: String {
            "\(healthy ? "healthy" : "lost") attach-\(late ? "after" : "before") \(fullFromStart ? "full-from-start" : "full-at-45015") answers-\(answers)"
        }
    }
    nonisolated static let losses: [Loss] = [true, false].flatMap { answers in
        [true, false].flatMap { full in [false, true].flatMap { late in [true, false].map {
            Loss(healthy: $0, late: late, fullFromStart: full, answers: answers)
        } } }
    }

    /// The G8 histories. X advertises once at 0. The healthy X renews at 5,010,
    /// 15,010 and so on, and the lost X is silent. A local object takes the
    /// slot of X at 45,015.
    @Test(arguments: TrialArm.selected, losses) func case1G8(arm: TrialArm, loss: Loss) async throws {
        try await with(arm, slots: loss.fullFromStart ? 2 : 3) { trial in
            trial.peers = [TrialPeer(objects: [x], lostAt: loss.healthy ? .max : 1, answers: loss.answers)]
            if loss.late, !loss.healthy { trial.peers[0].lostAt = 7_000; trial.peers[0].objects[0].refresh = 60_000 }
            trial.at(45_015) { trial in
                trial.advertiseLocal()
                if !loss.fullFromStart { trial.advertiseLocal() }
            }
            var shownAt55001 = false
            trial.at(55_001) { shownAt55001 = $0.isShown(x) }
            try await trial.run(until: 100_000, attachAt: loss.late ? 3_000 : nil)
            let lostAt = loss.healthy ? "-" : loss.late ? "7000" : "0"
            // Lost: gone by 55,000. Healthy: shown by then and never hidden.
            let passed = loss.healthy ? shownAt55001 && trial.hides(x).isEmpty : !shownAt55001 && !trial.isShown(x)
            report("G8 \(loss)", arm, passed, "lost@\(lostAt) | \(trial.history(x)) | shown at 55001: \(shownAt55001) | \(trial.cost)")
        }
    }

    // MARK: 2. Withdrawals

    enum Withdrawal: String, CaseIterable, Sendable { case provider, providerAndObject, objectOnly, sameTickChange }

    @Test(arguments: TrialArm.selected, Withdrawal.allCases)
    func case2Withdraw(arm: TrialArm, kind: Withdrawal) async throws {
        try await with(arm) { trial in
            let first = TrialObject(source: x.source, id: trialUUID(1, 1))
            let second = TrialObject(source: x.source, id: trialUUID(1, 2), refresh: 5_020)
            let other = TrialObject(source: trialUUID(2, 0), id: trialUUID(1, 1))
            trial.peers = [
                TrialPeer(objects: [first, second], lostAt: [.objectOnly, .sameTickChange].contains(kind) ? .max : 14_000),
                TrialPeer(objects: [other]),
            ]
            if kind == .objectOnly { trial.peers[0].objects = [second]; trial.at(0) { try await $0.advertise(first) } }
            trial.at(14_000) { trial in
                switch kind {
                case .provider: try await trial.withdraw([first.source], from: first.source)
                case .providerAndObject: try await trial.withdraw([first.source, first.id], from: first.source)
                case .objectOnly: try await trial.withdraw([first.id], from: first.source)
                case .sameTickChange:
                    try await trial.withdraw([first.id], from: first.source)
                    try await trial.advertise(first, revision: 2)
                }
            }
            try await trial.run(until: 70_000)
            let goes: [TrialObject] = switch kind {
            case .provider, .providerAndObject: [first, second]
            case .objectOnly: [first]
            case .sameTickChange: []
            }
            let passed = [first, second, other].allSatisfy { object in
                goes.contains(object) ? trial.hides(object).count == 1 && trial.hides(object)[0] <= 14_050 && !trial.isShown(object)
                    : trial.isShown(object) && (kind == .sameTickChange && object == first || trial.hides(object).isEmpty)
            }
            report("withdraw \(kind.rawValue) @14000", arm, passed, "first: \(trial.history(first)) | second: \(trial.history(second)) | other provider: \(trial.history(other)) | \(trial.cost)")
        }
    }

    /// The identity lease runs out while its sibling keeps renewing.
    @Test(arguments: TrialArm.selected) func case2RenewedSibling(arm: TrialArm) async throws {
        try await with(arm) { trial in
            let identity = TrialObject(source: x.source, id: x.source, type: "coaty.Identity")
            trial.peers = [TrialPeer(objects: [x])]
            trial.at(0) { try await $0.advertise(identity) }
            try await trial.run(until: 70_000)
            report("identity lease ends, sibling renews", arm, trial.isShown(x) && trial.hides(x).isEmpty, "\(trial.history(x)) | \(trial.cost)")
        }
    }

#if ORDERED_READER
    /// The reader also asks for the identity type, which carries no catalogue row.
    @Test(arguments: [false, true]) func case2IdentityType(late: Bool) async throws {
        try await with(.reader) { trial in
            trial.options.extraTypes = ["coaty.Identity"]
            let identity = TrialObject(source: x.source, id: x.source, type: "coaty.Identity")
            trial.peers = [TrialPeer(objects: [identity, x], lostAt: 14_000)]
            trial.at(14_000) { try await $0.withdraw([x.source], from: x.source) }
            try await trial.run(until: 70_000, attachAt: late ? 3_000 : nil)
            report("provider withdrawn @14000, identity type added, attach \(late ? "after" : "before")", .reader, !trial.isShown(x) && (trial.hides(x).first ?? .max) <= 14_050, "\(trial.history(x)) | \(trial.cost)")
        }
    }
#endif

    /// Gnostic #1000. The provider withdraws something unseen while a Discover
    /// is open. Its earlier answer arrives afterwards.
    @Test(arguments: TrialArm.selected, [false, true]) func case2UnseenLateResolve(arm: TrialArm, identity: Bool) async throws {
        try await with(arm) { trial in
            let ghost = TrialObject(source: x.source, id: x.id, type: GnosticObjectType.workspace)
            var first = true
            trial.onDiscover = { trial, id in
                guard first else { return }
                first = false
                let now = UInt64(max(0, trial.elapsed))
                trial.at(now + 100) { try await $0.withdraw([identity ? ghost.source : ghost.id], from: ghost.source) }
                trial.at(now + 200) { try await $0.answer(ghost, to: id) }
            }
            try await trial.run(until: 100_000)
            report("#1000 unseen \(identity ? "identity" : "object") withdrawn @100, late Resolve @200", arm, trial.shows(ghost).isEmpty, "\(trial.history(ghost)) | \(trial.cost)")
        }
    }

    // MARK: 3. Reconnect

    /// The connection is away from 20,000 to 25,000. X lives. Y dies at 21,000.
    @Test(arguments: TrialArm.selected) func case3Reconnect(arm: TrialArm) async throws {
        try await with(arm) { trial in
            let y = TrialObject(source: trialUUID(2, 0), id: trialUUID(2, 1))
            let stale = TrialObject(source: trialUUID(3, 0), id: trialUUID(3, 1))
            trial.peers = [TrialPeer(objects: [x]), TrialPeer(objects: [y], lostAt: 21_000)]
            var old: UUID16Box?
            trial.at(19_990) { old = UUID16Box($0.transport.discovers.withLock { $0.last! }) }
            trial.at(20_000) { $0.transport.fail(); await $0.settleConnection() }
            var before = 0, cleared = -1
            trial.at(20_001) { cleared = $0.shownCount; before = $0.discoverCount }
            trial.at(25_000) { $0.transport.recover(); await $0.settleConnection() }
            trial.at(25_010) { try await $0.answer(stale, to: old!.id) }
            var requests = -1
            trial.at(25_030) { requests = $0.discoverCount - before }
            try await trial.run(until: 80_000)
            let passed = cleared == 0 && trial.hides(x).count == 1 && trial.isShown(x) && trial.shows(x).last! <= 25_100
                && trial.shows(y).allSatisfy { $0 < 20_000 } && !trial.isShown(y) && trial.shows(stale).isEmpty
            report("reconnect 20000-25000", arm, passed, "rows right after loss: \(cleared) | alive: \(trial.history(x)) | died while away: \(trial.history(y)) | stale answer: \(trial.history(stale)) | Discovers in the first 30 ms: \(requests) | \(trial.cost)")
        }
    }
    struct UUID16Box { let id: UUID16; init(_ id: UUID16) { self.id = id } }

    // MARK: 4. Pressure

#if ORDERED_READER
    private static let raisedLimits = OrderedCatalogueFeed.Reader.Limits(keys: 512, batches: 512, changes: 1_024, bytes: 8_388_608)
#endif

    struct Pressure: Sendable, CustomTestStringConvertible {
        var burst: Bool, lost: Int, raised = false
        var testDescription: String { "\(burst ? "burst" : "paced") lose-\(lost)\(raised ? " raised-limits" : "")" }
    }
    nonisolated static let pressures: [Pressure] = [
        Pressure(burst: false, lost: 1), Pressure(burst: false, lost: 3), Pressure(burst: false, lost: 3, raised: true),
        Pressure(burst: true, lost: 1), Pressure(burst: true, lost: 1, raised: true),
    ]

    /// One Node announces and answers with all its objects back to back. A
    /// Node on Zenoh may have 32.
    @Test(arguments: [16, 31, 32, 64], [false, true]) func case4OneNode(count: Int, raised: Bool) async throws {
        for arm in TrialArm.selected { try await oneNode(arm, count, raised) }
    }
    private func oneNode(_ arm: TrialArm, _ count: Int, _ raised: Bool) async throws {
        if !arm.usesReader, raised { return }
        try await with(arm) { trial in
#if ORDERED_READER
            if raised { trial.options.limits = Self.raisedLimits }
#endif
            trial.peers = [TrialPeer(objects: (1...count).map { TrialObject(source: trialUUID(10, 0), id: trialUUID(10, $0), refresh: UInt64(5_000 + $0 * 100)) })]
            var counts: [String] = []
            for time: UInt64 in [1_000, 9_900, 19_900, 29_900] { trial.at(time) { counts.append("\($0.shownCount)@\(time)") } }
            try await trial.run(until: 30_000)
            let passed = counts.allSatisfy { $0.hasPrefix("\(count)@") } && !trial.log.contains { !$0.shown } && trial.hadNoReset
            report("one Node, \(count) objects back to back\(raised ? ", raised limits" : "")", arm, passed, "rows \(counts.joined(separator: " ")) | hidden events \(trial.log.count { !$0.shown }) | \(trial.cost)")
        }
    }

    /// 257 objects of nine Nodes against 256 slots, one of them for the
    /// observer. Whole Nodes die at 20,000.
    @Test(arguments: TrialArm.selected, pressures) func case4Objects(arm: TrialArm, pressure: Pressure) async throws {
        try await objects(arm, pressure)
    }
    private func objects(_ arm: TrialArm, _ pressure: Pressure) async throws {
        if !arm.usesReader, pressure.raised { return }
        try await with(arm) { trial in
#if ORDERED_READER
            if pressure.raised { trial.options.limits = Self.raisedLimits }
#endif
            trial.peers = (0..<9).map { peer in
                TrialPeer(objects: (0..<(peer == 8 ? 1 : 32)).map { index in
                    let position = peer * 32 + index
                    return TrialObject(source: trialUUID(10 + peer, 0), id: trialUUID(10 + peer, index + 1),
                                       refresh: UInt64(5_000 + position * 37 % 9_000),
                                       delay: pressure.burst ? 0 : UInt64(position * 5))
                }, lostAt: peer < pressure.lost ? 20_000 : .max)
            }
            let all = trial.peers.flatMap(\.objects)
            trial.answerSpacing = pressure.burst ? 0 : 5
            var counts: [String] = []
            for time: UInt64 in [100, 2_000, 15_000, 19_990] { trial.at(time) { counts.append("\($0.shownCount)@\(time)") } }
            try await trial.run(until: 80_000)
            let dead = Set(trial.peers.filter { $0.lostAt < .max }.flatMap(\.objects))
            let live = all.filter { !dead.contains($0) }
            let deadHidden = dead.map { object in trial.log.last { $0.key.id == object.id && !$0.shown }?.at ?? -1 }
            let falseHides = live.reduce(0) { sum, object in sum + trial.log.count { $0.key.id == object.id && !$0.shown } }
            let firstHide = trial.log.first { entry in !entry.shown && live.contains { $0.id == entry.key.id } }?.at
            let passed = counts.suffix(2).allSatisfy { $0.hasPrefix("257@") } && falseHides == 0 && trial.hadNoReset
                && live.allSatisfy(trial.isShown) && !dead.contains(where: trial.isShown) && deadHidden.max()! <= 20_000 + 55_000
            report("257 objects \(pressure)", arm, passed, "rows \(counts.joined(separator: " ")) | dead rows \(dead.count), removed between \(deadHidden.min()!) and \(deadHidden.max()!), still shown \(dead.count { trial.isShown($0) }) | live rows \(live.count), wrongly hidden \(falseHides) times, first @\(firstHide.map(String.init) ?? "-"), shown at end \(live.count { trial.isShown($0) }) | \(trial.cost)")
        }
    }

    /// All 257 objects, with refreshes, while the feed of the catalogue is
    /// stalled for each burst. Nobody dies.
    @Test(arguments: TrialArm.selected, [false, true]) func case4Stalled(arm: TrialArm, raised: Bool) async throws {
        try await stalled(arm, raised)
    }
    private func stalled(_ arm: TrialArm, _ raised: Bool) async throws {
        if !arm.usesReader, raised { return }
        try await with(arm) { trial in
#if ORDERED_READER
            if raised { trial.options.limits = Self.raisedLimits }
#endif
            let all = (0..<257).map { TrialObject(source: trialUUID(10 + $0 / 32, 0), id: trialUUID(10 + $0 / 32, $0 + 1)) }
            for time: UInt64 in [0, 5_000, 15_000, 25_000, 35_000] {
                trial.at(time) { trial in try await trial.stalled { for object in all { try await trial.advertise(object) } } }
            }
            trial.onDiscover = { trial, id in
                trial.at(UInt64(max(0, trial.elapsed)) + 20) { trial in
                    try await trial.stalled { for object in all { try await trial.answer(object, to: id) } }
                }
            }
            var counts: [String] = []
            for time: UInt64 in [10, 1_000, 4_990, 5_010, 6_000, 14_000, 24_000, 34_000] { trial.at(time) { counts.append("\($0.shownCount)@\(time)") } }
            try await trial.run(until: 40_000)
            let passed = counts.dropFirst().allSatisfy { $0.hasPrefix("257@") } && !trial.log.contains { !$0.shown } && trial.hadNoReset
            report("257 objects, stalled feed\(raised ? ", raised limits" : "")", arm, passed, "rows \(counts.joined(separator: " ")) | hidden events \(trial.log.count { !$0.shown }) | \(trial.cost)")
        }
    }

    /// 18 Nodes die together while the reader of the unfiltered loss stream,
    /// which keeps 16 events, is paused.
    @Test(arguments: TrialArm.selected, [16, 64]) func case4Providers(arm: TrialArm, batches: Int) async throws {
        if !arm.usesReader, batches == 16 { return }
        try await with(arm) { trial in
#if ORDERED_READER
            trial.options.limits = .init(batches: batches)
#endif
            trial.peers = (0..<18).map {
                TrialPeer(objects: [TrialObject(source: trialUUID(40 + $0, 0), id: trialUUID(40 + $0, 1))], lostAt: 1)
            }
            let shared = await trial.catalog.providerEvictionStream()
            var single: [AsyncStream<String>] = []
            for peer in trial.peers { single.append(await trial.catalog.providerEvictionStream(for: peer.objects[0].source.uuidString)) }
            let counts = Mutex((0, 0))
            try await trial.run(until: 60_000)
            let readers = [Task { for await _ in shared { counts.withLock { $0.0 += 1 } } }]
                + single.map { stream in Task { for await _ in stream { counts.withLock { $0.1 += 1 } } } }
            try await Task.sleep(for: .milliseconds(100))
            for reader in readers { reader.cancel() }
            let hidden = trial.peers.map { peer in trial.log.last { $0.key.id == peer.objects[0].id && !$0.shown }?.at ?? -1 }
            let gone = hidden.min()! > 0 && hidden.max()! <= 55_000 && trial.shownCount == 0
            report("18 providers, shared loss stream\(batches == 16 ? ", 16 batches" : "")", arm, counts.withLock { $0.0 } == 18, "delivered \(counts.withLock { $0.0 }) of 18")
            report("18 providers lost @0\(batches == 16 ? ", 16 batches" : "")", arm, gone && counts.withLock { $0.1 } == 18, "removed between \(hidden.min()!) and \(hidden.max()!) | shared stream delivered \(counts.withLock { $0.0 }) of 18 | addressed streams \(counts.withLock { $0.1 }) of 18 | \(trial.cost)")
        }
    }

    // MARK: 5. Stale and overlapping answers

    /// Revision 1 answers late, after the object changed to revision 2.
    @Test(arguments: TrialArm.selected, [GnosticObjectType.workspace, GnosticObjectType.timeline])
    func case5StaleResolve(arm: TrialArm, type: String) async throws {
        try await with(arm) { trial in
            let object = TrialObject(source: x.source, id: x.id, type: type)
            trial.at(0) { try await $0.advertise(object) }
            var round = 0
            var names: [String] = []
            trial.onDiscover = { trial, id in
                round += 1
                guard round == 2 else { return }
                let now = UInt64(trial.elapsed)
                trial.at(now + 100) {
                    try await $0.withdraw([object.id], from: object.source)
                    try await $0.advertise(object, revision: 2)
                }
                trial.at(now + 200) { try await $0.answer(object, to: id) }
                trial.at(now + 300) { trial in
                    names.append(await trial.catalog.object(id: object.id, providerID: object.source.uuidString.lowercased())?.name ?? "none")
                }
            }
            try await trial.run(until: 25_000)
            report("stale Resolve after a change, \(type)", arm, names == ["revision 2"], "row holds: \(names) | \(trial.history(object)) | \(trial.cost)")
        }
    }

    /// The first answer is dropped. A second lookup starts while the periodic
    /// one is open.
    @Test(arguments: TrialArm.selected) func case5OverlapAndDrop(arm: TrialArm) async throws {
        try await with(arm) { trial in
            // X's announcement came before this catalogue attached.
            var round = 0
            trial.onDiscover = { trial, id in
                round += 1
                guard round > 1 else { return }
                trial.at(UInt64(trial.elapsed) + 20) { try await $0.answer(x, to: id) }
            }
            trial.at(1_000) { trial in
#if ORDERED_READER
                if let feed = trial.feed, let reader = feed.reader { await feed.discover(reader); return }
#endif
                let subscription = GnosticSubscription(catalog: trial.catalog, communicationManager: trial.manager)
                Task { await subscription.discover(using: trial.manager, timeout: .seconds(3)) }
            }
            try await trial.run(until: 25_000)
            report("first answer dropped, second lookup @1000", arm, (trial.shows(x).first ?? .max) <= 1_100 && trial.hides(x).isEmpty, "\(trial.history(x)) | \(trial.cost)")
        }
    }
}
