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
    @Test("transport failures normalize to one reason, status, and retry policy")
    func transportFailures() {
        let timedOut = AxolotyError.runtime(code: .timedOut, reason: "deadline")
        let cancelled = AxolotyError.runtime(code: .cancelled, reason: "cancelled")
        let unavailable = AxolotyError.runtime(code: .brokerUnavailable, reason: "offline")

        #expect(GnosticCallChannel.transportFailure(timedOut) == .callFailed(reasonCode: "callTimedOut", statusCode: 504, retryable: true))
        #expect(GnosticCallChannel.transportFailure(cancelled) == .callFailed(reasonCode: "callCancelled", statusCode: 499, retryable: false))
        #expect(GnosticCallChannel.transportFailure(unavailable) == .callFailed(reasonCode: "transportFailure", statusCode: 503, retryable: true))
    }

    @Test("an answer without a readable reply is unknown", arguments: [
        "callTimedOut", "callCancelled", "providerOffline", "transportFailure", "invalidResponse", "callFailed",
    ])
    func unansweredCallIsUnknown(reason: String) throws {
        let error = GnosticClientError.callFailed(reasonCode: reason, statusCode: 503, retryable: true)

        #expect(try GnosticTurnClient.answerResult(for: error) == .unknown)
    }

    @Test("a call that was never sent says so, and whether it can be retried")
    func callNotSent() {
        #expect(GnosticCallChannel.notSent(.init(retryable: true)) == .callFailed(reasonCode: "callNotSent", statusCode: 503, retryable: true))
        #expect(GnosticCallChannel.notSent(.init(retryable: false)) == .callFailed(reasonCode: "callNotSent", statusCode: 400, retryable: false))
    }

    @Test("an answer that was not sent is an error, not an unknown result")
    func unsentAnswerThrows() async throws {
        // A manager that never started sends nothing. The catalogue already holds
        // the Timeline, so the client gets as far as the send.
        let manager = try CommunicationManager(
            identity: Identity(name: "unsent"),
            communicationOptions: CommunicationOptions(
                namespace: "unsent", shouldEnableCrossNamespacing: false,
                mqttClientOptions: MQTTClientOptions(host: "127.0.0.1", port: 1883, shouldTryMDNSDiscovery: false),
                shouldAutoStart: false
            ),
            commonOptions: nil
        )
        defer { manager.stop() }
        let catalog = NetworkCatalog()
        let providerID = manager.identity.objectId.string
        let runtimeInstanceID = UUID(), timelineID = UUID()
        await catalog.ingest(try advertisement(of: GnosticRuntimeInstanceObject(
            id: runtimeInstanceID, name: "Runtime", kind: "acp", nodeID: UUID(), rawCapabilities: [:]
        ), from: providerID))
        await catalog.ingest(try advertisement(of: GnosticTimelineObject(timeline: RuntimeInstanceTimeline(
            id: timelineID, title: "Timeline", attachedWorkspaceIDs: [], runtimeInstanceID: runtimeInstanceID,
            isArchived: false, isPrivate: false, createdAt: .distantPast, updatedAt: .distantPast
        )), from: providerID))
        let client = GnosticTurnClient(
            manager: manager, catalog: catalog,
            subscription: GnosticSubscription(catalog: catalog, communicationManager: manager),
            timeout: .seconds(1), promptTimeout: .seconds(1)
        )

        await #expect(throws: GnosticClientError.callFailed(reasonCode: "callNotSent", statusCode: 503, retryable: true)) {
            try await client.answer(TurnPermissionResponse(
                correlationID: "unsent", timelineID: timelineID, clientTurnID: "turn-1", approved: true
            ))
        }
    }

    @Test("reason codes are stable and each failure has a description")
    func reasonCodesAreStable() {
        let id = UUID()
        let codes: [(GnosticClientError, String)] = [
            (.brokerUnreachable("x"), "brokerUnreachable"), (.connectionFailed("x"), "connectionFailed"),
            (.invalidCredentials, "invalidCredentials"), (.notStarted, "notStarted"), (.alreadyStopped, "alreadyStopped"),
            (.nodeUnavailable, "nodeUnavailable"), (.nodeAmbiguous, "nodeAmbiguous"),
            (.runtimeInstanceUnavailable(id), "runtimeInstanceUnavailable"),
            (.runtimeInstanceAmbiguous(id), "runtimeInstanceAmbiguous"),
            (.timelineUnavailable(id), "timelineUnavailable"), (.timelineAmbiguous(id), "timelineAmbiguous"),
            (.workspaceUnavailable(id), "workspaceUnavailable"), (.workspaceAmbiguous(id), "workspaceAmbiguous"),
            (.workspaceUnsupported(id), "workspaceUnsupported"), (.providerMismatch, "providerMismatch"),
            (.callFailed(reasonCode: "turnConflict", statusCode: 409, retryable: true), "turnConflict"),
        ]
        for (error, code) in codes {
            #expect(error.reasonCode == code)
            #expect(error.errorDescription?.isEmpty == false)
        }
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

        #expect(GnosticCallChannel.remoteFailure(failure) == .callFailed(reasonCode: "turnConflict", statusCode: 409, retryable: true, message: "conflict"))
        let workspace = GnosticCallChannel.remoteFailure(failure)
        #expect(workspace == .callFailed(reasonCode: "turnConflict", statusCode: 409, retryable: true, message: "conflict"))
        #expect(workspace.errorDescription == "The serve rejected the operation: conflict (turnConflict, status 409).")
    }

    @Test("the message of a serve is one bounded line")
    func protocolFailureMessageIsBounded() throws {
        let body = try JSONEncoder().encode(GnosticProtocolFailure(
            reasonCode: "x", message: "one\n\u{1B}[31mtwo" + String(repeating: "a", count: 5_000), statusCode: 400, retryable: false
        ))
        guard case let .callFailed(_, _, _, message?) = GnosticCallChannel.remoteFailure(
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

        #expect(GnosticCallChannel.remoteFailure(failure) == .callFailed(reasonCode: "callFailed", statusCode: 418, retryable: false))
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
        // A caller that names a Node gets that Node, also while another one advertises the object too.
        #expect(GnosticCatalogLookup.provider(of: GnosticObjectType.timeline, id: id, in: two, expected: "NODE-B") == .provider("node-b"))
        #expect(GnosticCatalogLookup.provider(of: GnosticObjectType.timeline, id: id, in: two, expected: "node-c") == .mismatch)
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

    private func advertisement(of object: CoatyObject, from providerID: String) throws -> AdvertiseEventSnapshot {
        AdvertiseEventSnapshot(sourceId: providerID, object: CoatyObjectSnapshot(
            objectId: object.objectId.string,
            coreType: .coatyObject,
            objectType: object.objectType,
            name: object.name,
            payload: String(decoding: try JSONEncoder().encode(object), as: UTF8.self)
        ))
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
