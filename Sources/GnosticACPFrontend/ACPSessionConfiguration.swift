// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticCore
import GnosticProtocol

struct ACPConfigParameters: Decodable {
    let sessionId: String
    let configId: String
    let type: String
    let value: GnosticJSONValue

    func change() throws -> SessionConfigChange {
        switch (type, value) {
        case ("id", .string), ("boolean", .boolean):
            return SessionConfigChange(configId: configId, value: value)
        default:
            throw JSONRPCMethodError.invalidParams("Expected an option ID or a boolean of the advertised type.")
        }
    }
}

/// Each frontend observes only Sessions opened or resumed on this connection.
/// A notice is a hint to fetch a specific snapshot, never a request to open a
/// Session. Revision comparisons are scoped to the serving process.
@MainActor
final class ACPConfigObservation {
    private struct Binding {
        let sessionID: String
        let providerID: String
        let runtimeID: UUID
        let revision: UInt64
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

    /// The editor has no Session ID until the registry write finishes. Keep
    /// at most one newer hint while the initial pages or that write are in flight.
    func beginOpening(_ target: SessionConfigTarget, providerID: String) {
        opening[target.timelineID] = Opening(providerID: providerID.lowercased(), runtimeID: target.runtimeID)
    }

    func endOpening(_ timelineID: UUID) {
        opening[timelineID] = nil
    }

    func opened(
        _ record: ACPSessionRecord, providerID: String, revision: UInt64, options: [GnosticJSONValue]?
    ) async -> [GnosticJSONValue]? {
        let pending = opening.removeValue(forKey: record.timelineID)?.latest
        bind(record, providerID: providerID, revision: revision)
        guard let pending, pending.revision > revision,
              let (updated, values) = try? await client.sessionConfig(
                  pending.target, providerID: providerID, notice: pending
              ) else { return options }
        bind(record, providerID: providerID, revision: updated)
        return values
    }

    func bind(_ record: ACPSessionRecord, providerID: String, revision: UInt64) {
        let provider = providerID.lowercased()
        if let existing = bindings[record.timelineID], existing.providerID == provider,
           existing.revision >= revision { return }
        bindings[record.timelineID] = Binding(
            sessionID: record.id, providerID: provider, runtimeID: record.ascendantID, revision: revision
        )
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
              binding.providerID == source.lowercased(), notice.revision > binding.revision,
              let (_, options) = try? await client.sessionConfig(target, providerID: source, notice: notice),
              let options, let record = try? await registry.record(id: binding.sessionID),
              record.closedAt == nil, record.timelineID == target.timelineID, record.ascendantID == target.runtimeID,
              let current = bindings[target.timelineID], current.providerID == binding.providerID,
              current.sessionID == binding.sessionID, notice.revision > current.revision else { return }
        bind(record, providerID: source, revision: notice.revision)
        publish("session/update", .dictionary([
            "sessionId": .string(record.id),
            "update": .dictionary(["sessionUpdate": .string("config_option_update"), "configOptions": .array(options)]),
        ]))
    }
}
