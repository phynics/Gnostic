// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticACPWire
import Testing

/// How the patches of a tool call build its state (#1045). The patches start from
/// JSON text, because only there `null` differs from an absent field.
@Suite("Tool call fold")
struct ACPToolCallFoldTests {
    private static func patch(_ id: String = "tool", _ fields: String = "") throws -> ACPToolCallUpdate {
        try JSONDecoder().decode(ACPToolCallUpdate.self, from: Data(#"{"toolCallId":"\#(id)"\#(fields)}"#.utf8))
    }

    private static let full = #","name":"fs.edit","title":"Edit","kind":"edit","status":"completed","locations":[{"path":"/a","line":3}],"rawOutput":{"ok":true}"#

    @Test("an unseen call starts with the client's defaults")
    func unseenCall() throws {
        var fold = ACPToolCallFold()
        let call = fold.apply(try Self.patch())

        #expect(call.status == "pending")
        #expect(call.title == nil)
        #expect(call.kind == nil)
        #expect(call.locations.isEmpty)
        #expect(call.rawOutput == nil)
    }

    @Test("an omitted field keeps its value")
    func absentFieldsStay() throws {
        var fold = ACPToolCallFold()
        let first = fold.apply(try Self.patch("tool", Self.full))
        let second = fold.apply(try Self.patch())

        #expect(second == first)
        let retitled = fold.apply(try Self.patch("tool", #","title":"Edited""#))
        #expect(retitled.title == "Edited")
        #expect(retitled.status == "completed")
        #expect(retitled.locations == [ACPToolCallLocation(path: "/a", line: 3)])
    }

    @Test("null clears a field, and a null status becomes pending")
    func nullClearsFields() throws {
        var fold = ACPToolCallFold()
        _ = fold.apply(try Self.patch("tool", Self.full))
        let call = fold.apply(try Self.patch(
            "tool", #","name":null,"title":null,"kind":null,"status":null,"locations":null,"rawOutput":null"#
        ))

        #expect(call.name == nil)
        #expect(call.title == nil)
        #expect(call.kind == nil)
        #expect(call.status == "pending")
        #expect(call.locations.isEmpty)
        #expect(call.rawOutput == nil)
    }

    @Test("a list of locations replaces the whole list", arguments: [
        ("[]", []), (#"[{"path":"/b"}]"#, [ACPToolCallLocation(path: "/b")]),
    ])
    func locationsAreReplaced(_ list: String, _ expected: [ACPToolCallLocation]) throws {
        var fold = ACPToolCallFold()
        _ = fold.apply(try Self.patch("tool", Self.full))

        #expect(fold.apply(try Self.patch("tool", #","locations":\#(list)"#)).locations == expected)
    }

    @Test("a status that Gnostic does not know stays as it is, and a finished call can run again", arguments: [
        "paused", "in_progress",
    ])
    func explicitStatusIsFollowed(_ status: String) throws {
        var fold = ACPToolCallFold()
        _ = fold.apply(try Self.patch("tool", Self.full))

        #expect(fold.apply(try Self.patch("tool", #","status":"\#(status)""#)).status == status)
    }

    @Test("calls keep their start order and their own state")
    func startOrder() throws {
        var fold = ACPToolCallFold()
        _ = fold.apply(try Self.patch("b", #","status":"completed""#))
        _ = fold.apply(try Self.patch("a"))
        _ = fold.apply(try Self.patch("b", #","title":"B""#))

        #expect(fold.order == ["b", "a"])
        #expect(fold.orderedCalls().map(\.status) == ["completed", "pending"])
        #expect(fold.orderedCalls().map(\.title) == ["B", nil])
    }

    @Test("a null stays a null when a patch is encoded again")
    func nullSurvivesEncoding() throws {
        let patch = try Self.patch("tool", #","title":null,"locations":null"#)
        let reread = try JSONDecoder().decode(ACPToolCallUpdate.self, from: JSONEncoder().encode(patch))

        #expect(reread == patch)
        #expect(reread != (try Self.patch()))
    }
}
