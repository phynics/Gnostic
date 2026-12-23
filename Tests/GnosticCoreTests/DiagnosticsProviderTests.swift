// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticProtocol
import Testing

@testable import GnosticCore

@Suite("Diagnostics provider")
struct DiagnosticsProviderTests {
    private let nodeID = UUID(uuidString: "D1A60000-0000-4000-8000-000000000001")!
    private let ascendantID = UUID(uuidString: "D1A60000-0000-4000-8000-000000000002")!
    private let timelineID = UUID(uuidString: "D1A60000-0000-4000-8000-000000000003")!
    private let workspaceID = UUID(uuidString: "D1A60000-0000-4000-8000-000000000004")!

    private func nodeSnapshot() -> NodeDiagnostics {
        NodeDiagnostics(
            nodeID: nodeID,
            runtimeInstances: [
                DiagnosticsRuntimeInstanceSummary(
                    id: ascendantID,
                    name: "Ascendant",
                    health: .healthy,
                    quarantined: false
                ),
            ],
            timelines: [
                DiagnosticsTimelineSummary(id: timelineID, title: "Timeline", runtimeInstanceID: ascendantID),
            ],
            workspaces: [
                DiagnosticsWorkspaceSummary(id: workspaceID, uri: "workspace://alpha", status: .available),
            ],
            turns: DiagnosticsTurnCounters(inFlight: 2, completed: 5, observationPending: 1, observationClosed: false),
            observer: DiagnosticsObserverDrain(
                liveObservations: 3,
                cleanupFailures: 0,
                retainedInFlight: 1,
                retainedCompleted: 4,
                retainedTombstones: 0
            )
        )
    }

    private func provider(
        node: @escaping DiagnosticsProvider.NodeExecutor = { fatalError("unused") },
        runtimeInstance: @escaping DiagnosticsProvider.RuntimeInstanceExecutor = { _ in fatalError("unused") },
        timeline: @escaping DiagnosticsProvider.TimelineExecutor = { _ in fatalError("unused") }
    ) -> DiagnosticsProvider {
        DiagnosticsProvider(node: node, runtimeInstance: runtimeInstance, timeline: timeline)
    }

    @Test("node diagnostics encode a payload-free snapshot")
    func nodeDiagnosticsEncodePayloadFreeSnapshot() async throws {
        let snapshot = nodeSnapshot()
        let result = try await provider(node: { snapshot })
            .handle(operation: DiagnosticsProvider.nodeOperation, parameters: encoded(DiagnosticsNodeRequest()))

        guard case let .success(payload, _) = result else {
            Issue.record("expected success, got \(result)")
            return
        }
        let decoded = try JSONDecoder().decode(NodeDiagnostics.self, from: Data(payload.utf8))
        #expect(decoded == snapshot)
        #expect(decoded.protocolMajor == GnosticProtocol.currentMajor)
        // The encoded result carries counts and identifiers only: no Turn body,
        // no secret value, and no raw wire payload field.
        #expect(!payload.contains("\"payload\""))
        #expect(!payload.contains("clientTurnID"))
        #expect(!payload.contains("text"))
    }

    @Test("ascendant and timeline diagnostics resolve their target")
    func targetDiagnosticsResolveTarget() async throws {
        let ascendant = RuntimeInstanceDiagnostics(
            runtimeInstance: DiagnosticsRuntimeInstanceSummary(
                id: ascendantID,
                name: "Ascendant",
                health: .healthy,
                quarantined: false
            ),
            description: "Test ascendant",
            timelines: []
        )
        let timeline = TimelineDiagnostics(
            timeline: DiagnosticsTimelineSummary(id: timelineID, title: "Timeline", runtimeInstanceID: ascendantID),
            workspaces: []
        )
        let handler = provider(
            runtimeInstance: { id in
                #expect(id == ascendantID)
                return ascendant
            },
            timeline: { id in
                #expect(id == timelineID)
                return timeline
            }
        )

        let ascendantResult = try await handler.handle(
            operation: DiagnosticsProvider.runtimeInstanceOperation,
            parameters: encoded(DiagnosticsTargetRequest(id: ascendantID))
        )
        guard case let .success(ascendantPayload, _) = ascendantResult else {
            Issue.record("expected ascendant success, got \(ascendantResult)")
            return
        }
        let decodedAscendant = try JSONDecoder().decode(RuntimeInstanceDiagnostics.self, from: Data(ascendantPayload.utf8))
        #expect(decodedAscendant == ascendant)
        #expect(!ascendantPayload.contains("capabilities"))

        let timelineResult = try await handler.handle(
            operation: DiagnosticsProvider.timelineOperation,
            parameters: encoded(DiagnosticsTargetRequest(id: timelineID))
        )
        guard case let .success(timelinePayload, _) = timelineResult else {
            Issue.record("expected timeline success, got \(timelineResult)")
            return
        }
        let decodedTimeline = try JSONDecoder().decode(TimelineDiagnostics.self, from: Data(timelinePayload.utf8))
        #expect(decodedTimeline == timeline)
    }

    @Test("Timeline diagnostics disclose lost Runtime context without exposing Session data")
    func timelineDiagnosticsDiscloseContextLoss() async throws {
        let recovery = DiagnosticsTimelineSessionRecovery(
            state: .live,
            contextWasLost: true,
            message: "A prior Runtime Session was definitively lost. Gnostic did not reconstruct its context in a replacement Session."
        )
        let timeline = TimelineDiagnostics(
            timeline: DiagnosticsTimelineSummary(id: timelineID, title: "Timeline", runtimeInstanceID: ascendantID),
            workspaces: [],
            sessionRecovery: recovery
        )
        let result = try await provider(timeline: { _ in timeline })
            .handle(operation: DiagnosticsProvider.timelineOperation, parameters: encoded(DiagnosticsTargetRequest(id: timelineID)))
        guard case let .success(payload, _) = result else {
            Issue.record("expected success, got \(result)")
            return
        }

        let decoded = try JSONDecoder().decode(TimelineDiagnostics.self, from: Data(payload.utf8))
        #expect(decoded.sessionRecovery == recovery)
        #expect(payload.contains("contextWasLost"))
        #expect(payload.contains("definitively lost"))
        #expect(!payload.contains("sessionId"))
        #expect(!payload.contains("cwd"))
    }

    @Test("Diagnostics cursors require the same collection and provider incarnation")
    func diagnosticsCursorScope() async throws {
        let sample = nodeSnapshot()
        let timelines = (1...20).map { index in
            DiagnosticsTimelineSummary(
                id: UUID(), title: String(repeating: #"escaped "title" "#, count: 8) + "\(index)",
                runtimeInstanceID: ascendantID
            )
        }.sorted { $0.id.uuidString < $1.id.uuidString }
        let snapshot = NodeDiagnostics(
            nodeID: sample.nodeID, runtimeInstances: sample.runtimeInstances,
            timelines: timelines, workspaces: sample.workspaces, turns: sample.turns, observer: sample.observer
        )
        let source = DiagnosticsSource(snapshot)
        let handler = provider(
            node: { await source.snapshot },
            runtimeInstance: { _ in RuntimeInstanceDiagnostics(
                runtimeInstance: sample.runtimeInstances[0], description: "Runtime", timelines: timelines
            ) }
        )
        let restarted = provider(node: { snapshot })
        let codec = AxolotyPayloadCodec(profile: .axoloty1CBOR)
        let first = try await handler.handle(
            operation: DiagnosticsProvider.nodeOperation,
            parameters: encoded(DiagnosticsPageRequest(id: nil, cursor: nil)),
            codec: codec
        )
        guard case let .success(value, _) = first else {
            Issue.record("expected first diagnostics page, got \(first)")
            return
        }
        let page = try JSONDecoder().decode(DiagnosticsPage<NodeDiagnostics>.self, from: Data(value.utf8))
        let cursor = try #require(page.nextCursor)
        #expect(try codec.encodeReturn(result: value).count <= GnosticWirePayload.maximumBytes)

        let operations = [
            (restarted, DiagnosticsProvider.nodeOperation, DiagnosticsPageRequest(id: nil, cursor: cursor)),
            (handler, DiagnosticsProvider.runtimeInstanceOperation, DiagnosticsPageRequest(id: ascendantID, cursor: cursor)),
        ]
        for (provider, operation, request) in operations {
            let result = try await provider.handle(operation: operation, parameters: encoded(request))
            expectDiagnosticsFailure(result, code: 409, reason: "staleDiagnosticsCursor")
        }

        let parts = cursor.split(separator: ":")
        try #require(parts.count == 2)
        let offset = try #require(Int(parts[0]))
        let tampered = try await handler.handle(
            operation: DiagnosticsProvider.nodeOperation,
            parameters: encoded(DiagnosticsPageRequest(id: nil, cursor: "\(offset + 1):\(parts[1])"))
        )
        expectDiagnosticsFailure(tampered, code: 409, reason: "staleDiagnosticsCursor")

        let otherRuntimeID = UUID()
        let runtimePage = try await handler.handle(
            operation: DiagnosticsProvider.runtimeInstanceOperation,
            parameters: encoded(DiagnosticsPageRequest(id: ascendantID, cursor: nil))
        )
        guard case let .success(runtimeValue, _) = runtimePage else {
            Issue.record("expected the first Runtime diagnostics page")
            return
        }
        let runtimeCursor = try #require(JSONDecoder().decode(
            DiagnosticsPage<RuntimeInstanceDiagnostics>.self, from: Data(runtimeValue.utf8)
        ).nextCursor)
        let wrongTarget = try await handler.handle(
            operation: DiagnosticsProvider.runtimeInstanceOperation,
            parameters: encoded(DiagnosticsPageRequest(id: otherRuntimeID, cursor: runtimeCursor))
        )
        expectDiagnosticsFailure(wrongTarget, code: 409, reason: "staleDiagnosticsCursor")

        var changedTimelines = timelines
        changedTimelines[0] = DiagnosticsTimelineSummary(
            id: timelines[0].id, title: "Changed title", runtimeInstanceID: ascendantID
        )
        await source.update(NodeDiagnostics(
            nodeID: snapshot.nodeID, runtimeInstances: snapshot.runtimeInstances, timelines: changedTimelines,
            workspaces: snapshot.workspaces, turns: snapshot.turns, observer: snapshot.observer
        ))
        let changed = try await handler.handle(
            operation: DiagnosticsProvider.nodeOperation,
            parameters: encoded(DiagnosticsPageRequest(id: nil, cursor: cursor))
        )
        expectDiagnosticsFailure(changed, code: 409, reason: "staleDiagnosticsCursor")

        for token in ["1:garbage", String(repeating: "9", count: 100)] {
            let malformed = try await handler.handle(
                operation: DiagnosticsProvider.nodeOperation,
                parameters: encoded(DiagnosticsPageRequest(id: nil, cursor: token))
            )
            expectDiagnosticsFailure(malformed, code: 400, reason: "invalidDiagnosticsCursor")
        }
    }

    @Test("Legacy oversized diagnostics return a specific failure")
    func diagnosticsOversizeFailure() async throws {
        let snapshot = RuntimeInstanceDiagnostics(
            runtimeInstance: DiagnosticsRuntimeInstanceSummary(
                id: ascendantID, name: String(repeating: "\u{0001}", count: 256),
                health: .healthy, quarantined: false
            ),
            description: String(repeating: "\u{0001}", count: 256),
            timelines: []
        )
        let handler = provider(runtimeInstance: { _ in snapshot })
        for params in [
            encoded(DiagnosticsTargetRequest(id: ascendantID)),
            encoded(DiagnosticsPageRequest(id: ascendantID, cursor: nil)),
        ] {
            let result = try await handler.handle(operation: DiagnosticsProvider.runtimeInstanceOperation, parameters: params)
            expectDiagnosticsFailure(result, code: 413, reason: "diagnosticsResultTooLarge")
        }
    }

    private func expectDiagnosticsFailure(_ result: CallHandlerResult, code expected: Int, reason: String) {
        guard case let .failure(code, message, _) = result else {
            Issue.record("expected diagnostics failure, got \(result)")
            return
        }
        #expect(code == expected)
        #expect(message.contains(reason))
    }

    private actor DiagnosticsSource {
        private(set) var snapshot: NodeDiagnostics

        init(_ snapshot: NodeDiagnostics) {
            self.snapshot = snapshot
        }

        func update(_ snapshot: NodeDiagnostics) {
            self.snapshot = snapshot
        }
    }

    @Test("unknown operation returns 404")
    func unknownOperationReturnsNotFound() async throws {
        let result = try await provider().handle(operation: "me.atkn.gnostic.diagnostics.missing", parameters: nil)
        guard case let .failure(code, message, _) = result else {
            Issue.record("expected failure, got \(result)")
            return
        }
        #expect(code == 404)
        #expect(message.contains("unknownDiagnosticsOperation"))
    }

    @Test("invalid payload returns 400")
    func invalidPayloadReturnsBadRequest() async throws {
        // A valid protocol envelope with a missing target field fails request
        // decoding, which is the diagnostics-specific 400 path.
        let result = try await provider().handle(
            operation: DiagnosticsProvider.runtimeInstanceOperation,
            parameters: "{\"protocolMajor\":\(GnosticProtocol.currentMajor)}"
        )
        guard case let .failure(code, message, _) = result else {
            Issue.record("expected failure, got \(result)")
            return
        }
        #expect(code == 400)
        #expect(message.contains("invalidDiagnosticsPayload"))
    }

    @Test("a runtime error maps to a structured 404")
    func runtimeErrorMapsToStructuredNotFound() async throws {
        let missing = UUID()
        let result = try await provider(runtimeInstance: { _ in throw NodeRuntimeError.unknownAscendant(missing) })
            .handle(
                operation: DiagnosticsProvider.runtimeInstanceOperation,
                parameters: encoded(DiagnosticsTargetRequest(id: missing))
            )
        guard case let .failure(code, message, _) = result else {
            Issue.record("expected failure, got \(result)")
            return
        }
        #expect(code == 404)
        #expect(message.contains("unknownRuntimeInstance"))
    }

    private func encoded<T: Encodable>(_ value: T) -> String {
        String(decoding: try! GnosticWirePayload.encode(value, context: "test diagnostics payload"), as: UTF8.self)
    }
}
