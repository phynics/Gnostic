// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticCore
import GnosticProtocol
import Synchronization

struct ACPConfigParameters: Decodable {
    let sessionId: String
    let configId: String
    let type: String
    let value: GnosticJSONValue

    func change(generation: UUID) throws -> SessionConfigChange {
        switch (type, value) {
        case ("id", .string), ("boolean", .boolean):
            return SessionConfigChange(configId: configId, value: value, generation: generation)
        default:
            throw JSONRPCMethodError.invalidParams("Expected an option ID or a boolean of the advertised type.")
        }
    }
}

/// Each frontend observes only Sessions opened or resumed on this connection.
/// A notice is a hint to fetch a specific snapshot, never a request to open a
/// Session. Compare revisions only within one Session generation.
@MainActor
final class ACPConfigObservation {
    /// Selection and notification delivery are separate. A setter can return
    /// a live revision before its notice arrives, and only a notification can
    /// carry the update's metadata to the editor.
    fileprivate struct Selection: Sendable {
        private enum Delivery { case none, pending, sent }

        var current: SessionConfigObservation?
        var active = false
        private(set) var hasOfferedOptions: Bool
        private var delivery = Delivery.none

        init(_ observation: SessionConfigObservation, notice: Bool) {
            current = observation
            hasOfferedOptions = observation.options?.isEmpty == false
            if notice || observation.meta != nil { delivery = .pending }
        }

        func accepts(_ notice: SessionConfigNotice) -> Bool {
            guard let current, current.generation == notice.generation else { return false }
            return notice.revision > current.revision
                || (notice.revision == current.revision && delivery != .sent)
        }

        mutating func select(_ observation: SessionConfigObservation, notice: Bool) {
            guard let current, current.generation == observation.generation,
                  observation.revision >= current.revision else { return }
            if observation.revision > current.revision {
                if observation.options?.isEmpty == false { hasOfferedOptions = true }
                let alreadyDelivered = !notice && delivery == .sent && current.meta != nil
                    && Self.samePayload(current, observation)
                delivery = alreadyDelivered ? .sent : .none
                self.current = observation
            } else if current.meta == nil, observation.meta != nil {
                self.current = observation
            }
            if delivery == .none && (notice || observation.meta != nil) { delivery = .pending }
        }

        // Swift string equality normalizes distinct opaque IDs. Only
        // suppress a notice if options and metadata match on the wire.
        private static func samePayload(_ lhs: SessionConfigObservation, _ rhs: SessionConfigObservation) -> Bool {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            func bytes(_ observation: SessionConfigObservation) -> Data? {
                guard let options = observation.options, let meta = observation.meta else { return nil }
                return try? encoder.encode([GnosticJSONValue.array(options), .dictionary(meta)])
            }
            guard let previous = bytes(lhs) else { return false }
            return previous == bytes(rhs)
        }

        mutating func takeUpdate() -> SessionConfigObservation? {
            guard active, delivery == .pending else { return nil }
            delivery = .sent
            return current
        }
    }

    /// Identity also changes on close and explicit reattachment to the same
    /// Runtime generation. A setter in flight must keep its original binding.
    final class Binding: Sendable {
        let sessionID: String
        let providerID: String
        let runtimeID: UUID
        let generation: UUID
        fileprivate let selection: Mutex<Selection>

        fileprivate init(_ record: ACPSessionRecord, providerID: String, observation: SessionConfigObservation, notice: Bool) {
            sessionID = record.id
            self.providerID = providerID
            runtimeID = record.ascendantID
            generation = observation.generation
            selection = Mutex(Selection(observation, notice: notice))
        }
    }

    private let client: RemoteTurnClient
    private let registry: ACPSessionRegistry
    private let publish: @Sendable (String, GnosticJSONValue) -> Void
    private var bindings: [UUID: Binding] = [:]
    // Replies and notices travel independently. Remember proven retirements
    // within a bounded window. An unfamiliar generation still fails closed.
    private struct Retirement: Equatable {
        let target: SessionConfigTarget
        let provider: String
        let generation: UUID
    }
    private var retirements: [Retirement] = []

    private func remember(_ retirement: Retirement) {
        guard !retirements.contains(retirement) else { return }
        if retirements.count == 64 { retirements.removeFirst() }
        retirements.append(retirement)
    }

    private struct Opening {
        let providerID: String
        let runtimeID: UUID
        var latest: SessionConfigNotice?
        var retired: UUID?
        enum Phase { case reading, bound, cancelled }
        var phase = Phase.reading

        func validate(_ current: SessionConfigObservation) throws {
            guard phase != .cancelled else {
                throw JSONRPCMethodError.invalidState("The Session was closed while reading its options.")
            }
            if retired == current.generation {
                throw JSONRPCMethodError.invalidState("The Session changed while reading its options. Resume to refresh.")
            }
            if let latest, latest.generation != current.generation || latest.revision > current.revision {
                throw JSONRPCMethodError.invalidState("The Session options changed while reading them. Resume to refresh.")
            }
        }
    }
    private var opening: [UUID: Opening] = [:]
    private var observer: Task<Void, Never>?
    private var pageReader: Task<Void, Never>?

    init(client: RemoteTurnClient, registry: ACPSessionRegistry, publish: @escaping @Sendable (String, GnosticJSONValue) -> Void) {
        self.client = client
        self.registry = registry
        self.publish = publish
    }

    deinit {
        observer?.cancel()
        pageReader?.cancel()
    }

    func start() async throws {
        let updates = try await client.sessionConfigNotices()
        observer?.cancel()
        pageReader?.cancel()
        // Process invalidations on receipt. A single bounded reader fetches
        // snapshots, so a slow page cannot block another Session's retirement.
        let pages = AsyncStream<(Binding, SessionConfigNotice)>.makeStream(bufferingPolicy: .bufferingNewest(64))
        observer = Task { [weak self] in
            defer { pages.continuation.finish() }
            for await (source, notice) in updates {
                guard !Task.isCancelled else { return }
                if let binding = self?.receive(notice, from: source) {
                    pages.continuation.yield((binding, notice))
                }
            }
        }
        pageReader = Task { [weak self] in
            for await (binding, notice) in pages.stream {
                guard !Task.isCancelled else { return }
                await self?.read(notice, for: binding)
            }
        }
    }

    /// Keep at most one hint while the initial pages are in flight.
    func beginOpening(_ target: SessionConfigTarget, providerID: String) throws {
        guard opening[target.timelineID] == nil else {
            throw JSONRPCMethodError.invalidState("A Session configuration read is already in progress.")
        }
        opening[target.timelineID] = Opening(providerID: providerID.lowercased(), runtimeID: target.runtimeID)
    }

    func endOpening(_ timelineID: UUID) {
        opening[timelineID] = nil
    }

    func promptGeneration(for record: ACPSessionRecord) throws -> UUID? {
        guard let binding = bindings[record.timelineID], binding.sessionID == record.id else {
            guard record.requiresConfigResume != true else {
                throw JSONRPCMethodError.invalidState("Resume this Session to check its options before prompting.")
            }
            return nil
        }
        return try binding.selection.withLock { selection in
            guard selection.current != nil else {
                throw JSONRPCMethodError.invalidState("The Session changed. Resume to refresh its options.")
            }
            // An empty list withdraws choices, not the Session identity
            // under which the editor selected its current configuration.
            return selection.hasOfferedOptions || record.requiresConfigResume == true ? binding.generation : nil
        }
    }

    func activeBinding(for record: ACPSessionRecord, providerID: String) throws -> Binding {
        guard let binding = bindings[record.timelineID], binding.sessionID == record.id,
              binding.providerID == providerID.lowercased(), binding.runtimeID == record.ascendantID,
              binding.selection.withLock({ $0.active && $0.current != nil }) else {
            throw JSONRPCMethodError.invalidState("Resume this Session before changing its options.")
        }
        return binding
    }

    /// Only open and explicit resume can select another generation. In
    /// particular a delayed setter must never rebind a closed or replaced Session.
    func opened(
        _ record: ACPSessionRecord, providerID: String, observation: SessionConfigObservation,
        resuming: Bool = false
    ) async throws -> [GnosticJSONValue]? {
        var current = observation
        if let notice = opening[record.timelineID]?.latest, notice.generation == current.generation,
           notice.revision > current.revision || (notice.revision == current.revision && current.meta == nil) {
            current = try await client.sessionConfig(notice.target, providerID: providerID, notice: notice)
        }
        let key = Retirement(
            target: .init(timelineID: record.timelineID, runtimeID: record.ascendantID),
            provider: providerID.lowercased(), generation: current.generation
        )
        guard !retirements.contains(key) else {
            throw JSONRPCMethodError.invalidState("The Session changed while reading its options. Resume to refresh.")
        }
        try opening[record.timelineID]?.validate(current)
        if resuming || record.pendingOpen == true {
            // Complete all page reads before reopening a closed record. Another
            // window may have closed it while those reads were in progress.
            try await registry.confirmBinding(record, hasOptions: current.options?.isEmpty == false)
            try opening[record.timelineID]?.validate(current)
        }
        let buffered = opening[record.timelineID]?.latest
        opening[record.timelineID]?.phase = .bound
        return bind(
            record, providerID: providerID, observation: current,
            notice: buffered?.generation == current.generation && buffered?.revision == current.revision
        )
    }

    @discardableResult
    func bind(
        _ record: ACPSessionRecord, providerID: String, observation: SessionConfigObservation, notice: Bool = false
    ) -> [GnosticJSONValue]? {
        let provider = providerID.lowercased()
        if let existing = bindings[record.timelineID], existing.providerID == provider,
           existing.sessionID == record.id, existing.runtimeID == record.ascendantID,
           existing.generation == observation.generation, existing.selection.withLock({ $0.current != nil }) {
            return existing.selection.withLock { selection in
                selection.select(observation, notice: notice)
                return selection.current?.options
            }
        }
        if let previous = bindings[record.timelineID] {
            previous.selection.withLock { $0.current = nil }
            if previous.generation != observation.generation {
                remember(Retirement(
                    target: .init(timelineID: record.timelineID, runtimeID: previous.runtimeID),
                    provider: previous.providerID, generation: previous.generation
                ))
            }
        }
        bindings[record.timelineID] = Binding(record, providerID: provider, observation: observation, notice: notice)
        return observation.options
    }

    func remove(_ timelineID: UUID) {
        opening[timelineID]?.phase = .cancelled
        bindings.removeValue(forKey: timelineID)?.selection.withLock { $0.current = nil }
    }

    func reply(
        for record: ACPSessionRecord, fields: [String: GnosticJSONValue], opening: Bool
    ) throws -> JSONRPCSession.Reply {
        guard let binding = bindings[record.timelineID], binding.sessionID == record.id else {
            throw JSONRPCMethodError.invalidState("Resume this Session before reading its options.")
        }
        return .ordered { [publish] send in
            try binding.selection.withLock { selection in
                guard let current = selection.current else {
                    let message = "The Session changed. Resume to refresh its options."
                    if opening && fields["sessionId"] != nil {
                        throw JSONRPCMethodError.recoverSession(binding.sessionID, message)
                    }
                    throw JSONRPCMethodError.invalidState(message)
                }
                var result = fields
                result["configOptions"] = current.options.map(GnosticJSONValue.array)
                send(.dictionary(result))
                // The handler may have returned well before the writer ran.
                // Activate the binding only once the editor has its Session ID.
                if opening { selection.active = true }
                if let update = selection.takeUpdate(), let options = update.options {
                    Self.notify(binding.sessionID, options, update.meta, publish)
                }
            }
        }
    }

    @discardableResult
    func receive(_ notice: SessionConfigNotice, from source: String) -> Binding? {
        let target = notice.target
        let key = Retirement(target: target, provider: source.lowercased(), generation: notice.generation)
        // A duplicate retirement cannot count as another change while
        // the editor is resuming a later generation.
        guard !retirements.contains(key) else { return nil }
        if notice.retired == true {
            if let binding = bindings[target.timelineID], binding.runtimeID == target.runtimeID,
               binding.providerID == key.provider {
                remember(key)
                if binding.generation == notice.generation { binding.selection.withLock { $0.current = nil } }
            }
            if var pending = opening[target.timelineID], pending.phase == .reading,
               pending.runtimeID == target.runtimeID, pending.providerID == source.lowercased() {
                remember(key)
                // One retirement can accompany a successful replacement.
                // Multiple changes leave the read uncertain.
                if let prior = pending.retired, prior != notice.generation { pending.phase = .cancelled }
                pending.retired = notice.generation
                if pending.latest?.generation == notice.generation { pending.latest = nil }
                opening[target.timelineID] = pending
            }
            return nil
        }
        // Invalidate even an ordered reply that has yet to reach stdout.
        // Only an explicit open or resume can select a new binding.
        if let binding = bindings[target.timelineID], binding.runtimeID == target.runtimeID,
           binding.providerID == source.lowercased(), binding.generation != notice.generation {
            binding.selection.withLock { $0.current = nil }
        }
        if let pending = opening[target.timelineID], pending.phase == .reading, pending.providerID == source.lowercased(),
           pending.runtimeID == target.runtimeID {
            if pending.latest?.generation != notice.generation || notice.revision > (pending.latest?.revision ?? 0) {
                opening[target.timelineID]?.latest = notice
            }
            // Keep the established subscription live during a refresh. If
            // the refresh fails, its buffered notice would otherwise be lost.
            guard let existing = bindings[target.timelineID],
                  existing.selection.withLock({ $0.active }) else { return nil }
        }
        guard let binding = bindings[target.timelineID], binding.runtimeID == target.runtimeID,
              binding.providerID == source.lowercased(), binding.selection.withLock({ $0.accepts(notice) }) else { return nil }
        return binding
    }

    private func read(_ notice: SessionConfigNotice, for binding: Binding) async {
        let target = notice.target
        guard bindings[target.timelineID] === binding, binding.selection.withLock({ $0.accepts(notice) }),
              let observation = try? await client.sessionConfig(target, providerID: binding.providerID, notice: notice),
              let options = observation.options,
              let record = try? await registry.recordForUpdate(id: binding.sessionID, hasOptions: !options.isEmpty),
              record.timelineID == target.timelineID, record.ascendantID == target.runtimeID,
              bindings[target.timelineID] === binding else { return }
        binding.selection.withLock { selection in
            guard selection.accepts(notice) else { return }
            selection.select(observation, notice: true)
            if let update = selection.takeUpdate(), let options = update.options {
                Self.notify(record.id, options, update.meta, publish)
            }
        }
    }

    nonisolated private static func notify(
        _ sessionID: String, _ options: [GnosticJSONValue], _ meta: [String: GnosticJSONValue]?,
        _ publish: @Sendable (String, GnosticJSONValue) -> Void
    ) {
        var update: [String: GnosticJSONValue] = [
            "sessionUpdate": .string("config_option_update"), "configOptions": .array(options),
        ]
        update["_meta"] = meta.map(GnosticJSONValue.dictionary)
        publish("session/update", .dictionary(["sessionId": .string(sessionID), "update": .dictionary(update)]))
    }
}
