// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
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
        #expect(sent.workspaceURI == "workspace://notes")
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
