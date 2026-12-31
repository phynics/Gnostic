// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
@testable import GnosticACPFrontend
import Testing

@Suite("ACP input")
struct ACPInputTests {
    /// A message can need several reads, because a pipe holds 64 KiB. No read may
    /// lose input or stop the ones after it (#1014).
    @Test("input that needs many reads arrives complete", .timeLimit(.minutes(1)))
    func readsEverything() async {
        let pipe = Pipe()
        let sent = Data((0 ..< 16 * 1_024 * 1_024).map { UInt8(truncatingIfNeeded: $0 / 7) })
        let writer = Thread {
            pipe.fileHandleForWriting.write(sent)
            try? pipe.fileHandleForWriting.close()
        }
        writer.start()

        var received = Data()
        while true {
            let chunk = await ACPServer.readInput(from: pipe.fileHandleForReading.fileDescriptor)
            if chunk.isEmpty { break }
            received.append(chunk)
        }

        #expect(received.count == sent.count)
        #expect(received == sent)
    }

    /// When the broker is lost, the server ends while it still waits for input.
    @Test("a cancelled read ends without input", .timeLimit(.minutes(1)))
    func cancelledReadEnds() async throws {
        let pipe = Pipe()
        let reading = Task { await ACPServer.readInput(from: pipe.fileHandleForReading.fileDescriptor) }
        // Let the read start, so that the cancellation reaches a read that waits.
        try await Task.sleep(for: .milliseconds(200))
        reading.cancel()
        #expect(await reading.value.isEmpty)
        pipe.fileHandleForWriting.write(Data("next".utf8))
        #expect(await ACPServer.readInput(from: pipe.fileHandleForReading.fileDescriptor) == Data("next".utf8))
    }
}
