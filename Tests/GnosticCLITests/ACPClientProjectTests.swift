// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
@testable import GnosticACPFrontend
import GnosticProtocol
import Testing
@testable import GnosticCLI

@Suite("ACP client Project selection", .serialized)
@MainActor
struct ACPClientProjectTests {
    @Test func clientFolderRequiresOptIn() throws {
        #expect(try !ACPCommand.parse([]).useClientCWD)
        #expect(try ACPCommand.parse(["--use-client-cwd"]).useClientCWD)
    }

    @Test(.timeLimit(.minutes(2)), .enabled(if: ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"] != nil))
    func projectChoiceSurvivesRestart() async throws {
        let harness = try #require(await ACPFrontendHarness.start(allowClientProject: true))
        do {
            // An allowed cwd by itself does not request a local Project.
            let response = await harness.wire.response(id: 2, timeout: .seconds(2))
            let metadata = dictionary(dictionary(response?.result)["_meta"])
            #expect(metadata["gnosticCWD"] == .string(harness.scratch.path))
            #expect(metadata["gnosticProjectKind"] == .string("scratch"))
            #expect(metadata["gnosticProjectPath"] == nil)

            let root = harness.scratch
            let repo = root.appendingPathComponent("repo")
            let link = root.appendingPathComponent("checkout")
            try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: false)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: repo)
            let local = try await harness.openSecondConnection(useClientCWD: true)
            let id = await local.send("session/new", #"{"cwd":"\#(link.path)","mcpServers":[]}"#)
            let created = try #require(await local.wire.response(id: id, timeout: .seconds(20)))
            let result = dictionary(created.result)
            let applied = dictionary(result["_meta"])
            let canonical = try canonicalPath(repo.path)
            #expect(applied["gnosticCWD"] == .string(link.path))
            #expect(applied["gnosticProjectKind"] == .string("local"))
            #expect(applied["gnosticProjectPath"] == .string(canonical))
            #expect(applied["gnosticWorkspaceAttachmentState"] == .string("none"))
            guard case let .string(sessionID)? = result["sessionId"] else {
                throw JSONRPCMethodError.invalidState("No ACP session ID")
            }
            let prompt = #"{"sessionId":"\#(sessionID)","prompt":[{"type":"text","text":"test"}]}"#
            let first = await local.send("session/prompt", prompt)
            let answer = try #require(await local.wire.response(id: first, timeout: .seconds(20)))
            #expect(answer.error == nil)
            let sessions = try runtimeSessions(at: canonical, root: root)
            #expect(sessions.count == 1)

            try await harness.restartNode()
            // A fresh frontend without the flag must keep the selected Project.
            let restarted = try await harness.openSecondConnection(restarted: true)
            let changed = await restarted.send("session/resume", #"{"sessionId":"\#(sessionID)","cwd":"\#(root.path)"}"#)
            let denied = await restarted.wire.response(id: changed, timeout: .seconds(10))
            #expect(denied?.error?.code == -32602)
            let resume = await restarted.send("session/resume", #"{"sessionId":"\#(sessionID)","cwd":"\#(link.path)"}"#)
            let resumed = try #require(await restarted.wire.response(id: resume, timeout: .seconds(20)))
            #expect(resumed.error == nil)
            #expect(dictionary(dictionary(resumed.result)["_meta"])["gnosticProjectKind"] == nil)
            let again = await restarted.send("session/prompt", prompt)
            let next = try #require(await restarted.wire.response(id: again, timeout: .seconds(20)))
            #expect(next.error == nil)
            #expect(try runtimeSessions(at: canonical, root: root) == sessions)
        } catch {
            await harness.tearDown()
            throw error
        }
        await harness.tearDown()
    }

    @Test(.timeLimit(.minutes(2)), .enabled(if: ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"] != nil))
    func refusedProjectNeverCreatesScratch() async throws {
        let harness = try #require(await ACPFrontendHarness.start(allowClientProject: true))
        do {
            let local = try await harness.openSecondConnection(useClientCWD: true)
            let root = harness.scratch
            let before = await harness.timelineCount()
            let escape = root.appendingPathComponent("escape")
            try FileManager.default.createSymbolicLink(at: escape, withDestinationURL: root.deletingLastPathComponent())
            for (cwd, reason) in [
                ("relative", "projectInvalid"), (root.path + "/../" + root.lastPathComponent, "projectInvalid"),
                (root.path + "/\0", "projectInvalid"), (root.path + String(repeating: "x", count: 1001), "projectInvalid"),
                (root.path + "-other", "projectNotAllowed"), (escape.path, "projectNotAllowed"),
                (root.path + "/missing", "projectUnavailable"),
            ] {
                let params = String(decoding: try JSONEncoder().encode(["cwd": cwd]), as: UTF8.self)
                let id = await local.send("session/new", params)
                let response = try #require(await local.wire.response(id: id, timeout: .seconds(10)))
                #expect(response.result == nil)
                #expect(response.error?.code == -32602)
                #expect(dictionary(response.error?.data)["gnosticCode"] == .string(reason))
            }
            #expect(await harness.timelineCount() == before)
            let list = await local.send("session/list", "{}")
            let listed = try #require(await local.wire.response(id: list, timeout: .seconds(20)))
            let sessions = dictionary(listed.result)["sessions"]
            guard case let .array(entries) = sessions else { throw JSONRPCMethodError.invalidState("No Session list") }
            #expect(entries.count == 1)
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("missing").path))
        } catch {
            await harness.tearDown()
            throw error
        }
        await harness.tearDown()
    }

    private func canonicalPath(_ path: String) throws -> String {
        let resolved = try #require(realpath(path, nil))
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private func runtimeSessions(at path: String, root: URL) throws -> [String] {
        struct Session: Decodable { let cwd: String }
        let data = try Data(contentsOf: root.appendingPathComponent("agent-sessions.json"))
        let sessions = try JSONDecoder().decode([String: Session].self, from: data)
        return sessions.compactMap { id, session in session.cwd == path ? id : nil }
    }

    private func dictionary(_ value: GnosticJSONValue?) -> [String: GnosticJSONValue] {
        guard case let .dictionary(fields)? = value else { return [:] }
        return fields
    }
}
