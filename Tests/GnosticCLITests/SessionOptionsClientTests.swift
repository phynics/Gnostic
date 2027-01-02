// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticClient
@testable import GnosticCore
import GnosticProtocol
import Testing

/// The Session options of a Runtime, read and changed by a native client (#1057).
@Suite("Session options of a native client", .serialized, .enabled(if: ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"] != nil))
@MainActor
struct SessionOptionsClientTests {
    @Test(.timeLimit(.minutes(2)))
    func changesAnOptionAndSeesTheNewChoices() async throws {
        let node = try TimelineTestNode(extraTimelines: 1)
        node.fixtureEnvironment = ["GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "1"]
        try await TimelineTestNode.run(node) { node in
            try await node.withSession { session in
                let client = try session.timelineClient(timeout: .seconds(5), runtimeStartTimeout: .seconds(20))
                let timelineID = node.timelineIDs[0]

                let first = try await client.sessionOptions(timelineID: timelineID)
                #expect(first.timelineID == timelineID)
                let options = try #require(first.options)
                #expect(options.map(\.id) == ["model-choice", "effort-choice", "auto-summary"])
                #expect(options.map(\.type) == ["select", "select", "boolean"])
                #expect(options.allSatisfy { $0.isSupported })
                let model = options[0]
                #expect(model.name == "Model")
                #expect(model.category == "model")
                // Larger than one ordinary message, so the reply uses the large budget.
                #expect(model.description == String(repeating: "m", count: 2500))
                #expect(model.currentValue == .choice("compact"))
                #expect(model.choices.map(\.value) == ["compact", "deep", "restricted"])
                #expect(options[1].choices.map(\.value) == ["low"])
                #expect(options[2].currentValue == .toggle(false))
                #expect(options[2].choices.isEmpty)

                let changed = try await client.setSessionOption("model-choice", to: .choice("deep"), timelineID: timelineID)
                #expect(changed.revision > first.revision)
                #expect(changed.options?.first?.currentValue == .choice("deep"))
                #expect(changed.options?[1].choices.map(\.value) == ["low", "high"])
                let flagged = try await client.setSessionOption("auto-summary", to: .toggle(true), timelineID: timelineID)
                #expect(flagged.options?[2].currentValue == .toggle(true))

                // The option is advertised, and the Runtime refuses to apply it.
                await expectRefusal("runtimeConfigRejected.-32602", 400) {
                    try await client.setSessionOption("model-choice", to: .choice("restricted"), timelineID: timelineID)
                }
                await expectRefusal("invalidOption", 400) {
                    try await client.setSessionOption("model-choice", to: .toggle(true), timelineID: timelineID)
                }

                let other = try await client.sessionOptions(timelineID: node.timelineIDs[1])
                #expect(other.options?.first?.currentValue == .choice("compact"))
                let read = try await client.sessionOptions(timelineID: timelineID)
                #expect(read.options?.first?.currentValue == .choice("deep"))
            }
        }
    }

    /// A list of exactly the largest size that a Node keeps arrives whole. One
    /// byte more, and the Node keeps none of it.
    @Test(.timeLimit(.minutes(2)), arguments: [65_536, 65_537])
    func largestOptionListArrives(bytes: Int) async throws {
        let values = (0..<2_300).map { String(format: "%04d", $0) }
        func list(groupName: String) -> [GnosticJSONValue] {
            [.dictionary([
                "configId": "model-choice", "name": "Model", "type": "select", "currentValue": "0000",
                "options": .array([.dictionary([
                    "groupId": "all", "name": .string(groupName),
                    "options": .array(values.map { .dictionary(["value": .string($0), "name": "n"]) }),
                ])]),
            ])]
        }
        let padding = bytes - (try JSONEncoder().encode(list(groupName: "")).count)
        try #require(padding > 64)
        let encoded = try JSONEncoder().encode(list(groupName: String(repeating: "g", count: padding)))
        #expect(encoded.count == bytes)

        try await withOptions(encoded) { client, node in
            let option = try await client.sessionOptions(timelineID: node.timelineID).options?.first
            guard bytes <= 65_536 else {
                #expect(option == nil)
                return
            }
            let choices = try #require(option).choices
            #expect(choices.map(\.value) == values)
            let label = String(repeating: "g", count: 40)
            #expect(choices.allSatisfy { $0.name == "n" && $0.group == label && $0.groupTruncated == true })
        }
    }

    /// A choice that the Runtime advertises can be longer than an ordinary
    /// request.
    @Test(.timeLimit(.minutes(2)))
    func longAdvertisedChoiceCanBeChosen() async throws {
        let long = String(repeating: "v", count: 30_000)
        let list: [GnosticJSONValue] = [.dictionary([
            "configId": "model-choice", "name": "Model", "type": "select", "currentValue": "short",
            "options": .array(["short", long].map { .dictionary(["value": .string($0), "name": "n"]) }),
        ])]
        try await withOptions(JSONEncoder().encode(list)) { client, node in
            let changed = try await client.setSessionOption("model-choice", to: .choice(long), timelineID: node.timelineID)
            #expect(changed.options?.first?.currentValue == .choice(long))

            // No list that a Node keeps has a value of this size, so it is not sent.
            await expectRefusal("callNotSent", 400) {
                try await client.setSessionOption(
                    "model-choice", to: .choice(String(repeating: "v", count: 70_000)), timelineID: node.timelineID
                )
            }
        }
    }

    /// A Node whose Runtime reports the option list `encoded`.
    private func withOptions(
        _ encoded: Data, _ body: (GnosticTimelineClient, TimelineTestNode) async throws -> Void
    ) async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("options-list-\(UUID())")
        defer { try? FileManager.default.removeItem(at: file) }
        try encoded.write(to: file)
        let node = try TimelineTestNode()
        node.fixtureEnvironment = [
            "GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "file", "GNOSTIC_ACP_FIXTURE_CONFIG_FILE": file.path,
        ]
        try await TimelineTestNode.run(node) { node in
            try await node.withSession { session in
                try await body(session.timelineClient(timeout: .seconds(5), runtimeStartTimeout: .seconds(20)), node)
            }
        }
    }

    /// The Runtime applies the change and its reply is lost. Nobody sends the
    /// change again.
    @Test(.timeLimit(.minutes(2)))
    func unconfirmedChangeIsNeverResent() async throws {
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("options-wire-\(UUID())")
        defer { try? FileManager.default.removeItem(at: log) }
        let node = try TimelineTestNode()
        node.fixtureEnvironment = [
            "GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "1",
            "GNOSTIC_ACP_FIXTURE_MALFORMED_CONFIG_RESPONSE": "model-choice",
            "GNOSTIC_ACP_FIXTURE_WIRE_LOG_FILE": log.path,
        ]
        try await TimelineTestNode.run(node) { node in
            try await node.withSession { session in
                let client = try session.timelineClient(timeout: .seconds(5), runtimeStartTimeout: .seconds(20))
                await expectRefusal("configOutcomeUnknown", 502) {
                    try await client.setSessionOption("model-choice", to: .choice("deep"), timelineID: node.timelineID)
                }
                #expect(try changes(in: log) == 1)
                // The client reads again, and the Node resumes the Session for it.
                let read = try await client.sessionOptions(timelineID: node.timelineID)
                #expect(read.options?.first?.currentValue == .choice("deep"))
                #expect(try changes(in: log) == 1)
            }
        }
    }

    /// The answer of the Node does not reach the client in time.
    @Test(.timeLimit(.minutes(2)))
    func timedOutChangeIsNeverResent() async throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("options-slow-\(UUID())")
        let log = scratch.appendingPathExtension("wire")
        defer { [scratch, log].forEach { try? FileManager.default.removeItem(at: $0) } }
        let node = try TimelineTestNode()
        node.fixtureEnvironment = [
            "GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "1",
            "GNOSTIC_ACP_FIXTURE_SLOW_REQUEST": "set",
            "GNOSTIC_ACP_FIXTURE_SLOW_REQUEST_FILE": scratch.path,
            "GNOSTIC_ACP_FIXTURE_SLOW_REQUEST_MS": "3000",
            "GNOSTIC_ACP_FIXTURE_WIRE_LOG_FILE": log.path,
        ]
        try await TimelineTestNode.run(node) { node in
            try await node.withSession { session in
                let hasty = try session.timelineClient(timeout: .seconds(1), runtimeStartTimeout: .seconds(1))
                let patient = try session.timelineClient(timeout: .seconds(5), runtimeStartTimeout: .seconds(20))
                _ = try await patient.sessionOptions(timelineID: node.timelineID)
                await #expect(throws: GnosticClientError.callFailed(reasonCode: "callTimedOut", statusCode: 504, retryable: true)) {
                    try await hasty.setSessionOption("model-choice", to: .choice("deep"), timelineID: node.timelineID)
                }
                // The read waits for the change, which the Runtime still answers.
                let read = try await patient.sessionOptions(timelineID: node.timelineID)
                #expect(read.options?.first?.currentValue == .choice("deep"))
                #expect(try changes(in: log) == 1)
            }
        }
    }

    private func changes(in log: URL) throws -> Int {
        try String(contentsOf: log, encoding: .utf8).split(whereSeparator: \.isNewline)
            .filter { $0 == "set_config_option" }.count
    }

    /// A 0.6.0 Node subscribes to no such operation, and a Node answers nothing
    /// for a call that none of its handlers takes. The Node here advertises a
    /// Timeline and its Runtime as a 0.6.0 Node does, and registers no handler.
    @Test(.timeLimit(.minutes(1)))
    func nodeWithoutTheOperationLeavesTheCallUnanswered() async throws {
        let namespace = "options-old-node-\(UUID().uuidString.lowercased())"
        let runtimeID = UUID.makeVersion4(), timelineID = UUID.makeVersion4(), nodeID = UUID.makeVersion4()
        let node = try TestBroker.makeManager(name: "older node", namespace: namespace)
        node.publishAdvertise(GnosticRuntimeInstanceObject(
            id: runtimeID, name: "Runtime", kind: "fixture", nodeID: nodeID, rawCapabilities: ["session": .dictionary([:])]
        ))
        node.publishAdvertise(GnosticTimelineObject(
            id: timelineID, title: "Timeline", runtimeInstanceID: runtimeID, createdAt: .now, updatedAt: .now
        ))
        try await node.startAndWaitUntilReady()

        let session = try GnosticConsumerSession(broker: .test(namespace: namespace))
        do {
            try await session.start()
            try await session.discover()
            let client = try session.timelineClient(timeout: .seconds(2), runtimeStartTimeout: .seconds(2))
            let timedOut = GnosticClientError.callFailed(reasonCode: "callTimedOut", statusCode: 504, retryable: true)
            await #expect(throws: timedOut) {
                try await client.sessionOptions(timelineID: timelineID)
            }
            await #expect(throws: timedOut) {
                try await client.setSessionOption("model-choice", to: .choice("deep"), timelineID: timelineID)
            }
        } catch {
            await session.stop()
            await node.stopAndWait()
            throw error
        }
        await session.stop()
        await node.stopAndWait()
    }
}
