// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import Foundation
@testable import GnosticClient
@testable import GnosticCore
import Testing

/// Broker-free checks of the call and catalog seam every public consumer
/// client shares. The broker-backed facade suites cover the same behavior end
/// to end.
@Suite("Consumer call channel")
@MainActor
struct ConsumerCallChannelTests {
    private typealias TurnChannel = GnosticCallChannel<GnosticTurnClientError>
    private typealias WorkspaceChannel = GnosticCallChannel<GnosticWorkspaceClientError>
    private typealias TimelineChannel = GnosticCallChannel<GnosticTimelineClientError>

    @Test("transport failures normalize to one reason, status, and retry policy for every client")
    func transportFailures() {
        let timedOut = AxolotyError.runtime(code: .timedOut, reason: "deadline")
        let cancelled = AxolotyError.runtime(code: .cancelled, reason: "cancelled")
        let unavailable = AxolotyError.runtime(code: .brokerUnavailable, reason: "offline")

        #expect(TurnChannel.transportFailure(timedOut) == .callFailed(reasonCode: "callTimedOut", statusCode: 504, retryable: true))
        #expect(TurnChannel.transportFailure(cancelled) == .callFailed(reasonCode: "callCancelled", statusCode: 499, retryable: false))
        #expect(TurnChannel.transportFailure(unavailable) == .callFailed(reasonCode: "transportFailure", statusCode: 503, retryable: true))
        #expect(WorkspaceChannel.transportFailure(timedOut) == .callFailed(reasonCode: "callTimedOut", statusCode: 504, retryable: true))
        #expect(TimelineChannel.transportFailure(cancelled) == .callFailed(reasonCode: "callCancelled", statusCode: 499, retryable: false))
    }

    @Test("a call that was never sent says so, and whether it can be retried")
    func callNotSent() {
        #expect(TurnChannel.notSent(.init(retryable: true)) == .callFailed(reasonCode: "callNotSent", statusCode: 503, retryable: true))
        #expect(WorkspaceChannel.notSent(.init(retryable: false)) == .callFailed(reasonCode: "callNotSent", statusCode: 400, retryable: false))
    }

    @Test("a serve protocol failure keeps its reason, status, and retryability")
    func protocolFailureBody() throws {
        let body = try JSONEncoder().encode(GnosticProtocolFailure(
            reasonCode: "turnConflict",
            message: "conflict",
            statusCode: 409,
            retryable: true
        ))
        let failure = RemoteCallFailure(code: 500, message: String(decoding: body, as: UTF8.self))

        #expect(TurnChannel.remoteFailure(failure) == .callFailed(reasonCode: "turnConflict", statusCode: 409, retryable: true, message: "conflict"))
        let workspace = WorkspaceChannel.remoteFailure(failure)
        #expect(workspace == .callFailed(reasonCode: "turnConflict", statusCode: 409, retryable: true, message: "conflict"))
        #expect(workspace.errorDescription == "The serve rejected the operation: conflict (turnConflict, status 409).")
    }

    @Test("the message of a serve is one bounded line")
    func protocolFailureMessageIsBounded() throws {
        let body = try JSONEncoder().encode(GnosticProtocolFailure(
            reasonCode: "x", message: "one\n\u{1B}[31mtwo" + String(repeating: "a", count: 5_000), statusCode: 400, retryable: false
        ))
        guard case let .callFailed(_, _, _, message?) = TurnChannel.remoteFailure(
            RemoteCallFailure(code: 400, message: String(decoding: body, as: UTF8.self))
        ) else {
            Issue.record("The message is missing.")
            return
        }
        #expect(message.hasPrefix("one  [31mtwo"))
        #expect(message.count == 1_024)
    }

    @Test("a remote failure without a protocol body keeps its transport status")
    func bareRemoteFailure() {
        let failure = RemoteCallFailure(code: 418, message: "not json")

        #expect(TimelineChannel.remoteFailure(failure) == .callFailed(reasonCode: "callFailed", statusCode: 418, retryable: false))
    }

    @Test("provider resolution reports absence, ambiguity, and an unexpected provider")
    func providerResolution() {
        let id = UUID()
        let one = [entry(GnosticObjectType.timeline, id: id, provider: "Node-A")]
        let two = one + [entry(GnosticObjectType.timeline, id: id, provider: "node-b")]

        #expect(GnosticCatalogLookup.provider(of: GnosticObjectType.timeline, id: UUID(), in: one) == .unavailable)
        #expect(GnosticCatalogLookup.provider(of: GnosticObjectType.timeline, id: id, in: two) == .ambiguous)
        #expect(GnosticCatalogLookup.provider(of: GnosticObjectType.timeline, id: id, in: one, expected: "node-b") == .mismatch)
        #expect(GnosticCatalogLookup.provider(of: GnosticObjectType.timeline, id: id, in: one, expected: "node-a") == .provider("Node-A"))
    }

    @Test("Runtime instance checks match the operating Runtime instance on the addressed provider")
    func operatingRuntimeInstanceAdvertisement() {
        let timelineID = UUID()
        let runtimeID = UUID()
        let entries = [
            entry(GnosticObjectType.timeline, id: timelineID, provider: "node-a", properties: [
                "runtimeInstanceID": .string(runtimeID.uuidString),
            ]),
            entry(GnosticObjectType.runtimeInstance, id: runtimeID, provider: "node-a"),
        ]

        let operating = GnosticCatalogLookup.runtimeInstanceID(ofTimeline: timelineID, providerID: "NODE-A", in: entries)
        #expect(operating == runtimeID)
        #expect(GnosticCatalogLookup.advertisesRuntimeInstance(runtimeID, providerID: "node-a", in: entries))
        #expect(!GnosticCatalogLookup.advertisesRuntimeInstance(UUID(), providerID: "node-a", in: entries))
        #expect(!GnosticCatalogLookup.advertisesRuntimeInstance(providerID: "node-b", in: entries))
        #expect(GnosticCatalogLookup.providersAdvertisingRuntimeInstance(in: entries) == ["node-a"])
        #expect(GnosticCatalogLookup.providersAdvertisingRuntimeInstance(in: entries.filter { $0.objectType == GnosticObjectType.timeline }).isEmpty)
        #expect(GnosticCatalogLookup.runtimeInstanceID(ofTimeline: timelineID, providerID: "node-b", in: entries) == nil)
    }

    private func entry(
        _ objectType: String,
        id: UUID,
        provider: String,
        properties: [String: NetworkDynamicValue] = [:]
    ) -> NetworkCatalogEntry {
        NetworkCatalogEntry(
            objectID: id,
            objectType: objectType,
            providerID: provider,
            name: "entry",
            knownProperties: properties,
            dynamicProperties: [:],
            workspace: nil
        )
    }
}
