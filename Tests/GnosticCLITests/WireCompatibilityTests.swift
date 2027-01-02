// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyWire
import Foundation
@testable import GnosticCore
import GnosticProtocol
import Testing

/// The wire values of each Call operation and channel, as 0.6.0 writes them
/// (issue #1042).
///
/// `Tests/Fixtures/Wire/0.6.0/` holds the files of each request, answer and
/// channel. A channel file holds the Gnostic value of the event, not the Axoloty
/// envelope. The files never change. A later release adds a folder.
///
/// A file without `synthetic` in its name is a value that a 0.6.0 peer can send,
/// with its own identifiers put in. A `synthetic` file covers decoders only: it
/// fills fields that no live value carries together, or holds a cursor that a
/// live Node refuses.
///
/// `Tests/Fixtures/Wire/0.7.0/` holds the operations that 0.6.0 does not have.
@Suite("Wire compatibility with 0.6.0")
struct WireCompatibilityTests {
    /// Keys that a release after 0.6.0 adds, by file, as dotted paths such as
    /// `entries.stateCode`. Name each new key here.
    private static let addedKeys: [String: [String]] = [
        // The confirmation of a recorded permission answer (#1022).
        "permission.respond.response.json": ["recorded"],
        // The permission options of #1044.
        "permission.respond.request.json": ["selectedOptionID"],
        // The folder that the Timeline was attached with (#1046).
        "workspace.invoke.request.json": ["folderDigest"],
        "channel.permission-response.json": ["selectedOptionID"],
        "channel.turn-update.synthetic.json": [
            "update.permissionState.options", "update.permissionState.optionsTruncated",
            "update.permissionStates.selectedOptionID",
        ] + toolStateKeys(at: "update"),
        "timeline.list.response.synthetic.json": ["timelines.activeClientTurnID"],
        // The reason of a Turn's end (#1040).
        "timeline.history.response.json": ["entries.reasonCode"],
        "turn.replay.response.synthetic.json": [
            "state", "updates.permissionState.options", "updates.permissionState.optionsTruncated",
            "updates.permissionStates.selectedOptionID",
        ] + toolStateKeys(at: "updates"),
    ]

    /// The keys that 0.7.0 adds to each tool state of an update (#1045).
    private static func toolStateKeys(at update: String) -> [String] {
        ["toolState", "toolStates"].flatMap { state in
            ["kind", "locations", "truncated"].map { "\(update).\(state).\($0)" }
        }
    }

    static let directory = releaseDirectory("0.6.0")
    private static let directories = [directory, releaseDirectory("0.7.0")]

    private static func releaseDirectory(_ release: String) -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/Wire/\(release)")
    }

    @Test("Each registered operation and channel has golden bytes")
    func everyOperationHasGoldenBytes() throws {
        func short(_ name: String) -> String { name.replacingOccurrences(of: "me.atkn.gnostic.", with: "") }
        let required = CommunicationManager.registeredCallOperations.flatMap {
            ["\(short($0)).request.json", "\(short($0)).response.json"]
        } + CommunicationManager.registeredChannelIdentifiers.map {
            "channel.\(short($0).replacingOccurrences(of: ".", with: "-")).json"
        }
        let recorded = Self.directories.flatMap {
            (try? FileManager.default.contentsOfDirectory(atPath: $0.path)) ?? []
        }
        let files = Set(recorded)
        // A file belongs to the release that first wrote it.
        #expect(recorded.count == files.count)

        #expect(Set(required).subtracting(files).sorted() == [])
        // A file without a sample would never be checked.
        #expect(files.sorted() == WireSample.all.map(\.file).sorted())
        // The Node writes the first answer by hand and no client reads it. The
        // decoder of the others is private to its invoker, so
        // `WireCompatibilityBrokerTests` reads them through it.
        #expect(WireSample.all.filter { $0.decode == nil }.map(\.file).sorted() == [
            "permission.respond.response.json", "workspace.invoke.response.json", "workspace.invoke.response.success.json",
        ])
    }

    @Test("The current encoder keeps the recorded keys and values", arguments: WireSample.all)
    func currentEncoderKeepsTheRecordedKeys(_ sample: WireSample) async throws {
        let recorded = try Self.recorded(sample.file)
        let current = Self.withoutAddedKeys(try Self.json(try await sample.encode()), of: sample.file, recorded: recorded)

        #expect(try Self.canonical(current) == Self.canonical(recorded))
    }

    @Test("The current decoder reads the recorded bytes", arguments: WireSample.all.filter { $0.decode != nil })
    func currentDecoderReadsTheRecordedBytes(_ sample: WireSample) throws {
        let decode = try #require(sample.decode)
        let recorded = try Self.recorded(sample.file)
        // Encoding the decoded value again shows that no recorded key was dropped.
        let reread = Self.withoutAddedKeys(
            try Self.json(try decode(Data(Self.canonical(recorded).utf8))), of: sample.file, recorded: recorded
        )

        #expect(try Self.canonical(reread) == Self.canonical(recorded))
    }

    /// A 0.6.0 Node sends no folder, and its call is accepted (#1046).
    @Test("The recorded 0.6.0 Workspace call runs, and its bytes keep their form")
    func recordedWorkspaceCallRuns() async throws {
        let file = "workspace.invoke.request.json"
        let bytes = try Data(contentsOf: Self.directory.appendingPathComponent(file))

        let answer = try await WireValues.answer(
            to: String(decoding: bytes, as: UTF8.self), returning: .success("file contents")
        )

        guard case .success = answer else {
            Issue.record("The call was refused: \(answer)")
            return
        }
        // Without `addedKeys`: an absent folder writes no key.
        let reread = try JSONEncoder().encode(JSONDecoder().decode(WorkspaceInvocation.self, from: bytes))
        #expect(try Self.canonical(Self.json(reread)) == Self.canonical(Self.recorded(file)))
    }

    @Test("The 0.6.0 decoders read what the current encoder writes")
    func release060DecoderReadsCurrentAnswers() async throws {
        func read<Value: Decodable>(_ type: Value.Type, _ name: String) async throws {
            let samples = WireSample.all.filter { $0.file.hasPrefix(name + ".") }
            #expect(!samples.isEmpty, "\(name)")
            for sample in samples {
                let data = try await sample.encode()
                #expect(throws: Never.self, "\(sample.file)") { try JSONDecoder().decode(type, from: data) }
            }
        }
        // A 0.6.0 Node that serves a Workspace ignores the folder (#1046).
        try await read(Release060.WorkspaceInvocation.self, "workspace.invoke.request")
        try await read(Release060.TimelineHistoryPage.self, "timeline.history.response")
        try await read(Release060.TimelineStatus.self, "timeline.status.response")
        try await read(Release060.TimelineStatus.self, "timeline.create.response")
        try await read(Release060.TimelineStatus.self, "timeline.update.response")
        try await read(Release060.TimelineListResult.self, "timeline.list.response")
        try await read(Release060.TurnResult.self, "turn.response")
        try await read(Release060.TurnReplay.self, "turn.replay.response")
        try await read(Release060.TurnUpdateEvent.self, "channel.turn-update")
        try await read(Release060.TurnPermissionResponse.self, "channel.permission-response")
        try await read(Release060.DiagnosticsPage<Release060.NodeDiagnostics>.self, "diagnostics.node.response")
        try await read(
            Release060.DiagnosticsPage<Release060.RuntimeInstanceDiagnostics>.self,
            "diagnostics.runtimeInstance.response"
        )
        try await read(Release060.TimelineDiagnostics.self, "diagnostics.timeline.response")

        func advertisement<Value: Decodable>(_ type: Value.Type, _ object: some Encodable) throws {
            let data = try JSONEncoder().encode(object)
            #expect(throws: Never.self, "\(type)") { try JSONDecoder().decode(type, from: data) }
        }
        try advertisement(Release060.RuntimeInstanceAdvertisement.self, WireValues.runtimeInstanceObject())
        try advertisement(Release060.TimelineAdvertisement.self, WireValues.timelineObject())
        try advertisement(Release060.WorkspaceAdvertisement.self, WireValues.workspaceObject())
        try advertisement(Release060.WorkspaceToolAdvertisement.self, WireValues.workspaceToolObject())

        for file in ["channel.turn-update.json", "channel.turn-update.synthetic.json"] {
            let update = try #require(WireSample.all.first { $0.file == file })
            let event = try JSONSerialization.jsonObject(with: try await update.encode())
            #expect(Release060.hasPermissionDetail(["privateData": event]), "\(file)")
        }
    }

    /// The recorded page of a 0.6.0 Node, with one more row that is blocked.
    @Test("A 0.6.0 reader keeps a blocked row of a page and reads no activity for it")
    func release060ReaderReadsBlockedRow() throws {
        var blocked = WireValues.status(id: WireValues.otherTimelineID, title: "Notes")
        blocked.activity = .blocked
        guard case var .dictionary(fields) = try Self.recorded("timeline.list.response.synthetic.json"),
              case var .array(rows)? = fields["timelines"] else {
            Issue.record("the recorded list answer has no rows")
            return
        }
        rows.append(try Self.json(JSONEncoder().encode(blocked)))
        fields["timelines"] = .array(rows)
        let data = Data(try Self.canonical(.dictionary(fields)).utf8)
        let page = try JSONDecoder().decode(Release060.TimelineListResult.self, from: data)
        #expect(page.timelines.map(\.timelineID) == [WireValues.timelineID, WireValues.otherTimelineID])
        #expect(page.timelines.map(\.activity) == [.waiting, nil])
        #expect(page.nextOffset == 17)
    }

    /// A 0.6.0 client drops a live event over its budget, and the request then
    /// stays unanswered. The options of a Runtime must not cause that (#1044).
    /// A Node shortens names, or leaves the options to the replay.
    @Test(
        "A 0.6.0 client receives each pending permission request, and the replay has every option",
        arguments: [4, 16], [false, true]
    )
    func release060ClientReceivesPendingPermissions(optionCount: Int, hasDetail: Bool) async throws {
        // The longest IDs, names and title that an option and a request keep.
        func padded(_ index: Int, _ pad: String, to length: Int) -> String {
            "\(index)-".padding(toLength: length, withPad: pad, startingAt: 0)
        }
        let options = (0..<optionCount).map { index in
            TurnPermissionOption(optionID: padded(index, "i", to: 128), name: padded(index, "n", to: 256), kind: "allow_once")
        }
        let detail = hasDetail
            ? TurnPermissionDetail(kind: .command, text: String(repeating: "c", count: 4_000), cwd: "/workspace") : nil
        let store = TurnUpdateStore()
        let update = try await store.append(
            timelineID: WireValues.timelineID,
            clientTurnID: "turn-1",
            kind: TurnUpdateKind.permissionState.rawValue,
            permissionState: TurnPermissionState(
                correlationID: "permission-1", toolCallID: String(repeating: "t", count: 128),
                title: String(repeating: "T", count: 256), status: TurnPermissionStatus.pending.rawValue,
                detail: detail, options: options
            )
        )

        let envelope = try channelEnvelope(TurnProvider.updateEvent(WireValues.event(update)))

        for profile in [WireProfile.coaty3JSON, .axoloty1CBOR] {
            let codec = AxolotyPayloadCodec(profile: profile)
            let bytes = try codec.encodeChannel(envelope, channelID: TurnProvider.updateChannel)
            let received = try codec.channelObject(bytes, channelID: TurnProvider.updateChannel)
            #expect(bytes.count <= 2_048 || Release060.hasPermissionDetail(received), "\(profile): \(bytes.count) bytes")

            let event = try JSONSerialization.data(withJSONObject: try #require(received["privateData"]))
            let read = try JSONDecoder().decode(TurnUpdateStore.Event.self, from: event)
            let state = try #require(read.update.permissionState)
            _ = try JSONDecoder().decode(Release060.TurnUpdateEvent.self, from: event)
            #expect(state.permissionStatus == .pending)
            #expect(state.detail == detail)
            if let live = state.options {
                #expect(live.map(\.optionID) == options.map(\.optionID))
                #expect(live.map(\.kind) == options.map(\.kind))
                for (sent, offered) in zip(live, options) {
                    #expect(sent.nameTruncated == (sent.name == offered.name ? nil : true))
                }
            } else {
                #expect(state.optionsTruncated == true)
            }
        }

        // The replay has every option in full.
        let provider = TurnProvider(execute: { _ in throw CancellationError() }, replayStore: store)
        let request = TurnReplayRequest(
            timelineID: WireValues.timelineID, clientTurnID: "turn-1", afterSequence: update.sequence - 1
        )
        let answer = try await provider.handle(
            operation: TurnProvider.replayOperation,
            parameters: String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
        )
        guard case let .success(result, _) = answer else {
            Issue.record("turn.replay failed: \(answer)")
            return
        }
        let replay = try JSONDecoder().decode(TurnReplay.self, from: Data(result.utf8))
        #expect(replay.updates.first?.permissionState?.options == options)
        #expect(replay.updates.first?.permissionState?.optionsTruncated != true)
    }

    /// A 0.6.0 reply has no `recorded`, and a client reads its absence as no
    /// confirmation (#1022).
    @Test("The current reply to a permission answer confirms the record")
    func currentPermissionReplyConfirmsTheRecord() async throws {
        let sample = try #require(WireSample.all.first { $0.file == "permission.respond.response.json" })
        let reply = try Self.json(try await sample.encode())

        guard case let .dictionary(fields) = reply else {
            Issue.record("The reply is not an object: \(reply)")
            return
        }
        #expect(fields["recorded"] == .boolean(true))
    }

    /// The status is an old key, and a 0.7.0 Node can put a word under it that
    /// 0.6.0 did not send (#1045).
    @Test("A 0.6.0 decoder reads a tool status that 0.6.0 did not send", arguments: ["cancelled", "paused"])
    func release060DecoderReadsANewToolStatus(_ status: String) throws {
        let data = try JSONEncoder().encode(TurnUpdate(
            sequence: 1, kind: .toolState, toolState: TurnToolState(toolCallID: "tool-1", status: status)
        ))

        #expect(try JSONDecoder().decode(Release060.TurnUpdate.self, from: data).toolState?.status == status)
    }

    /// The reason code of an update is an old key, and a 0.7.0 Node puts words
    /// under it that 0.6.0 did not send (#1040).
    @Test(
        "A 0.6.0 decoder reads a reason code that 0.6.0 did not send",
        arguments: ["maxTokens", "maxTurnRequests", "refusal", "runtimeError"]
    )
    func release060DecoderReadsANewReasonCode(_ reasonCode: String) throws {
        let data = try JSONEncoder().encode(TurnUpdate(
            sequence: 1, kind: .completion, terminal: true, reasonCode: reasonCode
        ))

        #expect(try JSONDecoder().decode(Release060.TurnUpdate.self, from: data).reasonCode == reasonCode)
    }

    @Test("A 0.6.0 decoder reads a Turn completion of the journal that names a reason")
    func release060DecoderReadsAReasonedCompletion() throws {
        let data = try JSONEncoder().encode(TimelineJournalPayload.turnCompleted(
            clientTurnID: "turn-1", outcome: .completed, messageID: "message-1", reasonCode: "maxTokens"
        ))

        switch try JSONDecoder().decode(Release060.TimelineJournalPayload.self, from: data) {
        case let .turnCompleted(clientTurnID, outcome, messageID):
            #expect(clientTurnID == "turn-1")
            #expect(outcome == .completed)
            #expect(messageID == "message-1")
        }
    }

    /// A later Node can offer a kind of option that this build cannot change, and
    /// say that it is supported (#1057).
    @Test(
        "A client does not trust the support flag of an option that it cannot change",
        arguments: ["number", "select", "boolean"]
    )
    func unchangeableOptionIsNotSupported(_ type: String) throws {
        let data = Data(#"{"id":"budget","name":"Budget","type":"\#(type)","isSupported":true,"currentValue":5}"#.utf8)

        let option = try JSONDecoder().decode(GnosticSessionOption.self, from: data)

        #expect(!option.isSupported)
        #expect(option.currentValue == nil)
        #expect(option.type == type)
    }

    @Test("A value from a newer Node does not fail a decoder", arguments: UnknownValue.all)
    func unknownValuesDoNotFailADecoder(_ value: UnknownValue) throws {
        let recorded = try Self.json(value.source())
        let newer = Self.replacing(value.path.split(separator: ".")[...], in: recorded, with: .string("future_value"))
        // A path that names nothing would test nothing.
        #expect(newer != recorded, "\(value.testDescription)")

        try value.check(Data(Self.canonical(newer).utf8))
    }

    /// Sets a value at the end of a dotted path, in each element of an array on
    /// the way. An element without the path stays as it is.
    private static func replacing(
        _ path: ArraySlice<Substring>, in value: GnosticJSONValue, with replacement: GnosticJSONValue
    ) -> GnosticJSONValue {
        guard let head = path.first.map(String.init) else { return value }
        switch value {
        case let .array(elements):
            return .array(elements.map { replacing(path, in: $0, with: replacement) })
        case var .dictionary(fields):
            if let child = fields[head] {
                fields[head] = path.count == 1 ? replacement : replacing(path.dropFirst(), in: child, with: replacement)
            }
            return .dictionary(fields)
        default:
            return value
        }
    }

    /// Drops the keys that `addedKeys` names for a file from a current value.
    private static func withoutAddedKeys(
        _ current: GnosticJSONValue, of file: String, recorded: GnosticJSONValue
    ) -> GnosticJSONValue {
        (addedKeys[file] ?? []).reduce(current) { value, path in
            let keys = path.split(separator: ".")[...]
            // A listed key must be new, or the list could hide a changed key.
            #expect(removing(keys, from: recorded) == recorded, "\(path) is in the 0.6.0 file")
            return removing(keys, from: value)
        }
    }

    private static func recorded(_ file: String) throws -> GnosticJSONValue {
        let urls = directories.map { $0.appendingPathComponent(file) }
        let url = urls.first { FileManager.default.fileExists(atPath: $0.path) } ?? urls[0]
        return try json(try Data(contentsOf: url))
    }

    private static func json(_ data: Data) throws -> GnosticJSONValue {
        try JSONDecoder().decode(GnosticJSONValue.self, from: data)
    }

    private static func canonical(_ value: GnosticJSONValue) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    /// Removes the key at the end of a path, in each element of an array on the way.
    private static func removing(_ path: ArraySlice<Substring>, from value: GnosticJSONValue) -> GnosticJSONValue {
        guard let head = path.first.map(String.init) else { return value }
        switch value {
        case let .array(elements):
            return .array(elements.map { removing(path, from: $0) })
        case var .dictionary(fields):
            if path.count == 1 {
                fields[head] = nil
            } else if let child = fields[head] {
                fields[head] = removing(path.dropFirst(), from: child)
            }
            return .dictionary(fields)
        default:
            return value
        }
    }
}

/// One golden file with the code that writes and reads its value today.
struct WireSample: Sendable, CustomTestStringConvertible {
    let file: String
    let encode: @Sendable () async throws -> Data
    /// Reads the bytes with the current decoder and encodes the value again.
    let decode: (@Sendable (Data) throws -> Data)?

    var testDescription: String { file }

    private static func value<Value: Codable & Sendable>(_ file: String, _ value: Value) -> Self {
        Self(
            file: file,
            encode: { try GnosticWirePayload.encode(value, context: file) },
            decode: { try GnosticWirePayload.encode(JSONDecoder().decode(Value.self, from: $0), context: file) }
        )
    }

    /// An answer that only a Call handler writes.
    private static func handled(_ file: String, _ handle: @escaping @Sendable () async throws -> CallHandlerResult) -> Self {
        Self(
            file: file,
            encode: {
                guard case let .success(result, _) = try await handle() else {
                    throw NodeRuntimeError.turnFailed("\(file): the handler did not answer")
                }
                return Data(result.utf8)
            },
            decode: nil
        )
    }

    static let all: [Self] = [
        value("workspace.invoke.request.json", WireValues.invocation),
        handled("workspace.invoke.response.json") {
            try await WireValues.invoke(returning: BackendWorkspaceResult(message: "No such file.", isSuccess: false))
        },
        handled("workspace.invoke.response.success.json") {
            try await WireValues.invoke(returning: .success("file contents"))
        },
        value("turn.request.json", WireValues.turnRequest),
        value("turn.response.json", TurnResult(clientTurnID: "turn-1", text: "Two files.", replayed: true)),
        value("turn.replay.request.json", TurnReplayRequest(
            timelineID: WireValues.timelineID, clientTurnID: "turn-1", message: "List the files.", afterSequence: 4
        )),
        value("turn.replay.response.json", TurnReplay(
            updates: [WireValues.pendingUpdate, WireValues.selectedUpdate, WireValues.finalUpdate],
            compacted: false, terminal: true
        )),
        value("turn.replay.response.synthetic.json", TurnReplay(
            updates: [WireValues.fullUpdate], compacted: true, terminal: true, conflict: true, nextSequence: 7,
            state: TurnReplayState.ended.rawValue
        )),
        value("turn.cancel.request.json", TurnCancellationRequest(timelineID: WireValues.timelineID, clientTurnID: "turn-1")),
        value("turn.cancel.response.json", TurnCancellationResult(cancelled: true)),
        value("permission.respond.request.json", WireValues.permissionResponse),
        handled("permission.respond.response.json") { try await WireValues.respondToPermission() },
        value("workspace.list.request.json", WorkspaceListRequest(offset: 16, limit: 8)),
        value("workspace.list.response.json", WorkspaceListResult(
            workspaces: [WorkspaceListing(id: WireValues.workspaceID, name: "notes")]
        )),
        value("workspace.list.response.synthetic.json", WorkspaceListResult(
            workspaces: [WorkspaceListing(id: WireValues.workspaceID, name: "notes", status: .unsupported)], nextOffset: 17
        )),
        value("workspace.attach.request.json", WireValues.workspaceOps),
        value("workspace.attach.response.json", WorkspaceMutationResult(accepted: true)),
        value("workspace.detach.request.json", WireValues.workspaceOps),
        value("workspace.detach.response.json", WorkspaceMutationResult(accepted: true)),
        // One request carries a change or names a page, never both.
        value("session.config.request.json", SessionConfigRequest(
            target: WireValues.sessionTarget, change: SessionConfigChange(configId: "model", value: "large")
        )),
        value("session.options.request.json", SessionOptionsRequest(
            timelineID: WireValues.timelineID, change: .init(id: "model-choice", value: .choice("deep"))
        )),
        value("session.options.response.json", SessionOptionsReply(
            timelineID: WireValues.timelineID, revision: 7, options: [
                .init(
                    id: "model-choice", name: "Model", description: "The model of the Session.", category: "model",
                    type: "select", isSupported: true, currentValue: .choice("deep"),
                    choices: [
                        .init(value: "compact", name: "Compact", group: "Fast", groupTruncated: true),
                        .init(value: "deep", name: "Deep"),
                    ]
                ),
                .init(id: "auto-summary", name: "Auto summary", type: "boolean", isSupported: true, currentValue: .toggle(false)),
                .init(id: "budget", name: "Budget", type: "number", isSupported: false),
            ]
        )),
        value("session.config.request.page.json", SessionConfigRequest(
            target: WireValues.sessionTarget, revision: 4, offset: SessionConfigPage.pageBytes
        )),
        value("session.config.response.json", SessionConfigPage(
            notice: WireValues.sessionNotice, offset: 0,
            bytes: Data(#"[{"configId":"model","currentValue":"large"}]"#.utf8).base64EncodedString(), more: false
        )),
        value("timeline.status.request.json", TimelineStatusRequest(timelineID: WireValues.timelineID)),
        value("timeline.status.response.json", WireValues.status()),
        value("timeline.status.response.synthetic.json", WireValues.fullStatus),
        value("timeline.history.request.json", TimelineHistoryRequest(timelineID: WireValues.timelineID, limit: 8)),
        value("timeline.history.request.synthetic.json", TimelineHistoryRequest(
            timelineID: WireValues.timelineID, anchor: .before(cursor: "cursor-start"), limit: 8
        )),
        value("timeline.history.response.json", WireValues.historyPage),
        value("timeline.history.response.empty.json", TimelineHistoryPage(timelineID: WireValues.timelineID, entries: [])),
        value("timeline.create.request.json", TimelineCreateRequest(
            title: "Daily", runtimeInstanceID: WireValues.runtimeID, project: .local("/srv/project")
        )),
        value("timeline.create.response.json", WireValues.status(project: .local("/srv/project"))),
        value("timeline.create.response.synthetic.json", WireValues.fullStatus),
        value("timeline.list.request.json", TimelineListRequest(offset: 16, limit: 8)),
        value("timeline.list.response.json", TimelineListResult(timelines: WireValues.listRows)),
        value("timeline.list.response.synthetic.json", TimelineListResult(timelines: [WireValues.fullListRow], nextOffset: 17)),
        value("timeline.update.request.json", TimelineUpdateRequest(timelineID: WireValues.timelineID, title: "Weekly")),
        value("timeline.update.response.json", WireValues.status(title: "Weekly")),
        value("timeline.update.response.synthetic.json", WireValues.fullStatus),
        value("timeline.project-roots.request.json", TimelineProjectRootsRequest(runtimeInstanceID: WireValues.runtimeID)),
        value("timeline.project-roots.response.json", TimelineProjectRootsResult(roots: ["/srv/projects", "/srv/other"])),
        // A Node request names no subject. A live Node refuses an invented cursor.
        value("diagnostics.node.request.json", DiagnosticsPageRequest(id: nil, cursor: nil)),
        value("diagnostics.node.request.synthetic.json", DiagnosticsPageRequest(id: nil, cursor: WireValues.nodeCursor)),
        value("diagnostics.node.response.json", DiagnosticsPage(
            snapshot: WireValues.nodeDiagnostics, totalItems: 3, nextCursor: nil
        )),
        value("diagnostics.node.response.synthetic.json", DiagnosticsPage(
            snapshot: WireValues.fullNodeDiagnostics, totalItems: 4, nextCursor: WireValues.nodeCursor
        )),
        value("diagnostics.runtimeInstance.request.json", DiagnosticsPageRequest(id: WireValues.runtimeID, cursor: nil)),
        value("diagnostics.runtimeInstance.request.synthetic.json", DiagnosticsPageRequest(
            id: WireValues.runtimeID, cursor: WireValues.runtimeCursor
        )),
        value("diagnostics.runtimeInstance.response.json", DiagnosticsPage(
            snapshot: WireValues.runtimeDiagnostics, totalItems: 1, nextCursor: nil
        )),
        value("diagnostics.runtimeInstance.response.synthetic.json", DiagnosticsPage(
            snapshot: WireValues.runtimeDiagnostics, totalItems: 2, nextCursor: WireValues.runtimeCursor
        )),
        value("diagnostics.timeline.request.json", DiagnosticsTargetRequest(id: WireValues.timelineID)),
        value("diagnostics.timeline.response.json", TimelineDiagnostics(
            timeline: WireValues.timelineSummary, workspaces: [],
            journal: DiagnosticsTimelineJournal(state: .writable)
        )),
        value("diagnostics.timeline.response.quarantined.json", TimelineDiagnostics(
            timeline: WireValues.timelineSummary,
            workspaces: [WireValues.workspaceSummary],
            sessionRecovery: DiagnosticsTimelineSessionRecovery(state: .ambiguous, contextWasLost: true, message: "The result is unknown."),
            journal: DiagnosticsTimelineJournal(state: .quarantined, message: "The journal is read-only.")
        )),
        value("channel.permission-response.json", WireValues.permissionResponse),
        value("channel.turn-update.json", WireValues.event(WireValues.pendingUpdate)),
        value("channel.turn-update.final.json", WireValues.event(WireValues.finalUpdate)),
        value("channel.turn-update.synthetic.json", WireValues.event(WireValues.fullUpdate)),
        value("channel.session-config-update.json", WireValues.sessionNotice),
        // The answer of each operation that fails.
        value("failure.json", GnosticProtocolFailure(
            reasonCode: "staleDiagnosticsCursor", message: "Diagnostics changed since the previous page. Restart the read.",
            statusCode: 409, retryable: true
        )),
    ]
}

/// One value of a closed set that a newer Node can extend, with what a decoder
/// makes of it.
struct UnknownValue: Sendable, CustomTestStringConvertible {
    let name: String
    /// The dotted path of the value in the source.
    let path: String
    /// A golden file, or an advertisement as the current encoder writes it.
    let source: @Sendable () throws -> Data
    let check: @Sendable (Data) throws -> Void

    var testDescription: String { "\(name) \(path)" }

    private static func golden<Value: Codable & Sendable>(
        _ file: String, _ path: String, as _: Value.Type, check: @escaping @Sendable (Value) throws -> Void
    ) -> Self {
        Self(
            name: file, path: path,
            source: { try Data(contentsOf: WireCompatibilityTests.directory.appendingPathComponent(file)) },
            check: { try check(JSONDecoder().decode(Value.self, from: $0)) }
        )
    }

    /// The advertisements have no file here: `ProjectionWireGoldenTests` records them.
    private static func advertisement<Value: Codable & Sendable>(
        _ path: String, of object: @escaping @Sendable () -> Value, check: @escaping @Sendable (Value) throws -> Void
    ) -> Self {
        Self(
            name: "\(Value.self)", path: path,
            source: { try JSONEncoder().encode(object()) },
            check: { try check(JSONDecoder().decode(Value.self, from: $0)) }
        )
    }

    static let all: [Self] = [
        golden("timeline.history.response.json", "entries.outcome", as: TimelineHistoryPage.self) { page in
            let entry = try #require(page.entries.first { $0.entryKind == .outcome })
            #expect(entry.outcomeCode == "future_value")
            #expect(entry.outcome == nil)
        },
        golden("timeline.history.response.json", "journalState", as: TimelineHistoryPage.self) { page in
            #expect(page.journalStateCode == "future_value")
            #expect(page.journalState == nil)
        },
        golden("channel.turn-update.json", "update.permissionState.detail.kind", as: TurnUpdateStore.Event.self) { event in
            let detail = try #require(event.update.permissionState?.detail)
            #expect(detail.kind == "future_value")
            #expect(detail.detailKind == nil)
        },
        golden("timeline.create.response.json", "project.kind", as: TimelineStatus.self) { status in
            #expect(status.project == nil)
        },
        golden(
            "diagnostics.node.response.json", "snapshot.runtimeInstances.health",
            as: DiagnosticsPage<NodeDiagnostics>.self
        ) { page in
            #expect(page.snapshot?.runtimeInstances.first?.health == .unknown)
        },
        golden(
            "diagnostics.node.response.json", "snapshot.workspaces.status", as: DiagnosticsPage<NodeDiagnostics>.self
        ) { page in
            #expect(page.snapshot?.workspaces.first?.status == .unsupported)
        },
        golden("diagnostics.timeline.response.quarantined.json", "sessionRecovery.state", as: TimelineDiagnostics.self) {
            #expect($0.sessionRecovery?.stateCode == "future_value")
            #expect($0.sessionRecovery?.state == nil)
        },
        golden("diagnostics.timeline.response.quarantined.json", "journal.state", as: TimelineDiagnostics.self) {
            #expect($0.journal?.stateCode == "future_value")
            #expect($0.journal?.state == nil)
        },
        golden("workspace.list.response.json", "workspaces.status", as: WorkspaceListResult.self) { result in
            #expect(result.workspaces.first?.status == .unsupported)
        },
        advertisement("health", of: { WireValues.runtimeInstanceObject() }) { object in
            #expect(object.health == .unknown)
        },
        advertisement("status", of: { WireValues.workspaceObject() }) { object in
            #expect(object.status == .unknown)
        },
        advertisement("effectiveStatus", of: { WireValues.workspaceObject() }) { object in
            #expect(object.effectiveStatus == .unsupported)
        },
    ]
}

/// The values in the golden files. A live value leaves out what a 0.6.0 peer
/// leaves out. A full value fills each optional field, and gives a field with a
/// default another one.
private enum WireValues {
    static let timelineID = UUID(uuidString: "06000000-0000-4000-8000-000000000001")!
    static let workspaceID = UUID(uuidString: "06000000-0000-4000-8000-000000000002")!
    static let runtimeID = UUID(uuidString: "06000000-0000-4000-8000-000000000003")!
    static let nodeID = UUID(uuidString: "06000000-0000-4000-8000-000000000004")!
    static let providerID = "06000000-0000-4000-8000-000000000005"
    static let toolObjectID = "06000000-0000-4000-8000-000000000006"
    static let journalEpoch = "06000000-0000-4000-8000-000000000007"
    static let otherTimelineID = UUID(uuidString: "06000000-0000-4000-8000-000000000008")!
    static let date = Date(timeIntervalSinceReferenceDate: 1000)
    static let nodeCursor = "3:" + String(repeating: "0123456789abcdef", count: 4)
    static let runtimeCursor = "1:" + String(repeating: "0123456789abcdef", count: 4)

    static let invocation = WorkspaceInvocation(
        timelineID: timelineID, permissionApproved: true, workspaceID: workspaceID, providerID: providerID,
        toolID: "read", arguments: ["path": "notes/today.md", "limit": 20, "follow": true],
        folderDigest: WorkspaceInvocation.folderDigest(of: "workspace://notes")
    )

    static let turnRequest: TurnRequest = {
        var request = TurnRequest(message: "List the files.", timelineID: timelineID, clientTurnID: "turn-1")
        request.expectedOptions = ["model": "large", "thinking": true]
        return request
    }()

    static let permissionResponse = TurnPermissionResponse(
        correlationID: "permission-1", timelineID: timelineID, clientTurnID: "turn-1", approved: false,
        targetProviderID: providerID, unavailableReason: "permissionUnanswered", selectedOptionID: "allow-once"
    )

    static let workspaceOps = WorkspaceOpsRequest(workspaceID: workspaceID, timelineID: timelineID)
    static let sessionTarget = SessionConfigTarget(timelineID: timelineID, runtimeID: runtimeID)
    static let sessionNotice = SessionConfigNotice(protocolMajor: 3, target: sessionTarget, revision: 4)

    /// An answer of `status` or `update`, and of `create` when it has a Project.
    static func status(
        id: UUID = timelineID, title: String = "Daily", attachedWorkspaceIDs: [UUID] = [workspaceID],
        project: Project? = nil
    ) -> TimelineStatus {
        TimelineStatus(
            timelineID: id, title: title, attachedWorkspaceIDs: attachedWorkspaceIDs,
            runtimeInstanceID: runtimeID, project: project
        )
    }

    /// Only a list row reports activity, and it can lack one.
    static let listRows: [TimelineStatus] = {
        var idle = status()
        idle.activity = .idle
        return [idle, status(id: otherTimelineID, title: "Notes", attachedWorkspaceIDs: [])]
    }()

    static let fullStatus: TimelineStatus = {
        var status = TimelineStatus(
            timelineID: timelineID, title: "Daily", attachedWorkspaceIDs: [workspaceID], isArchived: true,
            isPrivate: true, runtimeInstanceID: runtimeID, project: .local("/srv/project")
        )
        status.activity = .waiting
        return status
    }()

    /// A full list row also names its Turn, with a key that 0.6.0 does not have.
    static let fullListRow: TimelineStatus = {
        var row = fullStatus
        row.activeClientTurnID = "turn-1"
        return row
    }()

    /// The newest page: one finished Turn, then one that still runs.
    static let historyPage = TimelineHistoryPage(
        timelineID: timelineID,
        entries: [
            TimelineHistoryEntry(
                clientTurnID: "turn-1", turnSequence: 3, part: 0, kind: .prompt, text: "List the files.", timestamp: date
            ),
            TimelineHistoryEntry(
                clientTurnID: "turn-1", turnSequence: 3, part: 1, kind: .assistantText, text: "Two files.",
                timestamp: date
            ),
            TimelineHistoryEntry(
                clientTurnID: "turn-1", turnSequence: 3, part: 2, kind: .outcome, outcome: .cancelled, timestamp: date,
                reasonCode: "cancelled"
            ),
            TimelineHistoryEntry(
                clientTurnID: "turn-2", turnSequence: 4, part: 0, kind: .prompt, text: "Read the first one.",
                timestamp: date, turnIsRunning: true
            ),
        ],
        startCursor: "1.\(journalEpoch).12.0", endCursor: "1.\(journalEpoch).20.0", hasMore: true
    )

    private static let permissionDetail = TurnPermissionDetail(kind: .command, text: "ls notes", cwd: "/srv/project")

    static let pendingUpdate = TurnUpdate(
        sequence: 1,
        kind: .permissionState,
        permissionState: TurnPermissionState(
            correlationID: "permission-1", toolCallID: "tool-1", title: "Run a command", status: "pending",
            detail: permissionDetail
        )
    )
    static let selectedUpdate = TurnUpdate(
        sequence: 2,
        kind: .permissionState,
        permissionState: TurnPermissionState(
            correlationID: "permission-1", toolCallID: "tool-1", title: "Run a command", status: .selected
        )
    )
    static let finalUpdate = TurnUpdate(sequence: 3, kind: .completion, text: "Two files.", terminal: true)

    private static let plan = TurnPlan(
        planID: "plan-1",
        entries: [TurnPlanEntry(content: "Read the files", priority: "high", status: "in_progress")],
        truncated: true
    )
    private static let tool = TurnToolState(
        toolCallID: "tool-1", title: "Read", status: "in_progress", content: "reading",
        kind: "read", locations: [TurnToolLocation(path: "/srv/project/notes.txt", line: 3)], truncated: true
    )

    static let fullUpdate = TurnUpdate(
        sequence: 7,
        kind: .permissionState,
        text: "Waiting.",
        toolState: tool,
        toolStates: [tool],
        permissionState: TurnPermissionState(
            correlationID: "permission-1", toolCallID: "tool-1", title: "Run a command", status: "pending",
            detail: TurnPermissionDetail(kind: .command, text: "ls notes", cwd: "/srv/project", truncated: true),
            titleTruncated: true, detailUnavailable: true,
            options: [
                TurnPermissionOption(optionID: "allow-always", name: "Always allow", kind: "allow_always"),
                TurnPermissionOption(optionID: "ask", name: "Ask", kind: "_vendor_ask", nameTruncated: true),
            ],
            optionsTruncated: true
        ),
        permissionStates: [TurnPermissionState(
            correlationID: "permission-0", toolCallID: "tool-0", title: "Read a file",
            status: TurnPermissionStatus.selected.rawValue, options: nil, selectedOptionID: "allow-once"
        )],
        plan: plan,
        plans: [plan],
        terminal: true,
        reasonCode: "cancelled",
        statusCode: 499,
        retryable: true
    )

    static func event(_ update: TurnUpdate) -> TurnUpdateStore.Event {
        TurnUpdateStore.Event(timelineID: timelineID, clientTurnID: "turn-1", update: update)
    }

    static let runtimeSummary = DiagnosticsRuntimeInstanceSummary(
        id: runtimeID, name: "Reference Runtime", health: .failed, quarantined: true
    )
    static let timelineSummary = DiagnosticsTimelineSummary(id: timelineID, title: "Daily", runtimeInstanceID: runtimeID)
    static let workspaceSummary = DiagnosticsWorkspaceSummary(id: workspaceID, uri: "workspace://notes", status: .unavailable)

    static let runtimeDiagnostics = RuntimeInstanceDiagnostics(
        runtimeInstance: DiagnosticsRuntimeInstanceSummary(
            id: runtimeID, name: "Reference Runtime", health: .healthy, quarantined: false
        ),
        description: "acp",
        timelines: [timelineSummary]
    )

    /// A Node without a label, with all its items on one page.
    static let nodeDiagnostics = NodeDiagnostics(
        nodeID: nodeID,
        runtimeInstances: [runtimeSummary],
        timelines: [timelineSummary],
        workspaces: [workspaceSummary],
        turns: DiagnosticsTurnCounters(inFlight: 1, completed: 2, observationPending: 0, observationClosed: false),
        observer: DiagnosticsObserverDrain(
            liveObservations: 1, cleanupFailures: 0, retainedInFlight: 3, retainedCompleted: 2, retainedTombstones: 0
        )
    )

    static let fullNodeDiagnostics = NodeDiagnostics(
        nodeID: nodeID,
        label: "build host",
        runtimeInstances: [runtimeSummary],
        timelines: [timelineSummary],
        workspaces: [workspaceSummary],
        turns: DiagnosticsTurnCounters(inFlight: 1, completed: 2, observationPending: 3, observationClosed: true),
        observer: DiagnosticsObserverDrain(
            liveObservations: 1, cleanupFailures: 2, retainedInFlight: 3, retainedCompleted: 4, retainedTombstones: 5
        )
    )

    static func invoke(returning result: BackendWorkspaceResult) async throws -> CallHandlerResult {
        let payload = try GnosticWirePayload.encode(invocation, context: "workspace.invoke request")
        return try await answer(to: String(decoding: payload, as: UTF8.self), returning: result)
    }

    /// Answers request bytes as the Node of the Workspace does.
    static func answer(to parameters: String, returning result: BackendWorkspaceResult) async throws -> CallHandlerResult {
        let workspace = await StubWorkspace(id: workspaceID, result: result)
        let provider = MultiplexedWorkspaceProvider(
            workspaces: [workspaceID: workspace],
            workspaceStatus: { _ in .available },
            setWorkspaceStatus: { _, _ in true },
            callerBoundAuthorization: { _, _, _ in true },
            admitInvocation: { _, _, _ in .admitted },
            isAvailable: { true }
        )
        return try await provider.handle(parameters: parameters)
    }

    static func respondToPermission() async throws -> CallHandlerResult {
        let coordinator = PermissionCoordinator(updates: TurnUpdateStore())
        let request = BackendPermissionRequest(
            correlationID: permissionResponse.correlationID, timelineID: timelineID,
            clientTurnID: permissionResponse.clientTurnID, toolCallID: "tool-1", title: "Run a command"
        )
        let waiting = Task { await coordinator.requestApproval(for: request) }
        defer { waiting.cancel() }
        let deadline = ContinuousClock.now + .seconds(10)
        while await coordinator.pendingCount == 0 {
            guard ContinuousClock.now < deadline else {
                throw NodeRuntimeError.turnFailed("The permission request did not become pending.")
            }
            try await Task.sleep(for: .milliseconds(1))
        }
        let payload = try GnosticWirePayload.encode(permissionResponse, context: "permission.respond request")
        return try await PermissionProvider(coordinator: coordinator)
            .handle(parameters: String(decoding: payload, as: UTF8.self))
    }

    // The advertisements have golden bytes in `ProjectionWireGoldenTests`.

    static func runtimeInstanceObject() -> GnosticRuntimeInstanceObject {
        GnosticRuntimeInstanceObject(
            id: runtimeID, name: "Reference Runtime", kind: "acp", nodeID: nodeID, version: "1.2.3",
            launchFingerprint: "fingerprint-1", health: .healthy, rawCapabilities: ["loadSession": true],
            contractRevision: GnosticProtocol.contractRevision
        )
    }

    static func timelineObject() -> GnosticTimelineObject {
        GnosticTimelineObject(
            id: timelineID, title: "Daily", attachedWorkspaceIDs: [workspaceID], runtimeInstanceID: runtimeID,
            isArchived: true, isPrivate: true, createdAt: date, updatedAt: date, nodeID: nodeID
        )
    }

    private static let toolDefinition = GnosticWorkspaceToolDefinition(
        id: "read", name: "Read", description: "Reads a file", parametersSchema: ["type": "object"],
        usageExample: "read path", requiresPermission: true
    )

    static func workspaceObject() -> GnosticWorkspaceObject {
        GnosticWorkspaceObject(workspace: GnosticWorkspaceReference(
            id: workspaceID, uri: "workspace://notes", trustLevel: .restricted, status: .active,
            tools: [toolDefinition], createdAt: date
        ))
    }

    static func workspaceToolObject() -> GnosticWorkspaceToolObject {
        let object = GnosticWorkspaceToolObject(workspaceID: workspaceID, definition: toolDefinition, page: 2)
        object.objectId = CoatyUUID(uuidString: toolObjectID)!
        return object
    }
}

@MainActor
private final class StubWorkspace: LocalWorkspace {
    let reference: BackendWorkspaceReference
    private let result: BackendWorkspaceResult

    init(id: UUID, result: BackendWorkspaceResult) {
        reference = BackendWorkspaceReference(id: id, uri: "workspace://notes", status: .available)
        self.result = result
    }

    func listTools() async throws -> [BackendWorkspaceTool] {
        [BackendWorkspaceTool(id: "read", name: "Read", description: "Reads a file")]
    }

    func executeTool(id _: String, parameters _: [String: GnosticJSONValue]) async throws -> BackendWorkspaceResult { result }
}
