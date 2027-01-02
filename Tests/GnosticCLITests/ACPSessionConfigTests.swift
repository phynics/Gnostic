// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
@testable import GnosticACPFrontend
@testable import GnosticCore
import GnosticProtocol
import Testing

@Suite("ACP Runtime Session options", .serialized, .enabled(if: ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"] != nil))
@MainActor
struct ACPSessionConfigTests {
    @Test(.timeLimit(.minutes(2)))
    func runtimeChoicesBeforeFirstPrompt() async throws {
        let prompted = FileManager.default.temporaryDirectory.appendingPathComponent("configured-prompt-\(UUID())")
        let opened = FileManager.default.temporaryDirectory.appendingPathComponent("configured-open-\(UUID())")
        defer {
            try? FileManager.default.removeItem(at: prompted)
            try? FileManager.default.removeItem(at: opened)
        }
        try await withHarness(environment: [
            "GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "1",
            "GNOSTIC_ACP_FIXTURE_PROMPT_REQUEST_FILE": prompted.path,
            "GNOSTIC_ACP_FIXTURE_NEW_SESSION_FILE": opened.path,
        ]) { harness in
            let created = try #require(await harness.wire.response(id: 2, timeout: .seconds(2)))
            try checkOptions(created.result, model: "compact", effort: "low")
            let changed = try await set("model-choice", to: "deep", on: harness)
            try checkOptions(changed.result, model: "deep", effort: "low")
            let effort = try await set("effort-choice", to: "high", on: harness)
            try checkOptions(effort.result, model: "deep", effort: "high")

            let flag = #"{"sessionId":"\#(harness.sessionID)","configId":"auto-summary","type":"boolean","value":true}"#
            let setFlag = await harness.send("session/set_config_option", flag)
            let enabled = try #require(await harness.wire.response(id: setFlag, timeout: .seconds(20)))
            try checkOptions(enabled.result, model: "deep", effort: "high", autoSummary: true)
            let mismatched = try await set("auto-summary", to: "false", on: harness)
            #expect(mismatched.error?.code == -32602)

            // This option is advertised, but the Runtime refuses to apply it.
            let refused = try await set("model-choice", to: "restricted", on: harness)
            #expect(refused.error?.code == -32602)
            #expect(refused.error?.message == "Invalid params: Fixture rejected choice")
            let unknown = try await set("not-a-choice", to: "deep", on: harness)
            #expect(unknown.error?.code == -32602)

            let params = #"{"cwd":"\#(harness.scratch.path)","mcpServers":[]}"#
            let second = await harness.send("session/new", params)
            let other = try #require(await harness.wire.response(id: second, timeout: .seconds(20)))
            try checkOptions(other.result, model: "compact", effort: "low")
            #expect(fields(other.result)["sessionId"] != .string(harness.sessionID))

            #expect(try await prompt(on: harness).error == nil)
            let used = try String(contentsOf: prompted, encoding: .utf8).split(whereSeparator: \.isNewline)
            let sessions = try String(contentsOf: opened, encoding: .utf8).split(whereSeparator: \.isNewline)
            // Startup hydrates the manifest Timeline before the editor opens either Session.
            try #require(sessions.count == 3)
            #expect(used.count == 1 && used.first == sessions[1])

            try await harness.restartNode()
            let fresh = try await harness.openSecondConnection(restarted: true)
            let id = await fresh.send("session/resume", resumeParameters(harness))
            let resumed = try #require(await fresh.wire.response(id: id, timeout: .seconds(20)))
            try checkOptions(resumed.result, model: "deep", effort: "high", autoSummary: true)
        }
    }

    @Test(.timeLimit(.minutes(2)), arguments: [true, false])
    func uncertainChangeIsNeverResent(refusesResume: Bool) async throws {
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("config-wire-\(UUID())")
        defer { try? FileManager.default.removeItem(at: log) }
        try await withHarness(environment: [
            "GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "1",
            "GNOSTIC_ACP_FIXTURE_MALFORMED_CONFIG_RESPONSE": "1",
            "GNOSTIC_ACP_FIXTURE_WIRE_LOG_FILE": log.path,
            "GNOSTIC_ACP_FIXTURE_INTERNAL_RESUME_ERROR": refusesResume ? "1" : "0",
        ]) { harness in
            for _ in 0..<2 {
                let failed = try await set("model-choice", to: "deep", on: harness)
                #expect(failed.error?.message.contains("unknown") == true)
            }
            let calls = try String(contentsOf: log, encoding: .utf8).split(whereSeparator: \.isNewline)
            #expect(calls == ["set_config_option"])
            #expect(try await prompt(on: harness).error == nil)

            let resumed = try await resume(harness)
            #expect(resumed.error == nil)
            if refusesResume {
                #expect(fields(resumed.result)["configOptions"] == nil)
            } else {
                try checkOptions(resumed.result, model: "deep", effort: "low")
            }
            #expect(try await prompt(on: harness).error == nil)
        }
    }

    /// The prompt depends on the model that the user chose. A later change of
    /// another option is not confirmed, so the Node does not know the options.
    @Test(.timeLimit(.minutes(2)), arguments: [true, false])
    func unknownOptionsAreReadBeforeAPromptThatDependsOnThem(readFails: Bool) async throws {
        let fault = FileManager.default.temporaryDirectory.appendingPathComponent("unread-\(UUID())")
        let resumes = fault.appendingPathExtension("resumes")
        let prompted = fault.appendingPathExtension("prompted")
        defer { [fault, resumes, prompted].forEach { try? FileManager.default.removeItem(at: $0) } }
        try await withHarness(environment: [
            "GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "1",
            "GNOSTIC_ACP_FIXTURE_MALFORMED_CONFIG_RESPONSE": "effort-choice",
            "GNOSTIC_ACP_FIXTURE_RESUME_FAULT_FILE": fault.path,
            "GNOSTIC_ACP_FIXTURE_RESUME_REQUEST_FILE": resumes.path,
            "GNOSTIC_ACP_FIXTURE_PROMPT_REQUEST_FILE": prompted.path,
        ]) { harness in
            try checkOptions(try await set("model-choice", to: "deep", on: harness).result, model: "deep", effort: "low")
            #expect(try await set("effort-choice", to: "high", on: harness).error?.message.contains("unknown") == true)
            if readFails {
                try Data().write(to: fault)
                let refused = try await prompt(on: harness)
                #expect(fields(refused.error?.data)["gnosticCode"] == .string("sessionOptionsUnknown"))
                #expect(lines(in: resumes) == 1)
                #expect(lines(in: prompted) == 0, "The refused prompt reached the Runtime.")
                try FileManager.default.removeItem(at: fault)
            }
            // The Node reads the options once, finds the chosen model and sends the prompt.
            #expect(try await prompt(on: harness).error == nil)
            #expect(lines(in: resumes) == (readFails ? 2 : 1))
            #expect(try await prompt(on: harness).error == nil)
            #expect(lines(in: resumes) == (readFails ? 2 : 1), "Known options are not read again.")
            #expect(lines(in: prompted) == 2)
        }
    }

    /// The Runtime reports no options when it resumes an active Session, so no
    /// read makes them known again. The editor goes on after it dropped the choice.
    @Test(.timeLimit(.minutes(2)), arguments: [true, false])
    func editorGoesOnWhenTheRuntimeKeepsOmittingItsOptions(restartsFrontend: Bool) async throws {
        try await withHarness(environment: [
            "GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "1",
            "GNOSTIC_ACP_FIXTURE_MALFORMED_CONFIG_RESPONSE": "effort-choice",
            "GNOSTIC_ACP_FIXTURE_RESUME_OMITS_OPTIONS": "1",
        ]) { harness in
            try checkOptions(try await set("model-choice", to: "deep", on: harness).result, model: "deep", effort: "low")
            #expect(try await set("effort-choice", to: "high", on: harness).error?.message.contains("unknown") == true)
            for _ in 0..<2 {
                let refused = try await prompt(on: harness)
                #expect(fields(refused.error?.data)["gnosticCode"] == .string("sessionOptionsUnknown"))
                #expect(refused.error?.message.contains("Send a new prompt") == true)
            }
            if restartsFrontend {
                let editor = try await harness.openSecondConnection(restarted: true)
                let reopened = await editor.send("session/resume", resumeParameters(harness))
                #expect(try #require(await editor.wire.response(id: reopened, timeout: .seconds(20))).error == nil)
                let next = await editor.prompt("Go on with the options of the Runtime")
                #expect(try #require(await editor.wire.response(id: next, timeout: .seconds(20))).error == nil)
            } else {
                let close = await harness.send("session/close", #"{"sessionId":"\#(harness.sessionID)"}"#)
                _ = try #require(await harness.wire.response(id: close, timeout: .seconds(20)))
                #expect(try await resume(harness).error == nil)
                #expect(try await prompt(on: harness).error == nil)
            }
        }
    }

    /// A 0.6.0 `gnostic acp` does not know `sessionOptionsUnknown`. Its dispatcher
    /// is the same as this one, so a reason code that this one does not know
    /// stands for it. The Node is simulated, to send such a code with the message
    /// of a real Node.
    @Test(.timeLimit(.minutes(2)))
    func olderFrontendShowsTheMessageOfTheNode() async throws {
        let message = TurnError.terminal(
            timelineID: UUID(), clientTurnID: "turn", code: "sessionOptionsUnknown", detail: "private detail",
            retryable: false
        ).publicMessage
        #expect(message == "The Session options are unknown, so the prompt was not sent. Send a new prompt to read "
            + "them again. If that fails too, restart gnostic acp, or close and resume the Session.")

        let namespace = "acp-options-\(UUID().uuidString.lowercased())"
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("gnostic-acp-options-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let runtimeID = UUID.makeVersion4(), timelineID = UUID.makeVersion4(), nodeID = UUID.makeVersion4()
        let node = try TestBroker.makeManager(name: "node", namespace: namespace)
        let turns = try await node.registerCallHandler(
            operation: TurnProvider.turnOperation, context: node.identity
        ) { _ in .failure(code: 500, reasonCode: "reasonOfALaterRelease", message: message) }
        let replays = try await node.registerCallHandler(
            operation: TurnProvider.replayOperation, context: node.identity
        ) { _ in .failure(code: 503, message: "not now") }
        defer { turns.cancel(); replays.cancel() }
        node.publishAdvertise(GnosticRuntimeInstanceObject(
            id: runtimeID, name: "Runtime", kind: "fixture", nodeID: nodeID, rawCapabilities: ["session": .dictionary([:])]
        ))
        node.publishAdvertise(GnosticTimelineObject(
            id: timelineID, title: "Timeline", runtimeInstanceID: runtimeID, createdAt: .now, updatedAt: .now
        ))
        try await node.startAndWaitUntilReady()

        let client = try RemoteTurnClient(host: "127.0.0.1", port: TestBroker.port, namespace: namespace, transport: TestBroker.transport)
        try await client.connect()
        while await client.listNetworkObjects().count < 2 { try await Task.sleep(for: .milliseconds(100)) }
        let registry = ACPSessionRegistry(url: scratch.appendingPathComponent("acp-sessions.json"))
        let session = try await registry.create(
            profileFingerprint: "\(namespace):\(runtimeID.uuidString.lowercased())", runtimeInstanceID: runtimeID,
            timelineID: timelineID, cwd: scratch.path, title: "Timeline", nodeID: nodeID
        ).id
        let wire = ACPWireCapture()
        let dispatcher = ACPDispatcher(
            client: client,
            registry: registry,
            requestedRuntimeID: runtimeID,
            publish: { method, params in wire.record(notification: method, params: params) },
            requestPermission: { _ in throw CancellationError() }
        )
        let connection = JSONRPCSession(
            handler: { request in try await dispatcher.handle(request) },
            output: { data in wire.record(frame: data) },
            initialize: { try await dispatcher.initialize() }
        )
        await connection.receive(Data((
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":2}}"# + "\n"
                + #"{"jsonrpc":"2.0","id":2,"method":"session/prompt","params":{"sessionId":"\#(session)","#
                + #""prompt":[{"type":"text","text":"go"}]}}"# + "\n"
        ).utf8))
        let response = try #require(await wire.response(id: 2, timeout: .seconds(30)))
        let notifications = await wire.notificationsAfterBoundary()
        await connection.finish()
        await client.stop()
        await node.stopAndWait()

        #expect(response.error?.code == JSONRPCErrorCode.invalidState.rawValue)
        #expect(response.error?.message
            == "The serve rejected the operation: \(message) (reasonOfALaterRelease, status 500).")
        #expect(response.error?.data == nil)
        #expect(notifications.contains { $0.contains(#""state":"idle""#) && $0.contains(#""stopReason":"error""#) })
    }

    @Test(.timeLimit(.minutes(2)), arguments: ["", "oversized", "malformed"])
    func sessionWithoutUsableOptions(_ reported: String) async throws {
        try await withHarness(environment: ["GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": reported]) { harness in
            let created = try #require(await harness.wire.response(id: 2, timeout: .seconds(2)))
            #expect(fields(created.result)["configOptions"] == nil)
            #expect(try await set("model-choice", to: "deep", on: harness).error?.code == -32602)
            #expect(try await prompt(on: harness).error == nil)
        }
    }

    @Test(.timeLimit(.minutes(2)))
    func nodeRestartsUnderAnOpenEditor() async throws {
        try await withHarness(environment: ["GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "forget"]) { harness in
            try await harness.restartNode()
            #expect(try await prompt(on: harness).error == nil, "A user who changed nothing can go on.")

            try checkOptions(try await set("model-choice", to: "deep", on: harness).result, model: "deep", effort: "low")
            #expect(try await prompt(on: harness).error == nil)
            try await harness.restartNode()
            await harness.wire.markBoundary()
            let refused = try await prompt(on: harness)
            #expect(fields(refused.error?.data)["gnosticCode"] == .string("sessionOptionsChanged"))
            try checkOptions(try await optionUpdate(on: harness), model: "compact", effort: "low")
            #expect(try await prompt(on: harness).error == nil, "The lost choice is refused once.")
        }
    }

    @Test(.timeLimit(.minutes(2)))
    func refusedResumeDoesNotBlockTheConversation() async throws {
        let fault = FileManager.default.temporaryDirectory.appendingPathComponent("fault-\(UUID())")
        let prompted = fault.appendingPathExtension("prompted")
        defer { [fault, prompted].forEach { try? FileManager.default.removeItem(at: $0) } }
        try await withHarness(environment: [
            "GNOSTIC_ACP_FIXTURE_RESUME_FAULT_FILE": fault.path, "GNOSTIC_ACP_FIXTURE_PROMPT_REQUEST_FILE": prompted.path,
        ]) { harness in
            #expect(try await prompt(on: harness).error == nil)
            try await harness.restartNode()
            try Data().write(to: fault)
            let editor = try await harness.openSecondConnection(restarted: true)
            let reopened = await editor.send("session/resume", resumeParameters(harness))
            #expect(try #require(await editor.wire.response(id: reopened, timeout: .seconds(20))).error == nil)
            try FileManager.default.removeItem(at: fault)
            let next = await editor.prompt("Go on after the repair")
            #expect(try #require(await editor.wire.response(id: next, timeout: .seconds(20))).error == nil)
            let sessions = try String(contentsOf: prompted, encoding: .utf8).split(whereSeparator: \.isNewline)
            #expect(sessions.count == 2 && Set(sessions).count == 1)
        }
    }

    @Test(.timeLimit(.minutes(2)))
    func closedSessionIsUsableAfterAResume() async throws {
        try await withHarness(environment: ["GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "1"]) { harness in
            let close = await harness.send("session/close", #"{"sessionId":"\#(harness.sessionID)"}"#)
            _ = try #require(await harness.wire.response(id: close, timeout: .seconds(20)))
            #expect(try await harness.isEnded(harness.sessionID))
            #expect(try await set("model-choice", to: "deep", on: harness).error?.message.contains("Resume") == true)
            try checkOptions(try await resume(harness).result, model: "compact", effort: "low")
            #expect(try await !harness.isEnded(harness.sessionID))
            try checkOptions(try await set("model-choice", to: "deep", on: harness).result, model: "deep", effort: "low")
        }
    }

    @Test(.timeLimit(.minutes(2)))
    func runtimeChangesOptionsOutsideATurn() async throws {
        let trigger = FileManager.default.temporaryDirectory.appendingPathComponent("option-update-\(UUID())")
        defer { try? FileManager.default.removeItem(at: trigger) }
        try await withHarness(environment: [
            "GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "1",
            "GNOSTIC_ACP_FIXTURE_CONFIG_TRIGGER": trigger.path,
        ]) { harness in
            await harness.wire.markBoundary()
            try Data().write(to: trigger)
            try checkOptions(try await optionUpdate(on: harness), model: "deep", effort: "high")
        }
    }

    @Test(.timeLimit(.minutes(2)))
    func refusedOpenLeavesOneUsableBindingAfterRetry() async throws {
        let refuse = FileManager.default.temporaryDirectory.appendingPathComponent("refuse-new-\(UUID())")
        let opened = FileManager.default.temporaryDirectory.appendingPathComponent("opened-\(UUID())")
        defer {
            try? FileManager.default.removeItem(at: refuse)
            try? FileManager.default.removeItem(at: opened)
        }
        try await withHarness(environment: [
            "GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "1",
            "GNOSTIC_ACP_FIXTURE_REFUSE_NEW_FILE": refuse.path,
            "GNOSTIC_ACP_FIXTURE_NEW_SESSION_FILE": opened.path,
        ]) { harness in
            let params = #"{"cwd":"\#(harness.scratch.path)","mcpServers":[]}"#
            try Data().write(to: refuse)
            let attempt = await harness.send("session/new", params)
            let failed = try #require(await harness.wire.response(id: attempt, timeout: .seconds(20)))
            #expect(failed.error?.message.contains("Timeline") == true)
            try FileManager.default.removeItem(at: refuse)
            let retry = await harness.send("session/new", params)
            let created = try #require(await harness.wire.response(id: retry, timeout: .seconds(20)))
            try checkOptions(created.result, model: "compact", effort: "low")
            let retryID = try #require(fields(created.result)["sessionId"])
            let list = await harness.send("session/list", "{}")
            let listed = try #require(await harness.wire.response(id: list, timeout: .seconds(20)))
            guard case let .array(sessions)? = fields(listed.result)["sessions"] else {
                Issue.record("No Session list after retry")
                return
            }
            #expect(sessions.count == 2)
            #expect(Set(sessions.compactMap { fields($0)["sessionId"] }) == [.string(harness.sessionID), retryID])
            let runtimeOpens = try String(contentsOf: opened, encoding: .utf8).split(whereSeparator: \.isNewline)
            // The configured Timeline, the harness Session, and the successful retry.
            #expect(runtimeOpens.count == 3)
        }
    }

    private func lines(in file: URL) -> Int {
        ((try? String(contentsOf: file, encoding: .utf8)) ?? "").split(whereSeparator: \.isNewline).count
    }

    private func withHarness(
        environment: [String: String],
        _ body: @MainActor (ACPFrontendHarness) async throws -> Void
    ) async throws {
        let harness = try #require(await ACPFrontendHarness.start(environment: environment))
        do {
            try await body(harness)
        } catch {
            await harness.tearDown()
            throw error
        }
        await harness.tearDown()
    }

    private func set(_ config: String, to value: String, on harness: ACPFrontendHarness) async throws -> JSONRPCResponse {
        let params = #"{"sessionId":"\#(harness.sessionID)","configId":"\#(config)","type":"id","value":"\#(value)"}"#
        let id = await harness.send("session/set_config_option", params)
        return try #require(await harness.wire.response(id: id, timeout: .seconds(20)))
    }

    private func prompt(on harness: ACPFrontendHarness) async throws -> JSONRPCResponse {
        let id = await harness.prompt("Check the configured Session")
        return try #require(await harness.wire.response(id: id, timeout: .seconds(20)))
    }

    private func resumeParameters(_ harness: ACPFrontendHarness) -> String {
        #"{"sessionId":"\#(harness.sessionID)","cwd":"\#(harness.scratch.path)","mcpServers":[]}"#
    }

    private func resume(_ harness: ACPFrontendHarness) async throws -> JSONRPCResponse {
        let id = await harness.send("session/resume", resumeParameters(harness))
        return try #require(await harness.wire.response(id: id, timeout: .seconds(20)))
    }

    /// The last `config_option_update` that the editor got after the boundary.
    private func optionUpdate(on harness: ACPFrontendHarness) async throws -> GnosticJSONValue? {
        let prefix = "session/update "
        for _ in 0..<30 {
            let updates = await harness.wire.notificationsAfterBoundary().filter { $0.hasPrefix(prefix) }.compactMap {
                try? JSONDecoder().decode(GnosticJSONValue.self, from: Data($0.dropFirst(prefix.count).utf8))
            }.filter { fields(fields($0)["update"])["sessionUpdate"] == .string("config_option_update") }
            if let last = updates.last {
                #expect(fields(last)["sessionId"] == .string(harness.sessionID))
                return fields(last)["update"]
            }
        }
        return nil
    }

    private func fields(_ value: GnosticJSONValue?) -> [String: GnosticJSONValue] {
        guard case let .dictionary(fields)? = value else { return [:] }
        return fields
    }

    private func checkOptions(
        _ result: GnosticJSONValue?, model: String, effort: String, autoSummary: Bool = false
    ) throws {
        let options = try #require(fields(result)["configOptions"])
        guard case let .array(items) = options else {
            Issue.record("Expected an array of Session options")
            return
        }
        try #require(items.count == 3)
        let models = fields(items[0])
        #expect(models["category"] == .string("model"))
        #expect(models["configId"] == .string("model-choice"))
        #expect(models["description"] == .string(String(repeating: "m", count: 2500)))
        #expect(models["type"] == .string("select"))
        #expect(models["currentValue"] == .string(model))
        let choices = ["compact", "deep", "restricted"]
        #expect(models["options"] == .array(choices.map { .dictionary(["name": .string($0), "value": .string($0)]) }))
        #expect(fields(models["_meta"])["fixture"] == .string("runtime"))
        let efforts = fields(items[1])
        #expect(efforts["category"] == .string("thought_level"))
        #expect(efforts["configId"] == .string("effort-choice"))
        #expect(efforts["currentValue"] == .string(effort))
        let values = model == "deep" ? ["low", "high"] : ["low"]
        #expect(efforts["options"] == .array(values.map { .dictionary(["name": .string($0), "value": .string($0)]) }))
        let flag = fields(items[2])
        #expect(flag["configId"] == .string("auto-summary"))
        #expect(flag["type"] == .string("boolean"))
        #expect(flag["currentValue"] == .boolean(autoSummary))
    }
}
