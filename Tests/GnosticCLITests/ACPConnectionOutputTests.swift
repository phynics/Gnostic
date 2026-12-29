// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Dispatch
import Foundation
import Testing
@testable import GnosticACPFrontend

@Suite("ACP connection output")
struct ACPConnectionOutputTests {
    @Test("a permission request cannot split a large Session reply on the editor pipe")
    func concurrentEditorFrames() throws {
        let pipe = Pipe()
        let writer = pipe.fileHandleForWriting
        let reader = pipe.fileHandleForReading
        defer { try? reader.close() }
        let reply = Data(("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"configOptions\":[\""
            + String(repeating: "a", count: 48 * 1_024) + "\"]}}\n").utf8)
        let request = Data(("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/request_permission\",\"params\":{\"title\":\""
            + String(repeating: "b", count: 16 * 1_024) + "\"}}\n").utf8)

        // Model a short write on a slow pipe. Give the second producer a
        // chance to finish between the two writes of the first frame.
        let partial = DispatchSemaphore(value: 0)
        let second = DispatchSemaphore(value: 0)
        let output = ACPServer.connectionOutput { frame in
            if frame == reply {
                writer.write(frame.prefix(512))
                partial.signal()
                _ = second.wait(timeout: .now() + 0.5)
                writer.write(frame.dropFirst(512))
            } else {
                writer.write(frame)
                second.signal()
            }
        }
        let writes = DispatchGroup()
        let queue = DispatchQueue.global()
        queue.async(group: writes) { output(reply) }
        queue.async(group: writes) {
            guard partial.wait(timeout: .now() + 5) == .success else { return }
            output(request)
        }
        writes.notify(queue: queue) { try? writer.close() }
        let received = try reader.readToEnd()
        let intact = received == reply + request
        #expect(intact, "Both LF-delimited frames must reach the editor intact and in order")
    }
}
