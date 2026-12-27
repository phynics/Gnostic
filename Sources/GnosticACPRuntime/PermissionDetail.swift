// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticProtocol

extension TurnPermissionDetail {
    static func json(_ value: some Encodable, kind: Kind = .toolInput) throws -> Self {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return Self(kind: kind, text: String(decoding: try encoder.encode(value), as: UTF8.self))
    }
}
