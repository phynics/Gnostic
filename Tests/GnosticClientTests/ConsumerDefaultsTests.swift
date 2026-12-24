// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@testable import GnosticClient
@testable import GnosticCore
import Testing

@Suite("Consumer defaults")
@MainActor
struct ConsumerDefaultsTests {
    @Test("a Turn client waits longer than a Node lets a Turn run", .timeLimit(.minutes(1)))
    func turnClientOutlastsTheNode() async throws {
        let session = try GnosticConsumerSession(broker: .init(
            host: "127.0.0.1", port: 1883, namespace: "consumer-defaults", transport: .mqtt
        ))
        try await session.start()
        #expect(try session.turnClient().promptTimeout > GnosticWirePayload.maximumTurnDuration)
        #expect(try session.turnClient(promptTimeout: .seconds(1)).promptTimeout == .seconds(1))
        await session.stop()
    }

    @Test("a relayed Turn outlasts its owner, and the caller outlasts the relay")
    func relayTimeoutIsBetweenOwnerAndCaller() {
        #expect(RemoteTurnRouter.defaultTurnTimeout > GnosticWirePayload.maximumTurnDuration)
        #expect(RemoteTurnRouter.defaultTurnTimeout < GnosticWirePayload.defaultTurnCallTimeout)
    }
}
