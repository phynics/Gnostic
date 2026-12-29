// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticCore
import GnosticProtocol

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
    private struct Binding {
        let sessionID: String
        let providerID: String
        let runtimeID: UUID
        let observation: SessionConfigObservation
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
        return binding.observation.generation
    }

    /// Only open and explicit resume can select another generation. In
    /// particular a delayed setter must never rebind a closed or replaced Session.
    func opened(
        _ record: ACPSessionRecord, providerID: String, observation: SessionConfigObservation
    ) async throws -> [GnosticJSONValue]? {
        var current = observation
        if let notice = opening[record.timelineID]?.latest, notice.generation == current.generation,
           notice.revision > current.revision {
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
           existing.observation.generation == observation.generation,
           existing.observation.revision >= observation.revision { return existing.observation.options }
        bindings[record.timelineID] = Binding(
            sessionID: record.id, providerID: provider, runtimeID: record.ascendantID, observation: observation
        )
        return observation.options
    }

    func remove(_ timelineID: UUID) {
        bindings[timelineID] = nil
    }

    private func receive(_ notice: SessionConfigNotice, from source: String) async {
        let target = notice.target
        if let pending = opening[target.timelineID], pending.providerID == source.lowercased(),
           pending.runtimeID == target.runtimeID, notice.revision > (pending.latest?.revision ?? 0) {
            opening[target.timelineID]?.latest = notice
            return
        }
        guard let binding = bindings[target.timelineID], binding.runtimeID == target.runtimeID,
              binding.providerID == source.lowercased(), binding.observation.generation == notice.generation,
              notice.revision > binding.observation.revision,
              let observation = try? await client.sessionConfig(target, providerID: source, notice: notice),
              let options = observation.options, let record = try? await registry.record(id: binding.sessionID),
              record.closedAt == nil, record.timelineID == target.timelineID, record.ascendantID == target.runtimeID,
              let current = bindings[target.timelineID], current.providerID == binding.providerID,
              current.sessionID == binding.sessionID, current.observation.generation == notice.generation,
              notice.revision > current.observation.revision else { return }
        bind(record, providerID: source, observation: observation)
        var update: [String: GnosticJSONValue] = [
            "sessionUpdate": .string("config_option_update"), "configOptions": .array(options),
        ]
        update["_meta"] = observation.meta.map(GnosticJSONValue.dictionary)
        publish("session/update", .dictionary(["sessionId": .string(record.id), "update": .dictionary(update)]))
    }
}
