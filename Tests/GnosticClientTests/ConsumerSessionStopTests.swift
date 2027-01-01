import Foundation
@testable import GnosticClient
import GnosticCore
import Testing

/// Needs the anonymous broker of the test container.
@Suite("Consumer session stop", .serialized)
@MainActor
struct ConsumerSessionStopTests {
    @Test("a stop during the start leaves the session stopped", arguments: [true, false])
    func stopDuringStart(online: Bool) async throws {
        for turns in 0..<40 {
            let session = try GnosticConsumerSession(
                broker: .init(host: "127.0.0.1", port: 1883, namespace: "gnostic-stop-\(UUID().uuidString.lowercased())", transport: .mqtt),
                connectTimeout: .seconds(10)
            )
            let states = await session.transportStates()
            let start = Task { try await session.start() }
            if online { for await state in states where state == .online { break } }
            for _ in 0..<turns { await Task.yield() }
            await session.stop()
            if case let .failure(error) = await start.result {
                #expect(error as? GnosticClientError == .alreadyStopped, "after \(turns) turns")
            }
            #expect(throws: GnosticClientError.notStarted, "after \(turns) turns") { _ = try session.turnClient() }
        }
    }
}
