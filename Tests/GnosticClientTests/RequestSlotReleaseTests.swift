// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import Foundation
@testable import GnosticClient
@testable import GnosticCore
import Testing

/// Axoloty holds each request in a table of at most 64 and never expires one
/// on its own. A caller that has stopped waiting must give its slot back, and
/// a request the full table refuses was never sent.
@Suite("Request slot release", .serialized, .timeLimit(.minutes(1)))
@MainActor
struct RequestSlotReleaseTests {
    /// Axoloty's `protocolMaximumPendingCorrelations` ceiling.
    private static let slots = 64
    private static let operation = DiagnosticsProvider.nodeOperation

    @Test("finished discoveries give their slots back")
    func finishedDiscoveriesReleaseTheirSlots() async throws {
        try await withPair { client, _ in
            for _ in 0..<(Self.slots + 6) {
                let responses = await client.publishDiscover(.with(objectTypes: ["gnostic.test.absent"]))
                let reader = Task { for await _ in responses {} }
                reader.cancel()
                await reader.value
            }
            try await expectAnswer(from: client)
        }
    }

    @Test("finished queries give their slots back")
    func finishedQueriesReleaseTheirSlots() async throws {
        try await withPair { client, _ in
            for page in 0..<(Self.slots + 6) {
                let responses = await client.publishQuery(.with(
                    objectTypes: [GnosticObjectType.workspaceTool],
                    objectFilter: GnosticWorkspaceToolQuery.filter(workspaceID: UUID(), page: page)
                ))
                let reader = Task { for await _ in responses {} }
                reader.cancel()
                await reader.value
            }
            try await expectAnswer(from: client)
        }
    }

    @Test("timed-out Calls give their slots back")
    func timedOutCallsReleaseTheirSlots() async throws {
        try await withPair { client, _ in
            let calls = try await fillTable(of: client, timeout: .seconds(8))
            for call in calls {
                let error = await #expect(throws: AxolotyError.self) { try await call.value }
                guard case .runtime(code: .timedOut, reason: _)? = error else {
                    Issue.record("Expected a timeout, got \(String(describing: error))")
                    continue
                }
            }
            #expect(await client.runtimeDiagnosticsForTesting().pendingRequests == 0)
            try await expectAnswer(from: client)
        }
    }

    @Test("cancelled Calls give their slots back")
    func cancelledCallsReleaseTheirSlots() async throws {
        try await withPair { client, _ in
            let calls = try await fillTable(of: client)
            for call in calls { call.cancel() }
            for call in calls { _ = await call.result }
            try await expectAnswer(from: client)
        }
    }

    @Test("a Call the full table refuses is sent when a slot frees")
    func refusedCallWaitsForASlot() async throws {
        try await withPair { client, _ in
            let calls = try await fillTable(of: client)
            defer { for call in calls { call.cancel() } }

            async let answer = client.call(operation: Self.operation, timeout: .seconds(20))
            try await poll("the Call was refused") {
                await client.runtimeDiagnosticsForTesting().rejectedRequests > 0
            }
            calls[0].cancel()
            #expect(try await answer.result.contains("pong"))
        }
    }

    @Test("a Call that has expired or been cancelled is never offered, even on a healthy connection")
    func abandonedCallIsNeverOffered() async throws {
        try await withPair { client, _ in
            await #expect(throws: RequestNotSentError(retryable: true)) {
                try await client.call(operation: Self.operation, timeout: .zero)
            }
            let cancelled = Task { @MainActor in
                try await client.call(operation: Self.operation, timeout: .seconds(5))
            }
            // The Task has not run yet: this test holds the main actor.
            cancelled.cancel()
            await #expect(throws: CancellationError.self) { try await cancelled.value }

            let requests = await client.runtimeDiagnosticsForTesting()
            #expect(requests.acceptedRequests == 0)
            #expect(requests.rejectedRequests == 0)
            try await expectAnswer(from: client)
        }
    }

    @Test("a Call the table refuses until its deadline fails as not sent")
    func refusedCallFailsAsNotSent() async throws {
        try await withPair { client, _ in
            let calls = try await fillTable(of: client)
            defer { for call in calls { call.cancel() } }

            await #expect(throws: RequestNotSentError(retryable: true)) {
                try await client.call(operation: Self.operation, timeout: .seconds(1))
            }
        }
    }

    @Test("a discovery the full table refuses ends at once")
    func refusedDiscoveryEndsAtOnce() async throws {
        try await withPair { client, _ in
            let calls = try await fillTable(of: client)
            defer { for call in calls { call.cancel() } }

            let responses = await client.publishDiscover(.with(objectTypes: ["gnostic.test.absent"]))
            let ended = await withTaskGroup(of: Bool.self) { group in
                group.addTask { for await _ in responses {}; return true }
                group.addTask { try? await Task.sleep(for: .seconds(2)); return false }
                defer { group.cancelAll() }
                return await group.next() ?? false
            }
            #expect(ended)
        }
    }

    /// Attaching a Workspace uses the window to detect a second owner.
    @Test("a refused discovery still collects advertisements for its whole window")
    func refusedDiscoveryKeepsItsWindow() async throws {
        try await withPair { client, _ in
            let calls = try await fillTable(of: client)
            defer { for call in calls { call.cancel() } }

            let subscription = GnosticSubscription(catalog: NetworkCatalog(), communicationManager: client)
            var started = ContinuousClock.now
            await subscription.discover(using: client, timeout: .seconds(1))
            #expect(ContinuousClock.now - started >= .milliseconds(900))

            started = ContinuousClock.now
            await subscription.discoverForResolution(
                using: client, workspaceID: UUID(), deadline: started.advanced(by: .seconds(1))
            )
            #expect(ContinuousClock.now - started >= .milliseconds(900))
        }
    }

    private func fillTable(
        of client: CommunicationManager, timeout: Duration = .seconds(20)
    ) async throws -> [Task<UnaryCallResult, any Error>] {
        let calls = unansweredCalls(from: client, count: Self.slots, timeout: timeout)
        try await poll("the request table was full") {
            await client.runtimeDiagnosticsForTesting().pendingRequests >= Self.slots
        }
        return calls
    }

    private struct NeverHappened: Error { let what: String }

    private func poll(_ what: String, _ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while await !condition() {
            guard ContinuousClock.now < deadline else { throw NeverHappened(what: what) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// Calls an operation no peer answers, so each one holds its slot.
    private func unansweredCalls(
        from client: CommunicationManager, count: Int, timeout: Duration
    ) -> [Task<UnaryCallResult, any Error>] {
        (0..<count).map { _ in
            Task { @MainActor in
                try await client.call(operation: DiagnosticsProvider.timelineOperation, timeout: timeout)
            }
        }
    }

    private func expectAnswer(from client: CommunicationManager) async throws {
        let answer = try await client.call(operation: Self.operation, timeout: .seconds(3))
        #expect(answer.result.contains("pong"))
    }

    private func withPair(
        _ body: (CommunicationManager, CommunicationManager) async throws -> Void
    ) async throws {
        let namespace = "gnostic-slots-\(UUID().uuidString.prefix(8))"
        let owner = try manager("slot-owner", namespace: namespace)
        let client = try manager("slot-client", namespace: namespace)
        defer { client.stop(); owner.stop() }
        try await owner.startAndWaitUntilReady()
        let registration = try await owner.registerCallHandler(operation: Self.operation) { _ in
            .success(result: #"{"answer":"pong"}"#)
        }
        defer { registration.cancel() }
        try await client.startAndWaitUntilReady()
        try await body(client, owner)
    }

    private func manager(_ name: String, namespace: String) throws -> CommunicationManager {
        try CommunicationManager(
            identity: Identity(name: name),
            communicationOptions: CommunicationOptions(
                namespace: namespace,
                shouldEnableCrossNamespacing: false,
                mqttClientOptions: MQTTClientOptions(
                    host: "127.0.0.1", port: 1883, shouldTryMDNSDiscovery: false, autoReconnect: false
                ),
                shouldAutoStart: false
            ),
            commonOptions: nil
        )
    }
}
