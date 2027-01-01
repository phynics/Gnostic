// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticACPWire
import Testing

/// The text that the Turn result and the Timeline history build from message updates (#841).
@Suite("Assistant text fold")
struct ACPAssistantTextFoldTests {
    struct Case: Sendable, CustomTestStringConvertible {
        let testDescription: String
        let updates: [String]
        let text: String
    }

    private static func chunk(_ id: String, _ text: String) -> String {
        #"{"sessionUpdate":"agent_message_chunk","messageId":"\#(id)","content":{"type":"text","text":"\#(text)"}}"#
    }

    private static func message(_ id: String, _ content: String) -> String {
        #"{"sessionUpdate":"agent_message","messageId":"\#(id)"\#(content)}"#
    }

    private static let image = #"{"type":"image","data":"AA==","mimeType":"image/png"}"#

    static let cases = [
        Case(testDescription: "messages join in the order they started", updates: [chunk("a", "1"), chunk("b", "2"), chunk("a", "3")], text: "132"),
        Case(
            testDescription: "a chunk extends the replaced text",
            updates: [chunk("a", "old"), message("a", #","content":[{"type":"text","text":"new"}]"#), chunk("a", "er")], text: "newer"
        ),
        Case(testDescription: "an update without content keeps the text", updates: [chunk("a", "kept"), message("a", "")], text: "kept"),
        Case(testDescription: "an empty content list clears the message", updates: [chunk("a", "gone"), chunk("b", "kept"), message("a", #","content":[]"#)], text: "kept"),
        Case(testDescription: "a null content clears the message", updates: [chunk("a", "gone"), chunk("b", "kept"), message("a", #","content":null"#)], text: "kept"),
        Case(
            testDescription: "only text blocks count",
            updates: [
                message("a", #","content":[{"type":"text","text":"x"},\#(image),{"type":"text","text":"y"}]"#),
                #"{"sessionUpdate":"agent_message_chunk","messageId":"b","content":\#(image)}"#,
            ],
            text: "xy"
        ),
    ]

    @Test("message updates fold into one text", arguments: cases)
    func fold(_ testCase: Case) throws {
        var fold = ACPAssistantTextFold()
        for update in testCase.updates {
            fold.apply(try JSONDecoder().decode(ACPSessionUpdate.self, from: Data(update.utf8)))
        }
        #expect(fold.text == testCase.text)
    }

    @Test("a null and an omitted content stay different when a typed update is stored", arguments: [
        "agent_message", "agent_thought",
    ])
    func storedNullContentStaysAClear(_ kind: String) throws {
        func storedContent(_ content: String) throws -> [String: ACPValue] {
            let update = try JSONDecoder().decode(
                ACPSessionUpdate.self, from: Data(#"{"sessionUpdate":"\#(kind)","messageId":"a"\#(content)}"#.utf8)
            )
            return try JSONDecoder().decode([String: ACPValue].self, from: JSONEncoder().encode(update))
        }
        // `0.6.0-rc.5` also reads an empty list as a clear.
        #expect(try storedContent(#","content":null"#)["content"] == .array([]))
        #expect(try storedContent("")["content"] == nil)
    }
}
