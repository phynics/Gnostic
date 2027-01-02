// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation

/// The value of a Session option of a Runtime.
///
/// On the wire, a choice is a JSON string and a flag is a JSON boolean.
public enum GnosticSessionOptionValue: Codable, Sendable, Hashable {
    /// The ``GnosticSessionOptionChoice/value`` of a choice.
    case choice(String)
    /// The state of a flag.
    case toggle(Bool)

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let value = try? container.decode(String.self) {
            self = .choice(value)
        } else {
            self = .toggle(try container.decode(Bool.self))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .choice(value): try container.encode(value)
        case let .toggle(value): try container.encode(value)
        }
    }
}

/// One choice of a Session option.
public struct GnosticSessionOptionChoice: Codable, Sendable, Equatable {
    /// What ``GnosticSessionOptionValue/choice(_:)`` takes.
    public let value: String
    /// The Runtime's label for a person.
    public let name: String
    /// The label of the Runtime's group of this choice, at most 40 bytes of JSON
    /// string content, or `nil` without a group.
    public let group: String?
    /// `true` only when the Node cut ``group``.
    public let groupTruncated: Bool?

    public init(value: String, name: String, group: String? = nil, groupTruncated: Bool? = nil) {
        self.value = value
        self.name = name
        self.group = group
        self.groupTruncated = groupTruncated
    }
}

/// One option of a Runtime Session, such as the model. The Runtime owns what it
/// means.
public struct GnosticSessionOption: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let description: String?
    /// The Runtime's category, for example `model`.
    public let category: String?
    /// `select`, `boolean`, or the word of a type that this build does not know.
    public let type: String
    /// `false` for an option to show and not to change. A decoded option is also
    /// `false` when this build cannot change its ``type``, whatever the Node says.
    public let isSupported: Bool
    /// `nil` when the Runtime's value is neither a string nor a boolean.
    public let currentValue: GnosticSessionOptionValue?
    /// The choices of a `select` option, in the order of the Runtime.
    public let choices: [GnosticSessionOptionChoice]

    public init(
        id: String,
        name: String,
        description: String? = nil,
        category: String? = nil,
        type: String,
        isSupported: Bool,
        currentValue: GnosticSessionOptionValue? = nil,
        choices: [GnosticSessionOptionChoice] = []
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.category = category
        self.type = type
        self.isSupported = isSupported
        self.currentValue = currentValue
        self.choices = choices
    }

    /// A value of a later kind reads as no value, so the option stays visible.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        description = try container.decodeIfPresent(String.self, forKey: .description)
        category = try container.decodeIfPresent(String.self, forKey: .category)
        type = try container.decode(String.self, forKey: .type)
        currentValue = try? container.decodeIfPresent(GnosticSessionOptionValue.self, forKey: .currentValue)
        let reported = try container.decode(Bool.self, forKey: .isSupported)
        isSupported = switch (type, currentValue) {
        case ("select", .choice?), ("boolean", .toggle?): reported
        default: false
        }
        choices = try container.decodeIfPresent([GnosticSessionOptionChoice].self, forKey: .choices) ?? []
    }
}

/// The options of one Runtime Session, as the owning Node reports them.
public struct GnosticSessionOptions: Codable, Sendable, Equatable {
    public let timelineID: UUID
    /// The place of this report in the order of the Runtime's reports. A larger
    /// revision is newer.
    public let revision: UInt64
    /// `nil` when the Node does not know the options. Empty when the Runtime
    /// offers none.
    public let options: [GnosticSessionOption]?

    public init(timelineID: UUID, revision: UInt64, options: [GnosticSessionOption]?) {
        self.timelineID = timelineID
        self.revision = revision
        self.options = options
    }
}
