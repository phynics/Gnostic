// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import Foundation
import GnosticCore
import GnosticProtocol

/// Test-only serve-side scaffolding for the public Timeline client tests.
///
/// This file uses the production `TimelineManagementProvider` wire handlers and
/// the production advertisement projections so the consumer-facing
/// `TimelineClientFacadeTests.swift` can compile against the public
/// `GnosticCore` API alone. The provider below is a raw Axoloty host, not a
/// Gnostic Node; the consumer never advertises.
@MainActor
enum TimelineClientFacadeBridge {
    enum Outcome {
        case accept
        case protocolFailure
        case timeout
    }

    struct Options {
        /// Whether the Node advertises the Runtime instance that operates the Timeline.
        var advertisesRuntimeInstance = true
        var create: Outcome = .accept
        var update: Outcome = .accept
        /// Timelines that the Node has but does not advertise.
        var unadvertisedTimelineIDs: [UUID] = []
        var waitingTimelineID: UUID?
        /// Whether the Node repeats the first page of its list for ever.
        var listStandsStill = false
        var transport = GnosticTransport.mqtt
    }

    struct Fixture {
        let managers: [CommunicationManager]
        let runtimeInstanceID: UUID
        let timelineID: UUID
        let createdTimelineID: UUID
        let providerID: String
        let recorder: TimelineFixtureRecorder
        let registrations: [CallHandlerRegistration]

        var manager: CommunicationManager { managers[0] }

        @MainActor
        func teardown() {
            registrations.forEach { $0.cancel() }
            for manager in managers { manager.stop() }
        }
    }

    static func makeFixture(
        namespace: String,
        host: String,
        port: Int,
        options: Options = Options()
    ) async throws -> Fixture {
        let manager = try makeManager(
            name: "gnostic-timeline-client-provider", namespace: namespace, host: host, port: port, transport: options.transport
        )
        let runtimeInstanceID = UUID()
        let timelineID = UUID()
        let createdTimelineID = UUID()
        let recorder = TimelineFixtureRecorder()

        advertiseTimeline(
            timelineID: timelineID,
            runtimeInstanceID: runtimeInstanceID,
            advertisesRuntimeInstance: options.advertisesRuntimeInstance,
            on: manager
        )

        let provider = TimelineManagementProvider(
            create: { request in
                await recorder.recordCreate(title: request.title)
                return TimelineStatus(timelineID: createdTimelineID, title: request.title, attachedWorkspaceIDs: [])
            },
            list: {
                ([timelineID] + options.unadvertisedTimelineIDs).map {
                    var row = TimelineStatus(timelineID: $0, title: "Listed", attachedWorkspaceIDs: [], runtimeInstanceID: runtimeInstanceID)
                    if $0 == options.waitingTimelineID { row.activity = .waiting }
                    return row
                }
            },
            update: { request in
                await recorder.recordUpdate(request)
                return TimelineStatus(timelineID: request.timelineID, title: request.title, attachedWorkspaceIDs: [])
            }
        )

        var registrations: [CallHandlerRegistration] = []
        if options.create != .timeout {
            registrations.append(try await registerCreate(on: manager, provider: provider, outcome: options.create))
        }
        if options.update != .timeout {
            registrations.append(try await registerUpdate(on: manager, provider: provider, outcome: options.update))
        }
        registrations.append(try await manager.registerCallHandler(operation: TimelineManagementProvider.listOperation) {
            if options.listStandsStill {
                let page = try JSONEncoder().encode(TimelineListResult(timelines: [], nextOffset: 0))
                return .success(result: String(decoding: page, as: UTF8.self))
            }
            return try await provider.handle(operation: TimelineManagementProvider.listOperation, parameters: $0.parameters)
        })
        let status = TimelineStatusProvider { request in
            guard ([timelineID] + options.unadvertisedTimelineIDs).contains(request.timelineID) else {
                throw NodeRuntimeError.missingTimeline(request.timelineID)
            }
            return TimelineStatus(
                timelineID: request.timelineID, title: "Status", attachedWorkspaceIDs: [], runtimeInstanceID: runtimeInstanceID
            )
        }
        registrations.append(try await status.register(on: manager, context: manager.identity))

        try await start(manager)
        return Fixture(
            managers: [manager],
            runtimeInstanceID: runtimeInstanceID,
            timelineID: timelineID,
            createdTimelineID: createdTimelineID,
            providerID: manager.identity.objectId.string,
            recorder: recorder,
            registrations: registrations
        )
    }

    /// The old and the new process of one Node, which share its Node ID. Both
    /// are listed, and only the new one answers.
    static func makeRestartedNodeFixture(
        namespace: String,
        host: String,
        port: Int,
        nodeID: UUID
    ) async throws -> Fixture {
        let old = try makeManager(name: "timeline-old-process", namespace: namespace, host: host, port: port)
        let new = try makeManager(name: "timeline-new-process", namespace: namespace, host: host, port: port)
        let runtimeInstanceID = UUID()
        let timelineID = UUID()
        let createdTimelineID = UUID()
        let recorder = TimelineFixtureRecorder()
        for manager in [old, new] {
            advertiseTimeline(timelineID: timelineID, runtimeInstanceID: runtimeInstanceID, nodeID: nodeID, on: manager)
        }

        let provider = TimelineManagementProvider(
            create: { request in
                await recorder.recordCreate(title: request.title)
                return TimelineStatus(timelineID: createdTimelineID, title: request.title, attachedWorkspaceIDs: [])
            },
            list: { [TimelineStatus(timelineID: timelineID, title: "Listed", attachedWorkspaceIDs: [])] },
            update: { request in
                await recorder.recordUpdate(request)
                return TimelineStatus(timelineID: request.timelineID, title: request.title, attachedWorkspaceIDs: [])
            }
        )
        var registrations = [
            try await registerCreate(on: new, provider: provider, outcome: .accept),
            try await registerUpdate(on: new, provider: provider, outcome: .accept),
        ]
        registrations.append(try await new.registerCallHandler(operation: TimelineManagementProvider.listOperation) {
            try await provider.handle(operation: TimelineManagementProvider.listOperation, parameters: $0.parameters)
        })
        let status = TimelineStatusProvider { _ in
            TimelineStatus(
                timelineID: timelineID, title: "Status", attachedWorkspaceIDs: [], runtimeInstanceID: runtimeInstanceID
            )
        }
        registrations.append(try await status.register(on: new, context: new.identity))
        let snapshot = NodeDiagnostics(
            nodeID: nodeID, runtimeInstances: [], timelines: [], workspaces: [],
            turns: DiagnosticsTurnCounters(inFlight: 0, completed: 0, observationPending: 0, observationClosed: true),
            observer: DiagnosticsObserverDrain(
                liveObservations: 0, cleanupFailures: 0, retainedInFlight: 0, retainedCompleted: 0,
                retainedTombstones: 0
            )
        )
        let page = String(decoding: try GnosticWirePayload.encode(
            DiagnosticsPage(snapshot: snapshot, totalItems: 0, nextCursor: nil), context: "test page"
        ), as: UTF8.self)
        registrations.append(try await new.registerCallHandler(
            operation: DiagnosticsProvider.nodeOperation, context: new.identity
        ) { _ in .success(result: page) })

        try await start(old)
        try await start(new)
        return Fixture(
            managers: [old, new],
            runtimeInstanceID: runtimeInstanceID,
            timelineID: timelineID,
            createdTimelineID: createdTimelineID,
            providerID: new.identity.objectId.string,
            recorder: recorder,
            registrations: registrations
        )
    }

    /// Two providers advertise the same Runtime instance identifier, so resolution
    /// reports the Runtime instance as ambiguous.
    static func makeAmbiguousRuntimeInstanceFixture(
        namespace: String,
        host: String,
        port: Int
    ) async throws -> Fixture {
        let first = try makeManager(name: "runtime-instance-ambiguous-a", namespace: namespace, host: host, port: port)
        let second = try makeManager(name: "runtime-instance-ambiguous-b", namespace: namespace, host: host, port: port)
        let runtimeInstanceID = UUID()
        let timelineID = UUID()
        let createdTimelineID = UUID()

        advertiseTimeline(
            timelineID: timelineID,
            runtimeInstanceID: runtimeInstanceID,
            on: first
        )
        advertiseTimeline(
            timelineID: UUID(),
            runtimeInstanceID: runtimeInstanceID,
            on: second
        )

        try await start(first)
        try await start(second)
        return Fixture(
            managers: [first, second],
            runtimeInstanceID: runtimeInstanceID,
            timelineID: timelineID,
            createdTimelineID: createdTimelineID,
            providerID: first.identity.objectId.string,
            recorder: TimelineFixtureRecorder(),
            registrations: []
        )
    }

    /// Two providers advertise the same Timeline identifier, so resolution
    /// reports the Timeline as ambiguous.
    static func makeAmbiguousTimelineFixture(
        namespace: String,
        host: String,
        port: Int
    ) async throws -> Fixture {
        let first = try makeManager(name: "timeline-ambiguous-a", namespace: namespace, host: host, port: port)
        let second = try makeManager(name: "timeline-ambiguous-b", namespace: namespace, host: host, port: port)
        let runtimeInstanceID = UUID()
        let timelineID = UUID()

        advertiseTimeline(
            timelineID: timelineID,
            runtimeInstanceID: runtimeInstanceID,
            on: first
        )
        advertiseTimeline(
            timelineID: timelineID,
            runtimeInstanceID: UUID(),
            on: second
        )

        try await start(first)
        try await start(second)
        return Fixture(
            managers: [first, second],
            runtimeInstanceID: runtimeInstanceID,
            timelineID: timelineID,
            createdTimelineID: UUID(),
            providerID: first.identity.objectId.string,
            recorder: TimelineFixtureRecorder(),
            registrations: []
        )
    }

    /// A second provider answers calls addressed to the first provider, so the
    /// response source does not match the selected provider.
    static func makeForgedResponseFixture(
        namespace: String,
        host: String,
        port: Int
    ) async throws -> Fixture {
        let first = try makeManager(name: "timeline-forged-target", namespace: namespace, host: host, port: port)
        let second = try makeManager(name: "timeline-forged-responder", namespace: namespace, host: host, port: port)
        let runtimeInstanceID = UUID()
        let timelineID = UUID()

        advertiseTimeline(
            timelineID: timelineID,
            runtimeInstanceID: runtimeInstanceID,
            on: first
        )

        let registration = try await second.registerCallHandler(
            operation: TimelineManagementProvider.createOperation,
            context: first.identity
        ) { _ in
            .success(result: try Self.encodeStatus(timelineID: UUID(), title: "Forged"))
        }

        try await start(first)
        try await start(second)
        return Fixture(
            managers: [first, second],
            runtimeInstanceID: runtimeInstanceID,
            timelineID: timelineID,
            createdTimelineID: UUID(),
            providerID: first.identity.objectId.string,
            recorder: TimelineFixtureRecorder(),
            registrations: [registration]
        )
    }

    private static func registerCreate(
        on manager: CommunicationManager,
        provider: TimelineManagementProvider,
        outcome: Outcome
    ) async throws -> CallHandlerRegistration {
        try await manager.registerCallHandler(operation: TimelineManagementProvider.createOperation) { snapshot in
            switch outcome {
            case .accept:
                return try await provider.handle(
                    operation: TimelineManagementProvider.createOperation,
                    parameters: snapshot.parameters
                )
            case .protocolFailure:
                return .failure(
                    code: 409,
                    message: GnosticProtocol.failureMessage(
                        reasonCode: "timelineConflict",
                        message: "The Timeline already exists.",
                        statusCode: 409
                    )
                )
            case .timeout:
                return .failure(code: 500, message: "unreachable")
            }
        }
    }

    private static func registerUpdate(
        on manager: CommunicationManager,
        provider: TimelineManagementProvider,
        outcome: Outcome
    ) async throws -> CallHandlerRegistration {
        try await manager.registerCallHandler(operation: TimelineManagementProvider.updateOperation) { snapshot in
            switch outcome {
            case .accept:
                return try await provider.handle(
                    operation: TimelineManagementProvider.updateOperation,
                    parameters: snapshot.parameters
                )
            case .protocolFailure:
                return .failure(
                    code: 404,
                    message: GnosticProtocol.failureMessage(
                        reasonCode: "timelineNotFound",
                        message: "The Timeline does not exist.",
                        statusCode: 404
                    )
                )
            case .timeout:
                return .failure(code: 500, message: "unreachable")
            }
        }
    }

    private static func advertiseTimeline(
        timelineID: UUID,
        runtimeInstanceID: UUID,
        advertisesRuntimeInstance: Bool = true,
        nodeID: UUID? = nil,
        on manager: CommunicationManager
    ) {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        if advertisesRuntimeInstance {
            manager.publishAdvertise(GnosticRuntimeInstanceObject(
                id: runtimeInstanceID,
                name: "Timeline Runtime",
                kind: "acp",
                nodeID: nodeID ?? UUID(),
                rawCapabilities: ["session": .dictionary([:])]
            ))
        }
        manager.publishAdvertise(GnosticTimelineObject(timeline: RuntimeInstanceTimeline(
            id: timelineID,
            title: "Timeline",
            attachedWorkspaceIDs: [],
            runtimeInstanceID: runtimeInstanceID,
            isArchived: false,
            isPrivate: false,
            createdAt: now,
            updatedAt: now
        ), nodeID: nodeID))
    }

    private nonisolated static func encodeStatus(timelineID: UUID, title: String) throws -> String {
        String(decoding: try JSONEncoder().encode(
            TimelineStatus(timelineID: timelineID, title: title, attachedWorkspaceIDs: [])
        ), as: UTF8.self)
    }

    private static func makeManager(
        name: String,
        namespace: String,
        host: String,
        port: Int,
        transport: GnosticTransport = .mqtt
    ) throws -> CommunicationManager {
        if transport == .zenoh {
            return try CommunicationManager(
                identity: Identity(name: name),
                namespace: namespace,
                zenohEndpoint: GnosticTransport.zenohEndpoint(host: host, port: port)
            )
        }
        return try CommunicationManager(
            identity: Identity(name: name),
            communicationOptions: CommunicationOptions(
                namespace: namespace,
                shouldEnableCrossNamespacing: false,
                mqttClientOptions: MQTTClientOptions(
                    host: host,
                    port: UInt16(port),
                    shouldTryMDNSDiscovery: false,
                    autoReconnect: false
                ),
                shouldAutoStart: false
            ),
            commonOptions: nil
        )
    }

    private static func start(_ manager: CommunicationManager) async throws {
        let stream = await manager.observeCommunicationStateStream()
        var iterator = stream.makeAsyncIterator()
        try manager.start()
        while let state = await iterator.next() {
            if state == .online { return }
        }
        throw CancellationError()
    }
}

/// Records create and update requests observed by the fixture serve.
actor TimelineFixtureRecorder {
    private(set) var createTitles: [String] = []
    private(set) var updateRequests: [TimelineUpdateRequest] = []

    func recordCreate(title: String) {
        createTitles.append(title)
    }

    func recordUpdate(_ request: TimelineUpdateRequest) {
        updateRequests.append(request)
    }
}
