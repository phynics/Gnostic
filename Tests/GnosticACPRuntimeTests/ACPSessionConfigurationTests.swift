// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
@testable import GnosticACPRuntime
import GnosticACPWire
@testable import GnosticCore
import GnosticProtocol
import Testing

struct ACPSessionConfigurationTests {
    @Test("Only an advertised, byte-identical choice can be sent to the bound Session")
    func groupedChoices() throws {
        let choice = "e\u{301}"
        let option = ACPValue.object([
            "configId": .string("model"),
            "name": .string("Model"),
            "type": .string("select"),
            "currentValue": .string(choice),
            "options": .array([.object([
                "groupId": .string("models"),
                "name": .string("Models"),
                "options": .array([.object(["value": .string(choice), "name": .string("Example")])]),
            ])]),
        ])
        let config = ACPSessionConfiguration(.array([option]), position: 1)
        let change = SessionConfigChange(configId: "model", value: .string(choice))
        let request = try config.request(sessionID: "remote", change: change)
        #expect(request.type == "id")
        #expect(request.sessionId == "remote" && request.configId == "model")
        #expect(request.value == .string(choice))
        #expect(throws: SessionConfigError.self) {
            try config.request(sessionID: "remote", change: .init(configId: "model", value: .string("é")))
        }
        let duplicate = ACPSessionConfiguration(.array([option, option]), position: 2)
        #expect(throws: SessionConfigError.self) {
            try duplicate.request(sessionID: "remote", change: change)
        }
    }

    @Test("Unknown options satisfy no expectation, and an empty expectation always passes")
    func unknownOptionsDoNotSatisfyAnExpectation() {
        let unknown = ACPSessionConfiguration(unknownAt: 1)
        #expect(!unknown.satisfies(["model-choice": .string("deep")]))
        #expect(unknown.satisfies([:]))
    }

    @Test("The Session limit covers the encoded array including JSON escaping")
    func encodedOptionsLimit() throws {
        func options(_ text: String) -> [GnosticJSONValue]? {
            ACPSessionConfiguration(.array([.object(["configId": .string(text)])]), position: 1).snapshot.options
        }
        // The brackets, braces, key and quotes take 17 bytes, and each line feed takes two.
        let text = String(repeating: "\n", count: 32_759)
        #expect(options(text + "a") == [.dictionary(["configId": .string(text + "a")])])
        #expect(options(text + "aa") == nil)
    }

    @Test("An update after a response stays newer even when the request task resumes last")
    func adjacentUpdateOrder() {
        let order = ACPConfigOrder()
        let timeline = UUID()
        order.begin(.int(1), for: timeline)
        let before = ACPConfigOrder.next()
        order.received(.int(1))
        let after = ACPConfigOrder.next()
        let response = order.finish(timeline)
        #expect(before < response && response < after)
        order.begin(.int(3), for: timeline)
        order.received(.int(2))
        #expect(order.finish(timeline) == 0)
    }
}
