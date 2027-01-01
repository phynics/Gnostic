// Disposable experiment for phynics/axoloty#1384. Not for merge.
#if ORDERED_READER

@_spi(AxolotyExperimental) import Axoloty
import AxolotyWire
import Foundation
import GnosticProtocol

/// Feeds a NetworkCatalog from Axoloty's ordered reader on a borrowed runtime.
/// It stands in for GnosticSubscription and uses only existing catalogue calls.
@MainActor
final class OrderedCatalogueFeed {
    typealias Reader = RuntimeOrderedReader

    struct Options: Sendable {
        var extraTypes: [String] = []
        var limits = Reader.Limits()
        /// Discovers and expires from the read loop, with `next(untilMS:)`,
        /// instead of a second task with its own timer.
        var readsWithDeadline = false
    }

    /// The last sign of life. Only an unmanaged key needs a deadline here:
    /// Axoloty reports the end of a managed lease.
    private struct Evidence {
        var at: SuspendingClock.Instant
        var isManaged: Bool
    }

    private static let lease = Duration.milliseconds(Int64(CommunicationManager.zenohLeaseMS))
    private let catalog: NetworkCatalog
    private let manager: CommunicationManager
    private let options: Options
    private var evidence: [Reader.Key: Evidence] = [:]
    private var roundStart: NetworkCatalog.DiscoverySnapshot?
    private var tasks: [Task<Void, Never>] = []
    private(set) var attachments = 0
    private(set) var gaps: [Reader.Limit] = []
    private(set) var refusedRounds = 0
    private(set) var applied = 0
    private(set) var peakEvidence = 0
    private(set) var reader: Reader?

    init(catalog: NetworkCatalog, manager: CommunicationManager, options: Options) {
        self.catalog = catalog; self.manager = manager; self.options = options
    }

    func start() {
        tasks.append(Task { await self.run() })
    }

    func stop() async {
        for task in tasks { task.cancel() }
        for task in tasks { await task.value }
    }

    private func run() async {
        while !Task.isCancelled {
            evidence.removeAll()
            await catalog.invalidateRemotePresence()
            _ = try? await manager.runtime.withOrderedReader(objectTypes: GnosticSubscription.objectTypes + options.extraTypes, limits: options.limits) {
                try await self.consume($0)
            }
            // A gap or a failed runtime ends the reader. Start again, empty.
            try? await TrialClock.sleep(.milliseconds(250))
        }
    }

    private func consume(_ reader: Reader) async throws {
        attachments += 1
        self.reader = reader
        guard !options.readsWithDeadline else { return try await consumeWithDeadline(reader) }
        let timer = Task {
            while !Task.isCancelled {
                await self.discover(reader)
                for _ in 0..<10 {
                    do { try await TrialClock.sleep(.seconds(1)) } catch { return }
                    await self.expireOverdue()
                }
            }
        }
        defer { timer.cancel() }
        while let batch = try await reader.next() { await apply(batch, from: reader) }
    }

    private func consumeWithDeadline(_ reader: Reader) async throws {
        await discover(reader)
        var tick = reader.nowMS + 1_000, ticks = 0
        while true {
            switch try await reader.next(untilMS: tick) {
            case let .batch(batch): await apply(batch, from: reader)
            case .deadline:
                await expireOverdue()
                tick += 1_000
                ticks += 1
                if ticks % 10 == 0 { await discover(reader) }
            case .end: return
            }
        }
    }

    func discover(_ reader: Reader) async {
        let event = ["objectTypes": GnosticSubscription.objectTypes]
        guard let payload = try? manager.codec.encode(event, family: .discover) else { return }
        do { _ = try await reader.discover(payload: payload, timeoutMS: 3_000) } catch { refusedRounds += 1 }
    }

    private func expireOverdue() async {
        let now = TrialClock.instant
        for (key, last) in evidence where !last.isManaged && last.at + Self.lease <= now {
            evidence[key] = nil
            await catalog.ingestLeaseExpiry(Self.loss(of: [key]))
        }
        await catalog.expireZenohResolutions()
    }

    private func apply(_ batch: Reader.Batch, from reader: Reader) async {
        applied += 1
        defer { applied += 1 }
        let at = TrialClock.instant(atMS: batch.commitMS)
        switch batch.change {
        case let .announced(key, tracking):
            guard let value = batch.event, let event = manager.convertAdvertise(value),
                  await reader.isCurrent(batch) else { return }
            evidence[key] = Evidence(at: at, isManaged: tracking != .untracked)
            peakEvidence = max(peakEvidence, evidence.count)
            await catalog.ingestLeasedAdvertisement(event, receivedAt: at)
        case let .renewed(key, _, _, _):
            evidence[key] = Evidence(at: at, isManaged: true)
        case let .answered(key):
            guard let value = batch.event, let event = manager.convertResponse(value, family: .resolve),
                  let roundStart, await reader.isCurrent(batch) else { return }
            evidence[key]?.at = at
            await catalog.ingestResolutionResponse(event, startedAt: roundStart, trackZenohPresence: true)
        case let .displaced(key):
            evidence[key]?.isManaged = false
        case let .removed(keys, reason):
            for key in keys { evidence[key] = nil }
            switch reason {
            case .withdrawn, .replaced: await catalog.ingest(Self.loss(of: keys))
            case .expired, .hostLost: await catalog.ingestLeaseExpiry(Self.loss(of: keys))
            }
        case .started: roundStart = await catalog.workspaceAdvertisementSnapshot()
        case .interrupted:
            evidence.removeAll()
            await catalog.invalidateRemotePresence()
        case .resumed: await discover(reader)
        case let .gap(limit): gaps.append(limit)
        // A newer Axoloty can report more. None of it changes the catalogue.
        default: break
        }
    }

    /// A removal batch always has one source.
    private static func loss(of keys: [Reader.Key]) -> DeadvertiseEventSnapshot {
        func text(_ id: UUID16) -> String { UUID(uuid: id.bytes).uuidString.lowercased() }
        return .init(sourceId: keys.first.map { text($0.sourceID) }, objectIds: keys.map { text($0.objectID) })
    }
}
#endif
