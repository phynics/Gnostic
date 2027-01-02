// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation

/// A display copy of the action awaiting approval. Never execute this copy.
public struct TurnPermissionDetail: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        case command
        case toolInput = "tool_input"
        case other
    }

    /// What ``text`` holds, as the Node wrote it. See ``detailKind``.
    public let kind: String
    /// Command text or JSON. A truncated JSON prefix is display text only.
    public let text: String
    /// The command's working directory, when supplied.
    public let cwd: String?
    /// The text or working directory is incomplete.
    public let truncated: Bool

    /// The declared kind, or `nil` when the Node sent a kind this build does not know.
    public var detailKind: Kind? { .init(rawValue: kind) }

    public init(kind: Kind, text: String, cwd: String? = nil, truncated: Bool = false) {
        self.init(kindCode: kind.rawValue, text: text, cwd: cwd, truncated: truncated)
    }

    private init(kindCode: String, text: String, cwd: String?, truncated: Bool) {
        self.kind = kindCode
        self.text = GnosticWirePayload.prefix(text, maximumBytes: 65_536)
        self.cwd = cwd.map { GnosticWirePayload.prefix($0, maximumBytes: 4_096) }
        self.truncated = truncated || self.text.utf8.count != text.utf8.count || self.cwd?.utf8.count != cwd?.utf8.count
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            kindCode: try fields.decode(String.self, forKey: .kind),
            text: try fields.decode(String.self, forKey: .text),
            cwd: try fields.decodeIfPresent(String.self, forKey: .cwd),
            truncated: try fields.decode(Bool.self, forKey: .truncated)
        )
    }
}
