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

    @Test("A native client sees each option, and an option that it cannot change says so")
    func clientOptions() throws {
        func option(_ id: String, _ type: String, _ current: ACPValue, _ extra: [String: ACPValue] = [:]) -> ACPValue {
            var fields: [String: ACPValue] = ["configId": .string(id), "type": .string(type), "currentValue": current]
            fields.merge(extra) { _, new in new }
            return .object(fields)
        }
        let grouped = ACPValue.array([.object([
            "groupId": .string("fast"), "name": .string("Fast"),
            "options": .array([.object(["value": .string("a"), "name": .string("A")])]),
        ])])
        let read = try #require(ACPSessionConfiguration(.array([
            option("model", "select", .string("a"), ["name": .string("Model"), "options": grouped]),
            option("budget", "number", .int(5)),
            option("twice", "boolean", .bool(true)),
            option("twice", "boolean", .bool(true)),
        ]), position: 1).snapshot.clientOptions)

        #expect(read.map(\.id) == ["model", "budget", "twice", "twice"])
        #expect(read.map(\.isSupported) == [true, false, false, false])
        #expect(read[0].choices == [.init(value: "a", name: "A", group: "Fast")])
        #expect(read[1].name == "budget" && read[1].type == "number" && read[1].currentValue == nil)
        #expect(ACPSessionConfiguration(nil, position: 2).snapshot.clientOptions == [])
        #expect(ACPSessionConfiguration(unknownAt: 3).snapshot.clientOptions == nil)
    }

    @Test("The largest option list that the Node keeps fits one reply to a native client")
    func largestClientOptionsFitOneReply() throws {
        // The shortest choice takes the most room beside its group.
        let choices = ACPValue.array(Array(repeating: .object(["value": .string("")]), count: 5_000))
        let value = ACPValue.array([.object([
            "configId": .string("m"), "type": .string("select"), "currentValue": .string(""),
            "options": .array([.object([
                "groupId": .string("g"), "name": .string(String(repeating: "/", count: 200)), "options": choices,
            ])]),
        ])])
        let snapshot = ACPSessionConfiguration(value, position: 1).snapshot
        try #require(snapshot.options != nil, "The list is within the limit of the Node.")

        let reply = try JSONEncoder().encode(SessionOptionsReply(
            timelineID: UUID(), revision: .max, options: snapshot.clientOptions
        ))

        let read = try #require(snapshot.clientOptions?.first).choices
        #expect(read.count == 5_000)
        #expect(read.allSatisfy { $0.group == String(repeating: "/", count: 20) && $0.groupTruncated == true })
        #expect(reply.count > 400_000 && reply.count <= GnosticWirePayload.maximumLargeValueBytes)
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
