// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import AxolotyWire
import Foundation
@testable import GnosticCore
import GnosticProtocol
import Testing

/// The 0.6.0 answers whose current decoder needs a broker (issue #1042).
///
/// `WireCompatibilityTests` covers the other files and needs no broker.
@MainActor
@Suite("Wire compatibility with 0.6.0 over a broker", .serialized)
struct WireCompatibilityBrokerTests {
    @Test("The current invoker reads the recorded Workspace answers", .timeLimit(.minutes(1)), arguments: [
        ("workspace.invoke.response.json", BackendWorkspaceResult(message: "No such file.", isSuccess: false)),
        ("workspace.invoke.response.success.json", BackendWorkspaceResult(value: .string("file contents"))),
    ])
    func currentInvokerReadsTheRecordedAnswers(file: String, expected: BackendWorkspaceResult) async throws {
        let recorded = try String(contentsOf: WireCompatibilityTests.directory.appendingPathComponent(file), encoding: .utf8)
        let namespace = "wire-\(UUID().uuidString.lowercased())"
        let owner = try TestBroker.makeManager(name: "wire-owner", namespace: namespace)
        let caller = try TestBroker.makeManager(name: "wire-caller", namespace: namespace)
        let registration = try await owner.registerCallHandler(
            operation: GnosticWorkspaceProtocol.invocationOperation, context: owner.identity
        ) { _ in .success(result: recorded) }
        defer {
            registration.cancel()
            owner.stop()
            caller.stop()
        }
        try await owner.startAndWaitUntilReady()
        try await caller.startAndWaitUntilReady()

        let workspaceID = UUID()
        let catalog = NetworkCatalog()
        await catalog.ingest(try Self.advertisement(of: workspaceID, from: owner.identity.objectId.string))
        let invoker = AxolotyNetworkWorkspaceInvoker(catalog: catalog, communication: caller, timeout: .seconds(20))
        let result = try await invoker.invoke(BackendWorkspaceInvocation(workspaceID: workspaceID, toolID: "read"))

        #expect(result == expected)
    }

    /// The advertisement holds `workspace://notes`. A 0.6.0 owner checks no folder,
    /// so the caller refuses another one before the call (#1046).
    @Test("The current invoker sends the attached folder, and calls no other folder", .timeLimit(.minutes(1)))
    func currentInvokerSendsTheAttachedFolder() async throws {
        let namespace = "wire-\(UUID().uuidString.lowercased())"
        let owner = try TestBroker.makeManager(name: "wire-owner", namespace: namespace)
        let caller = try TestBroker.makeManager(name: "wire-caller", namespace: namespace)
        let received = ReceivedRequests()
        let registration = try await owner.registerCallHandler(
            operation: GnosticWorkspaceProtocol.invocationOperation, context: owner.identity
        ) { request in
            await received.record(request.parameters)
            return .success(result: #"{"isSuccess":true,"output":"","protocolMajor":3}"#)
        }
        defer {
            registration.cancel()
            owner.stop()
            caller.stop()
        }
        try await owner.startAndWaitUntilReady()
        try await caller.startAndWaitUntilReady()

        let workspaceID = UUID()
        let catalog = NetworkCatalog()
        await catalog.ingest(try Self.advertisement(of: workspaceID, from: owner.identity.objectId.string))
        let invoker = AxolotyNetworkWorkspaceInvoker(catalog: catalog, communication: caller, timeout: .seconds(20))

        await #expect(throws: WorkspaceServiceError.bindingChanged) {
            try await invoker.invoke(BackendWorkspaceInvocation(
                workspaceID: workspaceID, toolID: "read", workspaceURI: "workspace://before"
            ))
        }
        _ = try await invoker.invoke(BackendWorkspaceInvocation(
            workspaceID: workspaceID, toolID: "read", workspaceURI: "workspace://notes"
        ))

        let requests = await received.values
        #expect(requests.count == 1)
        let sent = try JSONDecoder().decode(WorkspaceInvocation.self, from: Data(try #require(requests.first ?? nil).utf8))
        #expect(sent.folderDigest == WorkspaceInvocation.folderDigest(of: "workspace://notes"))
    }

    /// A 0.6.0 request takes up to 1,800 bytes. The folder of 0.7.0 must not
    /// take from the room of the arguments (#1046).
    @Test("A call that fit in 0.6.0 still fits", .timeLimit(.minutes(1)))
    func callAtTheOldLimitStillFits() async throws {
        let received = ReceivedRequests()
        try await withInvoker(
            answer: { parameters in
                await received.record(parameters)
                return .success(result: #"{"isSuccess":true,"output":"","protocolMajor":3}"#)
            }
        ) { invoker, workspaceID, providerID in
            let timelineID = UUID()
            // The request as 0.6.0 writes it, with an empty query.
            let empty = try JSONEncoder().encode(WorkspaceInvocation(
                timelineID: timelineID, permissionApproved: true, workspaceID: workspaceID,
                providerID: providerID, toolID: "search", arguments: ["query": .string("")]
            ))
            func invocation(querySize: Int) -> BackendWorkspaceInvocation {
                BackendWorkspaceInvocation(
                    timelineID: timelineID, permissionApproved: true, workspaceID: workspaceID, toolID: "search",
                    arguments: ["query": .string(String(repeating: "q", count: querySize))],
                    workspaceURI: "workspace://notes"
                )
            }
            let largest = GnosticWirePayload.maximumEmbeddedValueBytes - empty.count

            _ = try await invoker.invoke(invocation(querySize: largest))
            await #expect(throws: GnosticWirePayload.Error.self) {
                try await invoker.invoke(invocation(querySize: largest + 1))
            }

            let requests = await received.values
            #expect(requests.count == 1)
            let sent = try #require(requests.first ?? nil)
            let envelope: [String: Any] = [
                "filter": ["conditions": ["objectId", [7, providerID.lowercased()] as [Any]] as [Any]],
                "parameters": try JSONSerialization.jsonObject(with: Data(sent.utf8)),
            ]
            for profile in [WireProfile.coaty3JSON, .axoloty1CBOR] {
                let event = try AxolotyPayloadCodec(profile: profile).encode(envelope, family: .call)
                print("largest workspace.invoke: request \(sent.utf8.count) bytes, \(profile) event \(event.count) bytes")
                #expect(event.count <= GnosticWirePayload.maximumStandardEventBytes)
            }
        }
    }

    /// Only the Workspace's Node sees another folder when the caller still holds
    /// the old advertisement (#1046), and only it sees a tool that still runs.
    @Test("The invoker maps a refusal for another folder and an unknown outcome, and no other", .timeLimit(.minutes(1)), arguments: [
        (WorkspaceServiceError.bindingChanged, true), (WorkspaceServiceError.busy, false),
        (WorkspaceServiceError.outcomeUnknown, true),
    ])
    func invokerReadsTheRefusal(refusal: WorkspaceServiceError, isLocal: Bool) async throws {
        let received = ReceivedRequests()
        try await withInvoker(
            answer: { parameters in
                await received.record(parameters)
                return .failure(GnosticProtocol.publicFailure(
                    for: refusal, fallbackCode: 500, fallbackReasonCode: "failed", fallbackMessage: "Failed."
                ))
            }
        ) { invoker, workspaceID, _ in
            let error = await #expect(throws: (any Error).self) {
                try await invoker.invoke(BackendWorkspaceInvocation(
                    workspaceID: workspaceID, toolID: "read", workspaceURI: "workspace://notes"
                ))
            }
            if isLocal {
                #expect(error as? WorkspaceServiceError == refusal)
            } else {
                #expect((error as? RemoteCallFailure)?.code == 503)
            }
            #expect(await received.values.count == 1)
        }
    }

    @Test("A call that gets no answer in time is an unknown outcome", .timeLimit(.minutes(1)))
    func callTimeoutIsAnUnknownOutcome() async throws {
        let received = ReceivedRequests()
        try await withInvoker(
            timeout: .milliseconds(200),
            answer: { parameters in
                await received.record(parameters)
                // The cancel of the registration ends this wait.
                try? await Task.sleep(for: .seconds(5))
                return .success(result: #"{"isSuccess":true,"output":"","protocolMajor":3}"#)
            }
        ) { invoker, workspaceID, _ in
            await #expect(throws: WorkspaceServiceError.outcomeUnknown) {
                try await invoker.invoke(BackendWorkspaceInvocation(workspaceID: workspaceID, toolID: "read"))
            }
            try await Self.wait { await !received.values.isEmpty }
            #expect(await received.values.count == 1)
        }
    }

    /// A 0.6.0 invoker catches no failure of its call (tag 0.6.0), so the failure
    /// of the transport is what its gateway reports.
    @Test("A 0.6.0 caller gets an unknown outcome as a failed call", .timeLimit(.minutes(1)))
    func release060CallerGetsAFailedCall() async throws {
        let namespace = "wire-\(UUID().uuidString.lowercased())"
        let owner = try TestBroker.makeManager(name: "wire-owner", namespace: namespace)
        let caller = try TestBroker.makeManager(name: "wire-caller", namespace: namespace)
        let registration = try await owner.registerCallHandler(
            operation: GnosticWorkspaceProtocol.invocationOperation, context: owner.identity
        ) { _ in
            .failure(GnosticProtocol.publicFailure(
                for: WorkspaceServiceError.outcomeUnknown,
                fallbackCode: 500, fallbackReasonCode: "failed", fallbackMessage: "Failed."
            ))
        }
        defer {
            registration.cancel()
            owner.stop()
            caller.stop()
        }
        try await owner.startAndWaitUntilReady()
        try await caller.startAndWaitUntilReady()
        let providerID = owner.identity.objectId.string
        let recorded = try String(
            contentsOf: WireCompatibilityTests.directory.appendingPathComponent("workspace.invoke.request.json"),
            encoding: .utf8
        )

        let error = await #expect(throws: RemoteCallFailure.self) {
            try await caller.call(
                operation: GnosticWorkspaceProtocol.invocationOperation, parameters: recorded,
                context: .provider(providerID), answeredBy: providerID, timeout: .seconds(5)
            )
        }

        let failure = try #require(error)
        #expect(failure.code == 504)
        // The envelope of a failure has not changed since 0.6.0.
        let envelope = try JSONDecoder().decode(GnosticProtocolFailure.self, from: Data(failure.message.utf8))
        #expect(envelope.reasonCode == "workspaceOutcomeUnknown")
        #expect(envelope.statusCode == 504)
        #expect(!envelope.retryable)
    }

    /// Runs `body` with an invoker whose catalogue holds `workspace://notes` of a
    /// peer that answers each call with `answer`.
    private func withInvoker(
        timeout: Duration = .seconds(20),
        answer: @escaping @Sendable (String?) async -> CallHandlerResult,
        body: @MainActor (AxolotyNetworkWorkspaceInvoker, UUID, String) async throws -> Void
    ) async throws {
        let namespace = "wire-\(UUID().uuidString.lowercased())"
        let owner = try TestBroker.makeManager(name: "wire-owner", namespace: namespace)
        let caller = try TestBroker.makeManager(name: "wire-caller", namespace: namespace)
        let registration = try await owner.registerCallHandler(
            operation: GnosticWorkspaceProtocol.invocationOperation, context: owner.identity
        ) { request in await answer(request.parameters) }
        defer {
            registration.cancel()
            owner.stop()
            caller.stop()
        }
        try await owner.startAndWaitUntilReady()
        try await caller.startAndWaitUntilReady()

        let workspaceID = UUID()
        let providerID = owner.identity.objectId.string
        let catalog = NetworkCatalog()
        await catalog.ingest(try Self.advertisement(of: workspaceID, from: providerID))
        let invoker = AxolotyNetworkWorkspaceInvoker(catalog: catalog, communication: caller, timeout: timeout)
        try await body(invoker, workspaceID, providerID)
    }

    @Test("A named choice selects its option, by call and by the one-way channel", .timeLimit(.minutes(1)), arguments: [
        false, true,
    ])
    func namedChoiceSelectsItsOption(oneWay: Bool) async throws {
        let coordinator = PermissionCoordinator(updates: TurnUpdateStore())
        let provider = PermissionProvider(coordinator: coordinator)
        let request = BackendPermissionRequest(
            correlationID: "permission-1", timelineID: UUID(), clientTurnID: "turn-1", toolCallID: "tool-1",
            title: "Write file", options: [
                .init(optionID: "allow-once", name: "Allow once", kind: "allow_once"),
                .init(optionID: "allow-always", name: "Always allow", kind: "allow_always"),
                .init(optionID: "reject-once", name: "Reject once", kind: "reject_once"),
                .init(optionID: "reject-always", name: "Always reject", kind: "reject_always"),
            ]
        )
        let response = TurnPermissionResponse(
            correlationID: request.correlationID, timelineID: request.timelineID,
            clientTurnID: request.clientTurnID, approved: true, selectedOptionID: "allow-always"
        )
        let received = ReceivedDecision()
        let decision = Task { await received.record(coordinator.requestApproval(for: request)) }
        try await Self.wait { await coordinator.pendingCount == 1 }

        if oneWay {
            let namespace = "wire-\(UUID().uuidString.lowercased())"
            let owner = try TestBroker.makeManager(name: "wire-owner", namespace: namespace)
            let caller = try TestBroker.makeManager(name: "wire-caller", namespace: namespace)
            defer {
                owner.stop()
                caller.stop()
            }
            try await owner.startAndWaitUntilReady()
            try await caller.startAndWaitUntilReady()
            let observer = try await provider.observeResponses(on: owner)
            defer { observer.cancel() }
            let event = try PermissionProvider.responseEvent(response)
            // The channel has no answer, so send until the request ends.
            try await Self.wait {
                caller.publishChannel(event)
                return await coordinator.pendingCount == 0
            }
            // The request leaves the list before the Turn gets the decision.
            try await Self.wait { await received.value != nil }
        } else {
            let answer = try await provider.handle(
                parameters: String(decoding: try JSONEncoder().encode(response), as: UTF8.self)
            )
            guard case .success = answer else {
                Issue.record("The provider refused the answer: \(answer)")
                await coordinator.denyAll(reason: .connectionLost)
                return
            }
        }
        // A request that still waits ends here, so a lost answer cannot hang the test.
        await coordinator.denyAll(reason: .connectionLost)

        await decision.value
        #expect(await received.value == .selected(optionID: "allow-always"))
    }

    /// The one-way answer of a 0.6.0 client, as recorded and as a plain yes.
    @Test("A 0.6.0 client's one-way answer resolves a request", .timeLimit(.minutes(1)), arguments: [false, true])
    func recordedOneWayAnswerResolves(asYes: Bool) async throws {
        let file = WireCompatibilityTests.directory.appendingPathComponent("channel.permission-response.json")
        var recorded = try #require(
            try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
        )
        if asYes {
            recorded["approved"] = true
            recorded["unavailableReason"] = nil
        }
        let timelineID = try #require((recorded["timelineID"] as? String).flatMap(UUID.init(uuidString:)))
        let coordinator = PermissionCoordinator(updates: TurnUpdateStore())
        let request = BackendPermissionRequest(
            correlationID: "permission-1", timelineID: timelineID, clientTurnID: "turn-1",
            toolCallID: "tool-1", title: "Write file",
            options: [.init(optionID: "allow-once", name: "Allow once", kind: "allow_once")]
        )
        let received = ReceivedDecision()
        let decision = Task { await received.record(coordinator.requestApproval(for: request)) }
        try await Self.wait { await coordinator.pendingCount == 1 }

        let namespace = "wire-\(UUID().uuidString.lowercased())"
        let owner = try TestBroker.makeManager(name: "wire-owner", namespace: namespace)
        let caller = try TestBroker.makeManager(name: "wire-caller", namespace: namespace)
        defer {
            owner.stop()
            caller.stop()
        }
        try await owner.startAndWaitUntilReady()
        try await caller.startAndWaitUntilReady()
        let observer = try await PermissionProvider(coordinator: coordinator).observeResponses(on: owner)
        defer { observer.cancel() }
        let event = try ChannelEvent.with(
            object: CoatyObject(
                coreType: .coatyObject, objectType: CoatyObject.objectType, objectId: CoatyUUID(),
                name: "Gnostic permission response"
            ),
            channelId: PermissionProvider.responseChannel,
            privateData: recorded
        )
        try await Self.wait {
            caller.publishChannel(event)
            return await received.value != nil
        }
        // A request that still waits ends here, so a lost answer cannot hang the test.
        await coordinator.denyAll(reason: .connectionLost)

        await decision.value
        let expected: PermissionDecision = asYes ? .approved : .unavailable(reason: "permissionUnanswered")
        #expect(await received.value == expected)
    }

    private static func wait(_ condition: @MainActor () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        Issue.record("The condition did not hold before the deadline.")
    }

    private static func advertisement(of workspaceID: UUID, from providerID: String) throws -> AdvertiseEventSnapshot {
        let object = GnosticWorkspaceObject(workspace: GnosticWorkspaceReference(id: workspaceID, uri: "workspace://notes"))
        return AdvertiseEventSnapshot(sourceId: providerID, object: CoatyObjectSnapshot(
            objectId: object.objectId.string,
            coreType: .coatyObject,
            objectType: GnosticObjectType.workspace,
            name: object.name,
            payload: String(decoding: try JSONEncoder().encode(object), as: UTF8.self)
        ))
    }
}

private actor ReceivedRequests {
    private(set) var values: [String?] = []

    func record(_ parameters: String?) { values.append(parameters) }
}

private actor ReceivedDecision {
    private(set) var value: PermissionDecision?

    func record(_ decision: PermissionDecision) { value = decision }
}
