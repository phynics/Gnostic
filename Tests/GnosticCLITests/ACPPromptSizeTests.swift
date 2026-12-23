// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
@testable import GnosticACPFrontend
import Testing

/// How large a prompt a `gnostic acp` client can send (issue #747).
@Suite("gnostic acp prompt size", .serialized, .timeLimit(.minutes(2)))
@MainActor
struct ACPPromptSizeTests {
    private struct Block: Encodable {
        var type = "text"
        let text: String
    }

    private struct Prompt: Encodable {
        let sessionId: String
        let prompt: [Block]
        let _meta: [String: String]
    }

    private func send(_ text: String, turnID: String, to harness: ACPFrontendHarness) async throws -> JSONRPCResponse {
        let prompt = Prompt(
            sessionId: harness.sessionID, prompt: [Block(text: text)], _meta: [ACPProtocol.turnIDMetadataKey: turnID]
        )
        let id = await harness.send("session/prompt", String(decoding: try JSONEncoder().encode(prompt), as: UTF8.self))
        return try #require(
            await harness.wire.response(id: id, timeout: .seconds(60)),
            "No response to \(turnID) with \(text.utf8.count) bytes; request \(id)"
        )
    }

    @Test(
        "a prompt of up to 65,536 bytes reaches the Runtime byte for byte, once",
        .enabled(
            if: ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"] != nil,
            "GNOSTIC_ACP_AGENT_FIXTURE is not set"
        )
    )
    func largePromptsReachTheRuntime() async throws {
        let record = FileManager.default.temporaryDirectory.appendingPathComponent("prompts-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: record) }
        guard let harness = try await ACPFrontendHarness.start(
            environment: ["GNOSTIC_ACP_FIXTURE_PROMPT_TEXT_FILE": record.path], promptTimeout: .seconds(60)
        ) else { return }

        let accepted = [
            String(repeating: "p", count: 1_401),
            "<client_instructions>\n" + String(repeating: "Use \"make\".\\ \t東京\n", count: 250) + "</client_instructions>\nhi",
            String(repeating: "a", count: 65_536),
            String(repeating: "\u{1F600}", count: 16_384),
            String(repeating: "\u{1}", count: 65_536),
        ]
        for (index, text) in accepted.enumerated() {
            let response = try await send(text, turnID: "size-\(index)", to: harness)
            #expect(response.error == nil, "\(text.utf8.count) bytes: \(String(describing: response.error))")
        }

        // The same ID with the same bytes replays; with other bytes it conflicts.
        let last = accepted.count - 1
        #expect(try await send(accepted[last], turnID: "size-\(last)", to: harness).error == nil)
        #expect(try await send(String(accepted[last].dropLast()) + "x", turnID: "size-\(last)", to: harness).error != nil)

        for text in [String(repeating: "a", count: 65_537), String(repeating: "\u{1F600}", count: 16_384) + "x"] {
            let response = try await send(text, turnID: "over-\(text.utf8.count)-\(text.count)", to: harness)
            #expect(response.error?.code == -32602)
        }

        let lines = try String(contentsOf: record, encoding: .utf8).split(separator: "\n")
        let received = try lines.map { try JSONDecoder().decode(String.self, from: Data($0.utf8)) }
        #expect(received.map(\.utf8.count) == accepted.map(\.utf8.count))
        #expect(received == accepted)
        await harness.tearDown()
    }
}
