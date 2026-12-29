// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticACPWire
import GnosticCore
import GnosticProtocol
import Synchronization

/// The transport reads responses and updates in order, but a caller resuming
/// after a response can lose a race to the next notification. Stamp both at
/// receipt. Only requests in a Timeline's serialized Session setup need a slot.
final class ACPConfigOrder: Sendable {
    private struct State {
        var position: UInt64 = 0
        var requests: [String: UUID] = [:]
        var responses: [UUID: UInt64] = [:]
    }
    private let state = Mutex(State())

    func begin(_ id: ACPRequestId, for timelineID: UUID) {
        guard let key = id.stringValue else { return }
        state.withLock { $0.requests[key] = timelineID }
    }

    func received(_ id: ACPRequestId) {
        guard let key = id.stringValue else { return }
        state.withLock { order in
            guard let timelineID = order.requests.removeValue(forKey: key) else { return }
            order.position += 1
            order.responses[timelineID] = order.position
        }
    }

    func notification() -> UInt64 {
        state.withLock { order in
            order.position += 1
            return order.position
        }
    }

    @discardableResult
    func finish(_ timelineID: UUID) -> UInt64 {
        state.withLock { order in
            if let position = order.responses.removeValue(forKey: timelineID) { return position }
            order.requests = order.requests.filter { $0.value != timelineID }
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

    var needsRefresh: Bool {
        if case .failure = options { return true }
        return false
    }

    init(uncertainAt position: UInt64, generation: UUID) {
        self.generation = generation
        self.position = position
        options = .failure(.outcomeUnknown)
    }

    init(_ values: [ACPValue]?, position: UInt64, generation: UUID = UUID()) {
        self.generation = generation
        self.position = position
        guard let values else {
            options = .success(nil)
            return
        }
        guard let encoded = try? JSONEncoder().encode(values), encoded.count <= SessionConfigPage.maximumBytes else {
            options = .failure(.tooLarge)
            return
        }
        options = .success(values.map(GnosticJSONValue.init(acp:)))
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
                  choices.contains(where: { Self.includes(value, in: $0) }) else { throw SessionConfigError.invalidOption }
            type = "id"
        default:
            throw SessionConfigError.invalidOption
        }
        return ACPSetConfigRequest(sessionId: sessionID, configId: change.configId, type: type, value: change.value)
    }

    private static func includes(_ value: String, in choice: GnosticJSONValue) -> Bool {
        func matches(_ entry: GnosticJSONValue) -> Bool {
            guard case let .dictionary(fields) = entry, case let .string(id)? = fields["value"] else { return false }
            return id.utf8.elementsEqual(value.utf8)
        }
        if case let .dictionary(group) = choice, case .string? = group["groupId"],
           case let .array(entries)? = group["options"] {
            return entries.contains(where: matches)
        }
        return matches(choice)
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
