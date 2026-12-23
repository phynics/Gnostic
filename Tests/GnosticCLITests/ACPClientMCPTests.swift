// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticProtocol
import Testing

@testable import GnosticCLI

@Suite("gnostic acp client MCP compatibility", .serialized)
struct ACPClientMCPTests {
    @Test func flagRequiresAnExplicitOptIn() throws {
        #expect(try !ACPCommand.parse([]).omitClientMCPServers)
        #expect(try ACPCommand.parse(["--omit-client-mcp-servers"]).omitClientMCPServers)
    }

    @Test(
        .enabled(if: ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"] != nil),
        arguments: [false, true]
    )
    @MainActor
    func sessionNewAndResume(omit: Bool) async throws {
        let harness = try #require(await ACPFrontendHarness.start(omitClientMCPServers: omit))
        let key = "gnosticOmittedMCPServerCount"
        let supplied = #"[{"name":"fixture-marker","command":"/nonexistent","env":[{"name":"TOKEN","value":"credential-marker"}]}]"#

        // The harness first opens an empty-list session. Preserve its response shape.
        let empty = await harness.wire.response(id: 2, timeout: .seconds(2))
        #expect(dictionary(dictionary(empty?.result)["_meta"])[key] == nil)

        let createID = await harness.send("session/new", #"{"cwd":"\#(harness.scratch.path)","mcpServers":\#(supplied)}"#)
        let created = await harness.wire.response(id: createID, timeout: .seconds(20))
        let resumeID = await harness.send(
            "session/resume",
            #"{"sessionId":"\#(harness.sessionID)","cwd":"\#(harness.scratch.path)","mcpServers":\#(supplied)}"#
        )
        let resumed = await harness.wire.response(id: resumeID, timeout: .seconds(20))
        if omit {
            #expect(dictionary(created?.result)["sessionId"] != nil)
            for response in [created, resumed] {
                _ = try #require(response, "No reply arrived.")
                #expect(response?.error == nil)
                #expect(dictionary(dictionary(response?.result)["_meta"])[key] == .integer(1))
                let encoded = (try? JSONEncoder().encode(response)).map { String(decoding: $0, as: UTF8.self) } ?? ""
                #expect(!encoded.contains("fixture-marker"))
                #expect(!encoded.contains("credential-marker"))
            }
        } else {
            #expect(created?.error?.code == -32602)
            #expect(resumed?.error?.code == -32602)
        }
        await harness.tearDown()
    }

    private func dictionary(_ value: GnosticJSONValue?) -> [String: GnosticJSONValue] {
        guard case let .dictionary(fields)? = value else { return [:] }
        return fields
    }
}
