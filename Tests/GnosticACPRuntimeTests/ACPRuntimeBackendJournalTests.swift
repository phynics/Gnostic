// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
@testable import GnosticACPRuntime
@_spi(RuntimeHost) import GnosticCore
@testable import GnosticCore
import GnosticEventLog
import GnosticProtocol
import Testing

extension ACPRuntimeBackendTests {
    @Test("raw ACP updates preserve unknown kinds and _meta in the Timeline journal")
    @MainActor
    func rawACPUpdatesReachTimelineJournal() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let runtimeID = UUID()
        let nodeID = UUID()
        let configuration = RuntimeBackendConfiguration(
            kind: ACPRuntimeBackend.kind,
            settings: try fixtureSettings(stateHome: stateHome.url)
        )
        let manifest = NodeManifest(
            broker: .init(host: "127.0.0.1", port: 1883, namespace: "acp-raw-journal-\(UUID().uuidString.lowercased())"),
            node: .init(id: nodeID),
            runtimeInstances: [.init(id: runtimeID, name: "Journal fixture", defaultTimelineID: timelineID, backend: configuration)],
            timelines: [.init(id: timelineID, title: "Journaled ACP", runtimeInstanceID: runtimeID)]
        )
        var adapters = NodeRuntimeAdapters.default
        adapters.runtimeInstances.registerBackend(
            kind: ACPRuntimeBackend.kind,
            settings: ACPRuntimeBackend.settingsSchema
        ) { runtimeInstance, backendConfiguration, services, timelines in
            try ACPRuntimeBackend(
                runtimeInstance: runtimeInstance,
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
            if case let .turnAdmitted(clientTurnID, _, _, _, _, _) = record.payload {
                return clientTurnID == "raw-acp"
            }
            return false
        })
        #expect(records.contains { record in
            if case let .sessionTransition(_, recordedRuntimeID, state, projectKind, cwd, _, _, _) = record.payload {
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
            runtimeInstances: [.init(
                id: runtimeID,
                name: "As-received fixture",
                defaultTimelineID: timelineIDs[0],
                backend: .init(
                    kind: ACPRuntimeBackend.kind,
                    settings: try fixtureSettings(
                        stateHome: stateHome, rawFramesFile: rawFramesFile, adjacentRawFrame: adjacentRawFrame,
                        adjacentRawFrameCount: adjacentRawFrameCount
                    )
                )
            )],
            timelines: timelineIDs.enumerated().map { index, id in
                .init(id: id, title: "As received \(index)", runtimeInstanceID: runtimeID)
            }
        )
        var adapters = NodeRuntimeAdapters.default
        adapters.runtimeInstances.registerBackend(
            kind: ACPRuntimeBackend.kind,
            settings: ACPRuntimeBackend.settingsSchema
        ) { runtimeInstance, backendConfiguration, services, timelines in
            try ACPRuntimeBackend(
                runtimeInstance: runtimeInstance,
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
            case let .sessionTransition(id, _, _, _, _, _, _, _): sessionID = sessionID ?? id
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
            runtimeInstances: [.init(
                id: runtimeID,
                name: "Genesis fixture",
                defaultTimelineID: configuredTimelineID,
                backend: .init(
                    kind: ACPRuntimeBackend.kind,
                    settings: try fixtureSettings(stateHome: stateHome.url)
                )
            )],
            timelines: [.init(
                id: configuredTimelineID,
                title: "Configured",
                runtimeInstanceID: runtimeID
            )]
        )
        var adapters = NodeRuntimeAdapters.default
        adapters.runtimeInstances.registerBackend(
            kind: ACPRuntimeBackend.kind,
            settings: ACPRuntimeBackend.settingsSchema
        ) { runtimeInstance, configuration, services, timelines in
            try ACPRuntimeBackend(
                runtimeInstance: runtimeInstance,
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

        let created = try await runtime.createTimeline(title: "Created", runtimeInstanceID: runtimeID)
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
            runtimeInstances: [.init(
                id: runtimeID,
                name: "Recovery fixture",
                defaultTimelineID: configuredTimelineID,
                backend: .init(
                    kind: ACPRuntimeBackend.kind,
                    settings: try fixtureSettings(stateHome: stateHome.url)
                )
            )],
            timelines: [.init(
                id: configuredTimelineID,
                title: "Configured",
                runtimeInstanceID: runtimeID
            )]
        )
        var adapters = NodeRuntimeAdapters.default
        adapters.runtimeInstances.registerBackend(
            kind: ACPRuntimeBackend.kind,
            settings: ACPRuntimeBackend.settingsSchema
        ) { runtimeInstance, configuration, services, timelines in
            try ACPRuntimeBackend(
                runtimeInstance: runtimeInstance,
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

        let created = try await firstRuntime.createTimeline(title: "Runtime Timeline", runtimeInstanceID: runtimeID)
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
}
