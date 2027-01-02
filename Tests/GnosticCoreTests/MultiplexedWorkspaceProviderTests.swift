// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import Foundation
@testable import GnosticCore
import GnosticProtocol
import GnosticWorkspaceTestSupport
import Synchronization
import Testing

@Suite("Production Workspace invocation and query")
@MainActor
struct MultiplexedWorkspaceProviderTests {
    private let definition = GnosticWorkspaceToolDefinition(
        id: "allowed", name: "Allowed tool", description: "An advertised tool.",
        parametersSchema: ["type": .string("object")], requiresPermission: true
    )

    @Test("registry status blocks remote execution and recovery permits it", arguments: [
        NodeRegistry.WorkspaceEffectiveStatus.unavailable, .unsupported,
    ])
    func rejectsUnavailableWorkspace(status: NodeRegistry.WorkspaceEffectiveStatus) async throws {
        let workspace = WorkspaceInvocationTestWorkspace(id: UUID(), tools: [definition])
        let registry = try registry(for: workspace)
        let provider = provider(for: workspace, registry: registry)
        #expect(await registry.setWorkspaceStatus(id: workspace.reference.id, status: status))

        let rejected = try await provider.handle(parameters: payload(for: workspace))

        try expectFailure(rejected, code: 409, reason: "workspaceUnavailable")
        #expect(workspace.invocationCount == 0)
        #expect(await registry.setWorkspaceStatus(id: workspace.reference.id, status: .available))
        let accepted = try await provider.handle(parameters: payload(for: workspace))
        guard case .success = accepted else { Issue.record("available Workspace was rejected"); return }
        #expect(workspace.invocationCount == 1)
    }

    @Test("a missing registry record cannot authorize execution")
    func rejectsMissingStatus() async throws {
        let workspace = WorkspaceInvocationTestWorkspace(id: UUID(), tools: [definition])
        let emptyManifest = NodeManifest.empty(broker: .init(host: "127.0.0.1", port: 1883, namespace: "fixture"))
        let registry = try NodeRegistry(plan: emptyManifest.compileLaunchPlan(), operatedTimelines: [])
        let provider = provider(for: workspace, registry: registry)

        try expectFailure(try await provider.handle(parameters: payload(for: workspace)), code: 409, reason: "workspaceUnavailable")
        #expect(workspace.invocationCount == 0)
    }

    @Test("an unadvertised tool is rejected without exposing its identifier")
    func rejectsUnadvertisedTool() async throws {
        let workspace = WorkspaceInvocationTestWorkspace(id: UUID(), tools: [definition])
        let registry = try registry(for: workspace)
        let provider = provider(for: workspace, registry: registry)
        let forged = "private-unadvertised-tool"

        let response = try await provider.handle(parameters: payload(for: workspace, toolID: forged))

        let failure = try expectFailure(response, code: 403, reason: "workspaceToolNotAdvertised")
        #expect(!failure.message.contains(forged))
        #expect(workspace.invocationCount == 0)
    }

    @Test("invocation uses the current tool catalog rather than a cached reference")
    func rejectsRemovedTool() async throws {
        let workspace = WorkspaceInvocationTestWorkspace(id: UUID(), tools: [definition])
        let registry = try registry(for: workspace)
        let provider = provider(for: workspace, registry: registry)
        workspace.tools = []

        try expectFailure(try await provider.handle(parameters: payload(for: workspace)), code: 403, reason: "workspaceToolNotAdvertised")
        #expect(workspace.invocationCount == 0)
    }

    @Test("a Workspace that becomes unhealthy after listing fails closed")
    func rejectsWorkspaceHealthChange() async throws {
        let workspace = WorkspaceInvocationTestWorkspace(id: UUID(), tools: [definition])
        let registry = try registry(for: workspace)
        let provider = provider(for: workspace, registry: registry)
        workspace.beforeListing = { workspace.isHealthy = false }

        try expectFailure(try await provider.handle(parameters: payload(for: workspace)), code: 409, reason: "workspaceUnavailable")
        #expect(workspace.invocationCount == 0)
    }

    @Test("availability is checked again after tool enumeration suspends")
    func rejectsStatusChangeDuringListing() async throws {
        let workspace = WorkspaceInvocationTestWorkspace(id: UUID(), tools: [definition])
        let registry = try registry(for: workspace)
        let workspaceID = workspace.reference.id
        workspace.beforeListing = {
            _ = await registry.setWorkspaceStatus(id: workspaceID, status: .unavailable)
        }
        let provider = provider(for: workspace, registry: registry)

        try expectFailure(try await provider.handle(parameters: payload(for: workspace)), code: 409, reason: "workspaceUnavailable")
        #expect(workspace.invocationCount == 0)
    }

    @Test("a status revision change across owner admission blocks execution")
    func rejectsStatusRevokedAcrossAdmission() async throws {
        let workspace = WorkspaceInvocationTestWorkspace(id: UUID(), tools: [definition])
        let registry = try registry(for: workspace)
        let provider = MultiplexedWorkspaceProvider(
            workspaces: [workspace.reference.id: workspace],
            workspaceStatus: { id in await registry.effectiveWorkspaceStatus(id: id) },
            setWorkspaceStatus: { id, status in await registry.setWorkspaceStatus(id: id, status: status) },
            callerBoundAuthorization: { _, _, _ in true },
            admitInvocation: { _, _, workspaceID in
                await registry.admitsWorkspaceInvocation(id: workspaceID) {
                    _ = await registry.setWorkspaceStatus(id: workspaceID, status: .unavailable)
                    return .admitted
                }
            },
            isAvailable: { true }
        )

        try expectFailure(
            try await provider.handle(parameters: payload(for: workspace)),
            code: 409,
            reason: "workspaceUnavailable"
        )

        #expect(await registry.effectiveWorkspaceStatus(id: workspace.reference.id) == .unavailable)
        #expect(workspace.invocationCount == 0)
    }

    @Test("a lifecycle generation change across owner admission blocks execution")
    func rejectsLifecycleChangeAcrossAdmission() async throws {
        let workspace = WorkspaceInvocationTestWorkspace(id: UUID(), tools: [definition])
        let registry = try registry(for: workspace)
        await registry.setLifecycleGeneration(1)
        let provider = MultiplexedWorkspaceProvider(
            workspaces: [workspace.reference.id: workspace],
            workspaceStatus: { id in await registry.effectiveWorkspaceStatus(id: id) },
            setWorkspaceStatus: { id, status in await registry.setWorkspaceStatus(id: id, status: status) },
            callerBoundAuthorization: { _, _, _ in true },
            admitInvocation: { _, _, workspaceID in
                await registry.admitsWorkspaceInvocation(id: workspaceID) {
                    await registry.setLifecycleGeneration(2)
                    return .admitted
                }
            },
            isAvailable: { true }
        )

        try expectFailure(
            try await provider.handle(parameters: payload(for: workspace)),
            code: 403,
            reason: "workspaceNotAttached"
        )
        #expect(workspace.invocationCount == 0)
    }

    @Test("a detach during the final status await is rejected by owner admission")
    func rejectsDetachBeforeOwnerAdmission() async throws {
        let workspace = WorkspaceInvocationTestWorkspace(id: UUID(), tools: [definition])
        let timelineID = UUID()
        let callerID = UUID()
        let registry = try registry(for: workspace)
        let catalog = NetworkCatalog()
        let statusGate = WorkspaceAdmissionStatusGate()
        await catalog.ingest(AdvertiseEventSnapshot(
            sourceId: callerID.uuidString.lowercased(),
            object: timelineSnapshot(timelineID: timelineID, workspaceID: workspace.reference.id)
        ))
        // The Node of the Timeline detaches. Its advertisement stays as it was.
        let owner = TimelineOwnerAttachments([workspace.reference.id])
        let authorizer = WorkspaceCallAuthorizer(
            nodeProviderID: UUID(),
            registry: registry,
            catalogContradicts: { await catalog.contradictsTimelineOwner($0, of: $1) },
            askOwner: { _, askedID in
                .status(TimelineStatus(
                    timelineID: askedID, title: "Remote timeline", attachedWorkspaceIDs: await owner.attached
                ))
            }
        )
        let provider = MultiplexedWorkspaceProvider(
            workspaces: [workspace.reference.id: workspace],
            workspaceStatus: { id in
                await statusGate.pauseOnSecondRead()
                return await registry.effectiveWorkspaceStatus(id: id)
            },
            setWorkspaceStatus: { id, status in await registry.setWorkspaceStatus(id: id, status: status) },
            callerBoundAuthorization: { _, _, _ in true },
            admitInvocation: { sourceID, timelineID, workspaceID in
                await registry.admitsWorkspaceInvocation(id: workspaceID) {
                    await authorizer.admit(sourceID: sourceID, timelineID: timelineID, workspaceID: workspaceID)
                }
            },
            isAvailable: { true }
        )
        let invocation = try payload(for: workspace, timelineID: timelineID)
        let operation = Task {
            try await provider.handle(
                parameters: invocation,
                expectedProviderID: nil,
                callerSourceID: callerID.uuidString
            )
        }
        do {
            try await withTestTimeout { await statusGate.waitUntilPaused() }
        } catch {
            await statusGate.release()
            throw error
        }
        await owner.detachAll()
        await statusGate.release()

        try expectFailure(try await operation.value, code: 403, reason: "workspaceNotAttached")
        #expect(workspace.invocationCount == 0)
    }

    @Test("an admission without an answer of the Timeline's Node is a retryable refusal")
    func refusesWithoutAnOwnerAnswer() async throws {
        let workspace = WorkspaceInvocationTestWorkspace(id: UUID(), tools: [definition])
        let registry = try registry(for: workspace)
        let provider = MultiplexedWorkspaceProvider(
            workspaces: [workspace.reference.id: workspace],
            workspaceStatus: { id in await registry.effectiveWorkspaceStatus(id: id) },
            setWorkspaceStatus: { id, status in await registry.setWorkspaceStatus(id: id, status: status) },
            callerBoundAuthorization: { _, _, _ in true },
            admitInvocation: { _, _, _ in .ownerDidNotAnswer },
            isAvailable: { true }
        )

        let failure = try expectFailure(
            try await provider.handle(parameters: payload(for: workspace)),
            code: 503,
            reason: "timelineOwnerNotAnswering"
        )

        #expect(failure.retryable)
        #expect(workspace.invocationCount == 0)
    }

    @Test("the enumerated permission definition remains the invocation policy snapshot")
    func usesEnumeratedToolPolicySnapshot() async throws {
        let workspace = WorkspaceInvocationTestWorkspace(id: UUID(), tools: [definition])
        let registry = try registry(for: workspace)
        let provider = MultiplexedWorkspaceProvider(
            workspaces: [workspace.reference.id: workspace],
            workspaceStatus: { id in await registry.effectiveWorkspaceStatus(id: id) },
            setWorkspaceStatus: { id, status in await registry.setWorkspaceStatus(id: id, status: status) },
            callerBoundAuthorization: { _, _, _ in true },
            admitInvocation: { _, _, _ in
                await MainActor.run { workspace.tools = [] }
                return .admitted
            },
            isAvailable: { true }
        )

        guard case .success = try await provider.handle(parameters: payload(for: workspace)) else {
            Issue.record("the invocation's enumerated tool definition was not honored")
            return
        }
        #expect(workspace.invocationCount == 1)
    }

    /// An advertisement cuts a URI to 256 bytes, so the caller knows no more of it.
    nonisolated private static let longURI = "workspace://" + String(repeating: "a", count: 300)

    @Test("a call for the Workspace's own folder runs, as does a call without a folder", arguments: [
        ("workspace://fixture", "workspace://fixture"),
        ("workspace://fixture", nil),
        ("workspace://fixture", ""),
        (longURI + "-own", longURI + "-cut-off"),
        (longURI, String(longURI.prefix(256))),
    ] as [(String, String?)])
    func acceptsTheSameFolder(current: String, attached: String?) async throws {
        let workspace = WorkspaceInvocationTestWorkspace(id: UUID(), tools: [definition], uri: current)
        let provider = provider(for: workspace, registry: try registry(for: workspace))

        let response = try await provider.handle(parameters: payload(for: workspace, workspaceURI: attached))

        guard case .success = response else { Issue.record("the call was refused: \(response)"); return }
        #expect(workspace.invocationCount == 1)
    }

    @Test("a call for another folder does not run, and the refusal shows no path", arguments: [
        ("workspace://second", "workspace://first"),
        (longURI, "workspace://" + String(repeating: "a", count: 200)),
    ])
    func refusesAnotherFolder(current: String, attached: String) async throws {
        let workspace = WorkspaceInvocationTestWorkspace(id: UUID(), tools: [definition], uri: current)
        let provider = provider(for: workspace, registry: try registry(for: workspace))

        let failure = try expectFailure(
            try await provider.handle(parameters: payload(for: workspace, workspaceURI: attached)),
            code: 409,
            reason: "workspaceBindingChanged"
        )

        #expect(failure.message == "The Workspace's folder changed since it was attached. Attach the Workspace again.")
        #expect(!failure.retryable)
        #expect(workspace.invocationCount == 0)
    }

    /// Swift calls the two strings equal. On Linux they name two folders.
    @Test("a precomposed and a decomposed spelling are two folders")
    func comparesTheBytesOfTheFolder() async throws {
        let workspace = WorkspaceInvocationTestWorkspace(id: UUID(), tools: [definition], uri: "/work/caf\u{00E9}")
        let provider = provider(for: workspace, registry: try registry(for: workspace))

        try expectFailure(
            try await provider.handle(parameters: payload(for: workspace, workspaceURI: "/work/cafe\u{0301}")),
            code: 409,
            reason: "workspaceBindingChanged"
        )
        #expect(workspace.invocationCount == 0)
    }

    /// Both Nodes build the value, so its input and form are part of the protocol.
    @Test("the folder digest is 128 bits of SHA-256 of the advertised bytes")
    func folderDigestHasAFixedForm() {
        #expect(WorkspaceInvocation.folderDigest(of: "workspace://notes") == "5313eeb958f88c621f350f7788e6699f")
        let long = "workspace://" + String(repeating: "a", count: 300)
        #expect(WorkspaceInvocation.folderDigest(of: long) == WorkspaceInvocation.folderDigest(of: String(long.prefix(256))))
    }

    @Test("a stopped Node cannot dispatch a Workspace tool")
    func rejectsStoppedNode() async throws {
        let workspace = WorkspaceInvocationTestWorkspace(id: UUID(), tools: [definition])
        let provider = MultiplexedWorkspaceProvider(
            workspaces: [workspace.reference.id: workspace],
            workspaceStatus: { _ in .available },
            setWorkspaceStatus: { _, _ in false },
            callerBoundAuthorization: { _, _, _ in true },
            admitInvocation: { _, _, _ in .admitted },
            isAvailable: { false }
        )

        try expectFailure(try await provider.handle(parameters: payload(for: workspace)), code: 503, reason: "notRunning")
        #expect(workspace.invocationCount == 0)
    }

    @Test("a tool that does not end in time is an unknown outcome and runs to its end", .timeLimit(.minutes(1)))
    func slowToolReportsAnUnknownOutcome() async throws {
        let (release, releaseSignal) = AsyncStream<Void>.makeStream()
        let (ends, endSignal) = AsyncStream<Bool>.makeStream()
        let workspace = WorkspaceInvocationTestWorkspace(id: UUID(), tools: [definition], execute: { _, _ in
            let released = await BoundedWait.run(timeout: .seconds(10)) {
                for await _ in release { return true }
                return false
            }
            endSignal.yield(released == true && !Task.isCancelled)
            return .success("late")
        })
        let provider = provider(
            for: workspace, registry: try registry(for: workspace), deadline: .milliseconds(200), clock: ManualClock()
        )

        let failure = try expectFailure(
            try await provider.handle(parameters: payload(for: workspace)),
            code: 504,
            reason: "workspaceOutcomeUnknown"
        )

        #expect(failure.message == "The Workspace tool did not finish in time. It can still be running.")
        #expect(!failure.retryable)
        // The Node stopped waiting. The tool was not cancelled, and nothing ran it again.
        releaseSignal.yield()
        #expect(await BoundedWait.run(timeout: .seconds(5)) {
            for await end in ends { return end }
            return false
        } == true)
        #expect(workspace.invocationCount == 1)
    }

    @Test("the Node runs a tool again only when the caller calls again", .timeLimit(.minutes(1)))
    func retryAfterAnUnknownOutcomeIsTheCallersCall() async throws {
        let (release, releaseSignal) = AsyncStream<Void>.makeStream()
        let workspace = WorkspaceInvocationTestWorkspace(id: UUID(), tools: [definition], execute: { _, _ in
            _ = await BoundedWait.run(timeout: .seconds(2)) {
                for await _ in release { return true }
                return false
            }
            return .success("late")
        })
        let provider = provider(
            for: workspace, registry: try registry(for: workspace), deadline: .milliseconds(200), clock: ManualClock()
        )

        try expectFailure(
            try await provider.handle(parameters: payload(for: workspace)),
            code: 504,
            reason: "workspaceOutcomeUnknown"
        )
        #expect(workspace.invocationCount == 1)
        releaseSignal.finish()

        guard case .success = try await provider.handle(parameters: payload(for: workspace)) else {
            Issue.record("the caller's retry was refused")
            return
        }
        #expect(workspace.invocationCount == 2)
    }

    /// The clock stands still except where the test moves it. The admission takes
    /// 30 of the 40 seconds, so the tool has 10.
    @Test("the deadline counts the time before the tool starts", .timeLimit(.minutes(1)), arguments: [
        (9, nil), (10, "workspaceOutcomeUnknown"),
    ] as [(Int, String?)])
    func deadlineCountsTheAdmission(toolSeconds: Int, refusal: String?) async throws {
        let clock = ManualClock()
        let workspace = WorkspaceInvocationTestWorkspace(id: UUID(), tools: [definition], execute: { _, _ in
            clock.advance(by: .seconds(toolSeconds))
            return .success("done")
        })
        let provider = try timedProvider(for: workspace, clock: clock, admissionTakes: .seconds(30))

        let response = try await provider.handle(parameters: payload(for: workspace))

        #expect(workspace.invocationCount == 1)
        if let refusal {
            try expectFailure(response, code: 504, reason: refusal)
        } else if case .success = response {} else {
            Issue.record("a result from before the deadline was refused: \(response)")
        }
    }

    @Test("a tool does not start when no time is left for it", .timeLimit(.minutes(1)))
    func toolDoesNotStartAfterTheDeadline() async throws {
        let clock = ManualClock()
        let workspace = WorkspaceInvocationTestWorkspace(id: UUID(), tools: [definition])
        let provider = try timedProvider(for: workspace, clock: clock, admissionTakes: .seconds(40))

        let failure = try expectFailure(
            try await provider.handle(parameters: payload(for: workspace)),
            code: 503,
            reason: "workspaceBusy"
        )

        #expect(failure.retryable)
        #expect(failure.message == "The time for the Workspace call ran out before the tool started, so the tool did not run.")
        #expect(workspace.invocationCount == 0)
    }

    /// The tool ends at once, and then no task of the cooperative pool runs until
    /// after the deadline. Only the main actor and Dispatch go on.
    @Test("a result that exists before the deadline wins when its waiter runs late", .timeLimit(.minutes(1)))
    func resultBeforeTheDeadlineWinsOverALateWaiter() async throws {
        let workspace = WorkspaceInvocationTestWorkspace(id: UUID(), tools: [definition], execute: { _, _ in
            holdCooperativePool(until: .now() + 3.5)
            return .success("in time")
        })
        let provider = provider(for: workspace, registry: try registry(for: workspace), deadline: .seconds(2))

        let start = ContinuousClock.now
        let response = try await provider.handle(parameters: payload(for: workspace))

        // The holders delayed the waiter until after the deadline, as the test needs.
        #expect(start.duration(to: .now) > .seconds(2))
        guard case .success = response else {
            Issue.record("the result was lost: \(response)")
            return
        }
    }

    @Test("tools that no caller waits for keep their places until they end", .timeLimit(.minutes(1)))
    func unfinishedToolsAreLimited() async throws {
        let gate = ToolGate()
        let workspace = WorkspaceInvocationTestWorkspace(id: UUID(), tools: [definition], execute: { _, _ in
            let opened = await BoundedWait.run(timeout: .seconds(20)) {
                await gate.pass()
                return true
            }
            return .success(opened == true ? "released" : "gave up")
        })
        let provider = provider(
            for: workspace, registry: try registry(for: workspace), deadline: .milliseconds(200), clock: ManualClock()
        )
        let parameters = try payload(for: workspace)
        let reasons = try await withThrowingTaskGroup(of: String?.self) { group in
            for _ in 0..<16 {
                group.addTask { Self.reason(of: try await provider.handle(parameters: parameters)) }
            }
            var reasons: [String?] = []
            while let reason = try await group.next() { reasons.append(reason) }
            return reasons
        }
        #expect(reasons == Array(repeating: "workspaceOutcomeUnknown", count: 16))

        let refused = try expectFailure(
            try await provider.handle(parameters: parameters), code: 503, reason: "workspaceBusy"
        )
        #expect(refused.retryable)
        #expect(workspace.invocationCount == 16)

        await gate.open()
        // A place is free when its tool has returned, which is soon after the gate opens.
        let end = ContinuousClock.now + .seconds(10)
        var response = try await provider.handle(parameters: parameters)
        while Self.reason(of: response) == "workspaceBusy", ContinuousClock.now < end {
            try await Task.sleep(for: .milliseconds(20))
            response = try await provider.handle(parameters: parameters)
        }
        guard case .success = response else {
            Issue.record("no place was free after the tools ended: \(response)")
            return
        }
        #expect(workspace.invocationCount == 17)
    }

    @Test("a cancelled call cancels its tool", .timeLimit(.minutes(1)))
    func cancelledCallCancelsTheTool() async throws {
        let (starts, startSignal) = AsyncStream<Void>.makeStream()
        let (cancels, cancelSignal) = AsyncStream<Void>.makeStream()
        let workspace = WorkspaceInvocationTestWorkspace(id: UUID(), tools: [definition], execute: { _, _ in
            startSignal.yield()
            do {
                try await Task.sleep(for: .seconds(10))
            } catch is CancellationError {
                cancelSignal.yield()
                throw CancellationError()
            }
            return .success("not cancelled")
        })
        let provider = provider(for: workspace, registry: try registry(for: workspace), deadline: .seconds(20))
        let parameters = try payload(for: workspace)
        let call = Task { try await provider.handle(parameters: parameters) }
        #expect(await BoundedWait.run(timeout: .seconds(5)) {
            for await _ in starts { return true }
            return false
        } == true)

        call.cancel()

        #expect(await BoundedWait.run(timeout: .seconds(5)) {
            for await _ in cancels { return true }
            return false
        } == true)
        await #expect(throws: CancellationError.self) { try await call.value }
    }

    /// A provider with a deadline of 40 seconds of `clock`, whose admission takes a part of it.
    private func timedProvider(
        for workspace: WorkspaceInvocationTestWorkspace, clock: ManualClock, admissionTakes: Duration
    ) throws -> MultiplexedWorkspaceProvider {
        let registry = try registry(for: workspace)
        return MultiplexedWorkspaceProvider(
            workspaces: [workspace.reference.id: workspace],
            workspaceStatus: { id in await registry.effectiveWorkspaceStatus(id: id) },
            setWorkspaceStatus: { id, status in await registry.setWorkspaceStatus(id: id, status: status) },
            callerBoundAuthorization: { _, _, _ in true },
            admitInvocation: { _, _, _ in
                clock.advance(by: admissionTakes)
                return .admitted
            },
            isAvailable: { true },
            executionDeadline: .seconds(40),
            now: { clock.now }
        )
    }

    nonisolated private static func reason(of response: CallHandlerResult) -> String? {
        guard case let .failure(_, encoded, _) = response else { return nil }
        return (try? JSONDecoder().decode(GnosticProtocolFailure.self, from: Data(encoded.utf8)))?.reasonCode
    }

    @Test("query defaults to the first sorted page and preserves the terminal answer")
    func queryPagination() async throws {
        let second = GnosticWorkspaceToolDefinition(id: "z-last", name: "Last", description: "Last tool.")
        let workspace = WorkspaceInvocationTestWorkspace(id: UUID(), tools: [second, definition])
        let provider = provider(for: workspace, registry: try registry(for: workspace))

        let first = try #require(try await provider.queryObjects(query(workspaceID: workspace.reference.id)))
        #expect(first.map(\.toolID) == [definition.id])
        let tool = try #require(first.first)
        #expect(tool.page == 0)
        #expect(tool.toolName == definition.name)
        #expect(tool.toolDescription == definition.description)
        #expect(tool.parametersSchema == definition.parametersSchema)
        #expect(tool.requiresPermission == definition.requiresPermission)
        let next = try #require(try await provider.queryObjects(query(workspaceID: workspace.reference.id, page: 1)))
        #expect(next.map(\.toolID) == [second.id])
        let terminal = try #require(try await provider.queryObjects(query(workspaceID: workspace.reference.id, page: 2)))
        #expect(terminal.isEmpty)
        #expect(try await provider.queryObjects(query(workspaceID: workspace.reference.id, page: -1)) == nil)
        #expect(try await provider.queryObjects(query(workspaceID: workspace.reference.id, page: "invalid")) == nil)
        #expect(try await provider.queryObjects(query(workspaceID: UUID())) == nil)
        #expect(workspace.invocationCount == 0)
    }

    private func registry(for workspace: WorkspaceInvocationTestWorkspace) throws -> NodeRegistry {
        let manifest = NodeManifest(
            broker: .init(host: "127.0.0.1", port: 1883, namespace: "fixture"), node: .init(id: UUID()),
            workspaces: [.init(id: workspace.reference.id, name: "Fixture", uri: workspace.reference.uri)]
        )
        return try NodeRegistry(plan: manifest.compileLaunchPlan(), operatedTimelines: [])
    }

    /// With a `clock`, the time before the tool takes none of the deadline.
    private func provider(
        for workspace: WorkspaceInvocationTestWorkspace, registry: NodeRegistry, deadline: Duration = .seconds(4),
        clock: ManualClock? = nil
    ) -> MultiplexedWorkspaceProvider {
        MultiplexedWorkspaceProvider(
            workspaces: [workspace.reference.id: workspace],
            workspaceStatus: { id in await registry.effectiveWorkspaceStatus(id: id) },
            setWorkspaceStatus: { id, status in await registry.setWorkspaceStatus(id: id, status: status) },
            callerBoundAuthorization: { _, _, _ in true },
            admitInvocation: { _, _, _ in .admitted },
            isAvailable: { true },
            executionDeadline: deadline,
            now: { clock?.now ?? ContinuousClock.now }
        )
    }

    @Test("an integer argument above 2^53 survives the wire and reaches the Workspace unchanged")
    func largeIntegerArgumentRoundTrips() async throws {
        let beyondDouble: Int64 = 9_007_199_254_740_993
        let arguments: [String: GnosticJSONValue] = [
            "id": .integer(beyondDouble),
            "floor": .integer(Int64.min),
            "ceiling": .unsignedInteger(UInt64.max),
            "ratio": .number(0.25),
        ]
        // The client encodes the invocation, the provider decodes it from the wire string.
        let workspace = WorkspaceInvocationTestWorkspace(id: UUID(), tools: [definition], execute: { _, received in
            .success(received == arguments ? "exact" : "changed: \(received)")
        })
        let registry = try registry(for: workspace)
        let provider = provider(for: workspace, registry: registry)
        let wire = String(decoding: try JSONEncoder().encode(WorkspaceInvocation(
            permissionApproved: true,
            workspaceID: workspace.reference.id,
            toolID: "allowed",
            arguments: arguments
        )), as: UTF8.self)
        #expect(wire.contains("9007199254740993"))

        let response = try await provider.handle(parameters: wire)

        guard case let .success(result, _) = response else {
            Issue.record("The invocation was rejected: \(response)")
            return
        }
        #expect(result.contains("exact"))
        #expect(workspace.invocationCount == 1)
    }

    @Test("a tool schema keeps an integer bound above 2^53 through the tool definition's encoding")
    func largeIntegerSchemaBoundRoundTrips() throws {
        let bound: Int64 = 9_007_199_254_740_993
        let tool = GnosticWorkspaceToolDefinition(
            id: "bounded", name: "Bounded", description: "A bounded tool.",
            parametersSchema: ["type": .string("object"), "maximum": .integer(bound)]
        )

        let decoded = try JSONDecoder().decode(GnosticWorkspaceToolDefinition.self, from: JSONEncoder().encode(tool))

        #expect(decoded == tool)
        #expect(decoded.parametersSchema["maximum"] == .integer(bound))
    }

    private func payload(for workspace: WorkspaceInvocationTestWorkspace, toolID: String = "allowed", permissionApproved: Bool = true, timelineID: UUID? = nil, workspaceURI: String? = nil) throws -> String {
        String(decoding: try JSONEncoder().encode(WorkspaceInvocation(
            timelineID: timelineID,
            permissionApproved: permissionApproved,
            workspaceID: workspace.reference.id,
            toolID: toolID,
            folderDigest: workspaceURI.flatMap { $0.isEmpty ? nil : WorkspaceInvocation.folderDigest(of: $0) }
        )), as: UTF8.self)
    }

    private func timelineSnapshot(timelineID: UUID, workspaceID: UUID) -> CoatyObjectSnapshot {
        let payload = """
        {"protocolMajor":3,"objectId":"\(timelineID.uuidString.lowercased())","coreType":"CoatyObject","objectType":"\(GnosticObjectType.timeline)","name":"Remote timeline","title":"Remote timeline","isArchived":false,"attachedWorkspaceIDs":["\(workspaceID.uuidString.lowercased())"]}
        """
        return CoatyObjectSnapshot(
            objectId: timelineID.uuidString.lowercased(),
            coreType: .coatyObject,
            objectType: GnosticObjectType.timeline,
            name: "Remote timeline",
            payload: payload
        )
    }

    private func query(workspaceID: UUID, page: Any? = nil) throws -> QueryEventSnapshot {
        var conditions: [[Any]] = [["workspaceID", [7, workspaceID.uuidString.lowercased()]]]
        if let page { conditions.append(["page", [7, page]]) }
        let filter = try JSONSerialization.data(withJSONObject: ["conditions": ["and": conditions]])
        return QueryEventSnapshot(objectTypes: [GnosticObjectType.workspaceTool], objectFilter: String(decoding: filter, as: UTF8.self))
    }

    @discardableResult
    private func expectFailure(_ response: CallHandlerResult, code: Int, reason: String) throws -> GnosticProtocolFailure {
        guard case let .failure(actualCode, encoded, _) = response else {
            Issue.record("expected a structured invocation failure")
            return GnosticProtocolFailure(reasonCode: "missing", message: "missing")
        }
        let failure = try JSONDecoder().decode(GnosticProtocolFailure.self, from: Data(encoded.utf8))
        #expect(actualCode == code)
        #expect(failure.statusCode == code)
        #expect(failure.reasonCode == reason)
        #expect(failure.protocolMajor == GnosticProtocol.currentMajor)
        return failure
    }
}

/// A clock that moves only when a test moves it.
private final class ManualClock: Sendable {
    private let instant = Mutex(ContinuousClock.now)

    var now: ContinuousClock.Instant { instant.withLock { $0 } }

    func advance(by duration: Duration) { instant.withLock { $0 = $0.advanced(by: duration) } }
}

/// Holds each tool until `open()`.
private actor ToolGate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func pass() async {
        guard !opened else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        opened = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }
}

/// Fills the cooperative pool until `end`, and returns when no further thread takes a holder.
private func holdCooperativePool(until end: DispatchTime) {
    let started = DispatchSemaphore(value: 0)
    // More holders than the pool has threads. Those that start after `end` return at once.
    for _ in 0..<(4 * ProcessInfo.processInfo.processorCount) {
        Task.detached {
            started.signal()
            // A blocked thread can make Linux add a thread, so the holder spins.
            while DispatchTime.now() < end {}
        }
    }
    while DispatchTime.now() < end, started.wait(timeout: .now() + 0.2) == .success {}
}

private actor TimelineOwnerAttachments {
    private(set) var attached: [UUID]

    init(_ attached: [UUID]) { self.attached = attached }

    func detachAll() { attached = [] }
}

private actor WorkspaceAdmissionStatusGate {
    private var reads = 0
    private var paused = false
    private var released = false
    private var releaseContinuation: CheckedContinuation<Void, Never>?
    private var pauseWaiters: [CheckedContinuation<Void, Never>] = []

    func pauseOnSecondRead() async {
        reads += 1
        guard reads == 2 else { return }
        paused = true
        resumePauseWaiters()
        guard !released else { return }
        await withCheckedContinuation { releaseContinuation = $0 }
    }

    func waitUntilPaused() async {
        guard !paused, !released else { return }
        await withCheckedContinuation { pauseWaiters.append($0) }
    }

    /// Opens the gate, also for a wait or a read that comes later.
    func release() {
        released = true
        resumePauseWaiters()
        releaseContinuation?.resume()
        releaseContinuation = nil
    }

    private func resumePauseWaiters() {
        for waiter in pauseWaiters { waiter.resume() }
        pauseWaiters.removeAll()
    }
}
