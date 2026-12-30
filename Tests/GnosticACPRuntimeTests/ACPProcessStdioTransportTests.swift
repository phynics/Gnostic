// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
@testable import GnosticACPRuntime
import GnosticACPWire
import GnosticCore
import Testing
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Exercises the stdio transport against real pipes, as a Runtime process would use it.
@Suite("ACP process stdio transport", .serialized)
struct ACPProcessStdioTransportTests {
    /// The two pipes a Runtime's stdout and stdin make, seen from the Runtime's side.
    private struct RuntimePipes {
        let stdout = Pipe()
        let stdin = Pipe()

        func makeTransport(onFailure: @escaping @Sendable () -> Void = {}) -> ACPProcessStdioTransport {
            ACPProcessStdioTransport(
                input: stdout.fileHandleForReading,
                output: stdin.fileHandleForWriting,
                onSessionUpdate: { _, _, _ in },
                onFailure: onFailure
            )
        }

        func runtimeWrites(_ text: String) throws {
            try stdout.fileHandleForWriting.write(contentsOf: Data(text.utf8))
        }
    }

    private final class Counter: @unchecked Sendable { // SAFETY: The count is only read or written while holding the lock.
        private let lock = NSLock()
        private var value = 0

        func increment() {
            lock.lock()
            value += 1
            lock.unlock()
        }

        var count: Int {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    private static func method(of message: ACPJSONRPCMessage?) -> String? {
        guard case .notification(let notification)? = message else { return nil }
        return notification.method
    }

    @Test("messages split across reads and a final unterminated line are all delivered")
    @MainActor
    func deliversMessagesAcrossReadBoundaries() async throws {
        let pipes = RuntimePipes()
        let transport = pipes.makeTransport()
        try await transport.start()
        var iterator = transport.messages.makeAsyncIterator()

        try pipes.runtimeWrites(#"{"jsonrpc":"2.0","met"#)
        try pipes.runtimeWrites("hod\":\"first\"}\n{\"jsonrpc\":\"2.0\",\"method\":\"second\"}\n")
        #expect(Self.method(of: await iterator.next()) == "first")
        #expect(Self.method(of: await iterator.next()) == "second")

        try pipes.runtimeWrites(#"{"jsonrpc":"2.0","method":"last"}"#)
        try pipes.stdout.fileHandleForWriting.close()
        #expect(Self.method(of: await iterator.next()) == "last")
        #expect(await iterator.next() == nil)
        await transport.close()
    }

    private final class Recorder: @unchecked Sendable { // SAFETY: Both arrays are only read or written while holding the lock.
        private let lock = NSLock()
        private var updates: [(sessionID: String, received: ReceivedACPUpdate)] = []
        private var diagnostics: [String] = []

        func record(_ sessionID: String, _ received: ReceivedACPUpdate) {
            lock.lock(); defer { lock.unlock() }
            updates.append((sessionID, received))
        }

        func diagnose(_ message: String) {
            lock.lock(); defer { lock.unlock() }
            diagnostics.append(message)
        }

        var snapshot: (updates: [(sessionID: String, received: ReceivedACPUpdate)], diagnostics: [String]) {
            lock.lock(); defer { lock.unlock() }
            return (updates, diagnostics)
        }
    }

    @Test("a session/update with a sessionId is handed over as its line, and one without is diagnosed and skipped")
    @MainActor
    func sessionUpdateFramesAreHandedOverAsText() async throws {
        let pipes = RuntimePipes()
        let recorder = Recorder()
        let failures = Counter()
        let transport = ACPProcessStdioTransport(
            input: pipes.stdout.fileHandleForReading,
            output: pipes.stdin.fileHandleForWriting,
            onSessionUpdate: { id, update, _ in recorder.record(id, update) },
            onFailure: { failures.increment() },
            onDiagnostic: { recorder.diagnose($0) }
        )
        try await transport.start()
        var iterator = transport.messages.makeAsyncIterator()

        let fits = #"{ "jsonrpc":"2.0", "method":"session/update", "params":{"sessionId":"s1","update":{"sessionUpdate":"state_update","state":"running","big":18446744073709551617}} }"#
        let misfit = #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":"not-an-object"}}"#
        let noSession = #"{"jsonrpc":"2.0","method":"session/update","params":{"update":{"sessionUpdate":"vendor_orphan"}}}"#
        let emptySession = #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"","update":{"sessionUpdate":"vendor_orphan"}}}"#
        let notJSONRPC = "not json at all"
        let last = #"{"jsonrpc":"2.0","method":"last"}"#
        try pipes.runtimeWrites([fits, misfit, noSession, emptySession, notJSONRPC, last].joined(separator: "\n") + "\n")

        // The transport stays usable: every JSON-RPC message still arrives.
        for _ in 0..<4 { #expect(Self.method(of: await iterator.next()) == "session/update") }
        #expect(Self.method(of: await iterator.next()) == "last")
        try pipes.stdout.fileHandleForWriting.close()
        #expect(await iterator.next() == nil)
        await transport.close()

        let seen = recorder.snapshot
        #expect(seen.updates.map(\.sessionID) == ["s1", "s1"])
        #expect(seen.updates.map(\.received.frame) == [fits, misfit])
        #expect(seen.updates[0].received.update == .stateUpdate(.running(meta: nil)))
        #expect(seen.updates[1].received.update == nil)
        #expect(seen.diagnostics.count == 2, "Each frame without a usable sessionId is diagnosed once.")
        #expect(!seen.diagnostics.contains { $0.contains("vendor_orphan") }, "A diagnostic must not carry Runtime content.")
        #expect(failures.count == 1, "Only the Runtime's exit fails the transport.")
    }

    @Test("Discarded mixed envelopes cannot withdraw a valid option generation")
    func configRecheckMixedNotification() async throws {
        let pipes = RuntimePipes()
        let skipped = Counter()
        let delivered = Counter()
        let transport = ACPProcessStdioTransport(
            input: pipes.stdout.fileHandleForReading, output: pipes.stdin.fileHandleForWriting,
            onSessionUpdate: { _, _, _ in delivered.increment() },
            onSkippedConfiguration: { _ in skipped.increment() }, onFailure: {}
        )
        try await transport.start()
        let prefix = #"{"jsonrpc":"2.0","method":"session/update","#
        let params = #""params":{"sessionId":"s","update":{"sessionUpdate":"config_option_update","configOptions":[]}}}"#
        for member in [#""result":null,"#, #""error":{},"#, #""error":null,"#] {
            try pipes.runtimeWrites(prefix + member + params + "\n")
        }
        // The fallback must still withdraw a genuine replacement with an unreadable body.
        let depth = JSONNesting.maximumDecodedDepth + 1
        let nested = String(repeating: "[", count: depth) + String(repeating: "]", count: depth)
        try pipes.runtimeWrites(prefix + params.replacingOccurrences(of: "[]", with: nested) + "\n")
        try pipes.stdout.fileHandleForWriting.close()
        for await _ in transport.messages {}
        await transport.close()
        #expect(delivered.count == 0)
        #expect(skipped.count == 1)
    }

    @Test("a message nested past the bound is diagnosed and skipped, and one at the bound is handed over whole")
    @MainActor
    func deepMessagesAreBoundedBeforeDecoding() async throws {
        let pipes = RuntimePipes()
        let recorder = Recorder()
        let failures = Counter()
        let transport = ACPProcessStdioTransport(
            input: pipes.stdout.fileHandleForReading,
            output: pipes.stdin.fileHandleForWriting,
            onSessionUpdate: { id, update, _ in recorder.record(id, update) },
            onFailure: { failures.increment() },
            onDiagnostic: { recorder.diagnose($0) }
        )
        try await transport.start()
        var iterator = transport.messages.makeAsyncIterator()

        func frame(depth: Int) -> String {
            #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"state_update","state":"running","deep":"#
                + String(repeating: "[", count: depth) + String(repeating: "]", count: depth) + "}}}"
        }
        // The envelope, `params`, and `update` take three levels.
        let bound = JSONNesting.maximumDecodedDepth
        let atBound = frame(depth: bound - 3)
        let pastBound = frame(depth: bound - 2)
        // A response nests too, and is bounded like any other message.
        let deepResponse = #"{"jsonrpc":"2.0","id":1,"result":"#
            + String(repeating: "[", count: 507) + String(repeating: "]", count: 507) + "}"
        let last = #"{"jsonrpc":"2.0","method":"last"}"#
        try pipes.runtimeWrites([pastBound, frame(depth: 507), frame(depth: 100_000), deepResponse, atBound, last]
            .joined(separator: "\n") + "\n")

        #expect(Self.method(of: await iterator.next()) == "session/update")
        #expect(Self.method(of: await iterator.next()) == "last")
        try pipes.stdout.fileHandleForWriting.close()
        #expect(await iterator.next() == nil)
        await transport.close()

        let seen = recorder.snapshot
        #expect(seen.updates.map(\.received.frame) == [atBound])
        #expect(seen.updates.first?.received.update == .stateUpdate(.running(meta: nil)))
        #expect(seen.diagnostics.count == 4, "Each message past the bound is diagnosed once.")
        #expect(!seen.diagnostics.contains { $0.contains("state_update") || $0.contains("s1") }, "A diagnostic must not carry Runtime content.")
        #expect(failures.count == 1, "Only the Runtime's exit fails the transport.")
    }

    @Test("a UTF-16 line cannot hide its nesting from the bound")
    @MainActor
    func utf16LinesAreNotDecoded() async throws {
        let pipes = RuntimePipes()
        let recorder = Recorder()
        let failures = Counter()
        let transport = ACPProcessStdioTransport(
            input: pipes.stdout.fileHandleForReading,
            output: pipes.stdin.fileHandleForWriting,
            onSessionUpdate: { id, update, _ in recorder.record(id, update) },
            onFailure: { failures.increment() },
            onDiagnostic: { recorder.diagnose($0) }
        )
        try await transport.start()
        var iterator = transport.messages.makeAsyncIterator()

        // The escaped quote puts a byte scan of this text out of step with a decoder
        // that reads it as UTF-16, so the scan alone would measure a shallow text.
        let frame = #"{"a":"\"","jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"vendor_x","deep":"#
            + String(repeating: "[", count: 200) + String(repeating: "]", count: 200) + "}}}"
        let utf16 = Data(frame.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] })
        try pipes.stdout.fileHandleForWriting.write(contentsOf: utf16 + Data([0x0A]))
        try pipes.runtimeWrites(#"{"jsonrpc":"2.0","method":"last"}"# + "\n")

        #expect(Self.method(of: await iterator.next()) == "last")
        try pipes.stdout.fileHandleForWriting.close()
        #expect(await iterator.next() == nil)
        await transport.close()

        let seen = recorder.snapshot
        #expect(seen.updates.isEmpty)
        #expect(seen.diagnostics.count == 1)
        #expect(failures.count == 1, "Only the Runtime's exit fails the transport.")
    }

    @Test("a frame keeps a leading byte order mark and a trailing carriage return, and invalid UTF-8 is not repaired")
    @MainActor
    func frameTextKeepsItsBytes() async throws {
        let body = #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"state_update","state":"running","text":"\#u{E9}\#u{1F600}"}}}"#
        let expected = ["\u{FEFF}" + body + "\r", body + "\r", body]

        let pipes = RuntimePipes()
        let recorder = Recorder()
        let failures = Counter()
        let transport = ACPProcessStdioTransport(
            input: pipes.stdout.fileHandleForReading,
            output: pipes.stdin.fileHandleForWriting,
            onSessionUpdate: { id, update, _ in recorder.record(id, update) },
            onFailure: { failures.increment() },
            onDiagnostic: { recorder.diagnose($0) }
        )
        try await transport.start()
        var iterator = transport.messages.makeAsyncIterator()
        try pipes.runtimeWrites(expected.joined(separator: "\n") + "\n")
        for _ in 0..<3 { #expect(Self.method(of: await iterator.next()) == "session/update") }

        let seen = recorder.snapshot
        #expect(seen.updates.map { Array($0.received.frame?.utf8 ?? "".utf8) } == expected.map { Array($0.utf8) })
        #expect(seen.updates.allSatisfy { $0.received.update == .stateUpdate(.running(meta: nil)) })

        // Invalid UTF-8 ends the transport, as it did before. It is not turned into U+FFFD.
        try pipes.stdout.fileHandleForWriting.write(contentsOf: Data([0xFF, 0xFE, 0x0A]))
        #expect(await iterator.next() == nil)
        await transport.close()
        #expect(failures.count == 1)
        #expect(recorder.snapshot.updates.count == 3)
    }

    @Test("a Runtime that exits ends the reader and reports one failure")
    @MainActor
    func runtimeExitEndsTheReader() async throws {
        let pipes = RuntimePipes()
        let failures = Counter()
        let transport = pipes.makeTransport { failures.increment() }
        try await transport.start()

        try pipes.stdout.fileHandleForWriting.close()
        var iterator = transport.messages.makeAsyncIterator()
        #expect(await iterator.next() == nil)
        await transport.close()
        #expect(failures.count == 1)
    }

    @Test("a Runtime that closed stdin fails the transport instead of ending the process")
    @MainActor
    func brokenStdinReportsFailure() async throws {
        let pipes = RuntimePipes()
        let failures = Counter()
        let transport = pipes.makeTransport { failures.increment() }
        try await transport.start()

        try pipes.stdin.fileHandleForReading.close()
        try await transport.send(.notification(.init(method: "ping")))
        var iterator = transport.messages.makeAsyncIterator()
        #expect(await iterator.next() == nil)
        try? pipes.stdout.fileHandleForWriting.close()
        await transport.close()
        #expect(failures.count == 1)
    }

    @Test("concurrent close calls finish while the Runtime leaves a large stdin write pending")
    @MainActor
    func closeCancelsBackpressuredStdin() async throws {
        let pipes = RuntimePipes()
        let failures = Counter()
        let transport = pipes.makeTransport { failures.increment() }
        try await transport.start()

        let stdin = pipes.stdin.fileHandleForReading
        let stdout = pipes.stdout.fileHandleForWriting
        let cleanup = Task.detached {
            try? await Task.sleep(for: .seconds(5))
            try? stdin.close()
            try? stdout.close()
        }
        defer { cleanup.cancel() }

        let payload = ACPValue.string(String(repeating: "x", count: 1_048_576))
        try await transport.send(.notification(.init(method: "pending", params: payload)))
        var readable = pollfd(fd: stdin.fileDescriptor, events: Int16(POLLIN), revents: 0)
        let ready = poll(&readable, 1, 2000)
        #expect(ready == 1 && readable.revents & Int16(POLLIN) != 0)
        // Leave the message unread. One megabyte exceeds both pipe capacities.
        let clock = ContinuousClock()
        let start = clock.now
        async let first: Void = transport.close()
        async let second: Void = transport.close()
        _ = await (first, second)
        #expect(clock.now - start < .seconds(2))
        #expect(failures.count == 0, "Explicit close must not report a transport failure")
    }

    @Test("An idle read while a prompt write is blocked precedes the prompt")
    @MainActor
    func partialPromptWriteDoesNotStartTurn() async throws {
        let pipes = RuntimePipes()
        let received = AsyncStream<UInt64>.makeStream()
        let completed = Counter()
        let transport = ACPProcessStdioTransport(
            input: pipes.stdout.fileHandleForReading,
            output: pipes.stdin.fileHandleForWriting,
            onPromptWritten: { _, _, _ in completed.increment() },
            onSessionUpdate: { _, _, writes in received.continuation.yield(writes) },
            onFailure: { received.continuation.finish() }
        )
        try await transport.start()
        let params = ACPValue.object(["sessionId": .string("s"), "prompt": .string(String(repeating: "x", count: 1_048_576))])
        try await transport.send(.request(.init(id: .int(1), method: ACPv2Protocol.AgentMethod.sessionPrompt, params: params)))
        // Wait for the first bytes but leave stdin full until the idle is processed.
        var readable = pollfd(fd: pipes.stdin.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
        let ready = poll(&readable, 1, 5000)
        #expect(ready == 1 && readable.revents & Int16(POLLIN) != 0)
        try pipes.runtimeWrites(#"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"state_update","state":"idle"}}}"# + "\n")
        try pipes.stdout.fileHandleForWriting.close()
        var stamps = received.stream.makeAsyncIterator()
        #expect(await stamps.next() == 0)
        #expect(completed.count == 0)
        await transport.close()
    }

    @Test("A delayed journal append cannot move a buffered idle past a prompt write")
    @MainActor
    func bufferedIdleKeepsReadOrder() async throws {
        let pipes = RuntimePipes()
        let received = AsyncStream<UInt64>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        defer { release.continuation.finish() }
        let transport = ACPProcessStdioTransport(
            input: pipes.stdout.fileHandleForReading,
            output: pipes.stdin.fileHandleForWriting,
            onSessionUpdate: { _, _, writes in
                received.continuation.yield(writes)
                for await _ in release.stream {}
            },
            onFailure: { received.continuation.finish() }
        )
        let idle = #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"state_update","state":"idle"}}}"# + "\n"
        // Both complete lines are waiting in one pipe read before the reader starts.
        try pipes.runtimeWrites(idle + idle)
        try await transport.start()
        var stamps = received.stream.makeAsyncIterator()
        #expect(await stamps.next() == 0)
        try await transport.send(.request(.init(
            id: .int(1), method: ACPv2Protocol.AgentMethod.sessionPrompt, params: .object(["sessionId": .string("s")])
        )))
        let prompt = pipes.stdin.fileHandleForReading.availableData
        try #require(prompt.last == 0x0A)
        try pipes.runtimeWrites(idle)
        try pipes.stdout.fileHandleForWriting.close()
        release.continuation.finish()
        #expect(await stamps.next() == 0)
        #expect(await stamps.next() == 1)
        await transport.close()
    }

    @Test("messages reach the Runtime's stdin in order")
    @MainActor
    func writesAreOrdered() async throws {
        let pipes = RuntimePipes()
        let transport = pipes.makeTransport()
        try await transport.start()
        for index in 0..<50 {
            try await transport.send(.notification(.init(method: "n\(index)")))
        }
        // Read before closing: the Runtime's end closing fails the transport,
        // which drops anything still queued.
        var received = Data()
        while received.filter({ $0 == 0x0A }).count < 50 {
            let chunk = pipes.stdin.fileHandleForReading.availableData
            guard !chunk.isEmpty else { break }
            received.append(chunk)
        }
        try? pipes.stdout.fileHandleForWriting.close()
        await transport.close()
        let methods = String(decoding: received, as: UTF8.self)
            .split(whereSeparator: \.isNewline)
            .map { try? JSONDecoder().decode(ACPJSONRPCMessage.self, from: Data($0.utf8)) }
            .compactMap { Self.method(of: $0) }
        #expect(methods == (0..<50).map { "n\($0)" })
    }
}
