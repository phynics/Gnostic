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
        let config = ACPSessionConfiguration([option], position: 1)
        let change = SessionConfigChange(configId: "model", value: .string(choice), generation: config.generation)
        let request = try config.request(sessionID: "remote", change: change)
        #expect(request.type == "id")
        #expect(request.sessionId == "remote")
        #expect(request.configId == "model")
        #expect(request.value == .string(choice))
        #expect(throws: SessionConfigError.self) {
            try config.request(sessionID: "remote", change: .init(configId: "model", value: .string("é"), generation: config.generation))
        }
        let duplicate = ACPSessionConfiguration([option, option], position: 2, generation: config.generation)
        #expect(throws: SessionConfigError.self) {
            try duplicate.request(sessionID: "remote", change: change)
        }
    }

    @Test("The Session limit covers the encoded array including JSON escaping")
    func encodedOptionsLimit() throws {
        let text = String(repeating: "\n", count: 32_766)
        let exact = ACPSessionConfiguration([.string(text)], position: 1)
        let options = try exact.options.get()
        #expect(options == [.string(text)])
        let over = ACPSessionConfiguration([.string(text + "a")], position: 2)
        do {
            _ = try over.options.get()
            Issue.record("Accepted a 65,537-byte configuration")
        } catch SessionConfigError.tooLarge {}
    }

    @Test("An update after a response stays newer even when the request task resumes last")
    func adjacentUpdateOrder() {
        let order = ACPConfigOrder()
        let timeline = UUID()
        order.begin(.int(1), for: timeline)
        let before = order.notification()
        order.received(.int(1))
        let after = order.notification()
        let response = order.finish(timeline)
        #expect(before < response)
        #expect(response < after)
        order.begin(.int(2), for: timeline)
        #expect(order.finish(timeline) == 0)
        order.begin(.int(3), for: timeline)
        order.received(.int(2))
        #expect(order.finish(timeline) == 0)
    }
}
