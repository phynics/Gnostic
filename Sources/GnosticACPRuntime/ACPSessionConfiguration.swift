// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticACPWire
import GnosticCore
import GnosticProtocol
import Synchronization

/// The transport reads responses and updates in order, but a caller that resumes
/// after a response can lose a race to the next update. Both get their position
/// at receipt. Each Timeline has one such request at a time.
final class ACPConfigOrder: Sendable {
    /// Clients compare positions across Sessions and Runtime processes, so all
    /// share one clock. It starts at the time, to stay ahead after a restart.
    private static let clock = Mutex(UInt64(Date().timeIntervalSince1970 * 1_000_000))
    private let requests = Mutex<[UUID: (id: ACPRequestId, position: UInt64)]>([:])

    static func next() -> UInt64 {
        clock.withLock { $0 += 1; return $0 }
    }

    func begin(_ id: ACPRequestId, for timelineID: UUID) {
        requests.withLock { $0[timelineID] = (id, 0) }
    }

    func received(_ id: ACPRequestId) {
        requests.withLock { requests in
            guard let request = requests.first(where: { $0.value.id.stringValue == id.stringValue }) else { return }
            requests[request.key]?.position = Self.next()
        }
    }

    /// The position of the response, or 0 if none arrived. A later one is ignored.
    @discardableResult
    func finish(_ timelineID: UUID) -> UInt64 {
        requests.withLock { $0.removeValue(forKey: timelineID)?.position ?? 0 }
    }
}

/// The options of one Runtime Session. They are never journaled as Session
/// state or applied to the Session that replaces it.
struct ACPSessionConfiguration {
    let snapshot: SessionConfigSnapshot
    /// Whether the options are what the Runtime last reported. They are not after
    /// a change that it did not confirm.
    let isKnown: Bool

    init(unknownAt position: UInt64) {
        snapshot = SessionConfigSnapshot(revision: position, options: nil)
        isKnown = false
    }

    /// Malformed or oversized options count as none, so the Session stays usable.
    init(_ value: ACPValue?, position: UInt64) {
        let options = Self.options(in: value)
        snapshot = SessionConfigSnapshot(
            revision: position, options: options, clientOptions: Self.clientOptions(from: options ?? [])
        )
        isKnown = true
    }

    private static func options(in value: ACPValue?) -> [GnosticJSONValue]? {
        guard case let .array(values)? = value,
              let encoded = try? JSONEncoder().encode(values), encoded.count <= SessionConfigPage.maximumBytes,
              values.allSatisfy({ if case let .object(option) = $0, case .string? = option["configId"] { true } else { false } })
        else { return nil }
        return values.map(GnosticJSONValue.init(acp:))
    }

    /// The options in the form of a native client, which knows no ACP names. An
    /// option is supported when ``request(sessionID:change:)`` can change it.
    private static func clientOptions(from options: [GnosticJSONValue]) -> [GnosticSessionOption] {
        func string(_ value: GnosticJSONValue?) -> String? {
            if case let .string(text)? = value { text } else { nil }
        }
        let entries = options.compactMap { option -> (id: String, fields: [String: GnosticJSONValue])? in
            guard case let .dictionary(fields) = option, let id = string(fields["configId"]) else { return nil }
            return (id, fields)
        }
        // By bytes, as a change finds its option.
        let counts = entries.reduce(into: [Data: Int]()) { $0[Data($1.id.utf8), default: 0] += 1 }
        return entries.map { id, fields in
            let type = string(fields["type"]) ?? ""
            let current: GnosticSessionOptionValue? = switch fields["currentValue"] {
            case let .string(value)?: .choice(value)
            case let .boolean(value)?: .toggle(value)
            default: nil
            }
            let choices = type == "select" ? clientChoices(in: fields["options"], group: nil) : []
            let isChangeable = switch (type, current) {
            case ("select", .choice?): !choices.isEmpty
            case ("boolean", .toggle?): true
            default: false
            }
            return GnosticSessionOption(
                id: id, name: string(fields["name"]) ?? id, description: string(fields["description"]),
                category: string(fields["category"]), type: type,
                isSupported: isChangeable && counts[Data(id.utf8)] == 1, currentValue: current, choices: choices
            )
        }
    }

    /// The choices without their groups. The label of a group repeats for each of
    /// its choices, so it is cut to 40 bytes and marked: the largest list then
    /// fits one reply.
    private static func clientChoices(
        in value: GnosticJSONValue?, group: (label: String, isCut: Bool)?
    ) -> [GnosticSessionOptionChoice] {
        guard case let .array(entries)? = value else { return [] }
        return entries.flatMap { entry -> [GnosticSessionOptionChoice] in
            guard case let .dictionary(fields) = entry else { return [] }
            let name: String? = if case let .string(text)? = fields["name"] { text } else { nil }
            if case let .string(groupID)? = fields["groupId"], case .array? = fields["options"] {
                let full = name ?? groupID
                let label = GnosticWirePayload.boundedJSONLabel(full, maximumBytes: 40)
                return clientChoices(in: fields["options"], group: (label, label.utf8.count < full.utf8.count))
            }
            guard case let .string(id)? = fields["value"] else { return [] }
            return [GnosticSessionOptionChoice(
                value: id, name: name ?? id, group: group?.label, groupTruncated: group?.isCut == true ? true : nil
            )]
        }
    }

    /// Whether the Session has the values that the user chose. Unknown options
    /// have none of them. An empty expectation checks nothing.
    func satisfies(_ expected: [String: GnosticJSONValue]) -> Bool {
        let values = snapshot.values
        return expected.isEmpty || isKnown && expected.allSatisfy { values[$0.key] == $0.value }
    }

    func request(sessionID: String, change: SessionConfigChange) throws -> ACPSetConfigRequest {
        let matches = (snapshot.options ?? []).compactMap { option -> [String: GnosticJSONValue]? in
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
        guard case let .dictionary(fields) = choice else { return false }
        if case .string? = fields["groupId"], case let .array(entries)? = fields["options"] {
            return entries.contains { includes(value, in: $0) }
        }
        guard case let .string(id)? = fields["value"] else { return false }
        return id.utf8.elementsEqual(value.utf8)
    }
}

struct ACPSetConfigRequest: Encodable, Sendable {
    let sessionId: String
    let configId: String
    let type: String
    let value: GnosticJSONValue
}

/// The parts of a `session/new`, `session/resume` or `session/set_config_option`
/// reply that Gnostic uses. Malformed options must not fail the request.
struct ACPSessionReply: Decodable, Sendable {
    let sessionId: String?
    let configOptions: ACPValue?
}
