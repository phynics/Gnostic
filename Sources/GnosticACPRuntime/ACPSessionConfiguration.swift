// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticACPWire
import GnosticCore
import GnosticProtocol
import Synchronization

/// The journal and the single Runtime reader order a clear without
/// holding a lock over disk I/O. Later frames wait for the committed clear.
final class ACPSetupClear: Sendable {
    private enum State { case pending, interrupted, admitted }
    private let state = Mutex(State.pending)

    func admit() -> Bool {
        state.withLock { value in
            guard value == .pending else { return false }
            value = .admitted
            return true
        }
    }

    func interrupt() -> Bool {
        state.withLock { value in
            guard value != .admitted else { return false }
            value = .interrupted
            return true
        }
    }
}

/// The transport reads responses and updates in order, but a caller resuming
/// after a response can lose a race to the next notification. Stamp both at
/// receipt. Only requests in a Timeline's serialized Session setup need a slot.
final class ACPConfigOrder: Sendable {
    struct Setter: Sendable {
        let change: SessionConfigChange
        let admission: TimelineJournal.WriteAdmission?
    }

    private struct State {
        var position: UInt64 = 0
        var requests: [ACPRequestId: (timelineID: UUID, setter: Setter?)] = [:]
        var responses: [UUID: UInt64] = [:]
    }
    private let state = Mutex(State())

    func begin(_ id: ACPRequestId, for timelineID: UUID, setter: Setter? = nil) {
        state.withLock { $0.requests[id] = (timelineID, setter) }
    }

    func isPending(_ id: ACPRequestId, on timelineID: UUID) -> Bool {
        state.withLock { $0.requests[id]?.timelineID == timelineID }
    }

    /// Only the pending request that validated this change may queue it.
    func setter(for id: ACPRequestId, on timelineID: UUID) -> Setter? {
        state.withLock { order in
            guard let pending = order.requests[id], pending.timelineID == timelineID else { return nil }
            return pending.setter
        }
    }

    @discardableResult
    func received(_ id: ACPRequestId) -> Bool {
        state.withLock { order in
            guard let pending = order.requests.removeValue(forKey: id) else { return false }
            order.position += 1
            order.responses[pending.timelineID] = order.position
            return true
        }
    }

    func notification() -> UInt64 {
        state.withLock { order in
            order.position += 1
            return order.position
        }
    }

    func responsePosition(for timelineID: UUID) -> UInt64? {
        state.withLock { $0.responses[timelineID] }
    }

    @discardableResult
    func finish(_ timelineID: UUID) -> UInt64 {
        state.withLock { order in
            if let position = order.responses.removeValue(forKey: timelineID) { return position }
            order.requests = order.requests.filter { $0.value.timelineID != timelineID }
            return 0
        }
    }
}

/// A snapshot belongs to exactly one Runtime Session. It is never restored
/// from a journal or applied as a preference to a replacement Session.
struct ACPSessionConfiguration {
    let generation: UUID
    let position: UInt64
    let options: Result<[GnosticJSONValue]?, SessionConfigError>
    private(set) var meta: [String: GnosticJSONValue]?

    func observation() throws -> SessionConfigObservation {
        SessionConfigObservation(generation: generation, revision: position, options: try options.get(), meta: meta)
    }

    /// Omission and an explicit empty list both offer no choices.
    /// A rejected snapshot is uncertain, not empty.
    var hasNoOptions: Bool {
        guard case let .success(values) = options else { return false }
        return values?.isEmpty != false
    }

    var needsRefresh: Bool {
        if case .failure = options { return true }
        return false
    }

    init(uncertainAt position: UInt64) {
        generation = UUID()
        self.position = position
        options = .failure(.outcomeUnknown)
    }

    init(
        _ values: [ACPValue]?, position: UInt64, generation: UUID = UUID(),
        meta: [String: ACPValue]? = nil, containsCredential: (String) -> Bool = { _ in false }
    ) {
        self.position = position
        guard let values else {
            self.generation = generation
            options = .success(nil)
            return
        }
        let payload: ACPValue = if let meta {
            .object(["configOptions": .array(values), "_meta": .object(meta)])
        } else {
            .array(values)
        }
        guard let encoded = try? JSONEncoder().encode(payload), encoded.count <= SessionConfigPage.maximumBytes else {
            // Old page and prompt preconditions must stay invalid even
            // after an explicit refresh of the same Runtime Session.
            self.generation = UUID()
            options = .failure(.tooLarge)
            return
        }
        // Inspect decoded strings, including extension keys. JSON escaping can
        // hide a credential from a search of the encoded bytes.
        func hasCredential(_ value: ACPValue) -> Bool {
            switch value {
            case let .string(text): containsCredential(text)
            case let .object(fields): fields.contains { containsCredential($0.key) || hasCredential($0.value) }
            case let .array(items): items.contains(where: hasCredential)
            default: false
            }
        }
        guard !hasCredential(payload) else {
            self.generation = UUID()
            options = .failure(.unavailable)
            return
        }
        let projected = values.map(GnosticJSONValue.init(acp:))
        guard Self.validOptions(projected) else {
            self.generation = UUID()
            options = .failure(.outcomeUnknown)
            return
        }
        self.generation = generation
        self.meta = meta?.mapValues(GnosticJSONValue.init(acp:))
        options = .success(projected)
    }

    /// Check required fields from the pinned v2 schema without reconstructing
    /// the payload. Future and custom variants only share the common fields.
    private static func validOptions(_ values: [GnosticJSONValue]) -> Bool {
        var ids = Set<[UInt8]>()
        for entry in values {
            guard case let .dictionary(option) = entry,
                  case let .string(id)? = option["configId"], ids.insert(Array(id.utf8)).inserted,
                  case .string? = option["name"], case let .string(type)? = option["type"] else { return false }
            switch type {
            case "boolean":
                guard case .boolean? = option["currentValue"] else { return false }
            case "select":
                guard case .string? = option["currentValue"], case let .array(items)? = option["options"],
                      selectValues(in: items) != nil else { return false }
            default:
                continue
            }
        }
        return true
    }

    /// Resolve the whole list as flat or grouped, in the same order for
    /// validation and dispatch. Extension fields cannot add a second set of choices.
    private static func selectValues(in items: [GnosticJSONValue]) -> [String]? {
        func flat(_ entries: [GnosticJSONValue]) -> [String]? {
            var values: [String] = []
            for entry in entries {
                guard case let .dictionary(fields) = entry, case .string? = fields["name"],
                      case let .string(value)? = fields["value"] else { return nil }
                values.append(value)
            }
            return values
        }
        if let values = flat(items) { return values }
        var values: [String] = []
        for item in items {
            guard case let .dictionary(group) = item, case .string? = group["groupId"],
                  case .string? = group["name"], case let .array(entries)? = group["options"],
                  let choices = flat(entries) else { return nil }
            values += choices
        }
        return values
    }

    /// A matching open, resume or setter reply confirms the already checked update.
    /// Keep the reply's later position and the update's metadata.
    mutating func preserveMetadata(from update: Self) {
        guard let meta = update.meta, update.generation == generation,
              case let .success(previous) = update.options, case let .success(current) = options else { return }
        // Swift equality folds canonically equivalent opaque IDs. Compare
        // UTF-8 spellings while allowing object members to be reordered.
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let bytes = try? encoder.encode(previous), bytes == (try? encoder.encode(current)) else { return }
        self.meta = meta
    }

    func request(sessionID: String, change: SessionConfigChange) throws -> ACPSetConfigRequest {
        guard generation == change.generation else { throw SessionConfigError.unavailable }
        guard let options = try options.get(), !options.isEmpty else { throw SessionConfigError.unsupported }
        let matches = options.compactMap { option -> [String: GnosticJSONValue]? in
            guard case let .dictionary(fields) = option,
                  case let .string(id)? = fields["configId"], id.utf8.elementsEqual(change.configId.utf8) else { return nil }
            return fields
        }
        guard matches.count == 1, let option = matches.first else { throw SessionConfigError.invalidOption }
        let type: String
        switch (option["type"], change.value) {
        case (.string("boolean")?, .boolean):
            type = "boolean"
        case let (.string("select")?, .string(value)):
            guard case let .array(choices)? = option["options"],
                  let advertised = Self.selectValues(in: choices),
                  advertised.contains(where: { $0.utf8.elementsEqual(value.utf8) }) else {
                throw SessionConfigError.invalidOption
            }
            type = "id"
        default:
            throw SessionConfigError.invalidOption
        }
        return ACPSetConfigRequest(sessionId: sessionID, configId: change.configId, type: type, value: change.value)
    }
}

struct ACPSetConfigRequest: Encodable, Sendable {
    let sessionId: String
    let configId: String
    let type: String
    let value: GnosticJSONValue
}

struct ACPSetConfigResponse: Decodable, Sendable {
    let configOptions: [ACPValue]
}
