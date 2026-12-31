// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticCore
import GnosticProtocol

/// The options of the Sessions that this connection opened or resumed, and the
/// ones that its user changed. A notice only names newer options to read.
@MainActor
final class ACPConfigObservation {
    private struct Binding {
        let target: SessionConfigTarget
        var sessionID: String?
        var providerID: String
        var current = SessionConfigSnapshot(revision: 0, options: nil)
        /// The values that the user chose and the editor still shows.
        var chosen: [String: GnosticJSONValue] = [:]
        /// Whether the editor has not seen `current`, because a reply was due.
        var isUnsent = false
    }

    private let client: RemoteTurnClient
    private let publish: @Sendable (String, GnosticJSONValue) -> Void
    private var bindings: [UUID: Binding] = [:]
    /// The requests whose reply carries options. Notices for their Timeline wait
    /// for the reply, so that it never shows options older than a notice before it.
    private var replies: [JSONRPCIdentifier: UUID] = [:]
    private var observer: Task<Void, Never>?

    init(client: RemoteTurnClient, publish: @escaping @Sendable (String, GnosticJSONValue) -> Void) {
        self.client = client
        self.publish = publish
    }

    deinit { observer?.cancel() }

    func start() async throws {
        let notices = try await client.sessionConfigNotices()
        observer?.cancel()
        observer = Task { [weak self] in
            for await (source, notice) in notices {
                guard !Task.isCancelled else { return }
                await self?.receive(notice, from: source)
            }
        }
    }

    func isBound(_ timelineID: UUID) -> Bool { bindings[timelineID] != nil }

    /// Starts to observe a Timeline. The user's choices survive a second resume.
    func bind(_ target: SessionConfigTarget, providerID: String, sessionID: String? = nil) {
        let chosen = bindings[target.timelineID]?.chosen ?? [:]
        bindings[target.timelineID] = Binding(target: target, sessionID: sessionID, providerID: providerID, chosen: chosen)
    }

    func opened(_ timelineID: UUID, sessionID: String) { bindings[timelineID]?.sessionID = sessionID }

    func remove(_ timelineID: UUID) { bindings[timelineID] = nil }

    /// Follows the Node to another process, which reports the options again.
    func rebind(_ timelineID: UUID, providerID: String) {
        guard let known = bindings[timelineID]?.providerID, !Self.isSame(known, providerID) else { return }
        bindings[timelineID]?.providerID = providerID
        bindings[timelineID]?.current = SessionConfigSnapshot(revision: 0, options: nil)
    }

    /// The options that a prompt depends on, or `nil` if the user changed none.
    func chosen(on timelineID: UUID) -> [String: GnosticJSONValue]? {
        bindings[timelineID].flatMap { $0.chosen.isEmpty ? nil : $0.chosen }
    }

    func forgetChoices(on timelineID: UUID) { bindings[timelineID]?.chosen = [:] }

    /// Holds the notices for a Timeline until ``replied(to:)`` for the request.
    func holdNotices(for timelineID: UUID, until request: JSONRPCIdentifier?) {
        if let request { replies[request] = timelineID }
    }

    func replied(to request: JSONRPCIdentifier?) {
        guard let request, let timelineID = replies.removeValue(forKey: request) else { return }
        publishIfUnsent(timelineID)
    }

    /// Reads the options, which opens the Session if it is not open.
    func read(_ timelineID: UUID) async throws {
        guard let binding = bindings[timelineID] else { return }
        apply(try await client.sessionConfig(binding.target, providerID: binding.providerID), to: timelineID)
    }

    /// Changes one option. Without a definite answer, the options and the
    /// user's choice are unknown, and the next resume reads them again.
    func set(_ change: SessionConfigChange, on timelineID: UUID) async throws {
        guard let binding = bindings[timelineID] else { return }
        let previous = bindings[timelineID]?.chosen.removeValue(forKey: change.configId)
        func keep(_ value: GnosticJSONValue?) {
            // An update can have changed the option meanwhile.
            guard let value, bindings[timelineID]?.current.values[change.configId] == value else { return }
            bindings[timelineID]?.chosen[change.configId] = value
        }
        do {
            let snapshot = try await client.sessionConfig(binding.target, providerID: binding.providerID, change: change)
            apply(snapshot, to: timelineID)
            keep(snapshot.values[change.configId])
        } catch {
            switch error {
            case SessionConfigError.rejected, JSONRPCMethodError.invalidParams, RemoteTurnClientError.timelineBusy:
                keep(previous)
            default:
                // Go one revision back, because the next read can return the same one again.
                let revision = bindings[timelineID]?.current.revision ?? 0
                let previousRevision = revision == 0 ? 0 : revision - 1
                bindings[timelineID]?.current = SessionConfigSnapshot(revision: previousRevision, options: nil)
            }
            throw error
        }
    }

    /// The newest options, for the reply that the caller returns now.
    func takeOptions(of timelineID: UUID) -> GnosticJSONValue? {
        bindings[timelineID]?.isUnsent = false
        return bindings[timelineID]?.current.options.map(GnosticJSONValue.array)
    }

    @discardableResult
    private func apply(_ snapshot: SessionConfigSnapshot, to timelineID: UUID) -> Bool {
        guard var binding = bindings[timelineID], snapshot.revision > binding.current.revision else { return false }
        binding.current = snapshot
        if snapshot.options != nil {
            // The editor is about to show the new values, so a lost choice is no surprise.
            let values = snapshot.values
            binding.chosen = binding.chosen.filter { values[$0.key] == $0.value }
        }
        bindings[timelineID] = binding
        return true
    }

    private func receive(_ notice: SessionConfigNotice, from source: String) async {
        let timelineID = notice.target.timelineID
        guard let binding = bindings[timelineID], binding.target == notice.target,
              Self.isSame(binding.providerID, source), notice.revision > binding.current.revision,
              let snapshot = try? await client.sessionConfig(
                  notice.target, providerID: binding.providerID, revision: notice.revision
              ), let latest = bindings[timelineID]?.providerID, Self.isSame(latest, source),
              apply(snapshot, to: timelineID) else { return }
        bindings[timelineID]?.isUnsent = true
        publishIfUnsent(timelineID)
    }

    private func publishIfUnsent(_ timelineID: UUID) {
        guard let binding = bindings[timelineID], binding.isUnsent, !replies.values.contains(timelineID),
              let sessionID = binding.sessionID, let options = takeOptions(of: timelineID) else { return }
        publish("session/update", .dictionary([
            "sessionId": .string(sessionID),
            "update": .dictionary(["sessionUpdate": .string("config_option_update"), "configOptions": options]),
        ]))
    }

    private static func isSame(_ provider: String, _ other: String) -> Bool { provider.lowercased() == other.lowercased() }
}
