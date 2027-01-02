// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticCore
import Testing

/// 0.7.0 removed three manifest keys (#1048, D135). The decoder refuses them by
/// name: a file that only ignored them would start an empty or a partial Node.
@Suite("Removed manifest keys")
struct RemovedManifestKeyTests {
    struct OldKey: Sendable, CustomTestStringConvertible {
        let old: String, new: String, path: String
        var testDescription: String { old }
    }

    private static let runtimeID = "11111111-1111-4111-8111-111111111111"
    private static let timelineID = "22222222-2222-4222-8222-222222222222"
    /// A manifest that 0.7.0 accepts.
    private static let current = """
        {
          "schemaVersion": 2,
          "broker": {"host":"localhost", "port":1883, "namespace":"removed-keys"},
          "node": {"id":"33333333-3333-4333-8333-333333333333", "kind":"node", "logLevel":"info"},
          "runtimeInstances": [{
            "id":"\(runtimeID)", "name":"Runtime",
            "backend":{"kind":"acp-client", "schemaVersion":1, "settings":{}, "secrets":{}},
            "defaultTimelineID":"\(timelineID)"
          }],
          "timelines": [{"id":"\(timelineID)", "title":"Default", "runtimeInstanceID":"\(runtimeID)"}]
        }
        """

    static let oldKeys = [
        OldKey(old: "ascendants", new: "runtimeInstances", path: "ascendants"),
        OldKey(old: "operatingAscendantID", new: "runtimeInstanceID", path: "timelines[\(timelineID)].operatingAscendantID"),
        OldKey(old: "timelineID", new: "defaultTimelineID", path: "runtimeInstances[\(runtimeID)].timelineID"),
    ]

    @Test("a file with an old key is refused by name", arguments: oldKeys)
    func fileWithAnOldKeyIsRefusedByName(_ key: OldKey) throws {
        try JSONDecoder().decode(NodeManifest.self, from: Data(Self.current.utf8)).validate()

        let old = Self.current.replacingOccurrences(of: "\"\(key.new)\"", with: "\"\(key.old)\"")
        let message = try refusal(of: old)
        for part in ["`\(key.old)`", "`\(key.new)`", " \(key.path) ", "Gnostic 0.6.0", "`gnostic config migrate`"] {
            #expect(message.contains(part), "\(message)")
        }
    }

    @Test("a file with an old key and its replacement is not told to rename", arguments: oldKeys)
    func fileWithBothKeysIsToldToRemoveTheOldOne(_ key: OldKey) throws {
        let both = Self.current.replacingOccurrences(of: "\"\(key.new)\":", with: "\"\(key.old)\":null, \"\(key.new)\":")
        #expect(both != Self.current)
        let message = try refusal(of: both)
        for part in [" \(key.path) ", "`\(key.new)`", "remove `\(key.old)`"] {
            #expect(message.contains(part), "\(message)")
        }
        #expect(!message.contains("Rename"), "\(message)")
    }

    private func refusal(of manifest: String) throws -> String {
        let error = try #require(throws: NodeManifestError.self) {
            try JSONDecoder().decode(NodeManifest.self, from: Data(manifest.utf8))
        }
        #expect(error.reasonCode == "removedKey")
        return try #require(error.errorDescription)
    }
}
