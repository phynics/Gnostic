// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import Foundation
@testable import GnosticACPFrontend
import GnosticCore
import GnosticProtocol
import Synchronization
import Testing

@Suite("ACP Runtime Session options", .serialized, .enabled(if: ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"] != nil))
@MainActor
struct ACPSessionConfigTests {
    @Test(.timeLimit(.minutes(2)), arguments: ["matching", "mismatch", "updateOnly"])
    func configRecheckOpeningMetadata(_ mode: String) async throws {
        try await withHarness(environment: [
            "GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "1",
            "GNOSTIC_ACP_FIXTURE_CONFIG_BEFORE_NEW": mode == "mismatch" ? "1" : "matching",
            "GNOSTIC_ACP_FIXTURE_OMIT_OPEN_OPTIONS": mode == "updateOnly" ? "1" : "0",
        ]) { harness in
            let created = try #require(await harness.wire.response(id: 2, timeout: .seconds(2)))
            try checkOptions(created.result, model: "compact", effort: "low")
            let prefix = "session/update "
            let notices = await harness.wire.notificationsAfterBoundary().filter {
                $0.hasPrefix(prefix) && $0.contains("config_option_update") && $0.contains("before-new")
            }
            #expect(notices.count == (mode == "mismatch" ? 0 : 1))
            if let notice = notices.first {
                let data = Data(notice.dropFirst(prefix.count).utf8)
                let params = fields(try JSONDecoder().decode(GnosticJSONValue.self, from: data))
                #expect(params["sessionId"] == .string(harness.sessionID))
                try checkOptions(params["update"], model: "compact", effort: "low")
            }
        }
    }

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
            #expect(stale.error?.message.contains("Resume") == true)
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
            try await checkIdleUpdate(on: harness, trigger: trigger)
        }
    }

    private func checkIdleUpdate(on harness: ACPFrontendHarness, trigger: URL) async throws {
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

    @Test(.timeLimit(.minutes(2)))
    func closedSessionCanResumeSetAndReceiveUpdates() async throws {
        let trigger = FileManager.default.temporaryDirectory.appendingPathComponent("resume-update-\(UUID())")
        defer { try? FileManager.default.removeItem(at: trigger) }
        try await withHarness(environment: [
            "GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "1",
            "GNOSTIC_ACP_FIXTURE_REPLY_ONLY": "1",
            "GNOSTIC_ACP_FIXTURE_CONFIG_TRIGGER": trigger.path,
        ]) { harness in
            let close = await harness.send("session/close", #"{"sessionId":"\#(harness.sessionID)"}"#)
            let closed = try #require(await harness.wire.response(id: close, timeout: .seconds(20)))
            #expect(closed.error == nil)
            #expect(try await harness.isEnded(harness.sessionID))
            let denied = try await set("model-choice", to: "deep", on: harness)
            #expect(denied.error != nil)
            let prompt = await harness.prompt("before resume")
            let refused = try #require(await harness.wire.response(id: prompt, timeout: .seconds(20)))
            #expect(refused.error != nil)

            let params = #"{"sessionId":"\#(harness.sessionID)","cwd":"\#(harness.scratch.path)","mcpServers":[]}"#
            let id = await harness.send("session/resume", params)
            let resumed = try #require(await harness.wire.response(id: id, timeout: .seconds(20)))
            try checkOptions(resumed.result, model: "compact", effort: "low")
            #expect(try await !harness.isEnded(harness.sessionID))
            let changed = try await set("model-choice", to: "deep", on: harness)
            try checkOptions(changed.result, model: "deep", effort: "low")
            try await checkIdleUpdate(on: harness, trigger: trigger)
        }
    }

    @Test(.timeLimit(.minutes(2)))
    func refusedReservationCannotBeUsedByID() async throws {
        let refuse = FileManager.default.temporaryDirectory.appendingPathComponent("refuse-binding-\(UUID())")
        let opened = FileManager.default.temporaryDirectory.appendingPathComponent("binding-opens-\(UUID())")
        defer {
            try? FileManager.default.removeItem(at: refuse)
            try? FileManager.default.removeItem(at: opened)
        }
        try await withHarness(environment: [
            "GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "1",
            "GNOSTIC_ACP_FIXTURE_REFUSE_NEW_FILE": refuse.path,
            "GNOSTIC_ACP_FIXTURE_NEW_SESSION_FILE": opened.path,
        ]) { harness in
            // Capture the reserved ID while it is on disk, even if the refusal
            // later withdraws it. Another window can read this same file.
            let url = harness.scratch.appendingPathComponent("reservations.json")
            let reserved = Mutex<ACPSessionRecord?>(nil)
            let registry = ACPSessionRegistry(url: url, publish: { temporary, destination in
                let data = try Data(contentsOf: temporary)
                let records = try JSONDecoder().decode([ACPSessionRecord].self, from: data)
                if let record = records.first { reserved.withLock { $0 = record } }
                try data.write(to: destination, options: .atomic)
            }, warn: { _ in Issue.record("Invalid registry") })
            let dispatcher = ACPDispatcher(
                client: harness.client, registry: registry, requestedRuntimeID: nil,
                publish: { _, _ in }, requestPermission: { _ in throw CancellationError() }
            )
            _ = try await dispatcher.initialize()
            try Data().write(to: refuse)
            let request = JSONRPCRequest(id: .number(1), method: "session/new", params: .dictionary([
                "cwd": .string(harness.scratch.path), "mcpServers": .array([]),
            ]))
            do {
                _ = try await dispatcher.handle(request)
                Issue.record("Runtime refusal did not end the open")
            } catch JSONRPCMethodError.invalidState {}
            try FileManager.default.removeItem(at: refuse)
            let captured = reserved.withLock { $0 }
            var reservation = try #require(captured)
            let id = reservation.id
            let reader = ACPDispatcher(
                client: harness.client, registry: ACPSessionRegistry(url: url), requestedRuntimeID: nil,
                publish: { _, _ in }, requestPermission: { _ in throw CancellationError() }
            )
            _ = try await reader.initialize()
            for method in ["session/resume", "session/prompt"] {
                let access = JSONRPCRequest(id: .number(2), method: method, params: .dictionary([
                    "sessionId": .string(id), "cwd": .string(harness.scratch.path), "mcpServers": .array([]),
                    "prompt": .array([.dictionary(["type": .string("text"), "text": .string("refused")])]),
                ]))
                do {
                    _ = try await reader.handle(access)
                    Issue.record("A refused editor ID admitted \(method)")
                } catch is JSONRPCMethodError {}
            }
            // A second window can have the reservation even if the first
            // frontend exited before the Node's refusal reached the editor.
            // Neither a prompt nor recovery may turn it into another open.
            for method in ["session/prompt", "session/resume"] {
                try JSONEncoder().encode([reservation]).write(to: url, options: .atomic)
                let access = JSONRPCRequest(id: .number(4), method: method, params: .dictionary([
                    "sessionId": .string(id), "cwd": .string(harness.scratch.path), "mcpServers": .array([]),
                    "prompt": .array([.dictionary(["type": .string("text"), "text": .string("pending")])]),
                ]))
                do {
                    _ = try await reader.handle(access)
                    Issue.record("An unconfirmed reservation started a new Session via \(method)")
                } catch is JSONRPCMethodError {}
            }
            // Older previews kept an ended reservation for diagnosis. Reproduce
            // markEnded's v1 record without relying on wall-clock resolution.
            reservation.closedAt = reservation.updatedAt.addingTimeInterval(1)
            try JSONEncoder().encode([reservation]).write(to: url, options: .atomic)
            let resume = JSONRPCRequest(id: .number(3), method: "session/resume", params: .dictionary([
                "sessionId": .string(id), "cwd": .string(harness.scratch.path), "mcpServers": .array([]),
            ]))
            do {
                _ = try await reader.handle(resume)
                Issue.record("A retained diagnostic record was reopened")
            } catch JSONRPCMethodError.invalidState {}
            // Only startup and the harness's own Session should have opened.
            #expect(try String(contentsOf: opened, encoding: .utf8).split(separator: "\n").count == 2)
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

    @Test(.timeLimit(.minutes(2)))
    func noticeBetweenSelectionAndWireReply() async throws {
        let trigger = FileManager.default.temporaryDirectory.appendingPathComponent("reply-gap-\(UUID())")
        defer { try? FileManager.default.removeItem(at: trigger) }
        let harness = try #require(await ACPFrontendHarness.start(environment: [
            "GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "1",
            "GNOSTIC_ACP_FIXTURE_CONFIG_TRIGGER": trigger.path,
        ], beforeReply: { request, wire in
            guard request.method == "session/resume" else { return }
            // The handler has already selected the old options. Hold the reply
            // until the editor actually receives the newer Runtime notice.
            try Data().write(to: trigger)
            let deadline = ContinuousClock.now + .seconds(10)
            repeat {
                let notices = await wire.notificationsAfterBoundary()
                if notices.contains(where: { $0.contains("config_option_update") && $0.contains("high") }) { return }
            } while ContinuousClock.now < deadline
            Issue.record("The editor did not receive the intervening update")
        }))
        do {
            await harness.wire.markBoundary()
            let params = #"{"sessionId":"\#(harness.sessionID)","cwd":"\#(harness.scratch.path)","mcpServers":[]}"#
            let id = await harness.send("session/resume", params)
            let reply = try #require(await harness.wire.response(id: id, timeout: .seconds(20)))
            try checkOptions(reply.result, model: "deep", effort: "high")
        } catch {
            await harness.tearDown()
            throw error
        }
        await harness.tearDown()
    }

    @Test(.timeLimit(.minutes(2)))
    func bufferedConfigNoticeKeepsMetadata() async throws {
        let trigger = FileManager.default.temporaryDirectory.appendingPathComponent("opening-\(UUID())")
        defer { try? FileManager.default.removeItem(at: trigger) }
        try await withHarness(environment: [
            "GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "1",
            "GNOSTIC_ACP_FIXTURE_CONFIG_TRIGGER": trigger.path,
        ]) { harness in
            let registry = ACPSessionRegistry(url: harness.scratch.appendingPathComponent("acp-sessions.json"))
            let record = try #require(await registry.record(id: harness.sessionID))
            let provider = try await harness.client.selectRuntime(id: record.ascendantID).providerID
            let wire = ACPWireCapture()
            let observer = ACPConfigObservation(client: harness.client, registry: registry) {
                wire.record(notification: $0, params: $1)
            }
            try await observer.start()
            let target = SessionConfigTarget(timelineID: record.timelineID, runtimeID: record.ascendantID)
            try observer.beginOpening(target, providerID: provider)
            defer { observer.endOpening(record.timelineID) }
            let initial = try await harness.client.sessionConfig(target, providerID: provider)
            try Data().write(to: trigger)
            let deadline = ContinuousClock.now + .seconds(10)
            var options = initial.options
            repeat {
                try await Task.sleep(for: .milliseconds(30))
                options = try await observer.opened(record, providerID: provider, observation: initial)
            } while options == initial.options && ContinuousClock.now < deadline
            try #require(options != initial.options)
            let result = try observer.reply(for: record, fields: [:], opening: true)
            let connection = JSONRPCSession(
                orderedHandler: { _ in result },
                output: { wire.record(frame: $0) },
                initialize: { .dictionary([:]) }
            )
            await connection.receive(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":2}}"#.utf8 + [10]))
            await connection.receive(Data(#"{"jsonrpc":"2.0","id":2,"method":"session/resume","params":{}}"#.utf8 + [10]))
            let reply = try #require(await wire.response(id: 2, timeout: .seconds(2)))
            try checkOptions(reply.result, model: "deep", effort: "high")
            let notices = await wire.notificationsAfterBoundary().filter { $0.contains("config_option_update") }
            try #require(notices.count == 1)
            let params = try JSONDecoder().decode(GnosticJSONValue.self, from: Data(notices[0].dropFirst("session/update ".count).utf8))
            #expect(fields(fields(fields(params)["update"])["_meta"])["origin"] == .string("idle"))
            await connection.finish()
        }
    }

    @Test(.timeLimit(.minutes(2)), arguments: [false, true])
    func firstReplyPrecedesNoticeInWriterGap(_ refreshing: Bool) async throws {
        let trigger = FileManager.default.temporaryDirectory.appendingPathComponent("new-reply-gap-\(UUID())")
        defer { try? FileManager.default.removeItem(at: trigger) }
        try await withHarness(environment: [
            "GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "1",
            "GNOSTIC_ACP_FIXTURE_CONFIG_TRIGGER": trigger.path,
        ]) { harness in
            let registry = ACPSessionRegistry(url: harness.scratch.appendingPathComponent("acp-sessions.json"))
            let record = try #require(await registry.record(id: harness.sessionID))
            let provider = try await harness.client.selectRuntime(id: record.ascendantID).providerID
            let target = SessionConfigTarget(timelineID: record.timelineID, runtimeID: record.ascendantID)
            let output = Mutex<[GnosticJSONValue]>([])
            let observer = ACPConfigObservation(client: harness.client, registry: registry) { _, params in
                output.withLock { $0.append(params) }
            }
            try await observer.start()
            try observer.beginOpening(target, providerID: provider)
            let initial = try await harness.client.sessionConfig(target, providerID: provider)
            _ = try await observer.opened(record, providerID: provider, observation: initial)
            let reply = try observer.reply(for: record, fields: ["sessionId": .string(record.id)], opening: true)
            observer.endOpening(record.timelineID)

            if refreshing {
                guard case let .ordered(send) = reply else {
                    Issue.record("Expected an ordered opening reply")
                    return
                }
                try send { _ in }
                // A second read that never confirms must not interrupt live
                // notices on the existing binding.
                try observer.beginOpening(target, providerID: provider)
                defer { observer.endOpening(record.timelineID) }
                try Data().write(to: trigger)
                let limit = ContinuousClock.now + .seconds(5)
                while output.withLock({ $0.isEmpty }) && ContinuousClock.now < limit {
                    try await Task.sleep(for: .milliseconds(20))
                }
                let frames = output.withLock { $0 }
                try #require(frames.count == 1)
                try checkOptions(fields(frames[0])["update"], model: "deep", effort: "high")
                return
            }

            // Release the writer only after the observer has selected the new
            // snapshot. Re-selecting the old page cannot roll the binding back.
            try Data().write(to: trigger)
            let deadline = ContinuousClock.now + .seconds(10)
            var selected = initial.options
            repeat {
                try await Task.sleep(for: .milliseconds(20))
                selected = observer.bind(record, providerID: provider, observation: initial)
            } while selected == initial.options && ContinuousClock.now < deadline
            try #require(selected != initial.options)
            let premature = output.withLock { $0.count }
            #expect(premature == 0)
            guard case let .ordered(write) = reply else {
                Issue.record("Expected an ordered Session reply")
                return
            }
            try write { result in output.withLock { $0.append(result) } }
            let frames = output.withLock { $0 }
            try #require(frames.count == 2)
            #expect(fields(frames[0])["sessionId"] == .string(record.id))
            try checkOptions(frames[0], model: "deep", effort: "high")
            let update = fields(frames[1])["update"]
            #expect(fields(fields(update)["_meta"])["origin"] == .string("idle"))
            try checkOptions(update, model: "deep", effort: "high")
        }
    }

    @Test(.timeLimit(.minutes(2)))
    func supersededOpeningCannotBindOldPages() async throws {
        try await withHarness(environment: [:]) { harness in
            let registry = ACPSessionRegistry(url: harness.scratch.appendingPathComponent("acp-sessions.json"))
            let record = try #require(await registry.record(id: harness.sessionID))
            let observer = ACPConfigObservation(client: harness.client, registry: registry) { _, _ in }
            let target = SessionConfigTarget(timelineID: record.timelineID, runtimeID: record.ascendantID)
            try observer.beginOpening(target, providerID: "owner")
            defer { observer.endOpening(record.timelineID) }
            let old = SessionConfigObservation(generation: UUID(), revision: 42, options: [.string("old")])
            let notice = try JSONDecoder().decode(SessionConfigNotice.self, from: Data("""
            {"target":{"timelineID":"\(record.timelineID)","runtimeID":"\(record.ascendantID)"},
             "protocolMajor":3,"generation":"\(UUID())","snapshot":"\(UUID())","revision":1}
            """.utf8))
            observer.receive(notice, from: "owner")
            do {
                _ = try await observer.opened(record, providerID: "owner", observation: old, resuming: true)
                Issue.record("A notice from the replacement did not invalidate the old Session pages")
            } catch JSONRPCMethodError.invalidState {}
        }
    }

    @Test(.timeLimit(.minutes(2)))
    func equalRevisionSetterRelaysMetadataOnce() async throws {
        try await withHarness(environment: [:]) { harness in
            let registry = ACPSessionRegistry(url: harness.scratch.appendingPathComponent("acp-sessions.json"))
            let record = try #require(await registry.record(id: harness.sessionID))
            let notices = Mutex<[GnosticJSONValue]>([])
            let observer = ACPConfigObservation(client: harness.client, registry: registry) { _, params in
                notices.withLock { $0.append(params) }
            }
            let generation = UUID()
            @MainActor func emit(_ observation: SessionConfigObservation, opening: Bool = false) throws {
                observer.bind(record, providerID: "owner", observation: observation)
                let response = try observer.reply(for: record, fields: [:], opening: opening)
                guard case let .ordered(write) = response else {
                    Issue.record("Expected an ordered Session reply")
                    return
                }
                try write { _ in }
            }
            try emit(.init(generation: generation, revision: 1, options: []), opening: true)
            // A setter may return the snapshot of a committed update before
            // the corresponding channel notice finishes paging.
            let options: [GnosticJSONValue] = [.string("new")]
            let update = SessionConfigObservation(
                generation: generation, revision: 2, options: options, meta: ["origin": .string("runtime")]
            )
            try emit(.init(generation: generation, revision: 2, options: options))
            try emit(update)
            try emit(update)
            try emit(.init(generation: generation, revision: 3, options: []))
            try emit(update)
            let frames = notices.withLock { $0 }
            try #require(frames.count == 1)
            let notice = fields(frames[0])["update"]
            #expect(fields(notice)["configOptions"] == .array(options))
            #expect(fields(fields(notice)["_meta"])["origin"] == .string("runtime"))
        }
    }

    @Test("Ordered setter replies deduplicate only byte-identical metadata and options")
    func configRecheckEditorMetadataIdentity() async throws {
        try await withHarness(environment: [:]) { harness in
            let registry = ACPSessionRegistry(url: harness.scratch.appendingPathComponent("acp-sessions.json"))
            let record = try #require(await registry.record(id: harness.sessionID))
            let notices = Mutex<[GnosticJSONValue]>([])
            let observer = ACPConfigObservation(client: harness.client, registry: registry) { _, params in
                notices.withLock { $0.append(params) }
            }
            let generation = UUID()
            let decomposed = "e\u{301}"
            for (index, pair) in [(decomposed, decomposed), ("é", decomposed), ("é", "é"), ("é", "é")].enumerated() {
                let value = SessionConfigObservation(
                    generation: generation, revision: UInt64(index + 1),
                    options: [.dictionary(["configId": .string(pair.0)])], meta: ["origin": .string(pair.1)]
                )
                observer.bind(record, providerID: "owner", observation: value)
                let response = try observer.reply(for: record, fields: [:], opening: index == 0)
                guard case let .ordered(write) = response else { throw CancellationError() }
                try write { _ in }
            }
            let frames = notices.withLock { $0 }
            #expect(frames.count == 3)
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

    @Test(.timeLimit(.minutes(2)), arguments: [false, true])
    func configuredPromptAfterRestartRequiresResume(emptyUpdate: Bool) async throws {
        let trigger = FileManager.default.temporaryDirectory.appendingPathComponent("empty-options-\(UUID())")
        defer { try? FileManager.default.removeItem(at: trigger) }
        let sent = FileManager.default.temporaryDirectory.appendingPathComponent("first-prompt-\(UUID())")
        defer { try? FileManager.default.removeItem(at: sent) }
        try await withHarness(environment: [
            "GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "1",
            "GNOSTIC_ACP_FIXTURE_TOOLS_ONCE": "codex",
            "GNOSTIC_ACP_FIXTURE_PROMPT_REQUEST_FILE": sent.path,
            "GNOSTIC_ACP_FIXTURE_CONFIG_TRIGGER": trigger.path,
            "GNOSTIC_ACP_FIXTURE_EMPTY_UPDATE": "1",
        ]) { harness in
            let changed = try await set("model-choice", to: "deep", on: harness)
            try checkOptions(changed.result, model: "deep", effort: "low")
            if emptyUpdate {
                await harness.wire.markBoundary()
                try Data().write(to: trigger)
                let deadline = ContinuousClock.now + .seconds(8)
                var emptied = false
                repeat {
                    try await Task.sleep(for: .milliseconds(20))
                    emptied = await harness.wire.notificationsAfterBoundary().contains {
                        $0.contains("config_option_update") && $0.contains(#""configOptions":[]"#)
                    }
                } while !emptied && ContinuousClock.now < deadline
                try #require(emptied)
                try FileManager.default.removeItem(at: trigger)
            }
            try await harness.restartNode()
            let first = await harness.prompt("Must not use defaults")
            let refusal = try #require(await harness.wire.response(id: first, timeout: .seconds(30)))
            #expect(refusal.error != nil)
            #expect(!FileManager.default.fileExists(atPath: sent.path))
            let resume = #"{"sessionId":"\#(harness.sessionID)","cwd":"\#(harness.scratch.path)","mcpServers":[]}"#
            let id = await harness.send("session/resume", resume)
            let refreshed = try #require(await harness.wire.response(id: id, timeout: .seconds(30)))
            try checkOptions(refreshed.result, model: "compact", effort: "low")
            let next = await harness.prompt("Fresh prompt")
            let answer = try #require(await harness.wire.response(id: next, timeout: .seconds(30)))
            #expect(answer.error == nil)
            #expect(try String(contentsOf: sent, encoding: .utf8).split(separator: "\n").count == 1)
        }
    }

    @Test(.timeLimit(.minutes(2)))
    func replacementInvalidatesUnwrittenReply() async throws {
        try await withHarness(environment: [:]) { harness in
            let registry = ACPSessionRegistry(url: harness.scratch.appendingPathComponent("acp-sessions.json"))
            let record = try #require(await registry.record(id: harness.sessionID))
            let observer = ACPConfigObservation(client: harness.client, registry: registry) { _, _ in }
            let old = SessionConfigObservation(generation: UUID(), revision: 42, options: [.string("old")])
            observer.bind(record, providerID: "owner", observation: old)
            let reply = try observer.reply(for: record, fields: [:], opening: true)
            guard case let .ordered(write) = reply else { throw CancellationError() }
            let notice = try JSONDecoder().decode(SessionConfigNotice.self, from: Data("""
            {"target":{"timelineID":"\(record.timelineID)","runtimeID":"\(record.ascendantID)"},
             "protocolMajor":3,"generation":"\(UUID())","snapshot":"\(UUID())","revision":1}
            """.utf8))
            observer.receive(notice, from: "owner")
            do {
                try write { _ in Issue.record("Retired options reached the editor") }
                Issue.record("A replacement must invalidate the pending reply")
            } catch JSONRPCMethodError.invalidState {}
        }
    }

    @Test(.timeLimit(.minutes(2)))
    func configRecheckRetiredPages() async throws {
        let flag = FileManager.default.temporaryDirectory.appendingPathComponent("unavailable-\(UUID())")
        defer { try? FileManager.default.removeItem(at: flag) }
        try await withHarness(environment: [
            "GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "1",
            "GNOSTIC_ACP_FIXTURE_LARGE_CONFIG_FILE": flag.path,
            "GNOSTIC_ACP_FIXTURE_CONFIG_TRIGGER": flag.path,
        ]) { harness in
            let registry = ACPSessionRegistry(url: harness.scratch.appendingPathComponent("acp-sessions.json"))
            let record = try #require(await registry.record(id: harness.sessionID))
            let notices = try await harness.client.sessionConfigNotices()
            let received = Mutex<[(String, SessionConfigNotice)]>([])
            let reader = Task {
                for await (source, notice) in notices where notice.target.timelineID == record.timelineID {
                    received.withLock { $0.append((source, notice)) }
                }
            }
            defer { reader.cancel() }
            let changed = try await set("model-choice", to: "deep", on: harness)
            try checkOptions(changed.result, model: "deep", effort: "low")
            let deadline = ContinuousClock.now + .seconds(8)
            while received.withLock({ $0.isEmpty }) && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            let (provider, first) = try #require(received.withLock { $0.first })
            let snapshot = try await harness.client.sessionConfig(first.target, providerID: provider, notice: first)
            let observer = ACPConfigObservation(client: harness.client, registry: registry) { _, _ in }
            observer.bind(record, providerID: provider, observation: snapshot)
            let reply = try observer.reply(for: record, fields: [:], opening: false)
            guard case let .ordered(write) = reply else { throw CancellationError() }
            try Data().write(to: flag)
            let limit = ContinuousClock.now + .seconds(8)
            while received.withLock({ $0.count < 2 }) && ContinuousClock.now < limit {
                try await Task.sleep(for: .milliseconds(20))
            }
            let (source, last) = try #require(received.withLock { $0.last })
            try #require(last.retired == true && last.generation == snapshot.generation)
            observer.receive(last, from: source)
            do {
                try write { _ in Issue.record("Stale choices reached stdout") }
                Issue.record("Expected retirement before delivery")
            } catch JSONRPCMethodError.invalidState {}
            do {
                _ = try await harness.client.sessionConfig(first.target, providerID: provider, notice: first)
                Issue.record("Retired pages remained readable")
            } catch JSONRPCMethodError.invalidState {}
        }
    }

    @Test(.timeLimit(.minutes(2)))
    func configRecheckSetterFirstChoices() async throws {
        let trigger = FileManager.default.temporaryDirectory.appendingPathComponent("first-choices-\(UUID())")
        let sent = FileManager.default.temporaryDirectory.appendingPathComponent("setter-prompt-\(UUID())")
        defer {
            try? FileManager.default.removeItem(at: trigger)
            try? FileManager.default.removeItem(at: sent)
        }
        try await withHarness(environment: [
            "GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "1", "GNOSTIC_ACP_FIXTURE_OMIT_OPEN_OPTIONS": "1",
            "GNOSTIC_ACP_FIXTURE_CONFIG_TRIGGER": trigger.path, "GNOSTIC_ACP_FIXTURE_TOOLS_ONCE": "codex",
            "GNOSTIC_ACP_FIXTURE_PROMPT_REQUEST_FILE": sent.path,
        ]) { harness in
            let registry = ACPSessionRegistry(url: harness.scratch.appendingPathComponent("acp-sessions.json"))
            // Drive the dispatcher without starting its live reader. The Node
            // sees the update, but only a setter reply reaches this editor.
            let dispatcher = ACPDispatcher(
                client: harness.client, registry: registry, requestedRuntimeID: nil,
                publish: { _, _ in }, requestPermission: { _ in throw CancellationError() }
            )
            let open = try await dispatcher.handle(.init(id: .number(1), method: "session/new", params: .dictionary([
                "cwd": .string(harness.scratch.path), "mcpServers": .array([]),
            ])))
            guard case let .ordered(write) = open else { throw CancellationError() }
            try write { _ in }
            let record = try #require(await registry.list(cwd: nil).first { $0.id != harness.sessionID })
            try #require(record.requiresConfigResume != true)
            let target = SessionConfigTarget(timelineID: record.timelineID, runtimeID: record.ascendantID)
            let provider = try await harness.client.selectRuntime(id: record.ascendantID)
            try Data().write(to: trigger)
            let deadline = ContinuousClock.now + .seconds(8)
            var ready = false
            repeat {
                try await Task.sleep(for: .milliseconds(50))
                let current = try await harness.client.sessionConfig(target, providerID: provider.providerID, existingOnly: true)
                ready = current.options?.isEmpty == false
            } while !ready && ContinuousClock.now < deadline
            try #require(ready)
            try FileManager.default.removeItem(at: trigger)
            let reply = try await dispatcher.handle(.init(id: .number(2), method: "session/set_config_option", params: .dictionary([
                "sessionId": .string(record.id), "configId": .string("model-choice"), "type": .string("id"), "value": .string("deep"),
            ])))
            guard case let .ordered(deliver) = reply else { throw CancellationError() }
            let response = Mutex<GnosticJSONValue?>(nil)
            try deliver { value in response.withLock { $0 = value } }
            try checkOptions(response.withLock { $0 }, model: "deep", effort: "low")
            #expect(try await registry.record(id: record.id)?.requiresConfigResume == true)
            try await harness.restartNode()
            let editor = try await harness.openSecondConnection(restarted: true)
            let params = #"{"sessionId":"\#(record.id)","prompt":[{"type":"text","text":"stale"}]}"#
            let id = await editor.send("session/prompt", params)
            let refusal = try #require(await editor.wire.response(id: id, timeout: .seconds(30)))
            #expect(refusal.error?.message.lowercased().contains("resume") == true)
            #expect(!FileManager.default.fileExists(atPath: sent.path))
        }
    }

    @Test(.timeLimit(.minutes(2)))
    func configRecheckDelayedPriorNotice() async throws {
        try await withHarness(environment: [:]) { harness in
            let registry = ACPSessionRegistry(url: harness.scratch.appendingPathComponent("acp-sessions.json"))
            let record = try #require(await registry.record(id: harness.sessionID))
            let observer = ACPConfigObservation(client: harness.client, registry: registry) { _, _ in }
            let target = SessionConfigTarget(timelineID: record.timelineID, runtimeID: record.ascendantID)
            let old = SessionConfigObservation(generation: UUID(), revision: 5, options: [.string("old")])
            observer.bind(record, providerID: "owner", observation: old)
            let fresh = SessionConfigObservation(generation: UUID(), revision: 1, options: [.string("fresh")])
            try observer.beginOpening(target, providerID: "owner")
            _ = try await observer.opened(record, providerID: "owner", observation: fresh, resuming: true)
            observer.endOpening(record.timelineID)
            let reply = try observer.reply(for: record, fields: [:], opening: true)
            guard case let .ordered(write) = reply else { throw CancellationError() }
            try write { _ in }
            func notice(_ generation: UUID) throws -> SessionConfigNotice {
                try JSONDecoder().decode(SessionConfigNotice.self, from: Data("""
                {"target":{"timelineID":"\(record.timelineID)","runtimeID":"\(record.ascendantID)"},
                 "protocolMajor":3,"generation":"\(generation)","snapshot":"\(UUID())","revision":6}
                """.utf8))
            }
            observer.receive(try notice(old.generation), from: "owner")
            #expect(try observer.promptGeneration(for: record) == fresh.generation)
            #expect(try observer.receive(notice(fresh.generation), from: "owner") != nil)
            observer.receive(try notice(UUID()), from: "owner")
            #expect(throws: JSONRPCMethodError.self) { _ = try observer.promptGeneration(for: record) }
        }
    }

    @Test(.timeLimit(.minutes(2)), arguments: [false, true])
    func configRecheckDuplicateRetirement(duplicateFirst: Bool) async throws {
        try await withHarness(environment: [:]) { harness in
            let registry = ACPSessionRegistry(url: harness.scratch.appendingPathComponent("acp-sessions.json"))
            let record = try #require(await registry.record(id: harness.sessionID))
            let observer = ACPConfigObservation(client: harness.client, registry: registry) { _, _ in }
            let target = SessionConfigTarget(timelineID: record.timelineID, runtimeID: record.ascendantID)
            let a = UUID(), b = UUID(), c = UUID()
            @MainActor func retire(_ generation: UUID) throws {
                let retirement = try JSONDecoder().decode(SessionConfigNotice.self, from: Data("""
                {"target":{"timelineID":"\(record.timelineID)","runtimeID":"\(record.ascendantID)"},
                 "protocolMajor":3,"generation":"\(generation)","snapshot":"\(UUID())","revision":2,"retired":true}
                """.utf8))
                observer.receive(retirement, from: "owner")
            }
            func options(_ generation: UUID) -> SessionConfigObservation {
                .init(generation: generation, revision: 1, options: [.string("model")])
            }
            observer.bind(record, providerID: "owner", observation: options(a))
            observer.bind(record, providerID: "owner", observation: options(b))
            try observer.beginOpening(target, providerID: "owner")
            // Ignoring a duplicate must not let a late reply rebind A.
            do {
                _ = try await observer.opened(record, providerID: "owner", observation: options(a), resuming: true)
                Issue.record("A reply from a known retired generation became current")
            } catch JSONRPCMethodError.invalidState {}
            observer.endOpening(record.timelineID)
            try observer.beginOpening(target, providerID: "owner")
            try retire(duplicateFirst ? a : b)
            try retire(duplicateFirst ? b : a)
            _ = try await observer.opened(record, providerID: "owner", observation: options(c), resuming: true)
            observer.endOpening(record.timelineID)
            #expect(try observer.promptGeneration(for: record) == c)

            // Two genuinely new retirements still leave a read uncertain.
            try observer.beginOpening(target, providerID: "owner")
            defer { observer.endOpening(record.timelineID) }
            try retire(c)
            try retire(UUID())
            do {
                _ = try await observer.opened(record, providerID: "owner", observation: options(UUID()), resuming: true)
                Issue.record("A resume ignored two distinct new retirements")
            } catch JSONRPCMethodError.invalidState {}
        }
    }

    @Test(.timeLimit(.minutes(2)))
    func configRecheckRestartedEditor() async throws {
        let sent = FileManager.default.temporaryDirectory.appendingPathComponent("restart-prompt-\(UUID())")
        defer { try? FileManager.default.removeItem(at: sent) }
        try await withHarness(environment: [
            "GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "1",
            "GNOSTIC_ACP_FIXTURE_TOOLS_ONCE": "codex",
            "GNOSTIC_ACP_FIXTURE_PROMPT_REQUEST_FILE": sent.path,
        ]) { harness in
            let changed = try await set("model-choice", to: "deep", on: harness)
            try checkOptions(changed.result, model: "deep", effort: "low")
            try await harness.restartNode()
            let editor = try await harness.openSecondConnection(restarted: true)
            await editor.wire.markBoundary()
            let first = await editor.prompt("No silent replacement")
            let refusal = try #require(await editor.wire.response(id: first, timeout: .seconds(30)))
            #expect(refusal.error?.message.lowercased().contains("resume") == true)
            let notices = await editor.wire.notificationsAfterBoundary()
            #expect(!notices.contains { $0.contains("No silent replacement") || $0.contains(#""state":"running""#) })
            #expect(!FileManager.default.fileExists(atPath: sent.path))
            let params = #"{"sessionId":"\#(harness.sessionID)","cwd":"\#(harness.scratch.path)","mcpServers":[]}"#
            let id = await editor.send("session/resume", params)
            let refreshed = try #require(await editor.wire.response(id: id, timeout: .seconds(30)))
            try checkOptions(refreshed.result, model: "compact", effort: "low")
            let next = await editor.prompt("After explicit resume")
            let answer = try #require(await editor.wire.response(id: next, timeout: .seconds(30)))
            #expect(answer.error == nil)
            #expect(try String(contentsOf: sent, encoding: .utf8).split(separator: "\n").count == 1)
        }
    }

    @Test(.timeLimit(.minutes(2)))
    func configRecheckCompletedReplay() async throws {
        let sent = FileManager.default.temporaryDirectory.appendingPathComponent("replay-prompt-\(UUID())")
        defer { try? FileManager.default.removeItem(at: sent) }
        try await withHarness(environment: [
            "GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS": "1",
            "GNOSTIC_ACP_FIXTURE_PROMPT_REQUEST_FILE": sent.path,
        ]) { harness in
            let first = await harness.prompt("Already answered", clientTurnID: "completed")
            let answer = try #require(await harness.wire.response(id: first, timeout: .seconds(30)))
            try #require(answer.error == nil)
            let fresh = try await harness.openSecondConnection(restarted: true)
            let retry = await fresh.send("session/prompt", #"""
            {"sessionId":"\#(harness.sessionID)","prompt":[{"type":"text","text":"Already answered"}],"_meta":{"\#(ACPProtocol.turnIDMetadataKey)":"completed"}}
            """#)
            let replay = try #require(await fresh.wire.response(id: retry, timeout: .seconds(30)))
            #expect(replay.error == nil)
            #expect(replay.result == answer.result)
            #expect(try String(contentsOf: sent, encoding: .utf8).split(separator: "\n").count == 1)
        }
    }

    @Test(.timeLimit(.minutes(2)))
    func configRecheckNewReplyRecovery() async throws {
        try await withHarness(environment: [:]) { harness in
            let registry = ACPSessionRegistry(url: harness.scratch.appendingPathComponent("acp-sessions.json"))
            var record = try #require(await registry.record(id: harness.sessionID))
            record.pendingOpen = true
            let observer = ACPConfigObservation(client: harness.client, registry: registry) { _, _ in }
            let old = SessionConfigObservation(generation: UUID(), revision: 1, options: [])
            observer.bind(record, providerID: "owner", observation: old)
            let reply = try observer.reply(for: record, fields: ["sessionId": .string(record.id)], opening: true)
            guard case let .ordered(write) = reply else { throw CancellationError() }
            observer.bind(record, providerID: "owner", observation: .init(generation: UUID(), revision: 1, options: []))
            do {
                try write { _ in Issue.record("Sent a retired Session") }
                Issue.record("A late failure must return the recovery ID")
            } catch let JSONRPCMethodError.recoverSession(id, _) {
                #expect(id == record.id)
            }
        }
    }

    @Test(.timeLimit(.minutes(2)))
    func configRecheckRetirement() async throws {
        try await withHarness(environment: [:]) { harness in
            let registry = ACPSessionRegistry(url: harness.scratch.appendingPathComponent("acp-sessions.json"))
            let record = try #require(await registry.record(id: harness.sessionID))
            let observer = ACPConfigObservation(client: harness.client, registry: registry) { _, _ in }
            let old = SessionConfigObservation(generation: UUID(), revision: 10, options: [.string("old")])
            observer.bind(record, providerID: "owner", observation: old)
            let reply = try observer.reply(for: record, fields: [:], opening: true)
            guard case let .ordered(write) = reply else { throw CancellationError() }
            let retirement = try JSONDecoder().decode(SessionConfigNotice.self, from: Data("""
            {"target":{"timelineID":"\(record.timelineID)","runtimeID":"\(record.ascendantID)"},
             "protocolMajor":3,"generation":"\(old.generation)","snapshot":"\(UUID())","revision":10,"retired":true}
            """.utf8))
            observer.receive(retirement, from: "owner")
            do {
                try write { _ in Issue.record("Retired choices reached stdout") }
                Issue.record("An editor must discard a retired generation")
            } catch JSONRPCMethodError.invalidState {}
            let next = SessionConfigObservation(generation: UUID(), revision: 1, options: [.string("new")])
            observer.bind(record, providerID: "owner", observation: next)
            observer.receive(retirement, from: "owner")
            #expect(try observer.promptGeneration(for: record) == next.generation)
        }
    }

    @Test("a stalled page for another Session cannot delay a retirement", .timeLimit(.minutes(1)))
    func retirementDuringPageFetch() async throws {
        let namespace = "retirement-\(UUID().uuidString.lowercased())"
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(namespace)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let provider = try TestBroker.makeManager(name: "config-provider", namespace: namespace)
        let started = Mutex(false)
        let gate = AsyncStream<Void>.makeStream()
        let calls = try await provider.registerCallHandler(
            operation: SessionConfigProvider.operation, context: provider.identity
        ) { _ in
            started.withLock { $0 = true }
            for await _ in gate.stream { break }
            return .failure(code: 503, message: "page unavailable")
        }
        try await provider.startAndWaitUntilReady()
        defer { calls.cancel(); provider.stop() }
        let client = try RemoteTurnClient(host: "127.0.0.1", port: TestBroker.port, namespace: namespace, transport: TestBroker.transport)
        try await client.connect()
        defer { await client.stop() }
        defer { gate.continuation.finish() }
        let registry = ACPSessionRegistry(url: scratch.appendingPathComponent("sessions.json"))
        let observer = ACPConfigObservation(client: client, registry: registry) { _, _ in }
        let source = provider.identity.objectId.string
        let runtimeID = UUID()
        func bind(_ name: String) async throws -> (ACPSessionRecord, UUID) {
            let record = try await registry.create(
                profileFingerprint: namespace, ascendantID: runtimeID, timelineID: UUID(), cwd: scratch.path, title: name
            )
            let generation = UUID()
            observer.bind(record, providerID: source, observation: .init(generation: generation, revision: 1, options: [.string(name)]))
            return (record, generation)
        }
        func publish(_ record: ACPSessionRecord, generation: UUID, retired: Bool) throws {
            let fields: [String: Any] = [
                "target": ["timelineID": record.timelineID.uuidString, "runtimeID": runtimeID.uuidString],
                "protocolMajor": GnosticProtocol.currentMajor, "generation": generation.uuidString,
                "snapshot": UUID().uuidString, "revision": 2, "retired": retired,
            ]
            provider.publishChannel(try ChannelEvent.with(
                object: CoatyObject(coreType: .coatyObject, objectType: CoatyObject.objectType,
                                    objectId: CoatyUUID(), name: "Options"),
                channelId: SessionConfigProvider.updates, privateData: fields
            ))
        }
        let (queued, old) = try await bind("queued")
        let (busy, active) = try await bind("blocked")
        let reply = try observer.reply(for: queued, fields: [:], opening: false)
        guard case let .ordered(write) = reply else { throw CancellationError() }
        try await observer.start()
        let deadline = ContinuousClock.now + .seconds(8)
        repeat {
            try publish(busy, generation: active, retired: false)
            try await Task.sleep(for: .milliseconds(100))
        } while !started.withLock({ $0 }) && ContinuousClock.now < deadline
        try #require(started.withLock { $0 })
        try publish(queued, generation: old, retired: true)
        let limit = ContinuousClock.now + .seconds(2)
        while (try? observer.promptGeneration(for: queued)) != nil && ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(20))
        }
        do {
            try write { _ in Issue.record("Retired choices reached stdout during the other page fetch") }
            Issue.record("Expected a retirement error before releasing the page")
        } catch JSONRPCMethodError.invalidState {}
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
