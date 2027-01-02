// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation

/// One choice that the Runtime offers with a permission request.
///
/// A client answers with ``TurnPermissionResponse/selectedOptionID``. The Runtime
/// owns what a choice means and how long it lasts.
public struct TurnPermissionOption: Codable, Sendable, Equatable {
    /// Names the option in an answer, at most 128 bytes. A Node sends a longer
    /// ID as `sha256:` and its digest.
    public let optionID: String
    /// The Runtime's label for a person, at most 256 bytes of JSON string content.
    public let name: String
    /// The Runtime's ACP kind, unchanged. See ``optionKind``.
    public let kind: String
    /// `true` only when the Node cut ``name``.
    public let nameTruncated: Bool?

    public init(optionID: String, name: String, kind: String, nameTruncated: Bool? = nil) {
        self.optionID = optionID
        self.name = name
        self.kind = kind
        self.nameTruncated = nameTruncated
    }

    /// The declared kind, or `nil` when the Runtime sent a kind this build does
    /// not know.
    public var optionKind: TurnPermissionOptionKind? { .init(rawValue: kind) }

    /// The most options that one permission state holds.
    package static let maximumCount = 16
}

/// The declared vocabulary of ``TurnPermissionOption/kind`` values.
public enum TurnPermissionOptionKind: String, Codable, Sendable, Equatable, CaseIterable {
    /// Allows this one call.
    case allowOnce = "allow_once"
    /// Allows this call and later ones, as the Runtime defines.
    case allowAlways = "allow_always"
    /// Rejects this one call.
    case rejectOnce = "reject_once"
    /// Rejects this call and later ones, as the Runtime defines.
    case rejectAlways = "reject_always"
}
