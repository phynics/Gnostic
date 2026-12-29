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
    /// One output order per Session generation. Both the MainActor notice
    /// path and the JSON-RPC writer select and emit under the same lock.
    private final class Binding: Sendable {
        let sessionID: String
        let providerID: String
        let runtimeID: UUID
        let current: Mutex<SessionConfigObservation?>

        init(_ record: ACPSessionRecord, providerID: String, observation: SessionConfigObservation) {
            sessionID = record.id
            self.providerID = providerID
            runtimeID = record.ascendantID
            current = Mutex(observation)
        }

        var observation: SessionConfigObservation? { current.withLock { $0 } }
    }

    private let client: RemoteTurnClient
    private let registry: ACPSessionRegistry
    private let publish: @Sendable (String, GnosticJSONValue) -> Void
    private var bindings: [UUID: Binding] = [:]
    private struct Opening {
        let providerID: String
        let runtimeID: UUID
        var latest: SessionConfigNotice?
    }
    private var opening: [UUID: Opening] = [:]
    private var observer: Task<Void, Never>?

    init(client: RemoteTurnClient, registry: ACPSessionRegistry, publish: @escaping @Sendable (String, GnosticJSONValue) -> Void) {
        self.client = client
        self.registry = registry
        self.publish = publish
    }

    deinit { observer?.cancel() }

    func start() async throws {
        let updates = try await client.sessionConfigNotices()
        observer?.cancel()
        observer = Task { [weak self] in
            for await (source, notice) in updates {
                guard !Task.isCancelled else { return }
                await self?.receive(notice, from: source)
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

    func generation(for record: ACPSessionRecord, providerID: String) throws -> UUID {
        guard let binding = bindings[record.timelineID], binding.sessionID == record.id,
              binding.providerID == providerID.lowercased(), binding.runtimeID == record.ascendantID else {
            throw JSONRPCMethodError.invalidState("Resume this Session before changing its options.")
        }
        guard let generation = binding.observation?.generation else {
            throw JSONRPCMethodError.invalidState("Resume the replaced Session before changing its options.")
        }
        return generation
    }

    /// Only open and explicit resume can select another generation. In
    /// particular a delayed setter must never rebind a closed or replaced Session.
    func opened(
        _ record: ACPSessionRecord, providerID: String, observation: SessionConfigObservation
    ) async throws -> [GnosticJSONValue]? {
        var current = observation
        if let notice = opening[record.timelineID]?.latest, notice.generation == current.generation,
           notice.revision >= current.revision {
            // Even the same revision carries extra metadata in its notice.
            current = try await client.sessionConfig(notice.target, providerID: providerID, notice: notice)
        }
        if let newer = opening[record.timelineID]?.latest, newer.generation == current.generation,
           newer.revision > current.revision {
            throw JSONRPCMethodError.invalidState("The Session options changed while reading them. Resume to refresh.")
        }
        return bind(record, providerID: providerID, observation: current)
    }

    @discardableResult
    func bind(
        _ record: ACPSessionRecord, providerID: String, observation: SessionConfigObservation
    ) -> [GnosticJSONValue]? {
        let provider = providerID.lowercased()
        if let existing = bindings[record.timelineID], existing.providerID == provider,
           existing.sessionID == record.id, existing.observation?.generation == observation.generation {
            return existing.current.withLock { current in
                if let previous = current, previous.revision > observation.revision
                    || (previous.revision == observation.revision && observation.meta == nil) {
                    return previous.options
                }
                current = observation
                return observation.options
            }
        }
        remove(record.timelineID)
        bindings[record.timelineID] = Binding(record, providerID: provider, observation: observation)
        return observation.options
    }

    func remove(_ timelineID: UUID) {
        bindings.removeValue(forKey: timelineID)?.current.withLock { $0 = nil }
    }

    func reply(
        for record: ACPSessionRecord, fields: [String: GnosticJSONValue], opening: Bool
    ) throws -> JSONRPCSession.Reply {
        guard let binding = bindings[record.timelineID], binding.sessionID == record.id else {
            throw JSONRPCMethodError.invalidState("Resume this Session before reading its options.")
        }
        let buffered = opening ? self.opening[record.timelineID]?.latest : nil
        return .ordered { [publish] send in
            try binding.current.withLock { current in
                guard let current else {
                    throw JSONRPCMethodError.invalidState("The Session changed. Resume to refresh its options.")
                }
                var result = fields
                result["configOptions"] = current.options.map(GnosticJSONValue.array)
                send(.dictionary(result))
                // The response carries choices but has no place for an update's
                // metadata. Relay the buffered notice after the editor has its ID.
                if buffered?.generation == current.generation, buffered?.revision == current.revision,
                   let options = current.options {
                    Self.notify(binding.sessionID, options, current.meta, publish)
                }
            }
        }
    }

    private func receive(_ notice: SessionConfigNotice, from source: String) async {
        let target = notice.target
        if let pending = opening[target.timelineID], pending.providerID == source.lowercased(),
           pending.runtimeID == target.runtimeID, notice.revision > (pending.latest?.revision ?? 0) {
            opening[target.timelineID]?.latest = notice
            return
        }
        guard let binding = bindings[target.timelineID], binding.runtimeID == target.runtimeID,
              binding.providerID == source.lowercased(), let previous = binding.observation,
              previous.generation == notice.generation, notice.revision > previous.revision,
              let observation = try? await client.sessionConfig(target, providerID: source, notice: notice),
              let options = observation.options, let record = try? await registry.record(id: binding.sessionID),
              record.closedAt == nil, record.timelineID == target.timelineID, record.ascendantID == target.runtimeID,
              bindings[target.timelineID] === binding else { return }
        binding.current.withLock { current in
            guard let previous = current, observation.generation == previous.generation,
                  observation.revision > previous.revision else { return }
            current = observation
            Self.notify(record.id, options, observation.meta, publish)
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
