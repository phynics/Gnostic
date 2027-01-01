// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticProtocol
import Testing

@testable import GnosticCore

@Suite("Diagnostics provider")
struct DiagnosticsProviderTests {
    private let nodeID = UUID(uuidString: "D1A60000-0000-4000-8000-000000000001")!
    private let runtimeInstanceID = UUID(uuidString: "D1A60000-0000-4000-8000-000000000002")!
    private let timelineID = UUID(uuidString: "D1A60000-0000-4000-8000-000000000003")!
    private let workspaceID = UUID(uuidString: "D1A60000-0000-4000-8000-000000000004")!

    private func nodeSnapshot(label: String? = nil) -> NodeDiagnostics {
        NodeDiagnostics(
            nodeID: nodeID,
            label: label,
            runtimeInstances: [
                DiagnosticsRuntimeInstanceSummary(
                    id: runtimeInstanceID,
                    name: "Runtime instance",
                    health: .healthy,
                    quarantined: false
                ),
            ],
            timelines: [
                DiagnosticsTimelineSummary(id: timelineID, title: "Timeline", runtimeInstanceID: runtimeInstanceID),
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

    // The field set used by 0.5.0-rc.1. Keep this independent of NodeDiagnostics.
    private struct PreviousNode: Codable, Sendable, Equatable {
        let protocolMajor: Int
        let nodeID: UUID?
        let runtimeInstances: [DiagnosticsRuntimeInstanceSummary]
        let timelines: [DiagnosticsTimelineSummary]
        let workspaces: [DiagnosticsWorkspaceSummary]
        let turns: DiagnosticsTurnCounters
        let observer: DiagnosticsObserverDrain
    }

    @Test("Node diagnostics retain the previous initializer and read both wire shapes")
    func nodeLabelCompatibility() throws {
        let make = NodeDiagnostics.init(nodeID:runtimeInstances:timelines:workspaces:turns:observer:protocolMajor:)
        let node = nodeSnapshot(label: "studio")
        let old = make(node.nodeID, node.runtimeInstances, node.timelines, node.workspaces,
                       node.turns, node.observer, node.protocolMajor)
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()
        let previous = try decoder.decode(PreviousNode.self, from: encoder.encode(node))
        #expect(try decoder.decode(NodeDiagnostics.self, from: encoder.encode(previous)) == old)
        #expect(old.label == nil)
        #expect(!encoded(old).contains("\"label\""))
        let page = DiagnosticsPage(snapshot: node, totalItems: node.pageItemCount, nextCursor: nil)
        let read = try decoder.decode(DiagnosticsPage<PreviousNode>.self, from: encoder.encode(page))
        #expect(read.snapshot == previous)
        #expect(read.diagnosticsPageVersion == 1)
        let previousPage = DiagnosticsPage(snapshot: previous, totalItems: node.pageItemCount, nextCursor: nil)
        let current = try decoder.decode(DiagnosticsPage<NodeDiagnostics>.self, from: encoder.encode(previousPage))
        #expect(current.snapshot == old)
    }

    @Test("Malformed wire labels fail decoding", arguments: [" ", "a\nb", String(repeating: "/", count: 33)])
    func rejectsInvalidWireLabel(_ label: String) throws {
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(nodeSnapshot())) as? [String: Any])
        json["label"] = label
        let data = try JSONSerialization.data(withJSONObject: json)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(NodeDiagnostics.self, from: data) }
    }

    @Test("Legacy Node reads drop only the label when it alone exceeds the wire budget")
    func legacyNodeLabelBudget() async throws {
        let sample = nodeSnapshot()
        let label = String(repeating: "\"", count: 32)
        let ids = (0..<5).map { _ in UUID() }.sorted { $0.uuidString < $1.uuidString }
        func snapshot(_ bytes: Int, label: String?) -> NodeDiagnostics {
            let timelines = ids.enumerated().map { index, id in
                let count = bytes / ids.count + (index < bytes % ids.count ? 1 : 0)
                return DiagnosticsTimelineSummary(
                    id: id, title: String(repeating: "x", count: count), runtimeInstanceID: runtimeInstanceID
                )
            }
            return NodeDiagnostics(
                nodeID: nodeID, label: label, runtimeInstances: sample.runtimeInstances, timelines: timelines,
                workspaces: [], turns: sample.turns, observer: sample.observer
            )
        }
        let encoder = JSONEncoder()
        let available = 1_800 - (try encoder.encode(snapshot(0, label: label)).count)
        let full = snapshot(available, label: label)
        let over = snapshot(available + 1, label: label)
        let without = snapshot(available + 1, label: nil)
        #expect(try encoder.encode(full).count == 1_800)
        #expect(try encoder.encode(over).count == 1_801)
        for codec in [AxolotyPayloadCodec(profile: .coaty3JSON), .init(profile: .axoloty1CBOR)] {
            for (input, expected) in [(full, full), (over, without)] {
                let result = try await provider(node: { input }).handle(
                    operation: DiagnosticsProvider.nodeOperation,
                    parameters: encoded(["protocolMajor": GnosticProtocol.currentMajor]), codec: codec
                )
                guard case let .success(value, _) = result else {
                    Issue.record("expected a complete legacy response")
                    return
                }
                #expect(value.utf8.count <= 1_800)
                #expect(try codec.encodeReturn(result: value).count <= 2_048)
                #expect(try JSONDecoder().decode(NodeDiagnostics.self, from: Data(value.utf8)) == expected)
            }
        }
        let oversized = snapshot(available + 100, label: label)
        let failure = try await provider(node: { oversized }).handle(
            operation: DiagnosticsProvider.nodeOperation, parameters: encoded(["protocolMajor": GnosticProtocol.currentMajor])
        )
        expectDiagnosticsFailure(failure, code: 413, reason: "diagnosticsResultTooLarge")
    }

    @Test("A label cannot displace a one-item page, including a continuation", arguments: [false, true])
    func singletonLabelBudget(largeFirst: Bool) async throws {
        let sample = nodeSnapshot()
        let large = String(repeating: "\u{1}", count: 200)
        let label = String(repeating: "x", count: 64)
        let titles = largeFirst ? [large, "other"] : ["other", large, "last"]
        let rows = titles.enumerated().map { index, title in
            DiagnosticsTimelineSummary(id: [nodeID, timelineID, workspaceID][index], title: title, runtimeInstanceID: runtimeInstanceID)
        }
        for codec in [AxolotyPayloadCodec(profile: .coaty3JSON), .init(profile: .axoloty1CBOR)] {
            for configured in [nil, label] {
                let snapshot = NodeDiagnostics(
                    nodeID: nodeID, label: configured, runtimeInstances: [], timelines: rows, workspaces: [],
                    turns: sample.turns, observer: sample.observer
                )
                let handler = provider(node: { snapshot })
                var cursor: String?
                var pages: [NodeDiagnostics] = []
                repeat {
                    let result = try await handler.handle(
                        operation: DiagnosticsProvider.nodeOperation,
                        parameters: encoded(DiagnosticsPageRequest(id: nil, cursor: cursor)), codec: codec
                    )
                    guard case let .success(value, _) = result else {
                        Issue.record("A previously readable Timeline no longer fits. Label set: \(configured != nil)")
                        break
                    }
                    #expect(value.utf8.count <= 1_800)
                    #expect(try codec.encodeReturn(result: value).count <= 2_048)
                    let data = Data(value.utf8)
                    let page = try JSONDecoder().decode(DiagnosticsPage<NodeDiagnostics>.self, from: data)
                    let previous = try JSONDecoder().decode(DiagnosticsPage<PreviousNode>.self, from: data)
                    #expect(previous.snapshot?.timelines == page.snapshot?.timelines)
                    pages.append(try #require(page.snapshot))
                    cursor = page.nextCursor
                } while cursor != nil && pages.count < rows.count
                try #require(pages.count == rows.count)
                let first = try #require(pages.first)
                let combined = NodeDiagnostics.combine(pages: pages, first: first)
                #expect(combined.timelines == rows)
                #expect(combined.label == (largeFirst ? nil : configured))
                #expect(pages.allSatisfy { $0.continues(first) })
            }
        }
    }

    @Test("Cancellation during a labelled legacy Node read prevents a successful reply")
    func cancelledLabelRead() async throws {
        let sample = nodeSnapshot(label: "studio")
        let handler = provider(node: {
            withUnsafeCurrentTask { $0?.cancel() }
            return sample
        })
        let parameters = encoded(["protocolMajor": GnosticProtocol.currentMajor])
        let task = Task {
            try await handler.handle(operation: DiagnosticsProvider.nodeOperation, parameters: parameters)
        }
        await #expect(throws: CancellationError.self) { _ = try await task.value }
    }

    @Test("node diagnostics encode a payload-free snapshot")
    func nodeDiagnosticsEncodePayloadFreeSnapshot() async throws {
        let snapshot = nodeSnapshot()
        let result = try await provider(node: { snapshot })
            .handle(operation: DiagnosticsProvider.nodeOperation, parameters: encoded(["protocolMajor": GnosticProtocol.currentMajor]))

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

    @Test("Runtime instance and Timeline diagnostics resolve their target")
    func targetDiagnosticsResolveTarget() async throws {
        let runtimeInstance = RuntimeInstanceDiagnostics(
            runtimeInstance: DiagnosticsRuntimeInstanceSummary(
                id: runtimeInstanceID,
                name: "Runtime instance",
                health: .healthy,
                quarantined: false
            ),
            description: "Test Runtime instance",
            timelines: []
        )
        let timeline = TimelineDiagnostics(
            timeline: DiagnosticsTimelineSummary(id: timelineID, title: "Timeline", runtimeInstanceID: runtimeInstanceID),
            workspaces: []
        )
        let handler = provider(
            runtimeInstance: { id in
                #expect(id == runtimeInstanceID)
                return runtimeInstance
            },
            timeline: { id in
                #expect(id == timelineID)
                return timeline
            }
        )

        let runtimeInstanceResult = try await handler.handle(
            operation: DiagnosticsProvider.runtimeInstanceOperation,
            parameters: encoded(DiagnosticsTargetRequest(id: runtimeInstanceID))
        )
        guard case let .success(runtimeInstancePayload, _) = runtimeInstanceResult else {
            Issue.record("expected Runtime instance success, got \(runtimeInstanceResult)")
            return
        }
        let decodedRuntimeInstance = try JSONDecoder().decode(RuntimeInstanceDiagnostics.self, from: Data(runtimeInstancePayload.utf8))
        #expect(decodedRuntimeInstance == runtimeInstance)
        #expect(!runtimeInstancePayload.contains("capabilities"))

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
            timeline: DiagnosticsTimelineSummary(id: timelineID, title: "Timeline", runtimeInstanceID: runtimeInstanceID),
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
                runtimeInstanceID: runtimeInstanceID
            )
        }.sorted { $0.id.uuidString < $1.id.uuidString }
        let snapshot = NodeDiagnostics(
            nodeID: sample.nodeID, label: String(repeating: "\"", count: 32), runtimeInstances: sample.runtimeInstances,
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
        #expect(page.snapshot?.label == snapshot.label)
        #expect(value.utf8.count <= 1_800)
        #expect(try codec.encodeReturn(result: value).count <= 2_048)

        let operations = [
            (restarted, DiagnosticsProvider.nodeOperation, DiagnosticsPageRequest(id: nil, cursor: cursor)),
            (handler, DiagnosticsProvider.runtimeInstanceOperation, DiagnosticsPageRequest(id: runtimeInstanceID, cursor: cursor)),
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
            parameters: encoded(DiagnosticsPageRequest(id: runtimeInstanceID, cursor: nil))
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

        await source.update(NodeDiagnostics(
            nodeID: snapshot.nodeID, runtimeInstances: snapshot.runtimeInstances, timelines: timelines,
            workspaces: snapshot.workspaces, turns: snapshot.turns, observer: snapshot.observer
        ))
        let removedLabel = try await handler.handle(
            operation: DiagnosticsProvider.nodeOperation,
            parameters: encoded(DiagnosticsPageRequest(id: nil, cursor: cursor))
        )
        expectDiagnosticsFailure(removedLabel, code: 409, reason: "staleDiagnosticsCursor")

        var changedTimelines = timelines
        changedTimelines[0] = DiagnosticsTimelineSummary(
            id: timelines[0].id, title: "Changed title", runtimeInstanceID: runtimeInstanceID
        )
        await source.update(NodeDiagnostics(
            nodeID: snapshot.nodeID, label: snapshot.label, runtimeInstances: snapshot.runtimeInstances, timelines: changedTimelines,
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
                id: runtimeInstanceID, name: String(repeating: "\u{0001}", count: 256),
                health: .healthy, quarantined: false
            ),
            description: String(repeating: "\u{0001}", count: 256),
            timelines: []
        )
        let handler = provider(runtimeInstance: { _ in snapshot })
        for params in [
            encoded(DiagnosticsTargetRequest(id: runtimeInstanceID)),
            encoded(DiagnosticsPageRequest(id: runtimeInstanceID, cursor: nil)),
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
        let result = try await provider(runtimeInstance: { _ in throw NodeRuntimeError.unknownRuntimeInstance(missing) })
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
