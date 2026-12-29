// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
@testable import GnosticACPFrontend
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
            "GNOSTIC_ACP_FIXTURE_MCP": "1",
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
            #expect(mismatched.result == nil)

            // This option is advertised, but the Runtime refuses to apply it.
            let refused = try await set("model-choice", to: "restricted", on: harness)
            #expect(refused.error?.code == -32602)
            // The fixture echoes its dynamically minted gateway credential. Never log it on failure.
            let safe = refused.error?.message == "The Runtime refused the Session option."
            #expect(safe)
            #expect(refused.result == nil)
            let unknown = try await set("not-a-choice", to: "deep", on: harness)
            #expect(unknown.error?.code == -32602)

            let params = #"{"cwd":"\#(harness.scratch.path)","mcpServers":[]}"#
            let second = await harness.send("session/new", params)
            let other = try #require(await harness.wire.response(id: second, timeout: .seconds(20)))
            try checkOptions(other.result, model: "compact", effort: "low")
            #expect(fields(other.result)["sessionId"] != .string(harness.sessionID))

            let prompt = await harness.prompt("Check the configured Session")
            let answer = try #require(await harness.wire.response(id: prompt, timeout: .seconds(20)))
            #expect(answer.error == nil)
            let used = try String(contentsOf: prompted, encoding: .utf8).split(whereSeparator: \.isNewline)
            let sessions = try String(contentsOf: opened, encoding: .utf8).split(whereSeparator: \.isNewline)
            // Startup hydrates the manifest Timeline before the editor opens either Session.
            try #require(sessions.count == 3)
            #expect(used.count == 1 && used.first == sessions[1])

            try await harness.restartNode()
            let fresh = try await harness.openSecondConnection(restarted: true)
            let resume = #"{"sessionId":"\#(harness.sessionID)","cwd":"\#(harness.scratch.path)","mcpServers":[]}"#
            let id = await fresh.send("session/resume", resume)
            let resumed = try #require(await fresh.wire.response(id: id, timeout: .seconds(20)))
            try checkOptions(resumed.result, model: "deep", effort: "high", autoSummary: true)
        }
    }

    @Test(.timeLimit(.minutes(2)))
    func uncertainChangeIsNeverResent() async throws {
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("config-wire-\(UUID())")
        defer { try? FileManager.default.removeItem(at: log) }
        try await withHarness(environment: [
            "GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "1",
            "GNOSTIC_ACP_FIXTURE_MALFORMED_CONFIG_RESPONSE": "1",
            "GNOSTIC_ACP_FIXTURE_WIRE_LOG_FILE": log.path,
        ]) { harness in
            let failed = try await set("model-choice", to: "deep", on: harness)
            #expect(failed.result == nil)
            #expect(failed.error?.message.contains("unknown") == true)
            let stale = try await set("model-choice", to: "compact", on: harness)
            #expect(stale.result == nil)
            #expect(stale.error?.message.contains("unknown") == true)
            let params = #"{"sessionId":"\#(harness.sessionID)","cwd":"\#(harness.scratch.path)","mcpServers":[]}"#
            let id = await harness.send("session/resume", params)
            let refreshed = try #require(await harness.wire.response(id: id, timeout: .seconds(20)))
            try checkOptions(refreshed.result, model: "deep", effort: "low")
            let calls = try String(contentsOf: log, encoding: .utf8).split(whereSeparator: \.isNewline)
            #expect(calls == ["set_config_option"])
        }
    }

    @Test(.timeLimit(.minutes(2)))
    func noInventedOptionsForAnUnconfiguredRuntime() async throws {
        try await withHarness(environment: [:]) { harness in
            let created = try #require(await harness.wire.response(id: 2, timeout: .seconds(2)))
            #expect(fields(created.result)["configOptions"] == nil)
            let unsupported = try await set("model-choice", to: "deep", on: harness)
            #expect(unsupported.error?.code == -32602)
            #expect(unsupported.result == nil)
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
            let prefix = "session/update "
            let deadline = ContinuousClock.now + .seconds(10)
            repeat {
                for line in await harness.wire.notificationsAfterBoundary() where line.hasPrefix(prefix) {
                    let data = Data(line.dropFirst(prefix.count).utf8)
                    let params = fields(try JSONDecoder().decode(GnosticJSONValue.self, from: data))
                    let update = params["update"]
                    guard fields(update)["sessionUpdate"] == .string("config_option_update") else { continue }
                    #expect(params["sessionId"] == .string(harness.sessionID))
                    #expect(fields(fields(update)["_meta"])["origin"] == .string("idle"))
                    try checkOptions(update, model: "deep", effort: "high")
                    return
                }
                try await Task.sleep(for: .milliseconds(20))
            } while ContinuousClock.now < deadline
            Issue.record("Missing Runtime-initiated config_option_update on an idle Session")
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
            #expect(failed.result == nil)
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

    @Test(.timeLimit(.minutes(2)))
    func oversizedOpenRecoversByEditorID() async throws {
        let flag = FileManager.default.temporaryDirectory.appendingPathComponent("large-config-\(UUID())")
        let opened = FileManager.default.temporaryDirectory.appendingPathComponent("config-open-\(UUID())")
        defer {
            try? FileManager.default.removeItem(at: flag)
            try? FileManager.default.removeItem(at: opened)
        }
        try await withHarness(environment: [
            "GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "1",
            "GNOSTIC_ACP_FIXTURE_LARGE_CONFIG_FILE": flag.path,
            "GNOSTIC_ACP_FIXTURE_NEW_SESSION_FILE": opened.path,
        ]) { harness in
            try Data().write(to: flag)
            let attempt = await harness.send("session/new", #"{"cwd":"\#(harness.scratch.path)","mcpServers":[]}"#)
            let failed = try #require(await harness.wire.response(id: attempt, timeout: .seconds(20)))
            #expect(failed.result == nil)
            guard case let .string(id)? = fields(failed.error?.data)["sessionId"] else {
                Issue.record("A confirmed Runtime Session has no editor ID for recovery")
                return
            }
            #expect(id != harness.sessionID)
            try FileManager.default.removeItem(at: flag)
            let params = #"{"sessionId":"\#(id)","cwd":"\#(harness.scratch.path)","mcpServers":[]}"#
            let resume = await harness.send("session/resume", params)
            let recovered = try #require(await harness.wire.response(id: resume, timeout: .seconds(20)))
            try checkOptions(recovered.result, model: "compact", effort: "low")
            #expect(await harness.timelineCount() == 3)
            #expect(try String(contentsOf: opened, encoding: .utf8).split(separator: "\n").count == 3)
        }
    }

    @Test(.timeLimit(.minutes(2)))
    func registryFailurePrecedesRuntimeCreation() async throws {
        let opened = FileManager.default.temporaryDirectory.appendingPathComponent("config-open-\(UUID())")
        defer { try? FileManager.default.removeItem(at: opened) }
        try await withHarness(environment: ["GNOSTIC_ACP_FIXTURE_NEW_SESSION_FILE": opened.path]) { harness in
            let lock = harness.scratch.appendingPathComponent(".acp-sessions.json.lock")
            try FileManager.default.removeItem(at: lock)
            try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: false)
            let params = #"{"cwd":"\#(harness.scratch.path)","mcpServers":[]}"#
            let attempt = await harness.send("session/new", params)
            let failed = try #require(await harness.wire.response(id: attempt, timeout: .seconds(20)))
            #expect(failed.error != nil)
            try FileManager.default.removeItem(at: lock)
            let retry = await harness.send("session/new", params)
            let created = try #require(await harness.wire.response(id: retry, timeout: .seconds(20)))
            #expect(created.error == nil)
            #expect(try String(contentsOf: opened, encoding: .utf8).split(separator: "\n").count == 3)
        }
    }

    @Test
    func delayedConfigPageCannotRollBackAnObservedChange() async throws {
        try await withHarness(environment: [:]) { harness in
            let registry = ACPSessionRegistry(url: harness.scratch.appendingPathComponent("acp-sessions.json"))
            let record = try #require(await registry.record(id: harness.sessionID))
            let observer = ACPConfigObservation(client: harness.client, registry: registry, publish: { _, _ in })
            let generation = UUID()
            observer.bind(record, providerID: "owner", observation: .init(generation: generation, revision: 3, options: [.string("latest")]))
            let result = try await observer.opened(
                record, providerID: "owner", observation: .init(generation: generation, revision: 2, options: [.string("stale")])
            )
            #expect(result == [.string("latest")])
        }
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
