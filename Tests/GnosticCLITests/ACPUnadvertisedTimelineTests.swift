// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
@testable import GnosticACPFrontend
import GnosticProtocol
import Testing

/// A Node with many Timelines advertises only its newest ones. An ACP client
/// must not lose a session because of that (ADR 0008).
@Suite("gnostic acp with a Timeline that is not advertised", .serialized)
struct ACPUnadvertisedTimelineTests {
    @Test(
        "two frontend windows and a restart list the same Sessions",
        .timeLimit(.minutes(2)),
        .enabled(
            if: ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"] != nil,
            "GNOSTIC_ACP_AGENT_FIXTURE is not set"
        )
    )
    @MainActor
    func independentWindows() async throws {
        guard let harness = try await ACPFrontendHarness.start() else { return }
        do {
            // Axoloty 1.8 allows four Zenoh sessions per process. The Node,
            // both writers and the fresh reader each need one.
            let second = try await harness.openSecondConnection(restarted: true)
            let params = #"{"cwd":"\#(harness.scratch.path)","mcpServers":[]}"#
            func createdSession(on wire: ACPWireCapture, requestID: Int) async throws -> String {
                let response = try #require(await wire.response(id: requestID, timeout: .seconds(20)))
                guard case let .dictionary(result)? = response.result, case let .string(session)? = result["sessionId"] else {
                    throw UnexpectedAnswer(text: String(describing: response))
                }
                return session
            }
            let firstID = await harness.send("session/new", params)
            let firstSession = try await createdSession(on: harness.wire, requestID: firstID)
            let secondID = await second.send("session/new", params)
            let secondSession = try await createdSession(on: second.wire, requestID: secondID)
            let expected: Set<String> = [harness.sessionID, firstSession, secondSession]
            #expect(expected.count == 3)
            let restarted = try await harness.openSecondConnection(restarted: true)
            let list = await harness.send("session/list", "{}")
            let response = await harness.wire.response(id: list, timeout: .seconds(30))
            #expect(Set(try Self.sessions(in: response)) == expected)
            for window in [second, restarted] {
                #expect(Set(try await sessions(in: window)) == expected)
            }
        } catch {
            await harness.tearDown()
            throw error
        }
        await harness.tearDown()
    }

    @Test(
        "a session on an old Timeline stays open and usable, and a lost one ends",
        .timeLimit(.minutes(3)),
        .enabled(
            if: ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"] != nil,
            "GNOSTIC_ACP_AGENT_FIXTURE is not set"
        )
    )
    @MainActor
    func oldSessionStaysOpen() async throws {
        guard let harness = try await ACPFrontendHarness.start() else { return }
        do {
            #expect(try await harness.hideSessionTimeline(), "The Node still advertises the session's Timeline.")
            #expect(await harness.visibleObjectCount() <= 64)
            let lost = try await harness.addLostSession()

            // A new `gnostic acp` process knows the sessions only from its file.
            let restarted = try await harness.openSecondConnection(restarted: true)
            #expect(try await sessions(in: restarted) == [harness.sessionID])
            #expect(try await harness.isEnded(lost))
            #expect(try await !harness.isEnded(harness.sessionID))

            let resume = await restarted.send(
                "session/resume", #"{"sessionId":"\#(harness.sessionID)","cwd":"\#(harness.scratch.path)","mcpServers":[]}"#
            )
            let resumed = try #require(await restarted.wire.response(id: resume, timeout: .seconds(20)))
            #expect(resumed.error == nil)

            let prompt = await restarted.prompt("still here")
            let answer = try #require(await restarted.wire.response(id: prompt, timeout: .seconds(20)))
            #expect(answer.error == nil)
            let updates = await restarted.wire.notificationsAfterBoundary()
            let reply = ACPThoughtAndPlanTests.rendered(updates, sessionUpdate: "agent_message_chunk").compactMap(\.text).joined()
            #expect(reply == "fixture reply: still here")
        } catch {
            await harness.tearDown()
            throw error
        }
        await harness.tearDown()
    }

    @Test(
        "a prompt on a Timeline that the Node lost reports timelineUnavailable",
        .timeLimit(.minutes(2)),
        .enabled(
            if: ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"] != nil,
            "GNOSTIC_ACP_AGENT_FIXTURE is not set"
        )
    )
    @MainActor
    func lostTimelineIsReported() async throws {
        guard let harness = try await ACPFrontendHarness.start() else { return }
        do {
            let lost = try await harness.addLostSession()
            let prompt = await harness.send(
                "session/prompt", #"{"sessionId":"\#(lost)","prompt":[{"type":"text","text":"anyone?"}]}"#
            )
            let answer = try #require(await harness.wire.response(id: prompt, timeout: .seconds(20)))
            guard case let .dictionary(data)? = answer.error?.data else {
                throw UnexpectedAnswer(text: String(describing: answer))
            }
            #expect(data["gnosticCode"] == .string("timelineUnavailable"))
            #expect(try await harness.isEnded(lost))
        } catch {
            await harness.tearDown()
            throw error
        }
        await harness.tearDown()
    }

    @Test(
        "sessions stay open while a provider of their Node does not answer, and a list asks it once",
        .timeLimit(.minutes(2)),
        .enabled(
            if: ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"] != nil,
            "GNOSTIC_ACP_AGENT_FIXTURE is not set"
        )
    )
    @MainActor
    func silentProviderKeepsTheSession() async throws {
        guard let harness = try await ACPFrontendHarness.start() else { return }
        do {
            var lost: [String] = []
            for _ in 0..<4 { lost.append(try await harness.addLostSession()) }
            // `gnostic acp` does not start while two providers offer its Runtime.
            let restarted = try await harness.openSecondConnection(restarted: true)
            try await harness.addSilentProvider()
            // The list leaves out a session that it cannot check, but does not end it.
            #expect(try await sessions(in: restarted) == [harness.sessionID])
            for session in lost { #expect(try await !harness.isEnded(session)) }
            #expect(harness.unansweredStatusCalls == 1)
        } catch {
            await harness.tearDown()
            throw error
        }
        await harness.tearDown()
    }

    @Test(
        "a restarted Node still has its sessions, and a provider that left without an answer proves nothing",
        .timeLimit(.minutes(2)),
        .enabled(
            if: ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"] != nil,
            "GNOSTIC_ACP_AGENT_FIXTURE is not set"
        )
    )
    @MainActor
    func restartedNodeKeepsItsSessions() async throws {
        guard let harness = try await ACPFrontendHarness.start() else { return }
        do {
            #expect(try await harness.presenceOfUnknownTimeline(silent: []) == .absent)
            #expect(try await harness.presenceOfUnknownTimeline(silent: ["provider-that-left"]) == .indeterminate)
            // The connection keeps the provider that it used before the restart.
            try await harness.restartNode()
            let list = await harness.send("session/list", "{}")
            #expect(try Self.sessions(in: await harness.wire.response(id: list, timeout: .seconds(30))) == [harness.sessionID])
        } catch {
            await harness.tearDown()
            throw error
        }
        await harness.tearDown()
    }

    @Test(
        "A missed return notification does not keep a provider offline for the next operation",
        .timeLimit(.minutes(2)),
        .enabled(
            if: ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"] != nil,
            "GNOSTIC_ACP_AGENT_FIXTURE is not set"
        )
    )
    @MainActor
    func missedProviderReturn() async throws {
        guard let harness = try await ACPFrontendHarness.start() else { return }
        do {
            let client = harness.client
            let selected = try await client.selectRuntime()
            let node = try #require(selected.nodeID)
            // Model an eviction delivered by the bounded changes stream
            // whose subsequent return event was dropped. The catalog is current.
            client.apply(.providerEvicted(selected.providerID))
            let current = try await client.promptRuntime(id: selected.runtimeID, nodeID: node)
            #expect(current?.providerID == selected.providerID)

            client.apply(.providerEvicted(selected.providerID))
            let admitted = try await client.tracked(selected.providerID, isTurn: false) { true }
            #expect(admitted)
            #expect(!client.evictedProviderIDs.contains(selected.providerID.lowercased()))
        } catch {
            await harness.tearDown()
            throw error
        }
        await harness.tearDown()
    }

    private struct UnexpectedAnswer: Error { let text: String }

    @MainActor
    private func sessions(in connection: ACPFrontendHarness.SecondConnection) async throws -> [String] {
        let id = await connection.send("session/list", "{}")
        return try Self.sessions(in: await connection.wire.response(id: id, timeout: .seconds(30)))
    }

    private static func sessions(in response: JSONRPCResponse?) throws -> [String] {
        guard case let .dictionary(result)? = response?.result, case let .array(sessions)? = result["sessions"] else {
            throw UnexpectedAnswer(text: String(describing: response))
        }
        return sessions.compactMap {
            guard case let .dictionary(session) = $0, case let .string(id)? = session["sessionId"] else { return nil }
            return id
        }
    }
}
