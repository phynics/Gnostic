// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import GnosticACPRuntime
import GnosticACPWire
import GnosticRuntimeConformance
@_spi(RuntimeHost) import GnosticCore
@testable import GnosticCore
import GnosticProtocol
import Testing
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

@Suite("ACP Ascendant backend", .serialized)
struct ACPAscendantBackendTests {
    actor RecordingPermissionService: AscendantBackendPermissionService {
        let decision: AscendantPermissionDecision
        private(set) var requests: [BackendPermissionRequest] = []

        init(decision: AscendantPermissionDecision) {
            self.decision = decision
        }

        func requestApproval(for request: BackendPermissionRequest) async -> AscendantPermissionDecision {
            requests.append(request)
            return decision
        }
    }

    @MainActor
    final class GatewayWorkspaceService: AscendantBackendWorkspaceService {
        var workspaceReference: BackendWorkspaceReference
        private(set) var invocations: [BackendWorkspaceInvocation] = []

        init(workspaceReference: BackendWorkspaceReference) {
            self.workspaceReference = workspaceReference
        }

        func reference(id: UUID) async -> BackendWorkspaceReference? {
            id == workspaceReference.id ? workspaceReference : nil
        }

        func invoke(_ invocation: BackendWorkspaceInvocation) async throws -> BackendWorkspaceResult {
            invocations.append(invocation)
            return .success("workspace result")
        }
    }

    private actor BackendFactoryCount {
        private(set) var value = 0

        func increment() { value += 1 }
    }

    @MainActor
    func backend(
        settings: [String: ManifestJSONValue] = ["command": .string("opencode")],
        secrets: [String: ManifestJSONValue] = [:],
        timelines: [NodeManifest.Timeline] = [],
        ascendantID: UUID = UUID(),
        permission: any AscendantBackendPermissionService = AscendantBackendServices.empty.permission,
        workspace: (any AscendantBackendWorkspaceService)? = nil,
        optionalCapabilities: [any AscendantBackendOptionalCapability] = [],
        protocolTimeoutSeconds: TimeInterval = 30,
        promptTimeoutSeconds: TimeInterval = 60 * 60,
        cancellationSettleSeconds: TimeInterval = ACPAscendantBackend.defaultCancellationSettleSeconds
    ) throws -> ACPAscendantBackend {
        let ascendant = NodeManifest.Ascendant(
            id: ascendantID,
            name: "External agent",
            defaultTimelineID: timelines.first?.id ?? UUID(),
            backend: .init(kind: ACPAscendantBackend.kind, settings: settings, secrets: secrets)
        )
        return try ACPAscendantBackend(
            ascendant: ascendant,
            configuration: ascendant.backend,
            services: AscendantBackendServices(
                workspace: workspace,
                permission: permission,
                optionalCapabilities: optionalCapabilities
            ),
            timelines: timelines,
            protocolTimeoutSeconds: protocolTimeoutSeconds,
            promptTimeoutSeconds: promptTimeoutSeconds,
            cancellationSettleSeconds: cancellationSettleSeconds
        )
    }

    @Test("raw ACP updates preserve unknown kinds and _meta in the Timeline journal")
    @MainActor
    func rawACPUpdatesReachTimelineJournal() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let runtimeID = UUID()
        let nodeID = UUID()
        let configuration = AscendantBackendConfiguration(
            kind: ACPAscendantBackend.kind,
            settings: try fixtureSettings(stateHome: stateHome.url)
        )
        let manifest = NodeManifest(
            broker: .init(host: "127.0.0.1", port: 1883, namespace: "acp-raw-journal-\(UUID().uuidString.lowercased())"),
            node: .init(id: nodeID),
            ascendants: [.init(id: runtimeID, name: "Journal fixture", defaultTimelineID: timelineID, backend: configuration)],
            timelines: [.init(id: timelineID, title: "Journaled ACP", operatingAscendantID: runtimeID)]
        )
        var adapters = NodeRuntimeAdapters.default
        adapters.ascendants.registerBackend(
            kind: ACPAscendantBackend.kind,
            settings: ACPAscendantBackend.settingsSchema
        ) { ascendant, backendConfiguration, services, timelines in
            try ACPAscendantBackend(
                ascendant: ascendant,
                configuration: backendConfiguration,
                services: services,
                timelines: timelines
            )
        }
        let journalDirectory = stateHome.url.appendingPathComponent("timeline-journals", isDirectory: true)
        let runtime = try await NodeRuntime(
            plan: manifest.compileLaunchPlan(),
            adapters: adapters,
            timelineJournalDirectory: journalDirectory
        )
        try await runtime.start()
        defer { Task { @MainActor in await runtime.shutdown() } }

        _ = try await runtime.turn(.init(
            message: "[fixture:unknown-update]",
            timelineID: timelineID,
            clientTurnID: "raw-acp"
        ))
        await runtime.shutdown()

        let nodeJournalDirectory = journalDirectory.appendingPathComponent(nodeID.uuidString.lowercased(), isDirectory: true)
        let fileURL = TimelineJournalStore.fileURL(for: timelineID, in: nodeJournalDirectory)
        let records = try AppendOnlyEventLog<TimelineJournalRecord>(fileURL: fileURL)
            .scan()
            .records
            .map(\.payload)
        #expect(records.contains { record in
            if case let .timelineCreated(title, runtimeInstanceID, _) = record.payload {
                return title == "Journaled ACP" && runtimeInstanceID == runtimeID
            }
            return false
        })
        #expect(records.contains { record in
            if case let .turnAdmitted(clientTurnID, _, _, _, _) = record.payload {
                return clientTurnID == "raw-acp"
            }
            return false
        })
        #expect(records.contains { record in
            if case let .sessionTransition(_, recordedRuntimeID, state, projectKind, cwd, _, _) = record.payload {
                return recordedRuntimeID == runtimeID && state == .live && projectKind != nil && !cwd.isEmpty
            }
            return false
        })
        let rawUpdate = try #require(records.first { record in
            if case let .acpUpdate(_, update) = record.payload {
                return update.clientTurnID == "raw-acp" && update.update?.updateKind == "vendor_future_update"
            }
            return false
        })
        guard case let .acpUpdate(_, turnUpdate) = rawUpdate.payload,
              case let .other(kind, fields)? = turnUpdate.update else {
            Issue.record("Expected the unknown ACP update to remain a raw extensible update")
            return
        }
        #expect(kind == "vendor_future_update")
        #expect(fields["_meta"] == .object(["trace_id": .string("fixture-raw-meta")]))
        #expect(fields["extension"] == .object(["phase": .string("fixture")]))
    }

    /// Runs one fixture Turn on a fresh journaled Node and returns its Timeline journal file.
    @MainActor
    private func journalAfterFixtureTurn(
        message: String,
        stateHome: URL,
        rawFramesFile: URL? = nil
    ) async throws -> (fileURL: URL, timelineID: UUID) {
        let journals = try await journalsAfterFixtureTurns(
            timelineCount: 1,
            turns: [(timeline: 0, message: message)],
            stateHome: stateHome,
            rawFramesFile: rawFramesFile
        )
        return journals[0]
    }

    /// Runs fixture Turns, in order, on a fresh journaled Node whose Timelines share one Runtime
    /// process, and returns each Timeline's journal file. A Turn that throws fails the test.
    @MainActor
    private func journalsAfterFixtureTurns(
        timelineCount: Int,
        turns: [(timeline: Int, message: String)],
        stateHome: URL,
        rawFramesFile: URL? = nil,
        adjacentRawFrame: String? = nil,
        adjacentRawFrameCount: Int = 1
    ) async throws -> [(fileURL: URL, timelineID: UUID)] {
        let timelineIDs = (0..<timelineCount).map { _ in UUID() }
        let runtimeID = UUID()
        let nodeID = UUID()
        let manifest = NodeManifest(
            broker: .init(host: "127.0.0.1", port: 1883, namespace: "acp-as-received-\(UUID().uuidString.lowercased())"),
            node: .init(id: nodeID),
            ascendants: [.init(
                id: runtimeID,
                name: "As-received fixture",
                defaultTimelineID: timelineIDs[0],
                backend: .init(
                    kind: ACPAscendantBackend.kind,
                    settings: try fixtureSettings(
                        stateHome: stateHome, rawFramesFile: rawFramesFile, adjacentRawFrame: adjacentRawFrame,
                        adjacentRawFrameCount: adjacentRawFrameCount
                    )
                )
            )],
            timelines: timelineIDs.enumerated().map { index, id in
                .init(id: id, title: "As received \(index)", operatingAscendantID: runtimeID)
            }
        )
        var adapters = NodeRuntimeAdapters.default
        adapters.ascendants.registerBackend(
            kind: ACPAscendantBackend.kind,
            settings: ACPAscendantBackend.settingsSchema
        ) { ascendant, backendConfiguration, services, timelines in
            try ACPAscendantBackend(
                ascendant: ascendant,
                configuration: backendConfiguration,
                services: services,
                timelines: timelines
            )
        }
        let journalDirectory = stateHome.appendingPathComponent("timeline-journals", isDirectory: true)
        let runtime = try await NodeRuntime(
            plan: manifest.compileLaunchPlan(),
            adapters: adapters,
            timelineJournalDirectory: journalDirectory
        )
        try await runtime.start()
        defer { Task { @MainActor in await runtime.shutdown() } }
        for (index, turn) in turns.enumerated() {
            _ = try await runtime.turn(.init(
                message: turn.message,
                timelineID: timelineIDs[turn.timeline],
                clientTurnID: "as-received-\(index)"
            ))
        }
        await runtime.shutdown()
        let nodeJournalDirectory = journalDirectory.appendingPathComponent(nodeID.uuidString.lowercased(), isDirectory: true)
        return timelineIDs.map { (TimelineJournalStore.fileURL(for: $0, in: nodeJournalDirectory), $0) }
    }

    /// Every record payload of the journal as JSON, read from the bytes on disk.
    private func payloadsOnDisk(_ fileURL: URL) throws -> [[String: Any]] {
        try String(contentsOf: fileURL, encoding: .utf8).split(separator: "\n").map { frame in
            let json = frame.split(separator: " ", maxSplits: 2)[2]
            let record = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
            return try #require(record["payload"] as? [String: Any])
        }
    }

    /// Every record payload of a reopened journal, re-encoded as JSON.
    private func payloadsAfterRestart(_ fileURL: URL, timelineID: UUID) async throws -> [[String: Any]] {
        let reopened = try TimelineJournal(fileURL: fileURL, timelineID: timelineID)
        return try await reopened.replay().map { record in
            let data = try JSONEncoder().encode(record.payload)
            return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
    }

    /// The stored `update` value of each ACP update payload: a string holding the received frame.
    private func storedUpdates(_ payloads: [[String: Any]]) -> [Any] {
        payloads.compactMap { payload in
            if let turn = (payload["acpUpdate"] as? [String: Any])?["update"] as? [String: Any] {
                return turn["update"]
            }
            return (payload["rawACPUpdate"] as? [String: Any])?["update"]
        }
    }

    /// The `params.update` object of a stored received frame.
    private func updateObject(ofStored stored: Any) -> [String: Any]? {
        guard let frame = stored as? String,
              let message = try? JSONSerialization.jsonObject(with: Data(frame.utf8)) as? [String: Any],
              let params = message["params"] as? [String: Any] else { return nil }
        return params["update"] as? [String: Any]
    }

    @Test("known ACP update kinds reach the Timeline journal exactly as received, and survive a restart")
    @MainActor
    func knownKindsAreJournaledAsReceived() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        // The misfit update must not fail the Turn.
        let (fileURL, timelineID) = try await journalAfterFixtureTurn(
            message: "[fixture:as-received] [fixture:unknown-update]",
            stateHome: stateHome.url
        )

        let expectedState: [String: Any] = [
            "sessionUpdate": "state_update", "state": "running", "vendorProgress": ["percent": 40],
        ]
        let expectedChunk: [String: Any] = [
            "sessionUpdate": "agent_message_chunk",
            "messageId": "fixture-as-received",
            "content": ["type": "text", "text": "as received"],
            "vendorTrace": ["a", ["b": 2]],
            "_meta": ["trace_id": "fixture-known-meta"],
        ]
        let expectedMisfit: [String: Any] = [
            "sessionUpdate": "agent_message_chunk",
            "messageId": 7,
            "content": ["type": "text", "text": "misfit"],
            "vendorMisfit": true,
        ]
        let expectedUnknown: [String: Any] = [
            "sessionUpdate": "vendor_future_update",
            "extension": ["phase": "fixture"],
            "_meta": ["trace_id": "fixture-raw-meta"],
        ]

        /// Sorted-key JSON text, so two values compare by what they serialize to.
        func canonical(_ object: [String: Any]) throws -> String {
            String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
        }
        func check(_ payloads: [[String: Any]], _ label: String) throws {
            let journaled = try storedUpdates(payloads).compactMap(updateObject(ofStored:)).map(canonical)
            for (name, expected) in [
                ("state_update with an extra field", expectedState),
                ("agent_message_chunk with extra fields", expectedChunk),
                ("agent_message_chunk that does not fit its type", expectedMisfit),
                ("unknown kind with _meta", expectedUnknown),
            ] {
                #expect(
                    try journaled.contains(canonical(expected)),
                    "\(label): \(name) was not journaled exactly as received"
                )
            }
        }
        try check(try payloadsOnDisk(fileURL), "on disk")
        try check(try await payloadsAfterRestart(fileURL, timelineID: timelineID), "after restart")
    }

    @Test("the journal stores each received frame byte for byte, even when it cannot be re-encoded or typed")
    @MainActor
    func receivedFramesAreJournaledVerbatim() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        // The transport decodes no frame nested deeper than 128 levels. This one is exactly at the
        // bound: the frame object, `params`, `update`, and 125 arrays.
        let nesting = 125
        let envelope = { (update: String) in
            #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"__SESSION__","update":\#(update)}}"#
        }
        let frames: [(name: String, line: String)] = [
            ("nested arrays at the nesting bound", envelope(
                #"{"sessionUpdate":"state_update","state":"running","deep":"#
                    + String(repeating: "[", count: nesting) + String(repeating: "]", count: nesting) + "}"
            )),
            ("number text, duplicate keys, key order, spacing", envelope(
                #"{ "sessionUpdate":"state_update", "state":"running", "big":18446744073709551617, "#
                    + #""one":1.0, "negzero":-0.0, "dup":1, "dup":2, "z":1, "a":2 }"#
            )),
            ("an update that is not an object", envelope(#""not-an-object""#)),
            ("an update without sessionUpdate", envelope(#"{"state":"running","marker":"missing-kind"}"#)),
        ]
        // Without a usable sessionId the frame cannot belong to a Timeline.
        let orphans = [
            #"{"jsonrpc":"2.0","method":"session/update","params":{"update":{"sessionUpdate":"vendor_orphan","marker":"no-session"}}}"#,
            #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"","update":{"sessionUpdate":"vendor_orphan","marker":"empty-session"}}}"#,
        ]
        let rawFramesFile = stateHome.url.appendingPathComponent("raw-frames.txt")
        try Data((frames.map(\.line) + orphans).joined(separator: "\n").utf8).write(to: rawFramesFile)

        // The orphans and the unusable frames must not fail the transport or the Turn.
        let (fileURL, timelineID) = try await journalAfterFixtureTurn(
            message: "[fixture:raw-frames]",
            stateHome: stateHome.url,
            rawFramesFile: rawFramesFile
        )

        func check(_ payloads: [[String: Any]], _ label: String) throws {
            let sessionIDs = payloads.compactMap {
                ($0["sessionTransition"] as? [String: Any])?["sessionID"] as? String
            }
            let sessionID = try #require(sessionIDs.first)
            let stored = storedUpdates(payloads).compactMap { $0 as? String }
            for (name, line) in frames {
                #expect(
                    stored.contains(line.replacingOccurrences(of: "__SESSION__", with: sessionID)),
                    "\(label): \(name) was not journaled as the received text"
                )
            }
        }
        try check(try payloadsOnDisk(fileURL), "on disk")
        try check(try await payloadsAfterRestart(fileURL, timelineID: timelineID), "after restart")
        let journalText = try String(contentsOf: fileURL, encoding: .utf8)
        #expect(!journalText.contains("no-session"), "a frame without a sessionId was journaled")
        #expect(!journalText.contains("empty-session"), "a frame with an empty sessionId was journaled")
        let reopened = try TimelineJournal(fileURL: fileURL, timelineID: timelineID)
        #expect(await reopened.status() == .writable)
    }

    /// A `session/update` frame whose `update` nests arrays `depth` levels deep, with a marker to find in a journal.
    private static func deepFrame(depth: Int, marker: String) -> String {
        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"__SESSION__","update":{"sessionUpdate":"state_update","state":"running","marker":"\#(marker)","deep":"#
            + String(repeating: "[", count: depth) + String(repeating: "]", count: depth) + "}}}"
    }

    @Test("a frame nested past the bound is diagnosed and not journaled, and the transport and the Turn carry on")
    @MainActor
    func framesNestedPastTheBoundAreNotJournaled() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let marker = #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"__SESSION__","update":{"sessionUpdate":"vendor_after","marker":"after-deep-frames"}}}"#
        let lines = [
            Self.deepFrame(depth: 507, marker: "too-deep-507"),
            Self.deepFrame(depth: 100_000, marker: "too-deep-100000"),
            marker,
        ]
        let rawFramesFile = stateHome.url.appendingPathComponent("raw-frames.txt")
        try Data(lines.joined(separator: "\n").utf8).write(to: rawFramesFile)

        let (fileURL, timelineID) = try await journalAfterFixtureTurn(
            message: "[fixture:raw-frames]",
            stateHome: stateHome.url,
            rawFramesFile: rawFramesFile
        )

        let journalText = try String(contentsOf: fileURL, encoding: .utf8)
        #expect(!journalText.contains("too-deep-507"), "a frame nested 507 levels deep was journaled")
        #expect(!journalText.contains("too-deep-100000"), "a frame nested 100,000 levels deep was journaled")
        #expect(journalText.contains("after-deep-frames"), "the frame after the deep ones was not journaled")
        let reopened = try TimelineJournal(fileURL: fileURL, timelineID: timelineID)
        #expect(await reopened.status() == .writable)
    }

    /// Frames that name a Session which Gnostic did not create. A Runtime that starts a subagent
    /// sends typed ones for its child Session (#735).
    private static let framesForUnknownSession = [
        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"unknown-session","update":"bad"}}"#,
        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"unknown-session","update":{"marker":"unknown-no-kind"}}}"#,
        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"unknown-session","update":{"sessionUpdate":"state_update","state":"running"}}}"#,
        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"unknown-session","update":{"sessionUpdate":"state_update","state":"idle","stopReason":"end_turn"}}}"#,
    ]

    @Test("a frame that names an unknown Session leaves the connection and other Sessions working")
    @MainActor
    func frameForUnknownSessionKeepsTheConnection() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let lines = Self.framesForUnknownSession
        let rawFramesFile = stateHome.url.appendingPathComponent("raw-frames.txt")
        try Data(lines.joined(separator: "\n").utf8).write(to: rawFramesFile)

        // Timeline 1 has a live Session before the frames arrive, and must keep working after them.
        let journals = try await journalsAfterFixtureTurns(
            timelineCount: 2,
            turns: [(1, "first"), (0, "[fixture:raw-frames]"), (1, "second"), (0, "third")],
            stateHome: stateHome.url,
            rawFramesFile: rawFramesFile
        )
        for journal in journals {
            let text = try String(contentsOf: journal.fileURL, encoding: .utf8)
            #expect(!text.contains("unknown-session") && !text.contains("unknown-no-kind"), "a frame for an unknown Session was journaled")
        }
        let completions = try payloadsOnDisk(journals[1].fileURL).filter { $0["turnCompleted"] != nil }
        #expect(completions.count == 2, "Timeline 1 completed \(completions.count) of its 2 Turns.")
    }

    /// The last case has more frames than Gnostic keeps while it creates a Session.
    @Test("frames that name an unknown Session while a Session is being created are dropped", arguments: zip(
        [framesForUnknownSession[0], framesForUnknownSession[2], framesForUnknownSession[2]], [1, 1, 1_100]
    ))
    @MainActor
    func framesForUnknownSessionDuringCreationAreDropped(frame: String, count: Int) async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let journals = try await journalsAfterFixtureTurns(
            timelineCount: 2,
            turns: [(0, "first"), (1, "second"), (0, "third")],
            stateHome: stateHome.url,
            adjacentRawFrame: frame,
            adjacentRawFrameCount: count
        )
        for journal in journals {
            let text = try String(contentsOf: journal.fileURL, encoding: .utf8)
            #expect(!text.contains("unknown-session"), "a frame for an unknown Session was journaled")
        }
        let completions = try payloadsOnDisk(journals[0].fileURL).filter { $0["turnCompleted"] != nil }
        #expect(completions.count == 2)
    }

    @Test("the journal keeps the bytes of a received frame: a leading byte order mark, a trailing carriage return, non-ASCII text")
    @MainActor
    func receivedFramesKeepTheirBytes() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        func frame(_ text: String) -> String {
            #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"__SESSION__","update":{"sessionUpdate":"vendor_text","text":"\#(text)"}}}"#
        }
        let lines = [
            "\u{FEFF}" + frame("bom") + "\r",
            frame("carriage return") + "\r",
            frame("precomposed \u{E9} \u{65E5}\u{672C} \u{1F600}"),
            frame("decomposed e\u{301} \u{65E5}\u{672C} \u{1F600}"),
        ]
        let rawFramesFile = stateHome.url.appendingPathComponent("raw-frames.txt")
        try Data(lines.joined(separator: "\n").utf8).write(to: rawFramesFile)

        let (fileURL, timelineID) = try await journalAfterFixtureTurn(
            message: "[fixture:raw-frames]",
            stateHome: stateHome.url,
            rawFramesFile: rawFramesFile
        )

        let reopened = try TimelineJournal(fileURL: fileURL, timelineID: timelineID)
        var sessionID: String?
        var stored: [[UInt8]] = []
        for record in try await reopened.replay() {
            switch record.payload {
            case let .sessionTransition(id, _, _, _, _, _, _): sessionID = sessionID ?? id
            case let .acpUpdate(_, update): stored.append(Array((update.receivedUpdate.frame ?? "").utf8))
            case let .rawACPUpdate(_, _, update): stored.append(Array((update.frame ?? "").utf8))
            default: break
            }
        }
        let session = try #require(sessionID)
        for line in lines {
            let expected = Array(line.replacingOccurrences(of: "__SESSION__", with: session).utf8)
            #expect(stored.contains(expected), "The journal lost bytes of: \(Array(expected.prefix(8)))…")
        }
    }

    @Test("runtime Timeline genesis is journaled before its ACP Session")
    @MainActor
    func runtimeTimelineGenesisPrecedesSession() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let nodeID = UUID()
        let runtimeID = UUID()
        let configuredTimelineID = UUID()
        let manifest = NodeManifest(
            broker: .init(host: "127.0.0.1", port: 1883, namespace: "acp-genesis-order-\(UUID().uuidString.lowercased())"),
            node: .init(id: nodeID),
            ascendants: [.init(
                id: runtimeID,
                name: "Genesis fixture",
                defaultTimelineID: configuredTimelineID,
                backend: .init(
                    kind: ACPAscendantBackend.kind,
                    settings: try fixtureSettings(stateHome: stateHome.url)
                )
            )],
            timelines: [.init(
                id: configuredTimelineID,
                title: "Configured",
                operatingAscendantID: runtimeID
            )]
        )
        var adapters = NodeRuntimeAdapters.default
        adapters.ascendants.registerBackend(
            kind: ACPAscendantBackend.kind,
            settings: ACPAscendantBackend.settingsSchema
        ) { ascendant, configuration, services, timelines in
            try ACPAscendantBackend(
                ascendant: ascendant,
                configuration: configuration,
                services: services,
                timelines: timelines
            )
        }
        let journalDirectory = stateHome.url.appendingPathComponent("timeline-journals", isDirectory: true)
        let runtime = try await NodeRuntime(
            plan: manifest.compileLaunchPlan(),
            adapters: adapters,
            timelineJournalDirectory: journalDirectory
        )
        try await runtime.start()
        defer { Task { @MainActor in await runtime.shutdown() } }

        let created = try await runtime.createTimeline(title: "Created", ascendantID: runtimeID)
        _ = try await runtime.turn(.init(
            message: "first Turn",
            timelineID: created.timelineID,
            clientTurnID: "first-runtime-turn"
        ))
        await runtime.shutdown()

        let nodeJournalDirectory = journalDirectory.appendingPathComponent(nodeID.uuidString.lowercased(), isDirectory: true)
        let fileURL = TimelineJournalStore.fileURL(for: created.timelineID, in: nodeJournalDirectory)
        let payloads = try AppendOnlyEventLog<TimelineJournalRecord>(fileURL: fileURL)
            .scan()
            .records
            .map(\.payload.payload)
        let genesisIndex = try #require(payloads.firstIndex { if case .timelineCreated = $0 { return true }; return false })
        let sessionIndex = try #require(payloads.firstIndex { if case .sessionTransition = $0 { return true }; return false })
        #expect(genesisIndex < sessionIndex)
    }

    @Test("journaled Timeline identity survives when the ACP Runtime no longer lists its Session")
    @MainActor
    func journalRestoresTimelineWithoutRuntimeSession() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let nodeID = UUID()
        let runtimeID = UUID()
        let configuredTimelineID = UUID()
        let manifest = NodeManifest(
            broker: .init(host: "127.0.0.1", port: 1883, namespace: "acp-timeline-recovery-\(UUID().uuidString.lowercased())"),
            node: .init(id: nodeID),
            ascendants: [.init(
                id: runtimeID,
                name: "Recovery fixture",
                defaultTimelineID: configuredTimelineID,
                backend: .init(
                    kind: ACPAscendantBackend.kind,
                    settings: try fixtureSettings(stateHome: stateHome.url)
                )
            )],
            timelines: [.init(
                id: configuredTimelineID,
                title: "Configured",
                operatingAscendantID: runtimeID
            )]
        )
        var adapters = NodeRuntimeAdapters.default
        adapters.ascendants.registerBackend(
            kind: ACPAscendantBackend.kind,
            settings: ACPAscendantBackend.settingsSchema
        ) { ascendant, configuration, services, timelines in
            try ACPAscendantBackend(
                ascendant: ascendant,
                configuration: configuration,
                services: services,
                timelines: timelines
            )
        }
        let journalDirectory = stateHome.url.appendingPathComponent("timeline-journals", isDirectory: true)
        let firstRuntime = try await NodeRuntime(
            plan: manifest.compileLaunchPlan(),
            adapters: adapters,
            timelineJournalDirectory: journalDirectory
        )
        try await firstRuntime.start()
        defer { Task { @MainActor in await firstRuntime.shutdown() } }

        let created = try await firstRuntime.createTimeline(title: "Runtime Timeline", ascendantID: runtimeID)
        _ = try await firstRuntime.turn(.init(
            message: "persist a Runtime Session",
            timelineID: created.timelineID,
            clientTurnID: "runtime-session"
        ))
        await firstRuntime.shutdown()

        try FileManager.default.removeItem(at: stateHome.url.appendingPathComponent("agent-sessions.json"))
        let restartedRuntime = try await NodeRuntime(
            plan: manifest.compileLaunchPlan(),
            adapters: adapters,
            timelineJournalDirectory: journalDirectory
        )
        defer { Task { @MainActor in await restartedRuntime.shutdown() } }

        try await restartedRuntime.start()
        let snapshot = await restartedRuntime.snapshot()
        #expect(snapshot.timelineIDs.contains(configuredTimelineID))
        #expect(snapshot.timelineIDs.contains(created.timelineID))
        #expect(await restartedRuntime.timeline(id: created.timelineID)?.title == "Runtime Timeline")
        await restartedRuntime.shutdown()
    }

    @Test("configuration maps command, JSON args/env, cwd, and display name to a launch spec")
    @MainActor
    func configurationBuildsLaunchSpec() throws {
        let backend = try backend(settings: [
            "command": .string("opencode"),
            "args": .string("[\"acp\",\"--verbose\"]"),
            "cwd": .string("/workspace/project"),
            "env": .string("{\"MODE\":\"safe\",\"TOKEN_HINT\":\"not-secret\"}"),
            "displayName": .string("OpenCode"),
        ])

        #expect(backend.launchSpec.command == "opencode")
        #expect(backend.launchSpec.arguments == ["acp", "--verbose"])
        #expect(backend.launchSpec.workingDirectory == "/workspace/project")
        #expect(backend.launchSpec.environment == ["MODE": "safe", "TOKEN_HINT": "not-secret"])
        #expect(backend.launchSpec.displayName == "OpenCode")
    }

    @Test("ACP initialize retains unknown capability fields verbatim")
    func initializeCapabilitiesPreserveUnknownFields() throws {
        let source = #"{"protocolVersion":2,"info":{"name":"future-agent","version":"1"},"capabilities":{"session":{"mcp":{"http":{},"futureTransport":{"mode":"safe"}},"futureSession":{"enabled":true}},"futureCapability":{"values":[1,"two",true]}}}"#
        let response = try JSONDecoder().decode(ACPInitializeResponse.self, from: Data(source.utf8))
        let originalValue = try JSONDecoder().decode(ACPValue.self, from: Data(source.utf8))

        #expect(response.rawCapabilities == originalValue["capabilities"]?.objectValue)
    }

    @Test("Runtime refuses an ACP initialize response that negotiates another version")
    @MainActor
    func initializeRejectsNonV2ProtocolVersion() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let backend = try backend(
            settings: fixtureSettings(
                stateHome: stateHome.url,
                initializeProtocolVersion: ACPv2Protocol.protocolVersion - 1
            ),
            timelines: [.init(id: timelineID, title: "Wrong protocol version")]
        )

        do {
            _ = try await backend.operatedTimelines()
            Issue.record("The ACP Runtime with a mismatched protocol version was accepted.")
        } catch let AscendantBackendError.lifecycleUnusable(failure) {
            #expect(failure.code == "acpProtocolVersionMismatch")
            #expect(failure.message.contains(String(ACPv2Protocol.protocolVersion)))
        }
        await backend.shutdown()
    }

    @Test("Runtime identity excludes environment values but includes configured names")
    @MainActor
    func launchFingerprintUsesEnvironmentNamesOnly() throws {
        let first = try backend(settings: [
            "command": .string("/usr/bin/node"),
            "args": .string("[\"agent.mjs\"]"),
            "env.API_TOKEN": .string("first-secret"),
        ])
        let sameConfiguration = try backend(settings: [
            "command": .string("/usr/bin/node"),
            "args": .string("[\"agent.mjs\"]"),
            "env.API_TOKEN": .string("second-secret"),
        ])
        let differentEnvironmentNames = try backend(settings: [
            "command": .string("/usr/bin/node"),
            "args": .string("[\"agent.mjs\"]"),
            "env.OTHER_TOKEN": .string("first-secret"),
        ])
        let differentCommand = try backend(settings: [
            "command": .string("/usr/bin/python3"),
            "args": .string("[\"agent.mjs\"]"),
            "env.API_TOKEN": .string("first-secret"),
        ])
        let differentArguments = try backend(settings: [
            "command": .string("/usr/bin/node"),
            "args": .string("[\"agent.mjs\",\"--alternate\"]"),
            "env.API_TOKEN": .string("first-secret"),
        ])

        #expect(first.launchSpec.launchFingerprint == sameConfiguration.launchSpec.launchFingerprint)
        #expect(first.launchSpec.launchFingerprint != differentEnvironmentNames.launchSpec.launchFingerprint)
        #expect(first.launchSpec.launchFingerprint != differentCommand.launchSpec.launchFingerprint)
        #expect(first.launchSpec.launchFingerprint != differentArguments.launchSpec.launchFingerprint)
        #expect(!first.launchSpec.launchFingerprint.contains("first-secret"))
        #expect(!first.launchSpec.launchFingerprint.contains("API_TOKEN"))
    }

    @Test("Runtime instance snapshot reports initialized metadata and raw capabilities")
    @MainActor
    func runtimeInstanceSnapshotReportsInitializeMetadata() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let backend = try backend(
            settings: fixtureSettings(
                stateHome: stateHome.url,
                initializeExtraCapabilities: #"{"futureCapability":{"values":[1,"two"]},"session":{"futureSession":{"enabled":true}}}"#
            ),
            timelines: [.init(id: timelineID, title: "Runtime discovery")]
        )

        _ = try await backend.operatedTimelines()

        let instance = try #require(backend.runtimeInstanceObject)
        #expect(instance.runtimeInstanceID == backend.identity.id)
        #expect(instance.runtimeKind == "local-command")
        #expect(instance.runtimeVersion == "1")
        #expect(instance.launchFingerprint == backend.launchSpec.launchFingerprint)
        #expect(instance.rawCapabilities["futureCapability"] == .dictionary(["values": .array([.integer(1), .string("two")])]))
        guard case let .dictionary(session)? = instance.rawCapabilities["session"] else {
            Issue.record("The Runtime's session capabilities must reach the advertisement.")
            return
        }
        #expect(session["futureSession"] == .dictionary(["enabled": .boolean(true)]))
        let serialized = try JSONEncoder().encode(instance)
        let decoded = try JSONDecoder().decode(GnosticRuntimeInstanceObject.self, from: serialized)
        #expect(decoded.launchFingerprint == instance.launchFingerprint)
        #expect(decoded.rawCapabilities == instance.rawCapabilities)
        await backend.shutdown()
    }

    @Test("a failed permission journal write prevents Workspace tool invocation")
    @MainActor
    func gatewayPermissionJournalFailurePreventsInvocation() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let runtimeID = UUID()
        let workspaceID = UUID()
        let store = TimelineJournalStore(directoryURL: stateHome.url.appendingPathComponent("journals"))
        let journal = try await store.journal(for: timelineID)
        let updates = AscendantTurnUpdateStore(timelineJournals: store)
        let permission = AscendantPermissionCoordinator(updates: updates)
        let workspace = GatewayWorkspaceService(workspaceReference: BackendWorkspaceReference(
            id: workspaceID, uri: "workspace://journal-fault", status: .available,
            tools: [.init(id: "write", name: "Write", description: "Write", parametersSchema: .dictionary([:]), requiresPermission: true)]
        ))
        let registry = AscendantTimelineRegistry(
            ascendantID: runtimeID, privateTimelineID: timelineID,
            configured: [.init(id: timelineID, title: "Gateway", operatingAscendantID: runtimeID, attachments: [.local(workspaceID)])],
            remote: .init(ensure: { _, _ in }, rename: { _, _ in }, delete: { _ in })
        )
        let gateway = WorkspaceMCPGateway(
            timelineID: timelineID, timelineRegistry: registry, workspaceService: workspace,
            permissionService: permission, activeTurn: { _ in ("gateway-turn", "session") }
        )
        guard case let .http(_, endpoint, headers, _) = try gateway.start(),
              let url = URL(string: endpoint), let token = headers?.first(where: { $0.name == "Authorization" })?.value else {
            Issue.record("Missing gateway endpoint"); return
        }
        defer { await gateway.stop() }
        let tool = "workspace_\(workspaceID.uuidString.lowercased().replacingOccurrences(of: "-", with: ""))__write"
        let call = Task { try await mcpRequest(url: url, authorization: token, method: "tools/call", params: ["name": .string(tool)]) }
        for _ in 0..<100 {
            if (try? await updates.replay(timelineID: timelineID, clientTurnID: "gateway-turn").updates.contains {
                $0.permissionState?.status == "pending"
            }) == true { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let replay = try await updates.replay(timelineID: timelineID, clientTurnID: "gateway-turn")
        let correlation = try #require(replay.updates.compactMap(\.permissionState?.correlationID).first)
        let journalURL = await journal.fileURL
        try FileManager.default.removeItem(at: journalURL)
        try FileManager.default.createDirectory(at: journalURL, withIntermediateDirectories: false)
        #expect(!(await permission.respond(correlationID: correlation, timelineID: timelineID, clientTurnID: "gateway-turn", approved: true)))
        let response = try await call.value
        #expect(response.message?.error != nil)
        #expect(workspace.invocations.isEmpty)
        #expect(try await updates.replay(timelineID: timelineID, clientTurnID: "gateway-turn").updates.allSatisfy { $0.permissionState?.status != "selected" })
    }

    @Test("MCP gateway lists attached tools and rechecks status before each call")
    @MainActor
    func mcpGatewayRechecksStatusAtInvocation() async throws {
        let ascendantID = UUID()
        let timelineID = UUID()
        let workspaceID = UUID()
        let tool = BackendWorkspaceTool(
            id: "search",
            name: "Search",
            description: "Search workspace records",
            parametersSchema: .dictionary(["type": .string("object"), "properties": .dictionary(["query": .dictionary(["type": .string("string")])])]),
            requiresPermission: true
        )
        let workspaceService = GatewayWorkspaceService(workspaceReference: BackendWorkspaceReference(
            id: workspaceID,
            uri: "workspace://gateway-test",
            status: .available,
            tools: [tool]
        ))
        let timelineRegistry = AscendantTimelineRegistry(
            ascendantID: ascendantID,
            privateTimelineID: timelineID,
            configured: [.init(
                id: timelineID,
                title: "Gateway test",
                operatingAscendantID: ascendantID,
                attachments: [.local(workspaceID)]
            )],
            remote: .init(ensure: { _, _ in }, rename: { _, _ in }, delete: { _ in })
        )
        let permission = RecordingPermissionService(decision: .approved)
        let gateway = WorkspaceMCPGateway(
            timelineID: timelineID,
            timelineRegistry: timelineRegistry,
            workspaceService: workspaceService,
            permissionService: permission,
            activeTurn: { _ in ("turn-1", "session-1") }
        )
        guard case let .http(_, endpoint, headers, _ ) = try gateway.start(),
              let endpointURL = URL(string: endpoint),
              let token = headers?.first(where: { $0.name == "Authorization" })?.value else {
            Issue.record("The gateway must return an authenticated HTTP MCP endpoint.")
            return
        }
        defer { await gateway.stop() }

        let listResponse = try await mcpRequest(
            url: endpointURL,
            authorization: token,
            method: "tools/list",
            params: [:]
        )
        #expect(listResponse.response.statusCode == 200)
        guard case let .object(listResult)? = listResponse.message?.result,
              case let .array(listedTools)? = listResult["tools"],
              case let .object(listedTool)? = listedTools.first,
              case let .string(toolName)? = listedTool["name"] else {
            Issue.record("tools/list must return the attached Workspace tool.")
            return
        }

        let missingAuthorization = try await mcpRequest(
            url: endpointURL,
            authorization: nil,
            method: "tools/list",
            params: [:]
        )
        #expect(missingAuthorization.response.statusCode == 401)

        let unattachedWorkspaceID = UUID()
        let unattachedCall = try await mcpRequest(
            url: endpointURL,
            authorization: token,
            method: "tools/call",
            params: ["name": .string("workspace_\(unattachedWorkspaceID.uuidString.lowercased().replacingOccurrences(of: "-", with: ""))__search"), "arguments": .object([:])]
        )
        #expect(unattachedCall.message?.error?.code == -32003)
        #expect(workspaceService.invocations.isEmpty)

        let successfulCall = try await mcpRequest(
            url: endpointURL,
            authorization: token,
            method: "tools/call",
            params: ["name": .string(toolName), "arguments": .object(["query": .string("needle")])]
        )
        #expect(successfulCall.response.statusCode == 200)
        _ = try #require(successfulCall.message, "No reply arrived.")
        #expect(successfulCall.message?.error == nil)
        #expect(workspaceService.invocations == [BackendWorkspaceInvocation(
            timelineID: timelineID,
            permissionApproved: true,
            workspaceID: workspaceID,
            toolID: "search",
            arguments: ["query": .string("needle")]
        )])
        #expect(await permission.requests.count == 1)

        timelineRegistry.detachWorkspace(workspaceID, from: timelineID)
        let detachedCall = try await mcpRequest(
            url: endpointURL,
            authorization: token,
            method: "tools/call",
            params: ["name": .string(toolName), "arguments": .object([:])]
        )
        #expect(detachedCall.message?.error?.code == -32003)
        #expect(workspaceService.invocations.count == 1)
        try timelineRegistry.attachWorkspace(workspaceID, to: timelineID)

        workspaceService.workspaceReference = BackendWorkspaceReference(
            id: workspaceID,
            uri: "workspace://gateway-test",
            status: .unavailable,
            tools: [tool]
        )
        let staleCall = try await mcpRequest(
            url: endpointURL,
            authorization: token,
            method: "tools/call",
            params: ["name": .string(toolName), "arguments": .object([:])]
        )
        #expect(staleCall.response.statusCode == 200)
        #expect(staleCall.message?.error?.code == -32003)
        #expect(workspaceService.invocations.count == 1)
    }

    @Test("a refused Session setup closes only the newly offered gateway", arguments: ["new", "resume"])
    @MainActor
    func failedSessionSetupReleasesGateway(_ method: String) async throws {
        let home = try makeTemporaryStateHome()
        defer { home.cleanup() }
        let runtimeID = UUID(), workspaceID = UUID()
        let workspace = GatewayWorkspaceService(workspaceReference: .init(
            id: workspaceID, uri: "workspace://setup", status: .available, tools: [SearchWorkspace.tool]
        ))
        let sibling = NodeManifest.Timeline(id: UUID(), title: "Live", attachments: [.local(workspaceID)])
        let target = NodeManifest.Timeline(id: UUID(), title: "Refused", project: .local(home.url.path))
        var settings = try fixtureSettings(stateHome: home.url, mcpGateway: true)
        if method == "resume" {
            let first = try backend(settings: settings, timelines: [target], ascendantID: runtimeID)
            defer { await first.shutdown() }
            _ = try await first.runTurn(.init(timelineID: target.id, message: "first"), updates: RecordingUpdateSink())
            settings["env.GNOSTIC_ACP_FIXTURE_REJECT_RESUME"] = .string("1")
        } else {
            settings["env.GNOSTIC_ACP_FIXTURE_REFUSE_CWD"] = .string(home.url.path)
        }
        let log = home.url.appendingPathComponent("gateways")
        settings["env.GNOSTIC_ACP_FIXTURE_GATEWAY_URLS"] = .string(log.path)
        let instance = try backend(
            settings: settings, timelines: [sibling, target], ascendantID: runtimeID, workspace: workspace
        )
        defer { await instance.shutdown() }
        _ = try await instance.runTurn(.init(timelineID: sibling.id, message: "start"), updates: RecordingUpdateSink())
        do {
            _ = try await instance.runTurn(.init(timelineID: target.id, message: "fail"), updates: RecordingUpdateSink())
            Issue.record("The Runtime should have refused Session setup.")
        } catch let AscendantBackendError.terminal(failure) {
            #expect(failure.code == (method == "resume" ? "acpSessionRecoveryAmbiguous" : "acpAgentFailure"))
        }

        let endpoints = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").compactMap { URL(string: String($0)) }
        try #require(endpoints.count == 2)
        #expect(endpoints[0] != endpoints[1])
        try await expectClosedGateway(endpoints[1])
        _ = try await instance.runTurn(
            .init(timelineID: sibling.id, message: "[fixture:workspace-tool]"), updates: RecordingUpdateSink()
        )
        #expect(workspace.invocations.count == 1)
        await instance.shutdown()
        try await expectClosedGateway(endpoints[0])
    }

    @Test("an accepted resume keeps its gateway if saving the Session map fails")
    @MainActor
    func acceptedResumeKeepsGatewayAfterMapFailure() async throws {
        let home = try makeTemporaryStateHome()
        defer { home.cleanup() }
        let runtimeID = UUID(), workspaceID = UUID()
        let workspace = GatewayWorkspaceService(workspaceReference: .init(
            id: workspaceID, uri: "workspace://resume", status: .available, tools: [SearchWorkspace.tool]
        ))
        let timeline = NodeManifest.Timeline(id: UUID(), title: "Resume", attachments: [.local(workspaceID)])
        let settings = try fixtureSettings(stateHome: home.url, mcpGateway: true)
        do {
            let first = try backend(settings: settings, timelines: [timeline], ascendantID: runtimeID)
            defer { await first.shutdown() }
            _ = try await first.runTurn(.init(timelineID: timeline.id, message: "first"), updates: RecordingUpdateSink())
        }
        let instance = try backend(settings: settings, timelines: [timeline], ascendantID: runtimeID, workspace: workspace)
        defer { await instance.shutdown() }
        // The backend has read the binding. Only the write after resume will fail.
        let map = home.url.appendingPathComponent("\(runtimeID.uuidString).json")
        try FileManager.default.removeItem(at: map)
        try FileManager.default.createDirectory(at: map, withIntermediateDirectories: false)
        await #expect(throws: AscendantBackendError.self) {
            _ = try await instance.runTurn(.init(timelineID: timeline.id, message: "resume"), updates: RecordingUpdateSink())
        }
        _ = try await instance.runTurn(
            .init(timelineID: timeline.id, message: "[fixture:workspace-tool]"), updates: RecordingUpdateSink()
        )
        #expect(workspace.invocations.count == 1)
    }

    @MainActor
    private func expectClosedGateway(_ endpoint: URL) async throws {
        do {
            let reply = try await mcpRequest(url: endpoint, authorization: nil, method: "ping", params: [:])
            Issue.record("The listener still answered with HTTP \(reply.response.statusCode).")
        } catch let error as URLError {
            #expect(error.code == .cannotConnectToHost)
        }
    }

    @Test("ACP sessions receive the live MCP gateway for attached Workspaces")
    @MainActor
    func acpSessionInvokesAttachedWorkspaceThroughMCP() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let workspaceID = UUID()
        let definition = BackendWorkspaceTool(id: "search", name: "Search", description: "Search records")
        let workspaceService = GatewayWorkspaceService(workspaceReference: BackendWorkspaceReference(
            id: workspaceID,
            uri: "workspace://mcp-integration",
            status: .available,
            tools: [definition]
        ))
        let timeline = NodeManifest.Timeline(
            id: timelineID,
            title: "Workspace MCP",
            attachments: [.local(workspaceID)]
        )
        let backend = try backend(
            settings: fixtureSettings(stateHome: stateHome.url, mcpGateway: true),
            timelines: [timeline],
            workspace: workspaceService
        )
        defer { Task { await backend.shutdown() } }

        _ = try await backend.runTurn(
            .init(timelineID: timelineID, message: "[fixture:workspace-tool]"),
            updates: RecordingUpdateSink()
        )

        #expect(workspaceService.invocations.count == 1)
        #expect(workspaceService.invocations.first?.workspaceID == workspaceID)
        #expect(workspaceService.invocations.first?.toolID == "search")

        let localProject = stateHome.url.appendingPathComponent("repository", isDirectory: true)
        try FileManager.default.createDirectory(at: localProject, withIntermediateDirectories: false)
        try await backend.setProject(.local(localProject.path), for: timelineID)
        _ = try await backend.runTurn(
            .init(timelineID: timelineID, message: "[fixture:workspace-tool]"),
            updates: RecordingUpdateSink()
        )
        #expect(workspaceService.invocations.count == 2)
    }

    @Test("an active ACP Session sees Workspace attachments added and removed at runtime")
    @MainActor
    func acpSessionReflectsRuntimeWorkspaceAttachmentChanges() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let workspaceID = UUID()
        let definition = BackendWorkspaceTool(id: "search", name: "Search", description: "Search records")
        let reference = BackendWorkspaceReference(
            id: workspaceID,
            uri: "workspace://dynamic-mcp",
            status: .available,
            tools: [definition]
        )
        let workspaceService = GatewayWorkspaceService(workspaceReference: reference)
        let timeline = NodeManifest.Timeline(id: timelineID, title: "Dynamic Workspace")
        let backend = try backend(
            settings: fixtureSettings(stateHome: stateHome.url, mcpGateway: true),
            timelines: [timeline],
            workspace: workspaceService
        )
        defer { Task { await backend.shutdown() } }

        _ = try await backend.runTurn(.init(timelineID: timelineID, message: "start"), updates: RecordingUpdateSink())
        let workspaceCapability = try backend.requireCapability(.workspace, as: (any AscendantBackendWorkspaceCapability).self)
        try await workspaceCapability.attachWorkspace(reference, to: timelineID)
        _ = try await backend.runTurn(
            .init(timelineID: timelineID, message: "[fixture:workspace-tool]"),
            updates: RecordingUpdateSink()
        )
        #expect(workspaceService.invocations.count == 1)

        try await workspaceCapability.detachWorkspace(workspaceID, from: timelineID)
        _ = try await backend.runTurn(
            .init(timelineID: timelineID, message: "[fixture:workspace-tool][fixture:workspace-tool-empty]"),
            updates: RecordingUpdateSink()
        )
        #expect(workspaceService.invocations.count == 1)
    }

    @Test("attaching a Workspace before the first Turn opens no Session in a client's folder")
    @MainActor
    func attachBeforeFirstTurnOpensNoSession() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let folder = stateHome.url.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let reference = BackendWorkspaceReference(id: UUID(), uri: "workspace://early", status: .available, tools: [])
        var settings = try fixtureSettings(stateHome: stateHome.url)
        settings["projectRoots"] = .string(String(decoding: try JSONEncoder().encode([folder.path]), as: UTF8.self))
        let backend = try backend(settings: settings, workspace: GatewayWorkspaceService(workspaceReference: reference))
        defer { Task { await backend.shutdown() } }
        let timelineID = UUID()
        _ = try await backend.createTimeline(id: timelineID, title: "Early", project: .local(folder.path))

        try await backend.attachWorkspace(reference, to: timelineID)
        let attached = try await backend.operatedTimelines().first { $0.id == timelineID }
        #expect(attached?.attachedWorkspaceIDs == [reference.id])
        try await backend.detachWorkspace(reference.id, from: timelineID)
        let detached = try await backend.operatedTimelines().first { $0.id == timelineID }
        #expect(detached?.attachedWorkspaceIDs == [])
        #expect(backend.sessionBinding(for: timelineID) == nil)

        _ = try await backend.runTurn(.init(timelineID: timelineID, message: "start"), updates: RecordingUpdateSink())
        #expect(backend.sessionBinding(for: timelineID) != nil)
    }

    @MainActor
    func mcpRequest(
        url: URL,
        authorization: String?,
        method: String,
        params: [String: ACPValue]
    ) async throws -> (response: HTTPURLResponse, message: ACPJSONRPCResponse?) {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        if method != "initialize" { request.setValue("2025-03-26", forHTTPHeaderField: "MCP-Protocol-Version") }
        if let authorization { request.setValue(authorization, forHTTPHeaderField: "Authorization") }
        request.httpBody = try JSONEncoder().encode(ACPJSONRPCRequest(id: .string("test"), method: method, params: .object(params)))
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (httpResponse, try? JSONDecoder().decode(ACPJSONRPCResponse.self, from: data))
    }

    @Test("local Project cwd is passed to ACP session/new")
    @MainActor
    func localProjectCWDIsUsedForSession() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let projectURL = stateHome.url.appendingPathComponent("repository", isDirectory: true)
        try FileManager.default.createDirectory(at: projectURL, withIntermediateDirectories: false)
        let timelineID = UUID()
        let timeline = NodeManifest.Timeline(
            id: timelineID,
            title: "Local repository",
            project: .local(projectURL.path)
        )
        let backend = try fixtureBackend(timelines: [timeline], stateHome: stateHome.url)
        defer { Task { await backend.shutdown() } }

        _ = try await backend.runTurn(.init(timelineID: timelineID, message: "inspect repository"), updates: RecordingUpdateSink())
        let binding = try #require(backend.sessionBinding(for: timelineID))
        #expect(binding.timelineID == timelineID)
        #expect(binding.projectKind == .local)
        #expect(binding.cwd == projectURL.standardizedFileURL.path)
        #expect(!binding.contextContinuityGuaranteed)

        let remoteData = try Data(contentsOf: stateHome.url.appendingPathComponent("agent-sessions.json"))
        let remoteSessions = try #require(JSONSerialization.jsonObject(with: remoteData) as? [String: [String: String]])
        #expect(remoteSessions[binding.sessionID]?["cwd"] == projectURL.standardizedFileURL.path)
        await backend.shutdown()
    }

    @Test("scratch Project is isolated and a cwd transition opens a new Session on the same Timeline")
    @MainActor
    func scratchProjectTransitionsToLocalSession() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let scratchRoot = stateHome.url.appendingPathComponent("scratch", isDirectory: true)
        let projectURL = stateHome.url.appendingPathComponent("checkout", isDirectory: true)
        try FileManager.default.createDirectory(at: projectURL, withIntermediateDirectories: false)
        let timelineID = UUID()
        let timeline = NodeManifest.Timeline(id: timelineID, title: "Transition", project: .scratch)
        var settings = try fixtureSettings(stateHome: stateHome.url)
        settings["scratchRoot"] = .string(scratchRoot.path)
        let backend = try backend(settings: settings, timelines: [timeline])
        defer { Task { await backend.shutdown() } }

        _ = try await backend.runTurn(.init(timelineID: timelineID, message: "start in scratch"), updates: RecordingUpdateSink())
        let scratchBinding = try #require(backend.sessionBinding(for: timelineID))
        #expect(scratchBinding.projectKind == .scratch)
        #expect(FileManager.default.fileExists(atPath: scratchBinding.cwd))
        #expect(scratchBinding.cwd.hasPrefix(scratchRoot.path + "/"))

        try await backend.setProject(.local(projectURL.path), for: timelineID)
        #expect(backend.sessionBinding(for: timelineID) == nil)
        #expect(!FileManager.default.fileExists(atPath: scratchBinding.cwd))

        _ = try await backend.runTurn(.init(timelineID: timelineID, message: "continue in checkout"), updates: RecordingUpdateSink())
        let localBinding = try #require(backend.sessionBinding(for: timelineID))
        #expect(localBinding.timelineID == timelineID)
        #expect(localBinding.projectKind == .local)
        #expect(localBinding.cwd == projectURL.standardizedFileURL.path)
        #expect(localBinding.sessionID != scratchBinding.sessionID)
        #expect(!localBinding.contextContinuityGuaranteed)
        await backend.shutdown()
    }

    @Test("changing a configured Project cwd across restart replaces the Session on the same Timeline")
    @MainActor
    func configuredProjectCWDChangeCreatesSessionAfterRestart() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let firstDirectory = stateHome.url.appendingPathComponent("first", isDirectory: true)
        let nextDirectory = stateHome.url.appendingPathComponent("next", isDirectory: true)
        try FileManager.default.createDirectory(at: firstDirectory, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: nextDirectory, withIntermediateDirectories: false)
        let timelineID = UUID()
        let ascendantID = UUID()
        let firstTimeline = NodeManifest.Timeline(id: timelineID, title: "Restart", project: .local(firstDirectory.path))
        let firstBackend = try backend(
            settings: fixtureSettings(stateHome: stateHome.url),
            timelines: [firstTimeline],
            ascendantID: ascendantID
        )
        _ = try await firstBackend.runTurn(.init(timelineID: timelineID, message: "before change"), updates: RecordingUpdateSink())
        let previousBinding = try #require(firstBackend.sessionBinding(for: timelineID))
        await firstBackend.shutdown()

        let nextTimeline = NodeManifest.Timeline(id: timelineID, title: "Restart", project: .local(nextDirectory.path))
        let nextBackend = try backend(
            settings: fixtureSettings(stateHome: stateHome.url),
            timelines: [nextTimeline],
            ascendantID: ascendantID
        )
        _ = try await nextBackend.operatedTimelines()
        let nextBinding = try #require(nextBackend.sessionBinding(for: timelineID))
        #expect(nextBinding.timelineID == timelineID)
        #expect(nextBinding.startedAt != previousBinding.startedAt)
        #expect(nextBinding.cwd == nextDirectory.standardizedFileURL.path)
        #expect(nextBinding.projectKind == .local)
        await nextBackend.shutdown()
    }

    @Test("journal recovery respects a changed configured Project")
    @MainActor
    func journalRecoveryRespectsConfiguredProject() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let first = stateHome.url.appendingPathComponent("first")
        let next = stateHome.url.appendingPathComponent("next")
        try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: next, withIntermediateDirectories: true)
        let timelineID = UUID()
        let runtimeID = UUID()
        let configuration = AscendantBackendConfiguration(
            kind: ACPAscendantBackend.kind, settings: try fixtureSettings(stateHome: stateHome.url)
        )
        var manifest = NodeManifest(
            broker: .init(host: "127.0.0.1", port: 1883, namespace: "project-journal-\(UUID().uuidString)"),
            node: .init(id: UUID()),
            ascendants: [.init(id: runtimeID, name: "Project fixture", defaultTimelineID: timelineID, backend: configuration)],
            timelines: [.init(id: timelineID, title: "Project", operatingAscendantID: runtimeID, project: .local(first.path))]
        )
        var adapters = NodeRuntimeAdapters.default
        adapters.ascendants.registerBackend(kind: ACPAscendantBackend.kind, settings: ACPAscendantBackend.settingsSchema) {
            ascendant, configuration, services, timelines in
            try ACPAscendantBackend(ascendant: ascendant, configuration: configuration, services: services, timelines: timelines)
        }
        let directory = stateHome.url.appendingPathComponent("journals")
        let runtime = try await NodeRuntime(plan: manifest.compileLaunchPlan(), adapters: adapters, timelineJournalDirectory: directory)
        try await runtime.start()
        _ = try await runtime.turn(.init(message: "first", timelineID: timelineID, clientTurnID: "first"))
        await runtime.shutdown()
        manifest.timelines[0].project = .local(next.path)
        let restarted = try await NodeRuntime(plan: manifest.compileLaunchPlan(), adapters: adapters, timelineJournalDirectory: directory)
        try await restarted.start()
        _ = try await restarted.turn(.init(message: "next", timelineID: timelineID, clientTurnID: "next"))
        await restarted.shutdown()
        let store = TimelineJournalStore(directoryURL: directory.appendingPathComponent(manifest.node.id.uuidString.lowercased()))
        let projection = try #require(try await store.timelineProjection(for: timelineID))
        #expect(projection.latestSession?.cwd == next.standardizedFileURL.path)
    }

    @Test("a Project change retires the journal binding before the next Turn")
    @MainActor
    func projectChangeRetiresJournalBinding() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let runtimeID = UUID()
        let store = TimelineJournalStore(directoryURL: stateHome.url.appendingPathComponent("journals"))
        try await store.ensureTimelineCreated(timelineID: timelineID, title: "Project", runtimeInstanceID: runtimeID, attachments: [])
        let timeline = NodeManifest.Timeline(id: timelineID, title: "Project")
        let instance = try backend(
            settings: fixtureSettings(stateHome: stateHome.url), timelines: [timeline], ascendantID: runtimeID,
            optionalCapabilities: [TimelineJournalRecorder(journals: store)]
        )
        _ = try await instance.runTurn(.init(timelineID: timelineID, message: "first", clientTurnID: "first"), updates: RecordingUpdateSink())
        #expect(try await store.timelineProjection(for: timelineID)?.latestSession != nil)
        let next = stateHome.url.appendingPathComponent("next")
        try FileManager.default.createDirectory(at: next, withIntermediateDirectories: true)
        try await instance.setProject(.local(next.path), for: timelineID)
        #expect(try await store.timelineProjection(for: timelineID)?.latestSession == nil)
        #expect(try await store.timelineProjection(for: timelineID)?.project == .local(next.path))
        await instance.shutdown()
        let restarted = try backend(
            settings: fixtureSettings(stateHome: stateHome.url), timelines: [timeline], ascendantID: runtimeID,
            optionalCapabilities: [TimelineJournalRecorder(journals: store)]
        )
        _ = try await restarted.operatedTimelines()
        #expect(restarted.sessionBinding(for: timelineID)?.cwd == next.standardizedFileURL.path)
        await restarted.shutdown()
    }

    @Test("an update adjacent to a new Session response is committed after its binding", arguments: ["before", "after"])
    @MainActor
    func immediateSessionUpdateWaitsForBinding(_ order: String) async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let runtimeID = UUID()
        let store = TimelineJournalStore(directoryURL: stateHome.url.appendingPathComponent("journals"))
        try await store.ensureTimelineCreated(timelineID: timelineID, title: "Immediate", runtimeInstanceID: runtimeID, attachments: [])
        var settings = try fixtureSettings(stateHome: stateHome.url)
        settings["env.GNOSTIC_ACP_FIXTURE_ADJACENT_SESSION_UPDATE"] = .string(order)
        let instance = try backend(
            settings: settings, timelines: [.init(id: timelineID, title: "Immediate")], ascendantID: runtimeID,
            optionalCapabilities: [TimelineJournalRecorder(journals: store)]
        )
        _ = try await instance.operatedTimelines()
        let journal = try await store.journal(for: timelineID)
        let records = try await journal.replay()
        let transition = try #require(records.firstIndex { if case .sessionTransition = $0.payload { return true }; return false })
        let update = try #require(records.firstIndex {
            if case let .rawACPUpdate(_, _, update) = $0.payload,
               case .other(sessionUpdate: "fixture_session_opened", fields: _)? = update.update { return true }
            return false
        })
        #expect(transition < update)
        _ = try await instance.runTurn(.init(timelineID: timelineID, message: "still healthy", clientTurnID: "healthy"), updates: RecordingUpdateSink())
        await instance.shutdown()
    }

    /// The first new Session sends more updates than Gnostic keeps, and one more while Gnostic closes it.
    @Test("a new Session that lost one of its own updates fails alone, and the connection stays")
    @MainActor
    func newSessionThatLostAnUpdateFailsAlone() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let runtimeID = UUID()
        let store = TimelineJournalStore(directoryURL: stateHome.url.appendingPathComponent("journals"))
        try await store.ensureTimelineCreated(timelineID: timelineID, title: "Lost", runtimeInstanceID: runtimeID, attachments: [])
        var settings = try fixtureSettings(stateHome: stateHome.url)
        settings["env.GNOSTIC_ACP_FIXTURE_FLOOD_FIRST_SESSION"] = .string("1100")
        let instance = try backend(
            settings: settings, timelines: [.init(id: timelineID, title: "Lost")], ascendantID: runtimeID,
            optionalCapabilities: [TimelineJournalRecorder(journals: store)]
        )
        do {
            _ = try await instance.operatedTimelines()
            Issue.record("a Session that lost an update was used")
        } catch let AscendantBackendError.terminal(failure) {
            #expect(failure.message.contains("Too many ACP updates arrived before a Session binding"))
        }
        #expect(try await store.timelineProjection(for: timelineID)?.latestSession == nil)
        // A second Session on the same connection works.
        _ = try await instance.runTurn(.init(timelineID: timelineID, message: "again", clientTurnID: "again"), updates: RecordingUpdateSink())
        #expect(try await store.timelineProjection(for: timelineID)?.latestSession != nil)
        await instance.shutdown()
    }

    @Test("Timeline journal restores the ACP Session when the backend session map is missing")
    @MainActor
    func journalRestoresSessionWithoutBackendMap() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let ascendantID = UUID()
        let timeline = NodeManifest.Timeline(id: timelineID, title: "Journal recovery")
        let firstBackend = try fixtureBackend(
            timelines: [timeline],
            ascendantID: ascendantID,
            stateHome: stateHome.url
        )
        _ = try await firstBackend.runTurn(
            .init(timelineID: timelineID, message: "before restart"),
            updates: RecordingUpdateSink()
        )
        let previousBinding = try #require(firstBackend.sessionBinding(for: timelineID))
        await firstBackend.shutdown()

        let journalStore = TimelineJournalStore(directoryURL: stateHome.url.appendingPathComponent("timeline-journals"))
        try await journalStore.ensureTimelineCreated(
            timelineID: timelineID,
            title: timeline.title,
            runtimeInstanceID: ascendantID,
            attachments: []
        )
        let journal = try await journalStore.journal(for: timelineID)
        try await journal.append(.sessionTransition(
            sessionID: previousBinding.sessionID,
            runtimeInstanceID: ascendantID,
            state: .live,
            projectKind: previousBinding.projectKind,
            cwd: previousBinding.cwd
        ))
        let journalRecorder = TimelineJournalRecorder(journals: journalStore)
        let journalSession = try #require(try await journalRecorder.sessionProjection(for: timelineID))

        let sessionMapURL = stateHome.url.appendingPathComponent("\(ascendantID.uuidString).json")
        try FileManager.default.removeItem(at: sessionMapURL)
        let restartedBackend = try backend(
            settings: fixtureSettings(stateHome: stateHome.url),
            timelines: [timeline],
            ascendantID: ascendantID,
            optionalCapabilities: [journalRecorder]
        )
        defer { Task { await restartedBackend.shutdown() } }

        _ = try await restartedBackend.operatedTimelines()
        let recoveredBinding = try #require(restartedBackend.sessionBinding(for: timelineID))
        #expect(recoveredBinding.sessionID == previousBinding.sessionID)
        #expect(recoveredBinding.cwd == previousBinding.cwd)
        #expect(recoveredBinding.startedAt == journalSession.startedAt)
        await restartedBackend.shutdown()
    }

    @Test("a restored ACP Session resumes with its original Runtime, session ID, and cwd")
    @MainActor
    func restoredSessionResumesNativelyWithOriginalIdentity() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let runtimeID = UUID()
        let timeline = NodeManifest.Timeline(id: timelineID, title: "Native resume")
        let store = TimelineJournalStore(directoryURL: stateHome.url.appendingPathComponent("journals"))
        try await store.ensureTimelineCreated(timelineID: timelineID, title: timeline.title, runtimeInstanceID: runtimeID, attachments: [])
        let resumeRequests = stateHome.url.appendingPathComponent("resume-requests.jsonl")
        let newSessions = stateHome.url.appendingPathComponent("new-sessions.txt")
        let prompts = stateHome.url.appendingPathComponent("prompts.txt")
        var settings = try fixtureSettings(stateHome: stateHome.url)
        settings["env.GNOSTIC_ACP_FIXTURE_RESUME_REQUEST_FILE"] = .string(resumeRequests.path)
        settings["env.GNOSTIC_ACP_FIXTURE_NEW_SESSION_FILE"] = .string(newSessions.path)
        settings["env.GNOSTIC_ACP_FIXTURE_PROMPT_REQUEST_FILE"] = .string(prompts.path)
        let recorder = TimelineJournalRecorder(journals: store)
        let firstBackend = try backend(settings: settings, timelines: [timeline], ascendantID: runtimeID, optionalCapabilities: [recorder])
        _ = try await firstBackend.runTurn(.init(timelineID: timelineID, message: "first", clientTurnID: "first"), updates: RecordingUpdateSink())
        let previous = try #require(firstBackend.sessionBinding(for: timelineID))
        await firstBackend.shutdown()

        let restartedBackend = try backend(settings: settings, timelines: [timeline], ascendantID: runtimeID, optionalCapabilities: [recorder])
        _ = try await restartedBackend.operatedTimelines()
        #expect(try await store.timelineProjection(for: timelineID)?.latestSession?.state == .live)
        _ = try await restartedBackend.runTurn(.init(timelineID: timelineID, message: "continue", clientTurnID: "continue"), updates: RecordingUpdateSink())
        await restartedBackend.shutdown()

        let requestData = try Data(contentsOf: resumeRequests)
        let request = try #require(try JSONSerialization.jsonObject(with: requestData) as? [String: Any])
        #expect(request["sessionId"] as? String == previous.sessionID)
        #expect(request["cwd"] as? String == previous.cwd)
        #expect(try String(contentsOf: newSessions, encoding: .utf8).split(whereSeparator: \.isNewline).count == 1)
        #expect(try String(contentsOf: prompts, encoding: .utf8).split(whereSeparator: \.isNewline).count == 2)
        #expect(try await store.timelineProjection(for: timelineID)?.latestSession?.runtimeInstanceID == runtimeID)
        let transitions = try await store.journal(for: timelineID).replay().compactMap { record -> TimelineJournalSessionState? in
            guard case let .sessionTransition(sessionID, _, state, _, _, _, _) = record.payload,
                  sessionID == previous.sessionID else { return nil }
            return state
        }
        #expect(transitions.suffix(2) == [.ambiguous, .live])
    }

    @Test("a quarantined journal prevents native resume dispatch")
    @MainActor
    func quarantinedResumeJournalBlocksDispatch() async throws {
        let stateHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("gnostic-acp-resume-journal-failure-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: stateHome, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: stateHome) }
        let timelineID = UUID()
        let runtimeID = UUID()
        let timeline = NodeManifest.Timeline(
            id: timelineID,
            title: "Resume journal failure",
            project: .local(stateHome.path)
        )
        let journalDirectory = stateHome.appendingPathComponent("journals")
        let store = TimelineJournalStore(directoryURL: journalDirectory)
        try await store.ensureTimelineCreated(timelineID: timelineID, title: timeline.title, runtimeInstanceID: runtimeID, attachments: [])
        let recorder = TimelineJournalRecorder(journals: store)
        let sessionID = "journal-write-failure-session"
        try await recorder.appendSessionTransition(
            timelineID: timelineID,
            sessionID: sessionID,
            runtimeInstanceID: runtimeID,
            state: .live,
            projectKind: .local,
            cwd: stateHome.path
        )

        let resumeRequests = stateHome.appendingPathComponent("resume-requests.jsonl")
        let newSessions = stateHome.appendingPathComponent("new-sessions.txt")
        let prompts = stateHome.appendingPathComponent("prompts.txt")
        var settings = try fixtureSettings(stateHome: stateHome)
        settings["env.GNOSTIC_ACP_FIXTURE_RESUME_REQUEST_FILE"] = .string(resumeRequests.path)
        settings["env.GNOSTIC_ACP_FIXTURE_NEW_SESSION_FILE"] = .string(newSessions.path)
        settings["env.GNOSTIC_ACP_FIXTURE_PROMPT_REQUEST_FILE"] = .string(prompts.path)

        let journalURL = TimelineJournalStore.fileURL(for: timelineID, in: journalDirectory)
        let journalFile = try FileHandle(forWritingTo: journalURL)
        try journalFile.seekToEnd()
        try journalFile.write(contentsOf: Data("not-json\n".utf8))
        try journalFile.close()

        let reopenedStore = TimelineJournalStore(directoryURL: journalDirectory)
        let restartedBackend = try backend(
            settings: settings,
            timelines: [timeline],
            ascendantID: runtimeID,
            optionalCapabilities: [TimelineJournalRecorder(journals: reopenedStore)]
        )
        defer { Task { await restartedBackend.shutdown() } }
        _ = try await restartedBackend.operatedTimelines()
        #expect(restartedBackend.sessionBinding(for: timelineID)?.sessionID == sessionID)
        let reopenedJournal = try await reopenedStore.journal(for: timelineID)
        if case .quarantined = await reopenedJournal.status() {
            // The committed prefix still supplies the native Session binding.
        } else {
            Issue.record("the corrupt committed tail must quarantine the journal")
        }
        #expect(try await reopenedStore.timelineProjection(for: timelineID)?.latestSession?.state == .live)
        do {
            _ = try await restartedBackend.runTurn(
                .init(timelineID: timelineID, message: "journal write must block resume"),
                updates: RecordingUpdateSink()
            )
            Issue.record("a failed ambiguity journal append must prevent native resume")
        } catch let AscendantBackendError.terminal(failure) {
            #expect(failure.code == "acpAgentFailure")
            #expect(failure.message.contains("journal is read-only because it is quarantined"))
        } catch {
            Issue.record("expected the quarantined journal append to fail before ACP dispatch; got \(error)")
        }
        await restartedBackend.shutdown()
        #expect(!FileManager.default.fileExists(atPath: resumeRequests.path))
        #expect(!FileManager.default.fileExists(atPath: newSessions.path))
        #expect(!FileManager.default.fileExists(atPath: prompts.path))
    }

    @Test("a failed resume is durably ambiguous before dispatch and blocks Sessions and prompts across restart", arguments: [
        "transport", "server-error", "invalid-params", "missing-scratch", "changed-project"
    ])
    @MainActor
    func uncertainResumeBlocksCreationAndPromptAfterRestart(_ failureKind: String) async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let runtimeID = UUID()
        // Refuse creation in a stable local Project for the replacement test.
        // A new scratch Session gets a different, freshly allocated directory.
        let timeline = NodeManifest.Timeline(
            id: timelineID, title: "Uncertain resume",
            project: ["server-error", "changed-project"].contains(failureKind) ? .local(stateHome.url.path) : .scratch
        )
        let journalDirectory = stateHome.url.appendingPathComponent("journals")
        let store = TimelineJournalStore(directoryURL: journalDirectory)
        try await store.ensureTimelineCreated(timelineID: timelineID, title: timeline.title, runtimeInstanceID: runtimeID, attachments: [])
        let resumeRequests = stateHome.url.appendingPathComponent("resume-requests.jsonl")
        let newSessions = stateHome.url.appendingPathComponent("new-sessions.txt")
        let prompts = stateHome.url.appendingPathComponent("prompts.txt")
        let ambiguousAtDispatch = stateHome.url.appendingPathComponent("ambiguous-at-dispatch.txt")
        let recorder = TimelineJournalRecorder(journals: store)
        let scratch = stateHome.url.appendingPathComponent("scratch", isDirectory: true)
        var initialSettings = try fixtureSettings(stateHome: stateHome.url)
        initialSettings["scratchRoot"] = .string(scratch.path)
        initialSettings["env.GNOSTIC_ACP_FIXTURE_NEW_SESSION_FILE"] = .string(newSessions.path)
        initialSettings["env.GNOSTIC_ACP_FIXTURE_PROMPT_REQUEST_FILE"] = .string(prompts.path)
        let firstBackend = try backend(settings: initialSettings, timelines: [timeline], ascendantID: runtimeID, optionalCapabilities: [recorder])
        _ = try await firstBackend.runTurn(.init(timelineID: timelineID, message: "first", clientTurnID: "first"), updates: RecordingUpdateSink())
        let previous = try #require(firstBackend.sessionBinding(for: timelineID))
        await firstBackend.shutdown()

        var exitingSettings = initialSettings
        if failureKind == "transport" {
            exitingSettings["env.GNOSTIC_ACP_FIXTURE_EXIT_ON_RESUME"] = .string("1")
        } else if failureKind == "invalid-params" {
            exitingSettings["env.GNOSTIC_ACP_FIXTURE_REJECT_RESUME"] = .string("1")
        } else {
            exitingSettings["env.GNOSTIC_ACP_FIXTURE_INTERNAL_RESUME_ERROR"] = .string("1")
        }
        exitingSettings["env.GNOSTIC_ACP_FIXTURE_RESUME_REQUEST_FILE"] = .string(resumeRequests.path)
        exitingSettings["env.GNOSTIC_ACP_FIXTURE_ASSERT_AMBIGUOUS_JOURNAL_FILE"] = .string(ambiguousAtDispatch.path)
        exitingSettings["env.GNOSTIC_ACP_FIXTURE_TIMELINE_JOURNAL_FILE"] = .string(TimelineJournalStore.fileURL(for: timelineID, in: journalDirectory).path)
        let uncertainBackend = try backend(settings: exitingSettings, timelines: [timeline], ascendantID: runtimeID, optionalCapabilities: [recorder])
        _ = try await uncertainBackend.operatedTimelines()
        do {
            _ = try await uncertainBackend.runTurn(.init(timelineID: timelineID, message: "uncertain", clientTurnID: "uncertain"), updates: RecordingUpdateSink())
            Issue.record("an uncertain resume must fail closed")
        } catch { }
        await uncertainBackend.shutdown()
        #expect(try await recorder.sessionProjection(for: timelineID)?.state == .ambiguous)
        #expect(try String(contentsOf: ambiguousAtDispatch, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) == "ambiguous")

        if failureKind == "changed-project" {
            let next = stateHome.url.appendingPathComponent("next")
            try FileManager.default.createDirectory(at: next, withIntermediateDirectories: true)
            let changed = NodeManifest.Timeline(id: timelineID, title: timeline.title, project: .local(next.path))
            var settings = initialSettings
            settings["env.GNOSTIC_ACP_FIXTURE_CLOSE_ERROR"] = .string("1")
            settings["env.GNOSTIC_ACP_FIXTURE_REFUSE_CWD"] = .string(next.path)
            let failed = try backend(settings: settings, timelines: [changed], ascendantID: runtimeID, optionalCapabilities: [recorder])
            await #expect(throws: (any Error).self) { _ = try await failed.operatedTimelines() }
            await failed.shutdown()
            let projection = try #require(try await store.timelineProjection(for: timelineID))
            #expect(projection.project == .local(next.path))
            #expect(projection.latestSession == nil)

            // Rolling back the manifest cannot revive the retired binding.
            initialSettings["env.GNOSTIC_ACP_FIXTURE_RESUME_REQUEST_FILE"] = .string(resumeRequests.path)
            let restored = TimelineJournalRecorder(journals: TimelineJournalStore(directoryURL: journalDirectory))
            let rollback = try backend(settings: initialSettings, timelines: [timeline], ascendantID: runtimeID, optionalCapabilities: [restored])
            _ = try await rollback.operatedTimelines()
            _ = try await rollback.runTurn(
                .init(timelineID: timelineID, message: "new", clientTurnID: "new"), updates: RecordingUpdateSink()
            )
            await rollback.shutdown()
            #expect(rollback.sessionBinding(for: timelineID)?.sessionID != previous.sessionID)
            #expect(try String(contentsOf: resumeRequests, encoding: .utf8).split(whereSeparator: \.isNewline).count == 1)
            return
        }

        var restartSettings = initialSettings
        if failureKind == "missing-scratch" {
            try FileManager.default.moveItem(atPath: previous.cwd, toPath: stateHome.url.appendingPathComponent("moved").path)
            restartSettings["env.GNOSTIC_ACP_FIXTURE_CLOSE_ERROR"] = .string("1")
        }
        let restartedBackend = try backend(settings: restartSettings, timelines: [timeline], ascendantID: runtimeID, optionalCapabilities: [recorder])
        _ = try await restartedBackend.operatedTimelines()
        do {
            _ = try await restartedBackend.runTurn(.init(timelineID: timelineID, message: "must remain blocked", clientTurnID: "blocked"), updates: RecordingUpdateSink())
            Issue.record("an ambiguous Session must stay blocked after restart")
        } catch { }
        await restartedBackend.shutdown()

        if failureKind == "missing-scratch" {
            #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.path).isEmpty)
        }
        #expect(try await recorder.sessionProjection(for: timelineID)?.state == .ambiguous)
        #expect(restartedBackend.sessionBinding(for: timelineID)?.sessionID == previous.sessionID)
        #expect(try String(contentsOf: newSessions, encoding: .utf8).split(whereSeparator: \.isNewline).count == 1)
        #expect(try String(contentsOf: prompts, encoding: .utf8).split(whereSeparator: \.isNewline).count == 1)
        #expect(try String(contentsOf: resumeRequests, encoding: .utf8).split(whereSeparator: \.isNewline).count == 1)

        // The explicit operator decision survives a failed replacement and a
        // restart. No old Turn is submitted to the new Session.
        guard failureKind == "server-error" else { return }
        let session = try #require(try await recorder.sessionProjection(for: timelineID))
        let journal = try await store.journal(for: timelineID)
        try await journal.append(.sessionTransition(
            sessionID: session.sessionID, runtimeInstanceID: runtimeID, state: .lost,
            projectKind: session.projectKind, cwd: session.cwd, operatorAbandoned: true
        ))
        var refusing = initialSettings
        refusing["env.GNOSTIC_ACP_FIXTURE_REFUSE_CWD"] = .string(session.cwd)
        let failed = try backend(settings: refusing, timelines: [timeline], ascendantID: runtimeID, optionalCapabilities: [recorder])
        await #expect(throws: (any Error).self) { _ = try await failed.operatedTimelines() }
        await failed.shutdown()
        #expect(try await recorder.sessionProjection(for: timelineID)?.state == .lost)

        let recovered = TimelineJournalRecorder(journals: TimelineJournalStore(directoryURL: journalDirectory))
        let replacement = try backend(
            settings: initialSettings, timelines: [timeline], ascendantID: runtimeID, optionalCapabilities: [recovered]
        )
        _ = try await replacement.operatedTimelines()
        let binding = try #require(replacement.sessionBinding(for: timelineID))
        #expect(binding.sessionID != previous.sessionID)
        #expect(binding.cwd == previous.cwd)
        #expect(try String(contentsOf: prompts, encoding: .utf8).split(whereSeparator: \.isNewline).count == 1)
        _ = try await replacement.runTurn(
            .init(timelineID: timelineID, message: "fresh", clientTurnID: "fresh"), updates: RecordingUpdateSink()
        )
        await replacement.shutdown()
        #expect(try String(contentsOf: prompts, encoding: .utf8).split(whereSeparator: \.isNewline).count == 2)
        #expect(try String(contentsOf: newSessions, encoding: .utf8).split(whereSeparator: \.isNewline).count == 2)
    }

    @Test("plain and secret per-variable values map to the launch environment")
    @MainActor
    func perVariableEnvironmentValuesAreCombined() throws {
        let backend = try backend(
            settings: [
                "command": .string("opencode"),
                "args": .string("[\"line 1\",\"private-token\"]"),
                "env": .string("{\"MODE\":\"1\"}"),
                "env.REGION": .string("test-west"),
            ],
            secrets: ["env-secret.API_TOKEN": .string("private-token")]
        )

        #expect(backend.launchSpec.environment == [
            "MODE": "1",
            "REGION": "test-west",
            "API_TOKEN": "private-token",
        ])
        #expect(backend.launchSpec.description.contains("API_TOKEN"))
        #expect(backend.launchSpec.description.contains("line 1"))
        #expect(!backend.launchSpec.description.contains("private-token"))
        #expect(!backend.launchSpec.debugDescription.contains("private-token"))
    }

    @Test("launch summaries redact original values before escaping arguments")
    @MainActor
    func launchSummaryRedactsEscapedSecrets() throws {
        let secret = #"fixture"token\suffix"#
        let args = try JSONEncoder().encode(["line 1", secret])
        let backend = try backend(
            settings: [
                "command": .string("opencode"),
                "args": .string(String(decoding: args, as: UTF8.self)),
                "displayName": .string(secret),
            ],
            secrets: ["env-secret.API_TOKEN": .string(secret)]
        )
        let summary = backend.launchSpec.description
        #expect(!summary.contains(String(reflecting: secret)))
        #expect(summary.contains("line 1"))
        #expect(summary.contains("[REDACTED]"))
    }

    @Test("agent receives configured environment only, not unrelated parent credentials")
    @MainActor
    func processEnvironmentIsAllowlisted() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let key = "GNOSTIC_ACP_PARENT_ONLY_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        let secret = "parent-secret-\(UUID().uuidString)"
        guard setenv(key, secret, 1) == 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { _ = unsetenv(key) }

        let backend = try backend(
            settings: fixtureSettings(stateHome: stateHome.url, requiredAbsentEnvironmentKey: key),
            timelines: [.init(id: UUID(), title: "Allowlist")]
        )
        _ = try await backend.operatedTimelines()
        await backend.shutdown()
    }

    @Test("process spawn failure is lifecycle unusable and does not expose configured secrets")
    @MainActor
    func spawnFailureIsLifecycleUnusableAndRedacted() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let secret = "spawn-secret-\(UUID().uuidString)"
        let timelineID = UUID()
        let backend = try backend(
            settings: ["command": .string("/missing/acp-agent-\(UUID().uuidString)")],
            secrets: ["env-secret.API_TOKEN": .string(secret)],
            timelines: [.init(id: timelineID, title: "Missing agent")]
        )

        do {
            _ = try await backend.runTurn(.init(timelineID: timelineID, message: "hello"), updates: RecordingUpdateSink())
            Issue.record("Expected the missing ACP agent process to fail.")
        } catch let AscendantBackendError.lifecycleUnusable(failure) {
            #expect(!failure.message.contains(secret))
            #expect(!String(describing: failure).contains(secret))
        }
        await backend.shutdown()
    }

    @Test("invalid per-variable names and conflicting values are rejected without exposing secrets")
    @MainActor
    func invalidDynamicEnvironmentConfigurationIsRejected() {
        #expect(throws: (any Error).self) {
            try backend(settings: [
                "command": .string("opencode"),
                "env.bad-name": .string("invalid"),
            ])
        }
        #expect(throws: (any Error).self) {
            try backend(
                settings: ["command": .string("opencode"), "env.API_TOKEN": .string("plain")],
                secrets: ["env-secret.API_TOKEN": .string("private-token")]
            )
        }
        do {
            _ = try backend(secrets: ["unrelated.API_TOKEN": .string("diagnostic-secret")])
            Issue.record("An unrelated secret key unexpectedly passed ACP configuration validation.")
        } catch {
            #expect(!String(describing: error).contains("diagnostic-secret"))
        }
    }

    @Test("malformed argument and environment JSON is rejected")
    @MainActor
    func malformedJSONIsRejected() {
        #expect(throws: (any Error).self) {
            try backend(settings: ["command": .string("opencode"), "args": .string("{not-an-array}")])
        }
        #expect(throws: (any Error).self) {
            try backend(settings: ["command": .string("opencode"), "env": .string("[\"not\",\"an object\"]")])
        }
        #expect(throws: (any Error).self) {
            try backend(settings: ["command": .string("opencode"), "env": .string("{\"COUNT\":3}")])
        }
        #expect(throws: (any Error).self) {
            try backend(settings: ["command": .string("opencode"), "env": .string("{\"bad-name\":\"value\"}")])
        }
        #expect(throws: (any Error).self) {
            try backend(settings: ["command": .string("opencode"), "env": .string("{\"BAD=NAME\":\"value\"}")])
        }
    }

    @Test("configuration requires a command and rejects undeclared or secret values")
    @MainActor
    func requiredAndUnknownConfigurationIsRejected() {
        #expect(throws: (any Error).self) { try backend(settings: [:]) }
        #expect(throws: (any Error).self) {
            try backend(settings: ["command": .string("opencode"), "apiKey": .string("secret")])
        }
        #expect(throws: (any Error).self) {
            try backend(secrets: ["env.API_KEY": .string("secret")])
        }
    }

    @Test("configuration validation names an unusable setting without printing secret values")
    @MainActor
    func validateConfigurationFailsFastAndRedactsSecrets() throws {
        let secret = "validation-secret-\(UUID().uuidString)"
        let cwdBackend = try backend(
            settings: ["command": .string("/missing/acp-command"), "cwd": .string("/missing/acp-working-directory")],
            secrets: ["env-secret.API_TOKEN": .string(secret)]
        )

        do {
            try cwdBackend.validateConfiguration()
            Issue.record("Expected configuration validation to reject the missing cwd.")
        } catch let AscendantBackendError.invalidConfiguration(message) {
            #expect(message.contains("cwd"))
            #expect(!message.contains(secret))
        }

        let invalidCommand = try backend(settings: ["command": .string("/missing/acp-command")])
        do {
            try invalidCommand.validateConfiguration()
            Issue.record("Expected configuration validation to reject the missing executable.")
        } catch let AscendantBackendError.invalidConfiguration(message) {
            #expect(message.contains("command"))
        }
    }

    @Test("stderr secret redaction spans separate pipe reads")
    func stderrRedactionHandlesReadBoundaries() {
        let redactor = ACPStderrRedactor(secrets: ["private-token"])
        let first = redactor.consume(Data("agent says private-".utf8))
        let second = redactor.consume(Data("token and private-token again\n".utf8), finishing: true)
        let result = String(decoding: first + second, as: UTF8.self)
        #expect(result == "agent says [REDACTED] and [REDACTED] again\n")
        #expect(!result.contains("private-token"))

        let straddlingRedactor = ACPStderrRedactor(secrets: ["SECRET"])
        let prefix = straddlingRedactor.consume(Data("SECRET".utf8))
        let remainder = straddlingRedactor.consume(Data(), finishing: true)
        let straddlingResult = String(decoding: prefix + remainder, as: UTF8.self)
        #expect(straddlingResult == "[REDACTED]")
        #expect(!straddlingResult.contains("S"))
    }

    @Test("stderr redaction handles a secret ending in its own prefix and split UTF-8")
    func stderrRedactionHandlesRepeatedPrefixesAndUTF8() {
        let redactor = ACPStderrRedactor(secrets: ["aba", "é", "~", ""])
        let first = redactor.consume(Data("aba: ".utf8))
        let second = redactor.consume(Data("~".utf8) + Data([0xc3]))
        let third = redactor.consume(Data([0xa9]) + Data(" line 1\n".utf8), finishing: true)
        #expect(String(decoding: first + second + third, as: UTF8.self) == "[REDACTED]: [REDACTED][REDACTED] line 1\n")
    }

    @Test("concurrent first connections spawn only one ACP process")
    @MainActor
    func concurrentConnectionEstablishmentIsSingleFlight() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let processIDs = stateHome.url.appendingPathComponent("process-ids.txt")
        let startCount = stateHome.url.appendingPathComponent("start-count.txt")
        let backend = try backend(
            settings: fixtureSettings(
                stateHome: stateHome.url,
                processPIDFile: processIDs,
                startCountFile: startCount
            ),
            timelines: [.init(id: UUID(), title: "Concurrent startup")]
        )

        async let first = backend.operatedTimelines()
        async let second = backend.operatedTimelines()
        _ = try await (first, second)
        await backend.shutdown()

        let starts = try String(contentsOf: startCount, encoding: .utf8)
            .split(whereSeparator: \.isNewline)
        #expect(starts.count == 1, "Concurrent startup launched \(starts.count) ACP processes.")
        let launchedPIDs = try String(contentsOf: processIDs, encoding: .utf8)
            .split(whereSeparator: \.isNewline)
            .compactMap { Int32($0) }
        for pid in launchedPIDs { _ = kill(-pid, SIGKILL) }
    }

    @Test("shutdown waits for in-flight connection setup and leaves no process")
    @MainActor
    func shutdownDuringConnectionSetupCleansProcess() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let processIDs = stateHome.url.appendingPathComponent("process-ids.txt")
        let backend = try backend(settings: fixtureSettings(
            stateHome: stateHome.url,
            processPIDFile: processIDs,
            initializeDelayMilliseconds: 1_000
        ))
        let connection = Task { try await backend.operatedTimelines() }
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: processIDs.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(FileManager.default.fileExists(atPath: processIDs.path))

        await backend.shutdown()
        do {
            _ = try await connection.value
            Issue.record("Connection setup unexpectedly completed after shutdown.")
        } catch { /* Shutdown rejects or interrupts the in-flight connection. */ }

        let launchedPIDs = try String(contentsOf: processIDs, encoding: .utf8)
            .split(whereSeparator: \.isNewline)
            .compactMap { Int32($0) }
        for pid in launchedPIDs {
            #expect(kill(pid, 0) != 0, "ACP process \(pid) survived shutdown during connection setup")
        }
    }

    @Test("same-Timeline concurrent Turns do not replace active cancellation state")
    @MainActor
    func concurrentTurnsOnOneTimelineAreRejectedWithoutReplacingActiveTurn() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let promptStarted = stateHome.url.appendingPathComponent("prompt-started")
        let backend = try backend(
            settings: fixtureSettings(
                stateHome: stateHome.url,
                promptDelayMilliseconds: 1_000,
                promptStartedFile: promptStarted
            ),
            timelines: [.init(id: timelineID, title: "Single active Turn")]
        )
        let first = Task {
            try await backend.runTurn(
                .init(timelineID: timelineID, message: "first"),
                updates: RecordingUpdateSink()
            )
        }
        for _ in 0..<200 where !FileManager.default.fileExists(atPath: promptStarted.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(FileManager.default.fileExists(atPath: promptStarted.path))

        do {
            _ = try await backend.runTurn(
                .init(timelineID: timelineID, message: "second"),
                updates: RecordingUpdateSink()
            )
            Issue.record("A second same-Timeline Turn unexpectedly replaced the active Turn.")
        } catch let AscendantBackendError.terminal(failure) {
            #expect(failure.code == "acpTurnAlreadyActive")
        }
        #expect(try await first.value == "fixture reply: first")
        await backend.shutdown()
    }

    @Test("scoped cancellation reaches one ACP session and preserves another Timeline Turn")
    @MainActor
    func scopedCancellationStopsOnlyTheAddressedTimeline() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let firstTimelineID = UUID()
        let secondTimelineID = UUID()
        let cancelFile = stateHome.url.appendingPathComponent("cancelled-sessions.txt")
        let promptStarted = stateHome.url.appendingPathComponent("prompt-started")
        let backend = try backend(
            settings: fixtureSettings(
                stateHome: stateHome.url,
                promptStartedFile: promptStarted,
                cancellationFile: cancelFile
            ),
            timelines: [
                .init(id: firstTimelineID, title: "Cancel target"),
                .init(id: secondTimelineID, title: "Concurrent survivor"),
            ]
        )
        let cancelledUpdates = RecordingUpdateSink()
        let first = Task {
            try await backend.runTurn(
                .init(timelineID: firstTimelineID, message: "[fixture:wait]", clientTurnID: "turn-a"),
                updates: cancelledUpdates
            )
        }
        let second = Task {
            try await backend.runTurn(
                .init(timelineID: secondTimelineID, message: "survive", clientTurnID: "turn-b"),
                updates: RecordingUpdateSink()
            )
        }
        for _ in 0..<200 where !FileManager.default.fileExists(atPath: promptStarted.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(FileManager.default.fileExists(atPath: promptStarted.path))

        await backend.cancelTurn(timelineID: firstTimelineID, clientTurnID: " turn-a ")

        do {
            _ = try await first.value
            Issue.record("The addressed ACP Turn unexpectedly completed successfully.")
        } catch let error as AscendantBackendError {
            guard case .cancelled = error else {
                Issue.record("Expected ACP cancellation, received \(error).")
                await backend.shutdown()
                return
            }
        }
        do {
            #expect(try await second.value == "fixture reply: survive")
        } catch {
            Issue.record("The unrelated Timeline Turn failed after scoped cancellation: \(error).")
        }
        // The Runtime records `session/cancel` as it processes it, after the
        // Turn ended, so wait for the record instead of racing it.
        for _ in 0..<200 where wireEvents(cancelFile).isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        let cancellationIDs = wireEvents(cancelFile)
        let sessionsData = try Data(contentsOf: stateHome.url.appendingPathComponent("\(backend.identity.id.uuidString).json"))
        let sessions = try #require(JSONSerialization.jsonObject(with: sessionsData) as? [String: [String: Any]])
        let targetSessionID = try #require(sessions[firstTimelineID.uuidString]?["sessionID"] as? String)
        #expect(cancellationIDs == [targetSessionID])
        #expect(await cancelledUpdates.updates.allSatisfy { $0.text != "late update" })
        await backend.shutdown()
    }

    @Test("shutdown terminates the agent process group and reaps its descendants")
    @MainActor
    func shutdownCleansProcessTree() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let pidFile = stateHome.url.appendingPathComponent("descendant.pid")
        let backend = try backend(settings: fixtureSettings(stateHome: stateHome.url, descendantPIDFile: pidFile))
        _ = try await backend.operatedTimelines()
        let pidText = try String(contentsOf: pidFile, encoding: .utf8)
        let childPID = try #require(Int32(pidText))

        await backend.shutdown()

        try await requireDead(pid: childPID, message: "ACP child process \(childPID) survived backend shutdown")
    }

    @Test("shutdown cleans the agent process group after its leader exits")
    @MainActor
    func shutdownCleansProcessTreeAfterLeaderExit() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let pidFile = stateHome.url.appendingPathComponent("descendant.pid")
        let leaderPIDFile = stateHome.url.appendingPathComponent("leader.pid")
        let leaderExitFile = stateHome.url.appendingPathComponent("leader-exited")
        let timelineID = UUID()
        let backend = try backend(
            settings: fixtureSettings(
                stateHome: stateHome.url,
                descendantPIDFile: pidFile,
                processExitFile: leaderExitFile,
                exitAfterPromptMilliseconds: 25,
                processPIDFile: leaderPIDFile
            ),
            timelines: [.init(id: timelineID, title: "Leader exits before retirement")]
        )
        _ = try await backend.operatedTimelines()
        let childPID = try #require(Int32(String(contentsOf: pidFile, encoding: .utf8)))
        #expect(try await backend.runTurn(
            .init(timelineID: timelineID, message: "exit leader"),
            updates: RecordingUpdateSink()
        ) == "fixture reply: exit leader")
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: leaderExitFile.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(FileManager.default.fileExists(atPath: leaderExitFile.path), "Fixture leader must exit before backend retirement")
        let leaderPIDText = try String(contentsOf: leaderPIDFile, encoding: .utf8)
        let leaderPID = try #require(Int32(leaderPIDText.split(whereSeparator: \.isNewline).first ?? ""))
        let processGroupID = try #require(backend.testProcessGroupID)
        #expect(processGroupID == leaderPID)
        for _ in 0..<500 where backend.testLeaderIsRunning {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!backend.testLeaderIsRunning, "Foundation.Process must observe and reap the exited fixture leader before shutdown")
        #expect(kill(childPID, 0) == 0, "Fixture descendant must still be alive before backend retirement")
        #expect(getpgid(childPID) == processGroupID, "Fixture descendant must remain in the recorded process group")

        let started = ContinuousClock.now
        await backend.shutdown()
        #expect(ContinuousClock.now - started < .seconds(5), "Shutdown must finish before the inherited writers expire")

        try await requireDead(pid: childPID, message: "ACP descendant \(childPID) survived retirement after its leader exited")
        #expect(kill(-processGroupID, 0) != 0 && errno == ESRCH, "Recorded ACP process group survived backend retirement")
    }

    @Test("an ACP process crash during a prompt is insertionUnknown and makes the lifecycle unusable")
    @MainActor
    func crashIsLifecycleUnusable() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let secret = "crash-secret-\(UUID().uuidString)"
        let backend = try backend(
            settings: fixtureSettings(stateHome: stateHome.url, crashOnPrompt: true),
            secrets: ["env-secret.API_TOKEN": .string(secret)],
            timelines: [.init(id: timelineID, title: "Crash")]
        )

        do {
            _ = try await backend.runTurn(.init(timelineID: timelineID, message: "crash"), updates: RecordingUpdateSink())
            Issue.record("Expected a crashed ACP process to leave the prompt's insertion unknown.")
        } catch let AscendantBackendError.insertionUnknown(failure) {
            // The prompt response was lost with the process, so the prompt may
            // have been inserted. The same failure retires the backend.
            #expect(failure?.code == "acpTransportUnusable")
            #expect(failure?.message.contains(secret) == false)
        }
        await backend.shutdown()
    }

    @Test("a reused ACP Session ID quarantines only its Runtime during startup", arguments: [false, true])
    @MainActor
    func sessionCollisionIsolatedAtStartup(recovering: Bool) async throws {
        let bad = try makeTemporaryStateHome()
        let good = try makeTemporaryStateHome()
        defer { bad.cleanup(); good.cleanup() }
        let nodeID = UUID(), badID = UUID(), goodID = UUID()
        let first = UUID(), second = UUID(), healthy = UUID()
        let manifest = NodeManifest(
            broker: .init(host: "127.0.0.1", port: 1883, namespace: "collision-\(UUID().uuidString.lowercased())"),
            node: .init(id: nodeID),
            ascendants: [
                .init(id: badID, name: "Reusing", defaultTimelineID: first, backend: .init(
                    kind: ACPAscendantBackend.kind, settings: try fixtureSettings(stateHome: bad.url, reuseID: true)
                )),
                .init(id: goodID, name: "Healthy", defaultTimelineID: healthy, backend: .init(
                    kind: ACPAscendantBackend.kind, settings: try fixtureSettings(stateHome: good.url)
                )),
            ],
            timelines: [
                .init(id: first, title: "First", operatingAscendantID: badID),
                .init(id: second, title: "Second", operatingAscendantID: badID),
                .init(id: healthy, title: "Healthy", operatingAscendantID: goodID),
            ]
        )
        var adapters = NodeRuntimeAdapters.default
        adapters.ascendants.registerBackend(
            kind: ACPAscendantBackend.kind, settings: ACPAscendantBackend.settingsSchema
        ) { ascendant, configuration, services, timelines in
            try ACPAscendantBackend(
                ascendant: ascendant, configuration: configuration, services: services, timelines: timelines
            )
        }
        let directory = bad.url.appendingPathComponent("journals")
        if recovering {
            let journals = TimelineJournalStore(
                directoryURL: directory.appendingPathComponent(nodeID.uuidString.lowercased())
            )
            let recorder = TimelineJournalRecorder(journals: journals)
            for id in [first, second] {
                try await journals.ensureTimelineCreated(
                    timelineID: id, title: "Recovered", runtimeInstanceID: badID, attachments: []
                )
                try await recorder.appendSessionTransition(
                    timelineID: id, sessionID: "private-collision-id", runtimeInstanceID: badID,
                    state: .live, projectKind: .scratch, cwd: bad.url.path
                )
            }
        }
        let runtime = try await NodeRuntime(
            plan: manifest.compileLaunchPlan(), adapters: adapters,
            timelineJournalDirectory: directory
        )
        try await runtime.start()
        defer { Task { @MainActor in await runtime.shutdown() } }
        let snapshot = try await runtime.diagnosticsAscendantSnapshot(badID)
        #expect(snapshot.runtimeInstance.quarantined)
        #expect(snapshot.runtimeInstance.health == .failed)
        #expect(Set(snapshot.timelines.map(\.id)) == [first, second])
        let reply = try await runtime.turn(.init(message: "hello", timelineID: healthy, clientTurnID: "healthy"))
        #expect(reply.text == "fixture reply: hello")
    }

    @Test("crashed process is quarantined and reconstructed once on the next Turn")
    @MainActor
    func crashQuarantinesAndReconstructsBackend() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let ascendantID = UUID()
        let timelineID = UUID()
        let crashMarker = stateHome.url.appendingPathComponent("crashed-once")
        let settings = try fixtureSettings(stateHome: stateHome.url, crashOnceMarker: crashMarker)
        let configuration = AscendantBackendConfiguration(kind: ACPAscendantBackend.kind, settings: settings)
        let manifest = NodeManifest(
            broker: .init(host: "127.0.0.1", port: 1883, namespace: "acp-crash-\(UUID().uuidString.lowercased())"),
            node: .init(id: UUID()),
            ascendants: [.init(id: ascendantID, name: "Crash fixture", defaultTimelineID: timelineID, backend: configuration)],
            timelines: [.init(id: timelineID, title: "Crash recovery", operatingAscendantID: ascendantID, project: .local(stateHome.url.path))]
        )
        let factoryCount = BackendFactoryCount()
        var adapters = NodeRuntimeAdapters.default
        adapters.ascendants.registerBackend(
            kind: ACPAscendantBackend.kind,
            settings: ACPAscendantBackend.settingsSchema
        ) { ascendant, backendConfiguration, services, timelines in
            await factoryCount.increment()
            return try ACPAscendantBackend(
                ascendant: ascendant,
                configuration: backendConfiguration,
                services: services,
                timelines: timelines
            )
        }
        let journalDirectory = stateHome.url.appendingPathComponent("timeline-journals")
        let runtime = try await NodeRuntime(
            plan: manifest.compileLaunchPlan(), adapters: adapters, timelineJournalDirectory: journalDirectory
        )
        try await runtime.start()

        do {
            _ = try await runtime.turn(.init(message: "crash", timelineID: timelineID, clientTurnID: "crash-once"))
            Issue.record("Expected the first ACP Turn to end insertionUnknown.")
        } catch let TurnError.insertionUnknown(failedTimelineID, failedClientTurnID) {
            #expect(failedTimelineID == timelineID)
            #expect(failedClientTurnID == "crash-once")
        } catch {
            await runtime.shutdown()
            throw error
        }
        #expect(await runtime.backendHealth(for: ascendantID) == .failed)
        #expect(runtime.runtimeInstanceObject(for: ascendantID)?.health == .failed)

        let recovered = try await runtime.turn(.init(message: "recover", timelineID: timelineID, clientTurnID: "after-crash"))
        #expect(recovered.text == "fixture reply: recover")
        #expect(await factoryCount.value == 2)
        #expect(await runtime.backendHealth(for: ascendantID) == .healthy)
        #expect(runtime.runtimeInstanceObject(for: ascendantID)?.health == .healthy)
        await runtime.shutdown()
        let store = TimelineJournalStore(directoryURL: journalDirectory.appendingPathComponent(manifest.node.id.uuidString.lowercased()))
        let journal = try await store.journal(for: timelineID)
        #expect(await journal.timelineProjection()?.latestSession?.cwd == stateHome.url.standardizedFileURL.path)
        let records = try await journal.replay()
        #expect(records.contains { record in
            if case let .acpUpdate(_, update) = record.payload {
                return update.clientTurnID == "after-crash"
            }
            return false
        })
    }

    @Test("a Runtime that exits during a Turn ends it, and Timeline requests start the Runtime again or say that it does not start", arguments: [true, false])
    @MainActor
    func runtimeExitEndsTheTurn(restarts: Bool) async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let ascendantID = UUID(), timelineID = UUID()
        let configuration = AscendantBackendConfiguration(
            kind: ACPAscendantBackend.kind, settings: try fixtureSettings(stateHome: stateHome.url)
        )
        let manifest = NodeManifest(
            broker: .init(host: "127.0.0.1", port: 1883, namespace: "acp-exit-\(UUID().uuidString.lowercased())"),
            node: .init(id: UUID()),
            ascendants: [.init(id: ascendantID, name: "Exit fixture", defaultTimelineID: timelineID, backend: configuration)],
            timelines: [.init(id: timelineID, title: "Exit", operatingAscendantID: ascendantID)]
        )
        let factoryCount = BackendFactoryCount()
        var adapters = NodeRuntimeAdapters.default
        adapters.ascendants.registerBackend(
            kind: ACPAscendantBackend.kind, settings: ACPAscendantBackend.settingsSchema
        ) { ascendant, backendConfiguration, services, timelines in
            await factoryCount.increment()
            if await factoryCount.value > 1, !restarts {
                throw AscendantBackendError.invalidConfiguration("private detail")
            }
            return try ACPAscendantBackend(
                ascendant: ascendant, configuration: backendConfiguration, services: services, timelines: timelines
            )
        }
        let runtime = try await NodeRuntime(
            plan: manifest.compileLaunchPlan(), adapters: adapters,
            timelineJournalDirectory: stateHome.url.appendingPathComponent("journals")
        )
        try await runtime.start()
        let started = ContinuousClock.now
        do {
            _ = try await runtime.turn(.init(
                message: "[fixture:exit-after-insertion]", timelineID: timelineID, clientTurnID: "exits"
            ))
            Issue.record("The Turn of a Runtime that exited must fail.")
        } catch let error as TurnError {
            #expect(error.reasonCode == "backendLifecycleUnusable")
            #expect(error.statusCode == 503)
        }
        #expect(ContinuousClock.now - started < .seconds(30))
        #expect(await runtime.backendHealth(for: ascendantID) == .failed)
        if restarts {
            let created = try await runtime.createTimeline(title: "After", ascendantID: ascendantID)
            #expect(created.title == "After")
            #expect(await runtime.backendHealth(for: ascendantID) == .healthy)
        } else {
            do {
                _ = try await runtime.createTimeline(title: "After", ascendantID: ascendantID)
                Issue.record("A Timeline needs a Runtime that starts.")
            } catch let error as NodeRuntimeError {
                #expect(error.reasonCode == "runtimeInstanceUnavailable")
                #expect(error.statusCode == 503)
                #expect(!error.publicMessage.contains("private detail"))
            }
        }
        await runtime.shutdown()
    }

    @Test("a Node with a corrupt journal starts and serves its other Timelines", arguments: [true, false])
    @MainActor
    func corruptJournalDoesNotStopTheNode(hasSession: Bool) async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let ascendantID = UUID(), corrupt = UUID(), sound = UUID()
        let scratchRoot = stateHome.url.appendingPathComponent("scratch", isDirectory: true)
        var settings = try fixtureSettings(stateHome: stateHome.url)
        settings["scratchRoot"] = .string(scratchRoot.path)
        let manifest = NodeManifest(
            broker: .init(host: "127.0.0.1", port: 1883, namespace: "acp-corrupt-\(UUID().uuidString.lowercased())"),
            node: .init(id: UUID()),
            ascendants: [.init(
                id: ascendantID, name: "Corrupt journal", defaultTimelineID: sound,
                backend: .init(kind: ACPAscendantBackend.kind, settings: settings)
            )],
            timelines: [
                .init(id: sound, title: "Sound", operatingAscendantID: ascendantID),
                .init(id: corrupt, title: "Corrupt", operatingAscendantID: ascendantID),
            ]
        )
        let journals = stateHome.url.appendingPathComponent("journals")
        let directory = journals.appendingPathComponent(manifest.node.id.uuidString.lowercased())
        do {
            let store = TimelineJournalStore(directoryURL: directory)
            try await store.ensureTimelineCreated(
                timelineID: corrupt, title: "Corrupt", runtimeInstanceID: ascendantID, attachments: []
            )
            if hasSession {
                try await TimelineJournalRecorder(journals: store).appendSessionTransition(
                    timelineID: corrupt, sessionID: "old", runtimeInstanceID: ascendantID,
                    state: .live, projectKind: .scratch, cwd: stateHome.url.path
                )
            }
        }
        let handle = try FileHandle(forWritingTo: TimelineJournalStore.fileURL(for: corrupt, in: directory))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("0000000000000000 1700000000000 {}\n".utf8))
        try handle.close()
        var adapters = NodeRuntimeAdapters.default
        adapters.ascendants.registerBackend(
            kind: ACPAscendantBackend.kind, settings: ACPAscendantBackend.settingsSchema
        ) { ascendant, backendConfiguration, services, timelines in
            try ACPAscendantBackend(
                ascendant: ascendant, configuration: backendConfiguration, services: services, timelines: timelines
            )
        }
        let runtime = try await NodeRuntime(
            plan: manifest.compileLaunchPlan(), adapters: adapters, timelineJournalDirectory: journals
        )
        try await runtime.start()
        let reply = try await runtime.turn(.init(message: "hello", timelineID: sound, clientTurnID: "sound"))
        #expect(reply.text == "fixture reply: hello")
        await #expect(throws: (any Error).self) {
            _ = try await runtime.turn(.init(message: "hello", timelineID: corrupt, clientTurnID: "corrupt"))
        }
        let folders = try FileManager.default.contentsOfDirectory(atPath: scratchRoot.path)
        #expect(folders.count == 1, "The read-only Timeline must get no scratch folder.")
        await runtime.shutdown()
    }

    @Test("runtime-created Timeline does not prevent NodeRuntime restart")
    @MainActor
    func runtimeTimelineDoesNotPreventRestart() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let ascendantID = UUID()
        let configuredTimelineID = UUID()
        let configuration = AscendantBackendConfiguration(
            kind: ACPAscendantBackend.kind,
            settings: try fixtureSettings(stateHome: stateHome.url, paginatedListMode: "later-page")
        )
        let manifest = NodeManifest(
            broker: .init(host: "127.0.0.1", port: 1883, namespace: "acp-restart-\(UUID().uuidString.lowercased())"),
            node: .init(id: UUID()),
            ascendants: [.init(id: ascendantID, name: "Restart fixture", defaultTimelineID: configuredTimelineID, backend: configuration)],
            timelines: [.init(id: configuredTimelineID, title: "Configured identity", operatingAscendantID: ascendantID)]
        )
        var adapters = NodeRuntimeAdapters.default
        adapters.ascendants.registerBackend(
            kind: ACPAscendantBackend.kind,
            settings: ACPAscendantBackend.settingsSchema
        ) { ascendant, backendConfiguration, services, timelines in
            try ACPAscendantBackend(
                ascendant: ascendant,
                configuration: backendConfiguration,
                services: services,
                timelines: timelines
            )
        }

        let firstRuntime = try await NodeRuntime(plan: manifest.compileLaunchPlan(), adapters: adapters)
        try await firstRuntime.start()
        let runtimeInstance = try #require(firstRuntime.runtimeInstanceObject(for: ascendantID))
        #expect(runtimeInstance.runtimeInstanceID == ascendantID)
        #expect(runtimeInstance.nodeID == manifest.node.id)
        #expect(runtimeInstance.runtimeKind == "local-command")
        #expect(runtimeInstance.runtimeVersion == "1")
        #expect(runtimeInstance.health == .healthy)
        #expect(runtimeInstance.rawCapabilities["session"] != nil)
        let createdTimeline = try await firstRuntime.createTimeline(title: "Process-scoped", ascendantID: ascendantID)
        #expect(createdTimeline.timelineID != configuredTimelineID)
        await firstRuntime.shutdown()
        #expect(firstRuntime.runtimeInstanceObject(for: ascendantID) == nil)

        let restartedRuntime = try await NodeRuntime(plan: manifest.compileLaunchPlan(), adapters: adapters)
        try await restartedRuntime.start()
        let snapshot = await restartedRuntime.snapshot()
        #expect(snapshot.operatedTimelineIDs == [configuredTimelineID])
        #expect(await restartedRuntime.timeline(id: configuredTimelineID)?.title == "Configured identity")
        #expect(await restartedRuntime.timeline(id: createdTimeline.timelineID) == nil)
        let configuredTurn = try await restartedRuntime.turn(.init(
            message: "verify configured session survives restart",
            timelineID: configuredTimelineID,
            clientTurnID: "configured-session-restart"
        ))
        #expect(configuredTurn.text == "fixture reply: verify configured session survives restart")
        await restartedRuntime.shutdown()
    }

    @Test("session list stops when an agent repeats its cursor")
    @MainActor
    func sessionListStopsOnRepeatedCursor() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let requestFile = stateHome.url.appendingPathComponent("list-requests.txt")
        let backend = try backend(
            settings: fixtureSettings(
                stateHome: stateHome.url,
                paginatedListMode: "repeating-cursor",
                listRequestFile: requestFile
            ),
            timelines: [.init(id: timelineID, title: "Configured")]
        )
        _ = try await backend.createTimeline(id: timelineID, title: "Configured")

        #expect(try await backend.operatedTimelines().map(\.id) == [timelineID])
        let requests = try String(contentsOf: requestFile, encoding: .utf8)
            .split(whereSeparator: \.isNewline)
        #expect(requests == ["first", "fixture-repeat"])
        await backend.shutdown()
    }

    @Test("session list stops at the maximum page count")
    @MainActor
    func sessionListStopsAtMaximumPageCount() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let requestFile = stateHome.url.appendingPathComponent("list-requests.txt")
        let backend = try backend(
            settings: fixtureSettings(
                stateHome: stateHome.url,
                paginatedListMode: "unbounded",
                listRequestFile: requestFile
            )
        )

        #expect(try await backend.operatedTimelines().isEmpty)
        let requests = try String(contentsOf: requestFile, encoding: .utf8)
            .split(whereSeparator: \.isNewline)
        #expect(requests.count == 100)
        await backend.shutdown()
    }

    @Test("an agent that exits during session pagination fails cleanly and a fresh backend recovers")
    @MainActor
    func paginationAgentExitIsBoundedAndRecoverable() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let configuredTimelineID = UUID()

        // The faulted agent answers page one with a cursor and exits on page two.
        let faulted = try backend(
            settings: fixtureSettings(
                stateHome: stateHome.url,
                paginatedListMode: "later-page",
                listExitAfter: 2
            ),
            timelines: [.init(id: configuredTimelineID, title: "Configured")]
        )
        do {
            _ = try await faulted.operatedTimelines()
            Issue.record("Exiting during session pagination did not surface as a failure.")
        } catch let error as AscendantBackendError {
            guard case .lifecycleUnusable = error else {
                Issue.record("Expected lifecycleUnusable from a dead pagination agent, got \(error).")
                await faulted.shutdown()
                return
            }
        }
        await faulted.shutdown()

        // A backend without the fault serves the same configured Timeline.
        let healthy = try backend(
            settings: fixtureSettings(stateHome: stateHome.url, paginatedListMode: "later-page"),
            timelines: [.init(id: configuredTimelineID, title: "Configured")]
        )
        #expect(try await healthy.operatedTimelines().map(\.id) == [configuredTimelineID])
        let response = try await healthy.runTurn(
            .init(timelineID: configuredTimelineID, message: "after pagination exit"),
            updates: RecordingUpdateSink()
        )
        #expect(response == "fixture reply: after pagination exit")
        await healthy.shutdown()
    }

    @Test("Node startup fails cleanly when the agent exits during pagination and a restart recovers")
    @MainActor
    func nodeStartupSurvivesPaginationExit() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let ascendantID = UUID()
        let timelineID = UUID()

        func makeRuntime(listExitAfter: Int?) async throws -> NodeRuntime {
            let manifest = NodeManifest(
                broker: .init(host: "127.0.0.1", port: 1883, namespace: "acp-pagination-\(UUID().uuidString.lowercased())"),
                node: .init(id: UUID()),
                ascendants: [.init(
                    id: ascendantID,
                    name: "Pagination fixture",
                    defaultTimelineID: timelineID,
                    backend: .init(
                        kind: ACPAscendantBackend.kind,
                        settings: try fixtureSettings(
                            stateHome: stateHome.url,
                            paginatedListMode: "later-page",
                            listExitAfter: listExitAfter
                        )
                    )
                )],
                timelines: [.init(id: timelineID, title: "Configured", operatingAscendantID: ascendantID)]
            )
            var adapters = NodeRuntimeAdapters.default
            adapters.ascendants.registerBackend(
                kind: ACPAscendantBackend.kind,
                settings: ACPAscendantBackend.settingsSchema
            ) { ascendant, configuration, services, timelines in
                try ACPAscendantBackend(
                    ascendant: ascendant,
                    configuration: configuration,
                    services: services,
                    timelines: timelines
                )
            }
            let runtime = try await NodeRuntime(plan: manifest.compileLaunchPlan(), adapters: adapters)
            try await runtime.start()
            return runtime
        }

        do {
            _ = try await makeRuntime(listExitAfter: 2)
            Issue.record("Node startup succeeded while the agent exited during session pagination.")
        } catch {
            // Startup must fail rather than hang or crash the process.
        }

        let restarted = try await makeRuntime(listExitAfter: nil)
        let turn = try await restarted.turn(.init(
            message: "restarted after pagination exit",
            timelineID: timelineID,
            clientTurnID: "pagination-restart"
        ))
        #expect(turn.text == "fixture reply: restarted after pagination exit")
        await restarted.shutdown()
    }

    @Test("Timeline operations are idempotent and unknown removals are ignored")
    @MainActor
    func timelineOperationsAreIdempotent() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let configuredID = UUID()
        let timeline = NodeManifest.Timeline(id: configuredID, title: "Configured")
        let backend = try fixtureBackend(timelines: [timeline], stateHome: stateHome.url)

        _ = try await backend.createTimeline(id: configuredID, title: timeline.title)
        #expect(try await backend.operatedTimelines().map(\.id) == [configuredID])
        let created = try await backend.createTimeline(id: UUID(), title: "Runtime")
        let createdAgain = try await backend.createTimeline(id: created.id, title: "Ignored")
        #expect(createdAgain.id == created.id)
        #expect(try await backend.operatedTimelines().count == 2)
        let renamed = try await backend.renameTimeline(id: created.id, title: "Renamed")
        #expect(renamed.title == "Renamed")
        await backend.removeTimeline(id: created.id)
        await backend.removeTimeline(id: created.id)
        #expect(try await backend.operatedTimelines().map(\.id) == [configuredID])
        await backend.shutdown()
    }

    @Test("runTurn streams assistant and tool updates before a terminal completion")
    @MainActor
    func runTurnStreamsFixtureEvents() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let backend = try fixtureBackend(timelines: [.init(id: timelineID, title: "Configured")], stateHome: stateHome.url)
        let sink = RecordingUpdateSink()

        let result = try await backend.runTurn(
            .init(timelineID: timelineID, message: "hello"),
            updates: sink
        )

        #expect(result == "fixture reply: hello")
        let updates = await sink.updates
        #expect(updates.map(\.kind) == [
            .assistantText,
            .assistantText,
            .toolCall,
            .toolState,
            .completion,
        ])
        #expect(updates.map(\.text).compactMap { $0 }.joined() == "fixture reply: hello")
        #expect(updates[2].toolState?.toolStatus == .pending)
        #expect(updates[3].toolState?.toolStatus == .completed)
        #expect(updates.last?.terminal == true)

        let limitedSink = RecordingUpdateSink()
        do {
            _ = try await backend.runTurn(
                .init(timelineID: timelineID, message: "[fixture:max-tokens]"),
                updates: limitedSink
            )
            Issue.record("Expected the fixture's max_tokens stop reason to be terminal.")
        } catch let AscendantBackendError.terminal(failure) {
            #expect(failure.code == "acpTurnStopped")
        }
        #expect(await limitedSink.updates.last?.kind == TurnUpdateKind.error)
        await backend.shutdown()
    }

    @Test("a Turn ends when the agent reports an idle without a stop reason")
    @MainActor
    func idleWithoutStopReasonEndsTheTurn() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let backend = try fixtureBackend(timelines: [.init(id: timelineID, title: "Configured")], stateHome: stateHome.url)
        let sink = RecordingUpdateSink()

        // An omitted stop reason ends the Turn with an unspecified reason,
        // which is neither success nor failure (ADR 0019 §2).
        let result = try await backend.runTurn(
            .init(timelineID: timelineID, message: "[fixture:idle-without-stop-reason]"),
            updates: sink
        )

        #expect(result == "fixture reply: [fixture:idle-without-stop-reason]")
        #expect(await sink.updates.last?.kind == .completion)
        await backend.shutdown()
    }

    @Test("a whole agent message upsert replaces the accumulated assistant text")
    @MainActor
    func wholeAgentMessageUpsertBecomesTheAssistantText() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let backend = try fixtureBackend(timelines: [.init(id: timelineID, title: "Configured")], stateHome: stateHome.url)
        let sink = RecordingUpdateSink()

        let result = try await backend.runTurn(
            .init(timelineID: timelineID, message: "[fixture:agent-message]"),
            updates: sink
        )

        #expect(result == "upserted reply: [fixture:agent-message]")
        let texts = await sink.updates.map(\.text).compactMap { $0 }
        #expect(texts == ["upserted reply: [fixture:agent-message]"])
        await backend.shutdown()
    }

    @Test("a whole-message update replaces only its own message in the Turn result")
    @MainActor
    func wholeAgentMessageKeepsOtherMessages() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let backend = try fixtureBackend(timelines: [.init(id: timelineID, title: "Configured")], stateHome: stateHome.url)
        let sink = RecordingUpdateSink()

        let result = try await backend.runTurn(
            .init(timelineID: timelineID, message: "[fixture:replace-first-message]"),
            updates: sink
        )

        #expect(result == "final second")
        // The live stream only appends, so it holds the draft too (D43 on #551).
        #expect(await sink.updates.compactMap(\.text) == ["draft", " second", "final"])
        await backend.shutdown()
    }

    @Test("prompt deadline exceeds the shorter protocol default")
    @MainActor
    func promptDeadlineIsSeparateFromProtocolDefault() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let backend = try backend(
            settings: fixtureSettings(
                stateHome: stateHome.url,
                promptProgressDurationMilliseconds: 2_500,
                promptProgressIntervalMilliseconds: 250
            ),
            timelines: [.init(id: timelineID, title: "Long Turn")],
            // Also bounds `initialize`, which starts the Node.js fixture.
            protocolTimeoutSeconds: 2,
            promptTimeoutSeconds: 10
        )
        let sink = RecordingUpdateSink()

        let response = try await backend.runTurn(
            .init(timelineID: timelineID, message: "do long work"),
            updates: sink
        )

        #expect(response.contains("fixture reply: do long work"))
        #expect(await sink.updates.filter { $0.kind == TurnUpdateKind.assistantText }.count >= 6)
        #expect(try await backend.operatedTimelines().map(\.id) == [timelineID])
        await backend.shutdown()
    }

    @Test("agent terminal failures are terminal and leave the backend usable")
    @MainActor
    func agentFailureIsTerminal() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        var settings = try fixtureSettings(stateHome: stateHome.url)
        settings["env.ORDINARY_TEXT"] = .string("fixture")
        let backend = try backend(
            settings: settings,
            secrets: ["env-secret.API_TOKEN": .string("terminal")],
            timelines: [.init(id: timelineID, title: "Configured")]
        )
        do {
            _ = try await backend.runTurn(
                .init(timelineID: timelineID, message: "[fixture:terminal-error]"),
                updates: RecordingUpdateSink()
            )
            Issue.record("Expected the fixture's terminal error.")
        } catch let AscendantBackendError.terminal(failure) {
            #expect(failure.message.contains("fixture [REDACTED] error"))
            #expect(!failure.message.contains("terminal"))
        }
        #expect(try await backend.operatedTimelines().map(\.id) == [timelineID])
        await backend.shutdown()
    }

    @Test("runtime Timeline session mappings are discarded after backend restart")
    @MainActor
    func runtimeTimelineMappingIsDiscardedAfterRestart() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let ascendantID = UUID()
        let timelineID = UUID()
        let timeline = NodeManifest.Timeline(id: timelineID, title: "Runtime")
        let settings = try fixtureSettings(stateHome: stateHome.url)
        let first = try backend(settings: settings, timelines: [], ascendantID: ascendantID)
        _ = try await first.createTimeline(id: timelineID, title: timeline.title)
        _ = try await first.runTurn(
            .init(timelineID: timelineID, message: "create the durable session"),
            updates: RecordingUpdateSink()
        )
        await first.shutdown()

        let restarted = try backend(settings: settings, timelines: [], ascendantID: ascendantID)
        let storedSessionMap = try Data(contentsOf: stateHome.url.appendingPathComponent("\(ascendantID.uuidString).json"))
        let storedSessions = try #require(JSONSerialization.jsonObject(with: storedSessionMap) as? [String: Any])
        #expect(storedSessions.isEmpty)
        let firstList = try await restarted.operatedTimelines()
        let secondList = try await restarted.operatedTimelines()
        #expect(firstList.isEmpty)
        #expect(secondList.isEmpty)
        await #expect(throws: AscendantBackendError.timelineNotFound(timelineID)) {
            try await restarted.runTurn(
                .init(timelineID: timelineID, message: "runtime Timelines do not survive restart"),
                updates: RecordingUpdateSink()
            )
        }
        await restarted.removeTimeline(id: UUID())
        #expect(try await restarted.operatedTimelines().isEmpty)
        await restarted.shutdown()
    }

    @Test("session list omission falls back to local Gnostic Timeline projections")
    @MainActor
    func sessionListCapabilityIsOptional() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let timeline = NodeManifest.Timeline(id: timelineID, title: "Configured")
        let backend = try backend(
            settings: fixtureSettings(stateHome: stateHome.url, supportsList: false),
            timelines: [timeline]
        )

        #expect(try await backend.operatedTimelines().map(\.id) == [timelineID])
        await backend.shutdown()
    }

    @Test("failed best-effort session close does not poison the backend")
    @MainActor
    func failedSessionCloseDoesNotPoisonBackend() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let initialID = UUID()
        let backend = try backend(
            settings: fixtureSettings(stateHome: stateHome.url, failClose: true),
            timelines: [.init(id: initialID, title: "Initial")]
        )

        _ = try await backend.createTimeline(id: initialID, title: "Initial")
        await backend.removeTimeline(id: initialID)
        let replacementID = UUID()
        _ = try await backend.createTimeline(id: replacementID, title: "Replacement")
        let response = try await backend.runTurn(
            .init(timelineID: replacementID, message: "backend remains usable"),
            updates: RecordingUpdateSink()
        )
        #expect(response == "fixture reply: backend remains usable")
        await backend.shutdown()
    }

    // MARK: - AscendantBackend conformance (GNO-PLAT-060, #452)

    @Test("conformance: identity and configuration")
    @MainActor
    func conformanceIdentityAndConfiguration() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let fixture = conformanceFixture(stateHome: stateHome.url, signal: AscendantConformanceTurnSignal())
        try await fixture.suite().checkIdentityAndConfiguration()
    }

    @Test("conformance: capability declaration agrees with conformance and fixture surfaces")
    @MainActor
    func conformanceCapabilityDeclarationAgrees() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let fixture = conformanceFixture(stateHome: stateHome.url, signal: AscendantConformanceTurnSignal())
        try await fixture.suite().checkCapabilityDeclarationAgrees()
    }

    @Test("conformance: Workspace attachment is projected")
    @MainActor
    func conformanceWorkspaceAttachmentProjects() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let fixture = conformanceFixture(stateHome: stateHome.url, signal: AscendantConformanceTurnSignal())
        try await fixture.suite().checkWorkspaceAttachmentProjects()
    }

    @Test("conformance: Timeline lifecycle")
    @MainActor
    func conformanceTimelineLifecycle() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let fixture = conformanceFixture(stateHome: stateHome.url, signal: AscendantConformanceTurnSignal())
        try await fixture.suite().checkTimelineLifecycle()
    }

    @Test("conformance: a successful Turn streams and returns text")
    @MainActor
    func conformanceSuccessfulTurn() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let fixture = conformanceFixture(stateHome: stateHome.url, signal: AscendantConformanceTurnSignal())
        try await fixture.suite().checkSuccessfulTurnStreamsText()
    }

    @Test("conformance: a terminal failure leaves the backend usable")
    @MainActor
    func conformanceTerminalFailure() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let fixture = conformanceFixture(stateHome: stateHome.url, signal: AscendantConformanceTurnSignal())
        try await fixture.suite().checkTerminalFailureKeepsBackendUsable()
    }

    @Test("conformance: backend cancellation interrupts a stalled Turn")
    @MainActor
    func conformanceBackendCancellation() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let fixture = conformanceFixture(stateHome: stateHome.url, signal: AscendantConformanceTurnSignal())
        try await fixture.suite().checkBackendCancellationInterruptsStall()
    }

    @Test("conformance: scoped cancellation interrupts a stalled Turn")
    @MainActor
    func conformanceScopedCancellation() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let fixture = conformanceFixture(stateHome: stateHome.url, signal: AscendantConformanceTurnSignal())
        try await fixture.suite().checkScopedCancellationInterruptsStall()
    }

    @Test("conformance: health, quarantine, reconstruction, and replay")
    @MainActor
    func conformanceHostHealthQuarantineAndReplay() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let fixture = conformanceHostFixture(stateHome: stateHome.url)
        try await fixture.suite().checkHealthQuarantineAndReplay()
    }

    /// The ACP backend implements the Workspace capability through the Gnostic gateway.
    @MainActor
    private func conformanceFixture(stateHome: URL, signal: AscendantConformanceTurnSignal) -> AscendantConformanceFixture {
        let workspace = AscendantConformanceWorkspaceService()
        return AscendantConformanceFixture(
            kind: ACPAscendantBackend.kind,
            surfaces: [.scopedCancellation, .terminalUpdate, .workspaceAttachment],
            workspaceService: workspace,
            expectedReply: { "fixture reply: \($0)" },
            awaitTurnStarted: { _ = await signal.waitUntilStarted() },
            makeBackend: { ascendant, timelines in
                let startedFile = stateHome.appendingPathComponent("prompt-started-\(UUID().uuidString).txt")
                watchACPStallStart(url: startedFile, signal: signal)
                let settings = try self.fixtureSettings(stateHome: stateHome, promptStartedFile: startedFile)
                let configured = NodeManifest.Ascendant(
                    id: ascendant.id,
                    name: ascendant.name,
                    defaultTimelineID: ascendant.defaultTimelineID,
                    backend: .init(kind: ACPAscendantBackend.kind, settings: settings)
                )
                return try ACPAscendantBackend(
                    ascendant: configured,
                    configuration: configured.backend,
                    services: AscendantBackendServices(workspace: workspace, permission: AscendantConformancePermissionService()),
                    timelines: timelines
                )
            }
        )
    }

    /// A host-level ACP fixture. `shutdown()` makes the live backend report
    /// lifecycle-unusable, so that breaks it until reconstruction.
    @MainActor
    private func conformanceHostFixture(stateHome: URL) -> AscendantHostConformanceFixture {
        let box = AscendantConformanceBackendBox()
        return AscendantHostConformanceFixture(
            kind: ACPAscendantBackend.kind,
            makeAdapters: {
                var adapters = NodeRuntimeAdapters.default
                adapters.ascendants.registerBackend(
                    kind: ACPAscendantBackend.kind,
                    settings: ACPAscendantBackend.settingsSchema
                ) { ascendant, _, services, timelines in
                    let settings = try self.fixtureSettings(stateHome: stateHome)
                    let configured = NodeManifest.Ascendant(
                        id: ascendant.id,
                        name: ascendant.name,
                        defaultTimelineID: ascendant.defaultTimelineID,
                        backend: .init(kind: ACPAscendantBackend.kind, settings: settings)
                    )
                    let backend = try ACPAscendantBackend(
                        ascendant: configured,
                        configuration: configured.backend,
                        services: services,
                        timelines: timelines
                    )
                    box.hold(backend)
                    return backend
                }
                return adapters
            },
            breakLiveBackend: {
                await box.backend?.shutdown()
            }
        )
    }

    /// Marks the shared signal once the ACP fixture writes its prompt-started file.
    private func watchACPStallStart(url: URL, signal: AscendantConformanceTurnSignal) {
        Task {
            let deadline = Date().addingTimeInterval(15)
            while Date() < deadline {
                if FileManager.default.fileExists(atPath: url.path) {
                    await signal.markStarted()
                    return
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
    }

    @MainActor
    private func fixtureBackend(
        timelines: [NodeManifest.Timeline],
        ascendantID: UUID = UUID(),
        stateHome: URL
    ) throws -> ACPAscendantBackend {
        try backend(settings: fixtureSettings(stateHome: stateHome), timelines: timelines, ascendantID: ascendantID)
    }

    func fixtureSettings(
        stateHome: URL,
        supportsList: Bool = true,
        reuseID: Bool = false,
        mcpGateway: Bool = false,
        paginatedListMode: String? = nil,
        listExitAfter: Int? = nil,
        listRequestFile: URL? = nil,
        failClose: Bool = false,
        permissionPrompt: Bool = false,
        permissionOutcome: String = "selected:allow-once",
        permissionResultFile: URL? = nil,
        unsupportedPermissionOptions: Bool = false,
        claudePermissionOptions: Bool = false,
        requiredAbsentEnvironmentKey: String? = nil,
        crashOnPrompt: Bool = false,
        descendantPIDFile: URL? = nil,
        processExitFile: URL? = nil,
        exitAfterPromptMilliseconds: Int? = nil,
        crashOnceMarker: URL? = nil,
        processPIDFile: URL? = nil,
        startCountFile: URL? = nil,
        initializeDelayMilliseconds: Int? = nil,
        promptDelayMilliseconds: Int? = nil,
        promptProgressDurationMilliseconds: Int? = nil,
        promptProgressIntervalMilliseconds: Int? = nil,
        promptStartedFile: URL? = nil,
        cancellationFile: URL? = nil,
        wireLogFile: URL? = nil,
        promptRequestFile: URL? = nil,
        initializeProtocolVersion: Int? = nil,
        initializeExtraCapabilities: String? = nil,
        rawFramesFile: URL? = nil,
        adjacentRawFrame: String? = nil,
        adjacentRawFrameCount: Int = 1
    ) throws -> [String: ManifestJSONValue] {
        let fixturePath = ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"]
            ?? URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("Fixtures/ACPAgent/agent.mjs")
                .path
        let statePath = stateHome.appendingPathComponent("agent-sessions.json").path
        var fixtureEnvironment = ["GNOSTIC_ACP_FIXTURE_STATE": statePath]
        if reuseID { fixtureEnvironment["GNOSTIC_ACP_FIXTURE_REUSE_ID"] = "1" }
        if mcpGateway { fixtureEnvironment["GNOSTIC_ACP_FIXTURE_MCP"] = "1" }
        if !supportsList { fixtureEnvironment["GNOSTIC_ACP_FIXTURE_NO_LIST"] = "1" }
        if let paginatedListMode { fixtureEnvironment["GNOSTIC_ACP_FIXTURE_PAGINATED_LIST"] = paginatedListMode }
        if let listExitAfter { fixtureEnvironment["GNOSTIC_ACP_FIXTURE_LIST_EXIT_AFTER"] = String(listExitAfter) }
        if let listRequestFile { fixtureEnvironment["GNOSTIC_ACP_FIXTURE_LIST_REQUEST_FILE"] = listRequestFile.path }
        if failClose { fixtureEnvironment["GNOSTIC_ACP_FIXTURE_CLOSE_ERROR"] = "1" }
        if permissionPrompt {
            fixtureEnvironment["GNOSTIC_ACP_FIXTURE_PERMISSION"] = "1"
            fixtureEnvironment["GNOSTIC_ACP_FIXTURE_PERMISSION_OUTCOME"] = permissionOutcome
        }
        if let permissionResultFile { fixtureEnvironment["GNOSTIC_ACP_FIXTURE_PERMISSION_RESULT_FILE"] = permissionResultFile.path }
        if unsupportedPermissionOptions { fixtureEnvironment["GNOSTIC_ACP_FIXTURE_PERMISSION_UNSUPPORTED"] = "1" }
        if claudePermissionOptions { fixtureEnvironment["GNOSTIC_ACP_FIXTURE_PERMISSION_CLAUDE"] = "1" }
        if let requiredAbsentEnvironmentKey {
            fixtureEnvironment["GNOSTIC_ACP_FIXTURE_PARENT_ONLY_KEY"] = requiredAbsentEnvironmentKey
        }
        if crashOnPrompt { fixtureEnvironment["GNOSTIC_ACP_FIXTURE_CRASH_ON_PROMPT"] = "1" }
        if let descendantPIDFile { fixtureEnvironment["GNOSTIC_ACP_FIXTURE_CHILD_PID_FILE"] = descendantPIDFile.path }
        if let processExitFile { fixtureEnvironment["GNOSTIC_ACP_FIXTURE_PROCESS_EXIT_FILE"] = processExitFile.path }
        if let exitAfterPromptMilliseconds {
            fixtureEnvironment["GNOSTIC_ACP_FIXTURE_EXIT_AFTER_PROMPT_MS"] = String(exitAfterPromptMilliseconds)
        }
        if let crashOnceMarker { fixtureEnvironment["GNOSTIC_ACP_FIXTURE_CRASH_ONCE_FILE"] = crashOnceMarker.path }
        if let processPIDFile { fixtureEnvironment["GNOSTIC_ACP_FIXTURE_PROCESS_PID_FILE"] = processPIDFile.path }
        if let startCountFile { fixtureEnvironment["GNOSTIC_ACP_FIXTURE_START_COUNT_FILE"] = startCountFile.path }
        if let initializeDelayMilliseconds {
            fixtureEnvironment["GNOSTIC_ACP_FIXTURE_INITIALIZE_DELAY_MS"] = String(initializeDelayMilliseconds)
        }
        if let initializeProtocolVersion {
            fixtureEnvironment["GNOSTIC_ACP_FIXTURE_PROTOCOL_VERSION"] = String(initializeProtocolVersion)
        }
        if let initializeExtraCapabilities {
            fixtureEnvironment["GNOSTIC_ACP_FIXTURE_EXTRA_CAPABILITIES"] = initializeExtraCapabilities
        }
        if let promptDelayMilliseconds {
            fixtureEnvironment["GNOSTIC_ACP_FIXTURE_PROMPT_DELAY_MS"] = String(promptDelayMilliseconds)
        }
        if let promptProgressDurationMilliseconds {
            fixtureEnvironment["GNOSTIC_ACP_FIXTURE_PROMPT_PROGRESS_DURATION_MS"] = String(promptProgressDurationMilliseconds)
        }
        if let promptProgressIntervalMilliseconds {
            fixtureEnvironment["GNOSTIC_ACP_FIXTURE_PROMPT_PROGRESS_INTERVAL_MS"] = String(promptProgressIntervalMilliseconds)
        }
        if let promptStartedFile {
            fixtureEnvironment["GNOSTIC_ACP_FIXTURE_PROMPT_STARTED_FILE"] = promptStartedFile.path
        }
        if let cancellationFile {
            fixtureEnvironment["GNOSTIC_ACP_FIXTURE_CANCEL_FILE"] = cancellationFile.path
        }
        if let wireLogFile {
            fixtureEnvironment["GNOSTIC_ACP_FIXTURE_WIRE_LOG_FILE"] = wireLogFile.path
        }
        if let promptRequestFile {
            fixtureEnvironment["GNOSTIC_ACP_FIXTURE_PROMPT_REQUEST_FILE"] = promptRequestFile.path
        }
        if let rawFramesFile {
            fixtureEnvironment["GNOSTIC_ACP_FIXTURE_RAW_FRAMES_FILE"] = rawFramesFile.path
        }
        if let adjacentRawFrame {
            fixtureEnvironment["GNOSTIC_ACP_FIXTURE_ADJACENT_RAW_FRAME"] = adjacentRawFrame
            fixtureEnvironment["GNOSTIC_ACP_FIXTURE_ADJACENT_RAW_FRAME_COUNT"] = String(adjacentRawFrameCount)
        }
        let encodedEnvironment = try JSONEncoder().encode(fixtureEnvironment)
        return [
            "command": .string("node"),
            "args": .string(try #require(String(data: JSONEncoder().encode([fixturePath]), encoding: .utf8))),
            "env": .string(try #require(String(data: encodedEnvironment, encoding: .utf8))),
        ]
    }

    private func requireDead(pid: pid_t, message: String) async throws {
        for _ in 0..<40 where kill(pid, 0) == 0 {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(kill(pid, 0) != 0, Comment(rawValue: message))
    }

    func makeTemporaryStateHome() throws -> TemporaryStateHome {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("gnostic-acp-test-state-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let originalValue = getenv("GNOSTIC_STATE_HOME").map { String(cString: $0) }
        guard setenv("GNOSTIC_STATE_HOME", url.path, 1) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
        return TemporaryStateHome(url: url, previousValue: originalValue)
    }

    struct TemporaryStateHome {
        let url: URL
        let previousValue: String?

        func cleanup() {
            if let previousValue {
                _ = setenv("GNOSTIC_STATE_HOME", previousValue, 1)
            } else {
                _ = unsetenv("GNOSTIC_STATE_HOME")
            }
            try? FileManager.default.removeItem(at: url)
        }
    }

    actor RecordingUpdateSink: AscendantBackendUpdateSink {
        private(set) var updates: [AscendantBackendUpdate] = []
        private(set) var boundMessageIDs: [String] = []

        func append(_ update: AscendantBackendUpdate) async throws {
            updates.append(update)
        }

        func bindMessage(_ messageID: String) async {
            boundMessageIDs.append(messageID)
        }

        /// Waits until the backend forwarded an update.
        func waitForUpdate() async throws {
            for _ in 0..<500 where updates.isEmpty {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(!updates.isEmpty, "The Runtime sent no update.")
        }

        /// Waits until the Runtime's success response for the prompt reached
        /// the backend, which records insertion before it binds the message.
        func waitForInsertion() async throws {
            for _ in 0..<500 where boundMessageIDs.isEmpty {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(!boundMessageIDs.isEmpty, "The prompt was not inserted.")
        }
    }
}
