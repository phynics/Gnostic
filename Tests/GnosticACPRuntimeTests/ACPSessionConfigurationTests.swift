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

    @Test("an equivalent spelling of an opaque choice cannot inherit metadata")
    func configRecheckMetadataIdentity() {
        func options(_ value: String) -> [ACPValue] {
            [.object([
                "configId": .string("model"), "type": .string("select"), "name": .string("Model"),
                "currentValue": .string(value),
                "options": .array([.object(["name": .string("Name"), "value": .string(value)])]),
            ])]
        }
        let early = ACPSessionConfiguration(options("e\u{301}"), position: 1, meta: ["origin": .string("initial")])
        var changed = ACPSessionConfiguration(options("é"), position: 2, generation: early.generation)
        changed.preserveMetadata(from: early)
        #expect(changed.meta == nil)
        var matching = ACPSessionConfiguration(options("e\u{301}"), position: 3, generation: early.generation)
        matching.preserveMetadata(from: early)
        #expect(matching.meta?["origin"] == .string("initial"))
    }

    @Test("The Session limit covers the encoded array including JSON escaping")
    func encodedOptionsLimit() throws {
        func extensionOption(_ text: String) -> ACPValue {
            .object(["configId": .string("custom"), "type": .string("_custom"),
                     "name": .string("Custom"), "_payload": .string(text)])
        }
        let available = 65_536 - (try JSONEncoder().encode([extensionOption("")]).count)
        let text = String(repeating: "\n", count: available / 2) + String(repeating: "x", count: available % 2)
        let exact = ACPSessionConfiguration([extensionOption(text)], position: 1)
        let options = try exact.options.get()
        #expect(options == [.dictionary(["configId": .string("custom"), "type": .string("_custom"),
                                         "name": .string("Custom"), "_payload": .string(text)])])
        let over = ACPSessionConfiguration([extensionOption(text + "a")], position: 2)
        do {
            _ = try over.options.get()
            Issue.record("Accepted a 65,537-byte configuration")
        } catch SessionConfigError.tooLarge {}
    }

    @Test("Invalid known options retire the whole snapshot without dropping future variants")
    func configRecheckOptionShape() throws {
        let future: ACPValue = .object([
            "configId": .string("x"), "type": .string("future"), "name": .string("Future"),
            "_extra": .array([.null, .bool(false)]),
        ])
        let original = ACPSessionConfiguration([future], position: 1)
        let values = try original.options.get()
        #expect(values?.count == 1)
        let fields: [String: ACPValue] = [
            "configId": .string("m"), "type": .string("select"), "name": .string("Model"),
            "currentValue": .string("m"), "options": .array([]),
        ]
        for invalid: ACPValue in [
            .null, .object([:]), .object(fields.merging(["options": .array([.null])]) { $1 }),
            .object(fields.merging(["type": .string("boolean")]) { $1 }),
            .object(fields.merging(["options": .array([.object([
                "groupId": .string("g"), "name": .string("Group"), "options": .array([.object([:])]),
            ])])]) { $1 }),
        ] {
            let snapshot = ACPSessionConfiguration([future, invalid], position: 2, generation: original.generation)
            #expect(snapshot.generation != original.generation)
            #expect(snapshot.needsRefresh)
        }
    }

    @Test("A peer request with a result field cannot answer a host configuration request")
    func configRecheckMixedEnvelope() {
        let frame = #"{"jsonrpc":"2.0","id":1,"method":"session/request_permission","result":{}}"#
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(ACPJSONRPCMessage.self, from: Data(frame.utf8))
        }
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
