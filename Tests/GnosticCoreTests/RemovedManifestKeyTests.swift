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

    @Test("a file with an old key is refused by name", arguments: [
        OldKey(old: "ascendants", new: "runtimeInstances", path: "ascendants"),
        OldKey(old: "operatingAscendantID", new: "runtimeInstanceID", path: "timelines[\(timelineID)].operatingAscendantID"),
        OldKey(old: "timelineID", new: "defaultTimelineID", path: "runtimeInstances[\(runtimeID)].timelineID"),
    ])
    func fileWithAnOldKeyIsRefusedByName(_ key: OldKey) throws {
        let current = """
        {
          "schemaVersion": 2,
          "broker": {"host":"localhost", "port":1883, "namespace":"removed-keys"},
          "node": {"id":"33333333-3333-4333-8333-333333333333", "kind":"node", "logLevel":"info"},
          "runtimeInstances": [{
            "id":"\(Self.runtimeID)", "name":"Runtime",
            "backend":{"kind":"acp-client", "schemaVersion":1, "settings":{}, "secrets":{}},
            "defaultTimelineID":"\(Self.timelineID)"
          }],
          "timelines": [{"id":"\(Self.timelineID)", "title":"Default", "runtimeInstanceID":"\(Self.runtimeID)"}]
        }
        """
        try JSONDecoder().decode(NodeManifest.self, from: Data(current.utf8)).validate()

        let old = current.replacingOccurrences(of: "\"\(key.new)\"", with: "\"\(key.old)\"")
        let error = try #require(throws: NodeManifestError.self) {
            try JSONDecoder().decode(NodeManifest.self, from: Data(old.utf8))
        }
        #expect(error.reasonCode == "removedKey")
        let message = try #require(error.errorDescription)
        for part in ["`\(key.old)`", "`\(key.new)`", " \(key.path) ", "Gnostic 0.6.0", "`gnostic config migrate`"] {
            #expect(message.contains(part), "\(message)")
        }
    }
}
