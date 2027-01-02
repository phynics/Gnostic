// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import Foundation
@testable import GnosticCore
import GnosticProtocol
import Testing

/// The rule of #1046: a Workspace call is allowed only when the Node of the
/// Timeline says, now, that the Workspace is attached.
@Suite("Workspace call authorization")
@MainActor
struct WorkspaceCallAuthorizerTests {
    private let timelineID = UUID()
    private let workspaceID = UUID()
    private let callerID = UUID()
    private let nodeProviderID = UUID()

    @Test("the caller's answer admits a call, and each call asks again")
    func asksTheCallerForEachCall() async throws {
        let owner = FakeTimelineOwner(.status(status(attached: [workspaceID])))
        let authorizer = try authorizer(owner: owner)

        #expect(await admission(authorizer) == .admitted)
        await owner.set(.status(status(attached: [])))
        #expect(await admission(authorizer) == .notAttached)

        #expect(await owner.askedProviders == [callerID.uuidString, callerID.uuidString])
    }

    @Test("a call without an advertisement of the Timeline asks the caller")
    func noAdvertisementIsNoContradiction() async throws {
        let owner = FakeTimelineOwner(.status(status(attached: [workspaceID])))
        let authorizer = try authorizer(owner: owner)

        #expect(await mayCall(authorizer))
        #expect(await owner.askedProviders.isEmpty, "The early check waited for a peer.")
    }

    @Test("an advertisement alone does not admit a call", arguments: [
        (WorkspaceCallAuthorizer.OwnerAnswer.notOwner, WorkspaceCallAdmission.notAttached),
        (.noAnswer, .ownerDidNotAnswer),
    ])
    func advertisementAloneDoesNotAdmit(
        answer: WorkspaceCallAuthorizer.OwnerAnswer, refusal: WorkspaceCallAdmission
    ) async throws {
        let catalog = NetworkCatalog()
        await advertise(in: catalog, from: callerID, nodeID: UUID())
        let authorizer = try authorizer(owner: FakeTimelineOwner(answer), catalog: catalog)

        #expect(await mayCall(authorizer))
        #expect(await admission(authorizer) == refusal)
    }

    @Test("a Timeline with another Workspace only admits no call")
    func anotherWorkspaceIsRefused() async throws {
        let authorizer = try authorizer(owner: FakeTimelineOwner(.status(status(attached: [UUID()]))))

        #expect(await admission(authorizer) == .notAttached)
    }

    @Test("an archived Timeline admits no call")
    func archivedTimelineIsRefused() async throws {
        let archived = status(attached: [workspaceID], isArchived: true)
        let authorizer = try authorizer(owner: FakeTimelineOwner(.status(archived)))

        #expect(await admission(authorizer) == .notAttached)
    }

    @Test("a status of another Timeline admits no call")
    func statusOfAnotherTimelineIsRefused() async throws {
        let other = TimelineStatus(timelineID: UUID(), title: "Other", attachedWorkspaceIDs: [workspaceID])
        let authorizer = try authorizer(owner: FakeTimelineOwner(.status(other)))

        #expect(await admission(authorizer) == .notAttached)
    }

    @Test("an old and a new advertisement of one Node are no contradiction")
    func restartedNodeIsNoContradiction() async throws {
        let catalog = NetworkCatalog()
        let node = UUID()
        await advertise(in: catalog, from: UUID(), nodeID: node)
        await advertise(in: catalog, from: callerID, nodeID: node)
        let authorizer = try authorizer(owner: FakeTimelineOwner(.noAnswer), catalog: catalog)

        #expect(await mayCall(authorizer))
    }

    @Test("an advertisement of another Node, or of no known Node, is a contradiction", arguments: [
        (UUID?.some(UUID()), UUID?.some(UUID())),
        (UUID?.none, UUID?.some(UUID())),
        (UUID?.some(UUID()), UUID?.none),
        (UUID?.none, UUID?.none),
    ])
    func anotherNodeIsAContradiction(other: UUID?, own: UUID?) async throws {
        let catalog = NetworkCatalog()
        await advertise(in: catalog, from: UUID(), nodeID: other)
        await advertise(in: catalog, from: callerID, nodeID: own)
        let authorizer = try authorizer(owner: FakeTimelineOwner(.noAnswer), catalog: catalog)

        #expect(!(await mayCall(authorizer)))
    }

    @Test("a Timeline that only others advertise is a contradiction")
    func advertisementOfOthersIsAContradiction() async throws {
        let catalog = NetworkCatalog()
        await advertise(in: catalog, from: UUID(), nodeID: UUID())
        let authorizer = try authorizer(owner: FakeTimelineOwner(.noAnswer), catalog: catalog)

        #expect(!(await mayCall(authorizer)))
    }

    @Test("a Timeline of this Node uses the registry and asks no peer")
    func localTimelineUsesTheRegistry() async throws {
        let manifest = NodeManifest(
            broker: .init(host: "127.0.0.1", port: 1883, namespace: "fixture"), node: .init(id: UUID()),
            timelines: [.init(id: timelineID, title: "Local")],
            workspaces: [.init(id: workspaceID, name: "Fixture", uri: "workspace://fixture")]
        )
        let registry = try NodeRegistry(plan: manifest.compileLaunchPlan(), operatedTimelines: [])
        try await registry.upsertAttachmentIntent(
            .init(workspaceID: workspaceID, scope: .local, uri: "workspace://fixture"), for: timelineID
        )
        let owner = FakeTimelineOwner(.noAnswer)
        let authorizer = authorizer(owner: owner, registry: registry, catalog: NetworkCatalog())

        let ownSource = nodeProviderID.uuidString
        #expect(await authorizer.mayCall(sourceID: ownSource, timelineID: timelineID, workspaceID: workspaceID))
        #expect(await authorizer.admit(sourceID: ownSource, timelineID: timelineID, workspaceID: workspaceID) == .admitted)
        // Another participant cannot use a Timeline of this Node.
        #expect(!(await mayCall(authorizer)))
        #expect(await admission(authorizer) == .notAttached)
        #expect(await owner.askedProviders.isEmpty)
    }

    private func status(attached: [UUID], isArchived: Bool = false) -> TimelineStatus {
        TimelineStatus(
            timelineID: timelineID, title: "Remote", attachedWorkspaceIDs: attached, isArchived: isArchived
        )
    }

    private func authorizer(
        owner: FakeTimelineOwner, catalog: NetworkCatalog = NetworkCatalog()
    ) throws -> WorkspaceCallAuthorizer {
        let manifest = NodeManifest.empty(broker: .init(host: "127.0.0.1", port: 1883, namespace: "fixture"))
        let registry = try NodeRegistry(plan: manifest.compileLaunchPlan(), operatedTimelines: [])
        return authorizer(owner: owner, registry: registry, catalog: catalog)
    }

    private func authorizer(
        owner: FakeTimelineOwner, registry: NodeRegistry, catalog: NetworkCatalog
    ) -> WorkspaceCallAuthorizer {
        WorkspaceCallAuthorizer(
            nodeProviderID: nodeProviderID,
            registry: registry,
            catalogContradicts: { await catalog.contradictsTimelineOwner($0, of: $1) },
            askOwner: { providerID, _ in await owner.answer(to: providerID) }
        )
    }

    private func mayCall(_ authorizer: WorkspaceCallAuthorizer) async -> Bool {
        await authorizer.mayCall(sourceID: callerID.uuidString, timelineID: timelineID, workspaceID: workspaceID)
    }

    private func admission(_ authorizer: WorkspaceCallAuthorizer) async -> WorkspaceCallAdmission {
        await authorizer.admit(sourceID: callerID.uuidString, timelineID: timelineID, workspaceID: workspaceID)
    }

    private func advertise(in catalog: NetworkCatalog, from providerID: UUID, nodeID: UUID?) async {
        let node = nodeID.map { #","nodeID":"\#($0.uuidString.lowercased())""# } ?? ""
        let payload = """
        {"protocolMajor":3,"objectId":"\(timelineID.uuidString.lowercased())","coreType":"CoatyObject","objectType":"\(GnosticObjectType.timeline)","name":"Remote","title":"Remote","isArchived":false,"attachedWorkspaceIDs":["\(workspaceID.uuidString.lowercased())"]\(node)}
        """
        await catalog.ingest(AdvertiseEventSnapshot(
            sourceId: providerID.uuidString.lowercased(),
            object: CoatyObjectSnapshot(
                objectId: timelineID.uuidString.lowercased(),
                coreType: .coatyObject,
                objectType: GnosticObjectType.timeline,
                name: "Remote",
                payload: payload
            )
        ))
    }
}

/// The Node of a Timeline, as the authorizer sees it.
private actor FakeTimelineOwner {
    private var current: WorkspaceCallAuthorizer.OwnerAnswer
    private(set) var askedProviders: [String] = []

    init(_ answer: WorkspaceCallAuthorizer.OwnerAnswer) { current = answer }

    func set(_ answer: WorkspaceCallAuthorizer.OwnerAnswer) { current = answer }

    func answer(to providerID: String) -> WorkspaceCallAuthorizer.OwnerAnswer {
        askedProviders.append(providerID)
        return current
    }
}
