// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticACPWire
import GnosticProtocol
import GnosticCore

/// Translates ACP v2 requests into Gnostic's existing remote object and
/// Timeline operations. ACP remains an adapter: no ACP identifiers are stored
/// in the Gnostic object advertisements.
@MainActor
final class ACPDispatcher: Sendable {
    /// The Runtime instance this ACP process is pinned to.
    ///
    /// `providerID` is the serve process that currently answers for it and is
    /// re-resolved after an eviction. `nodeID` is the manifest identity that
    /// outlives every such process, so it is what a session binds to.
    private struct RuntimeInstance {
        let runtimeID: UUID
        let name: String
        let providerID: String
        let nodeID: UUID?
    }

    private struct ActivePrompt {
        let timelineID: UUID
        let clientTurnID: String
        let providerID: String
        // Async so session close/cancel can await the completion transition
        // instead of spawning an unowned `Task` hop. The pending prompt's
        // polling loop observes the transition before it unwinds.
        let close: () async -> Void
        let cancel: () async -> Void
    }

    private struct ActivePermissionRequest {
        let token: UUID
        let task: Task<GnosticJSONValue, Error>
    }

    private let client: RemoteTurnClient
    private let registry: ACPSessionRegistry
    private let configObservation: ACPConfigObservation
    private let requestedRuntimeID: UUID?
    private let requestedProviderID: String?
    private let requestedNodeID: UUID?
    private let omitClientMCPServers: Bool
    private let useClientCWD: Bool
    private let publish: @Sendable (String, GnosticJSONValue) -> Void
    private let requestPermission: @Sendable (GnosticJSONValue) async throws -> GnosticJSONValue
    private var runtime: RuntimeInstance?
    private var requestedPermissionIDs: Set<String> = []
    /// Identical requests share a Turn, but each has its own local wait.
    private var activePrompts: [String: [UUID: ActivePrompt]] = [:]
    /// The Turn that holds each session's single foreground slot, from the
    /// moment its prompt is accepted until that prompt and its identical retries end.
    private var promptReservations: [String: (turnID: String, prompts: Int)] = [:]
    private var activePermissionRequests: [String: ActivePermissionRequest] = [:]
    private var cancelledSessions: Set<String> = []

    init(
        client: RemoteTurnClient,
        registry: ACPSessionRegistry,
        requestedRuntimeID: UUID?,
        requestedProviderID: String? = nil,
        requestedNodeID: UUID? = nil,
        omitClientMCPServers: Bool = false,
        useClientCWD: Bool = false,
        publish: @escaping @Sendable (String, GnosticJSONValue) -> Void,
        requestPermission: @escaping @Sendable (GnosticJSONValue) async throws -> GnosticJSONValue
    ) {
        self.client = client
        self.registry = registry
        configObservation = ACPConfigObservation(client: client, publish: publish)
        self.requestedRuntimeID = requestedRuntimeID
        self.requestedProviderID = requestedProviderID
        self.requestedNodeID = requestedNodeID
        self.omitClientMCPServers = omitClientMCPServers
        self.useClientCWD = useClientCWD
        self.publish = publish
        self.requestPermission = requestPermission
    }

    func initialize() async throws -> GnosticJSONValue {
        runtime = try await resolveRuntime()
        try await configObservation.start()
        return .dictionary([
            "protocolVersion": .integer(Int64(ACPProtocol.version)),
            "info": .dictionary([
                "name": .string("gnostic-acp"),
                "title": .string("Gnostic ACP"),
                "version": .string(GnosticRelease.version),
            ]),
            "capabilities": .dictionary([
                "session": .dictionary([:]),
            ]),
        ])
    }

    func handle(_ request: JSONRPCRequest) async throws -> GnosticJSONValue {
        do {
            return try await route(request)
        } catch let error as RemoteTurnClientError {
            switch error {
            case .providerOffline, .timelineCreationInterrupted:
                // The cached selection points at a provider that is gone. Drop
                // it so the next request re-resolves the Runtime instance instead of
                // reusing the dead binding.
                runtime = nil
            default: break
            }
            throw error
        }
    }

    private func route(_ request: JSONRPCRequest) async throws -> GnosticJSONValue {
        switch request.method {
        case "session/new":
            return try await newSession(request.params, id: request.id)
        case "session/resume":
            return try await resumeSession(request.params, id: request.id)
        case "session/set_config_option":
            return try await setConfigOption(request.params, id: request.id)
        case "session/list":
            return try await listSessions(request.params)
        case "session/close":
            return try await closeSession(request.params)
        case "session/cancel":
            return try await cancelSession(request.params)
        case "session/prompt":
            return try await prompt(request.params)
        default:
            throw JSONRPCMethodError.methodNotFound(request.method)
        }
    }

    /// Releases the option notices that waited for the reply to a request.
    func replied(to id: JSONRPCIdentifier) { configObservation.replied(to: id) }

    private func newSession(_ params: GnosticJSONValue?, id: JSONRPCIdentifier?) async throws -> GnosticJSONValue {
        let input: ACPSessionParameters = try decode(params)
        // Check the client's original spelling before a file URL can turn a
        // relative path into an absolute one or collapse a parent component.
        // Only the owning Node resolves links and authorizes the Project.
        let project: Project? = useClientCWD ? .local(try ProjectFolderPolicy.normalized(input.cwd)) : nil
        let cwd = try canonicalCWD(input.cwd)
        let omittedCount = try omittedMCPServerCount(input.mcpServers)
        let selected = try await currentRuntime()
        let status = try await client.createTimeline(
            title: GnosticWirePayload.boundedJSONLabel("ACP \(URL(fileURLWithPath: cwd).lastPathComponent)"),
            runtimeID: selected.runtimeID,
            project: project,
            providerID: selected.providerID
        )
        guard !useClientCWD || status.project?.localPath != nil else {
            throw JSONRPCMethodError.invalidState("The Node did not confirm the requested local Project.")
        }
        configObservation.holdNotices(for: status.timelineID, until: id)
        configObservation.bind(
            SessionConfigTarget(timelineID: status.timelineID, runtimeID: selected.runtimeID), providerID: selected.providerID
        )
        do {
            try await configObservation.read(status.timelineID)
        } catch {
            configObservation.remove(status.timelineID)
            guard case let JSONRPCMethodError.invalidState(message) = error else { throw error }
            throw JSONRPCMethodError.invalidState(
                "Timeline \(status.timelineID.uuidString.lowercased()) was created, but its Session is not open. \(message)"
            )
        }
        let record = try await registry.create(
            profileFingerprint: profileFingerprint(for: selected),
            runtimeInstanceID: selected.runtimeID,
            timelineID: status.timelineID,
            cwd: cwd,
            title: status.title,
            nodeID: selected.nodeID
        )
        // Only timeline.create reports the applied choice. A later status
        // omits it, so resume and list cannot infer a placement from cwd.
        var metadata = sessionMetadata(cwd: cwd, status: status, omittedMCPServerCount: omittedCount)
        let applied = status.project ?? .scratch
        metadata["gnosticProjectKind"] = .string(applied.kind.rawValue)
        if let path = applied.localPath { metadata["gnosticProjectPath"] = .string(path) }
        configObservation.opened(record.timelineID, sessionID: record.id)
        var result: [String: GnosticJSONValue] = [
            "sessionId": .string(record.id),
            "_meta": .dictionary(metadata.merging([
                "gnosticRuntimeID": .string(selected.runtimeID.uuidString.lowercased()),
                "gnosticTimelineID": .string(record.timelineID.uuidString.lowercased()),
            ]) { _, new in new }),
        ]
        result["configOptions"] = configObservation.takeOptions(of: record.timelineID)
        return .dictionary(result)
    }

    private func resumeSession(_ params: GnosticJSONValue?, id: JSONRPCIdentifier?) async throws -> GnosticJSONValue {
        let input: ACPResumeParameters = try decode(params)
        let cwd = try canonicalCWD(input.cwd)
        let omittedCount = try omittedMCPServerCount(input.mcpServers)
        let record = try await knownSession(id: input.sessionID, cwd: cwd)
        do {
            try await requireBinding(of: record)
            let providerID = try await boundProviderID(for: record)
            let status = try await client.timelineStatus(timelineID: record.timelineID, providerID: providerID)
            configObservation.holdNotices(for: record.timelineID, until: id)
            configObservation.bind(
                SessionConfigTarget(timelineID: record.timelineID, runtimeID: record.runtimeInstanceID),
                providerID: providerID, sessionID: record.id
            )
            do {
                try await configObservation.read(record.timelineID)
            } catch let error where !(error is CancellationError || error is RemoteTurnClientError) {
                // The Timeline is there. The editor gets no options, and the next
                // prompt reports what is wrong with the Runtime Session.
            }
            try await registry.reopen(id: record.id)
            var result: [String: GnosticJSONValue] = [
                "_meta": .dictionary(sessionMetadata(
                    cwd: record.cwd, status: status, omittedMCPServerCount: omittedCount
                )),
            ]
            result["configOptions"] = configObservation.takeOptions(of: record.timelineID)
            return .dictionary(result)
        } catch {
            throw await orphanAwareError(error, for: record)
        }
    }

    private func setConfigOption(_ params: GnosticJSONValue?, id: JSONRPCIdentifier?) async throws -> GnosticJSONValue {
        let input: ACPCloseParameters = try decode(params)
        let change: SessionConfigChange = try decode(params)
        let record = try await knownSession(id: input.sessionID, cwd: nil)
        guard configObservation.isBound(record.timelineID) else {
            throw JSONRPCMethodError.invalidState("Resume this Session before you change its options.")
        }
        configObservation.holdNotices(for: record.timelineID, until: id)
        try await followProvider(of: record)
        try await configObservation.set(change, on: record.timelineID)
        guard let options = configObservation.takeOptions(of: record.timelineID) else {
            throw JSONRPCMethodError.invalidState("The Session closed before the Runtime confirmed the option.")
        }
        return .dictionary(["configOptions": options])
    }

    private func listSessions(_ params: GnosticJSONValue?) async throws -> GnosticJSONValue {
        let input: ACPListParameters = try decode(params ?? .dictionary([:]))
        let cwd = try input.cwd.map { try canonicalCWD($0) }
        var selected = try await currentRuntime()
        // A restarted Node has another provider. Without it, every session of the
        // Node would stay out of the list. Another Node never takes its place.
        if requestedProviderID == nil, client.evictedProviderIDs.contains(selected.providerID.lowercased()),
           let nodeID = selected.nodeID,
           let current = try? await client.promptRuntime(id: selected.runtimeID, nodeID: nodeID) {
            selected = RuntimeInstance(
                runtimeID: current.runtimeID, name: current.name, providerID: current.providerID, nodeID: nodeID
            )
            runtime = selected
        }
        let records = try await registry.list(cwd: cwd)
        var sessions: [GnosticJSONValue] = []
        var unresolved: [ACPSessionRecord] = []
        // A provider that does not answer delays the list once, not for each session.
        var silentProviders: Set<String> = []
        // Registry entries survive process restarts, but a deleted remote
        // Timeline must not be presented as resumable. A closed record or one
        // bound to a different Node is omitted outright; a record whose
        // Timeline cannot be read is unresolved so ADR 0008 can end it once
        // absence is confirmed. The binding is namespace, Runtime instance, and Node,
        // so a record created by an earlier serve of the same Node resolves.
        for record in records where record.closedAt == nil && isBound(record, to: selected) {
            guard !silentProviders.contains(selected.providerID) else {
                unresolved.append(record)
                continue
            }
            let status: TimelineStatus
            do {
                status = try await client.timelineStatus(timelineID: record.timelineID, providerID: selected.providerID)
            } catch {
                if RemoteTurnClient.gaveNoAnswer(error) { silentProviders.insert(selected.providerID) }
                unresolved.append(record)
                continue
            }
            sessions.append(.dictionary([
                "sessionId": .string(record.id),
                "cwd": .string(record.cwd),
                "title": .string(record.title),
                "updatedAt": .string(Self.iso8601(record.updatedAt)),
                "_meta": .dictionary(sessionMetadata(cwd: record.cwd, status: status)),
            ]))
        }
        // ADR 0008: keep the on-disk record for diagnostics and mark it ended
        // once the Timeline is confirmed absent, so a restarted ACP child stops
        // retrying. One discovery refresh serves the whole registry, and it
        // only runs when something failed to resolve, so a healthy list costs
        // nothing extra. A record left unresolved by an undiscoverable Node
        // stays open: provider liveness is the separate problem in #249.
        if !unresolved.isEmpty {
            let presence = await client.timelinePresenceSnapshot()
            for record in unresolved {
                let found = await client.timelinePresence(
                    of: record.timelineID, ownedBy: record.nodeID, in: presence, silentProviders: &silentProviders
                )
                if found == .absent { _ = try? await registry.markEnded(id: record.id) }
            }
        }
        return .dictionary(["sessions": .array(sessions)])
    }

    private func closeSession(_ params: GnosticJSONValue?) async throws -> GnosticJSONValue {
        let input: ACPCloseParameters = try decode(params)
        let record = try await requireSession(id: input.sessionID, cwd: nil)
        configObservation.remove(record.timelineID)
        await endPrompts(in: input.sessionID, closing: true)
        _ = try await registry.close(id: input.sessionID)
        return .dictionary([:])
    }

    private func cancelSession(_ params: GnosticJSONValue?) async throws -> GnosticJSONValue {
        let input: ACPCloseParameters = try decode(params)
        _ = try await requireSession(id: input.sessionID, cwd: nil)
        await endPrompts(in: input.sessionID, closing: false)
        return .dictionary([:])
    }

    private func endPrompts(in sessionID: String, closing: Bool) async {
        activePermissionRequests.removeValue(forKey: sessionID)?.task.cancel()
        let prompts = activePrompts.removeValue(forKey: sessionID) ?? [:]
        if !closing || prompts.isEmpty, promptReservations[sessionID] != nil {
            cancelledSessions.insert(sessionID)
        }
        // The reservation fixes the Timeline and Turn ID. Forward once per
        // serving process before awaiting any of the individual local waits.
        var providers: Set<String> = []
        for prompt in prompts.values where providers.insert(prompt.providerID).inserted {
            forwardCancellation(of: prompt)
        }
        for prompt in prompts.values {
            if closing { await prompt.close() }
            else { await prompt.cancel() }
        }
    }

    /// Asks the Node to cancel the Turn. Ending the local wait does not stop it.
    private func forwardCancellation(of prompt: ActivePrompt) {
        client.requestCancellation(
            timelineID: prompt.timelineID, clientTurnID: prompt.clientTurnID, providerID: prompt.providerID
        ) {
            BrokenPipeSignal.writeToStandardError(Data(
                "ACP session cancellation could not be forwarded to the serving runtime.\n".utf8
            ))
        }
    }

    private func prompt(_ params: GnosticJSONValue?) async throws -> GnosticJSONValue {
        let input: ACPPromptParameters = try decode(params)
        guard let text = input.text else {
            throw JSONRPCMethodError.invalidParams("session/prompt accepts non-empty text content only")
        }
        let turnID: String
        if let clientTurnID = input.clientTurnID {
            // ACP metadata may contain compatibility whitespace. Canonicalize
            // once, before live-update filtering, and reuse this value for the
            // request and every update or permission correlation.
            turnID = try GnosticWirePayload.canonicalClientTurnID(clientTurnID)
        } else {
            turnID = "acp:\(input.sessionID):\(UUID().uuidString.lowercased())"
        }
        // One foreground Turn per session (ADR 0021). A distinct prompt that
        // arrives while another is active is rejected here, before any await
        // and before anything is published. It is not queued, and it must not
        // replace the active prompt's cancellation handle. An identical retry
        // of the active Turn proceeds and is attached by the Node.
        let held = promptReservations[input.sessionID]
        guard held == nil || held?.turnID == turnID else { throw RemoteTurnClientError.timelineBusy }
        promptReservations[input.sessionID] = (turnID, (held?.prompts ?? 0) + 1)
        // The last prompt of the Turn frees the slot and the session's cancellation
        // flag. A rejected prompt leaves both alone, so it cannot erase a cancel
        // that is still unwinding the active Turn.
        defer {
            let remaining = (promptReservations[input.sessionID]?.prompts ?? 1) - 1
            if remaining == 0 {
                promptReservations.removeValue(forKey: input.sessionID)
                cancelledSessions.remove(input.sessionID)
            } else {
                promptReservations[input.sessionID] = (turnID, remaining)
            }
        }
        let record = try await knownSession(id: input.sessionID, cwd: nil)
        do {
            // Refresh only before admission. A provider lost during a Turn may
            // already have accepted it, so never replay a prompt on that signal.
            try await followProvider(of: record)
        } catch {
            throw await orphanAwareError(error, for: record)
        }

        let messageID = "acp:user:\(turnID)"

        // A reconnect may retry a completed turn after the coordinator's
        // terminal-result cache has expired. The replay store is authoritative
        // for the bounded update stream, so consume it before attempting
        // admission and never risk a second Timeline mutation.
        if input.clientTurnID != nil,
           let existing = try? await client.replay(timelineID: record.timelineID, clientTurnID: turnID, message: text, providerID: try await boundProviderID(for: record)),
           existing.terminal {
            if existing.conflict {
                throw JSONRPCMethodError.invalidParams("clientTurnID was already used with different content")
            }
            // Text longer than one update spans pages, and the terminal update
            // comes last. A later page that fails ends this retry with that
            // error, because a partial replay must not report `end_turn`.
            var updates = existing.updates
            var nextSequence = existing.nextSequence
            while let after = nextSequence {
                // The first page has already compared the prompt.
                let page = try await client.replay(
                    timelineID: record.timelineID,
                    clientTurnID: turnID,
                    afterSequence: after,
                    providerID: try await boundProviderID(for: record)
                )
                // The Node dropped the Turn since the first page.
                guard page.terminal else {
                    throw JSONRPCMethodError.invalidState("The Node no longer holds the whole Turn. Read its history instead.")
                }
                Self.collect(page.updates, into: &updates)
                nextSequence = page.updates.isEmpty ? nil : page.nextSequence
            }
            if let error = updates.last(where: \.isTerminalFailure) {
                // A retry of a Turn whose insertion is unknown gets that state
                // back, structured, and never a second prompt.
                if error.reasonCode == "insertionUnknown" { throw RemoteTurnClientError.insertionUnknown }
                throw JSONRPCMethodError.invalidState(error.text ?? "ACP turn did not complete")
            }
            publishUserMessage(sessionID: record.id, messageID: messageID, text: text, turnID: turnID)
            for update in updates {
                publishUpdate(
                    sessionID: record.id,
                    turnID: turnID,
                    update: update,
                    replayed: true
                )
            }
            publishState(
                sessionID: record.id,
                state: "idle",
                stopReason: Self.stopReason(of: updates.last(where: \.terminal)),
                turnID: turnID
            )
            return .dictionary(["messageId": .string(messageID)])
        }
        // The client sees the user message and the running state only once the
        // Node has accepted the Turn. A prompt the Node rejects as busy was never
        // inserted, so nothing is published for it.
        var announced = false
        let announce = { [self] in
            guard !announced else { return }
            announced = true
            publishUserMessage(sessionID: record.id, messageID: messageID, text: text, turnID: turnID)
            publishState(sessionID: record.id, state: "running", stopReason: nil, turnID: turnID)
        }
        let streamed: (result: TurnResult, lastSequence: Int, end: TurnUpdate?)
        do {
            streamed = try await streamPrompt(
                message: text,
                record: record,
                turnID: turnID,
                announce: announce
            )
        } catch {
            if case RemoteTurnClientError.timelineBusy = error { throw error }
            if case RemoteTurnClientError.sessionOptionsChanged = error { configObservation.forgetChoices(on: record.timelineID) }
            announce()
            if cancelledSessions.contains(input.sessionID) {
                publishState(sessionID: record.id, state: "idle", stopReason: "cancelled", turnID: turnID)
                return .dictionary(["messageId": .string(messageID)])
            }
            publishState(sessionID: record.id, state: "idle", stopReason: "error", turnID: turnID)
            throw await orphanAwareError(error, for: record)
        }
        announce()
        if cancelledSessions.contains(input.sessionID) {
            publishState(sessionID: record.id, state: "idle", stopReason: "cancelled", turnID: turnID)
            return .dictionary(["messageId": .string(messageID)])
        }
        let (result, lastSequence) = (streamed.result, streamed.lastSequence)
        var updates: [TurnUpdate] = []
        var hasAllUpdates = false
        var after = 0
        // Only for a client that got no update. Any other client has the end or
        // the marker already, and nothing may follow the marker.
        while lastSequence == 0, let page = try? await client.replay(
            timelineID: record.timelineID,
            clientTurnID: turnID,
            message: text,
            afterSequence: after,
            providerID: try await boundProviderID(for: record)
        ) {
            Self.collect(page.updates, into: &updates)
            guard page.nextSequence != nil, let last = page.updates.last, last.sequence > after else {
                hasAllUpdates = page.terminal
                break
            }
            after = last.sequence
        }
        let mayMissText: Bool
        let lacksAnswer = !hasAllUpdates && !result.text.isEmpty && !updates.contains(where: \.carriesAssistantText)
        if lastSequence == 0, updates.isEmpty || lacksAnswer {
            updates.append(TurnUpdate(sequence: updates.last?.sequence ?? 1, kind: .assistantText, text: result.text))
            mayMissText = Self.mayBeCut(result)
        } else {
            mayMissText = !updates.isEmpty && !hasAllUpdates
        }
        if mayMissText {
            updates.append(TurnUpdate(
                sequence: updates.last?.sequence ?? lastSequence, kind: .assistantText, text: TurnUpdate.truncationMarker
            ))
        }
        for update in updates {
            publishUpdate(
                sessionID: record.id,
                turnID: turnID,
                update: update,
                replayed: result.replayed
            )
        }
        try await registry.touch(id: record.id)
        // An idle update without a stop reason reaches the client as it came:
        // the Turn ended, and the Runtime named no reason (ADR 0019 section 2).
        // The result does not say how the Turn ended, so without its last update
        // no reason is known either.
        let end = streamed.end ?? updates.last(where: \.terminal)
        publishState(sessionID: record.id, state: "idle", stopReason: Self.stopReason(of: end), turnID: turnID)
        return .dictionary(["messageId": .string(messageID)])
    }

    /// Adds the updates of a replay page to those of the pages before it, before
    /// any of them is published. A snapshot on a later page holds the text from the
    /// start again, because the Node compacted the Turn or dropped it from memory
    /// between the pages.
    private static func collect(_ page: [TurnUpdate], into updates: inout [TurnUpdate]) {
        var page = page
        if let snapshot = page.first(where: { $0.updateKind == .assistantTextSnapshot && $0.text != nil }) {
            let collected = updates.filter(\.carriesAssistantText).compactMap(\.text).joined()
            if ACPReplayCatchUp.isShorterCut(snapshot.text ?? "", of: collected) {
                // The collected text holds more than the cut snapshot, so it stays.
                page = page.compactMap { $0.updateKind == .assistantTextSnapshot ? $0.withoutAssistantText : $0 }
                if !collected.hasSuffix(TurnUpdate.truncationMarker) {
                    updates.append(TurnUpdate(
                        sequence: snapshot.sequence, kind: .assistantText, text: TurnUpdate.truncationMarker
                    ))
                }
            } else {
                updates = updates.compactMap(\.withoutAssistantText)
            }
        }
        updates += page
    }

    /// The Turn operation remains an authoritative unary completion, but
    /// replay is polled while it is active so ACP clients receive live updates
    /// instead of a burst after the call returns.
    private func streamPrompt(
        message: String,
        record: ACPSessionRecord,
        turnID: String,
        announce: () -> Void
    ) async throws -> (result: TurnResult, lastSequence: Int, end: TurnUpdate?) {
        let providerID = try await boundProviderID(for: record)
        let channel = try await client.turnUpdates(for: turnID, timelineID: record.timelineID, providerID: providerID)
        // The last suspension before the Turn starts is above.
        guard !cancelledSessions.contains(record.id) else { throw CancellationError() }
        let inbox = TurnUpdateInbox()
        let collector = Task {
            // A lost observation ends the stream with an error, not with an
            // update. It advances nothing: the loop below fills gaps from
            // replay, and the Turn call or replay reports how the Turn ended.
            do {
                for try await update in channel {
                    await inbox.append(update)
                }
            } catch {}
        }
        let chosen = configObservation.chosen(on: record.timelineID)
        let turnTask = Task {
            try await client.turn(
                message: message,
                timelineID: record.timelineID,
                clientTurnID: turnID,
                providerID: providerID,
                expectedOptions: chosen
            )
        }
        let completion = PromptCompletion()
        let completionWatcher = Task {
            do {
                await completion.set(.completed(try await turnTask.value))
            } catch {
                await completion.set(.failed(.of(error)))
            }
        }
        let promptToken = UUID()
        let stopTasks = {
            turnTask.cancel()
            collector.cancel()
            completionWatcher.cancel()
        }
        activePrompts[record.id, default: [:]][promptToken] = ActivePrompt(
            timelineID: record.timelineID,
            clientTurnID: turnID,
            providerID: providerID,
            close: {
                stopTasks()
                await completion.set(.failed(.message("ACP session was closed")))
            },
            cancel: {
                stopTasks()
                await completion.set(.cancelled)
            }
        )
        defer {
            stopTasks()
            activePrompts[record.id]?[promptToken] = nil
            if activePrompts[record.id]?.isEmpty == true {
                activePrompts.removeValue(forKey: record.id)
            }
        }
        var lastSequence = 0
        var deliveredEnd: TurnUpdate?

        var deliveredText = ""
        // The Node decides how long a permission request stays open.
        let isWithdrawn: @Sendable (String) async -> Bool = { correlationID in
            if await inbox.hasResolved(correlationID) { return true }
            return await completion.value() != nil
        }

        func deliver(_ update: TurnUpdate, skippingPermissions skipped: Set<String> = []) async throws {
            announce()
            publishUpdate(
                sessionID: record.id,
                turnID: turnID,
                update: update,
                replayed: false
            )
            if update.carriesAssistantText { deliveredText += update.text ?? "" }
            try await handlePermissionUpdate(
                update,
                sessionID: record.id,
                timelineID: record.timelineID,
                turnID: turnID,
                providerID: providerID,
                skipping: skipped,
                isWithdrawn: isWithdrawn
            )
            lastSequence = max(lastSequence, update.sequence)
            if update.terminal { deliveredEnd = update }
        }

        // Live events are best effort: a burst can overflow a buffer, and a
        // Turn can complete with updates still in transit. Replay is the
        // authoritative record, so it fills what the live path missed.
        //
        // Returns false when replay failed. A running Turn then keeps its
        // position and tries again later, because moving past a gap would lose
        // that text for good. Everything dropped here stays in replay.
        func catchUp(turnEnded: Bool) async throws -> Bool {
            var missed: [TurnUpdate] = []
            var after = lastSequence
            var replayFailed = false
            var pages = 0
            while true {
                guard let page = try? await client.replay(
                    timelineID: record.timelineID,
                    clientTurnID: turnID,
                    afterSequence: after,
                    providerID: providerID
                ) else {
                    replayFailed = true
                    break
                }
                if turnEnded, deliveredEnd == nil, ACPReplayCatchUp.missesTheEnd(page) { replayFailed = true }
                guard let last = page.updates.last, last.sequence > after else { break }
                missed += page.updates.filter { $0.sequence > after }
                after = last.sequence
                pages += 1
                // A running Turn can add pages as fast as they are read, so one
                // pass is bounded and the prompt loop still sees completion. Only
                // replay can say the Turn is terminal: a failed call does not, as
                // the Node's Turn can outlive it.
                guard page.nextSequence != nil, page.terminal || pages < Self.catchUpPagesPerPass else { break }
            }
            // A partial replay can't show whether a pending request was resolved
            // on the page that failed, so a running Turn delivers none of it.
            if replayFailed && !turnEnded { return false }
            let skipped = ACPReplayCatchUp.permissionsToSkip(in: missed, turnEnded: turnEnded)
            for update in missed where update.sequence > lastSequence {
                let adjusted: TurnUpdate?
                if let whole = ACPReplayCatchUp.replacementText(for: update, deliveredText: deliveredText) {
                    announce()
                    let replacement = ACPUpdateRenderer.replacement(
                        sessionID: record.id, turnID: turnID, text: whole, update: update
                    )
                    publish(replacement.method, replacement.params)
                    deliveredText = whole
                    adjusted = update.withoutAssistantText
                } else {
                    adjusted = ACPReplayCatchUp.removingDeliveredText(
                        from: update,
                        deliveredTextBytes: deliveredText.utf8.count
                    )
                }
                if let adjusted {
                    try await deliver(adjusted, skippingPermissions: skipped)
                } else {
                    lastSequence = max(lastSequence, update.sequence)
                }
            }
            return !replayFailed
        }

        func deliverLive(turnEnded: Bool) async throws {
            for update in await inbox.drain(afterSequence: lastSequence) where update.sequence > lastSequence {
                if update.sequence > lastSequence + 1, try await !catchUp(turnEnded: turnEnded) { return }
                if update.sequence == lastSequence + 1 {
                    let skipped = ACPReplayCatchUp.permissionsToSkip(in: [update], turnEnded: turnEnded)
                    try await deliver(update, skippingPermissions: turnEnded ? skipped : [])
                } else if update.sequence > lastSequence {
                    // A bounded pass stopped short of this update. Replay still holds it.
                    return
                }
            }
        }

        while true {
            try Task.checkCancellation()
            try await Task.sleep(for: .milliseconds(40))
            try await deliverLive(turnEnded: false)

            switch await completion.value() {
            case .completed(let result):
                // The owner may have stopped answering for only a moment, so a
                // failure is retried before the client is told text may be missing.
                // The last live updates can also still be in transit. Delivery never
                // skips a gap, so a client that has the end has everything.
                var replayed = try await catchUp(turnEnded: true) || deliveredEnd != nil
                for _ in 0..<2 where !replayed {
                    try await Task.sleep(for: .milliseconds(500))
                    try await deliverLive(turnEnded: true)
                    replayed = try await catchUp(turnEnded: true) || deliveredEnd != nil
                }
                // A client that got no update receives the result text from `prompt`.
                // One that got only thoughts or tool states receives it here.
                if !replayed, lastSequence > 0 {
                    let text = !deliveredText.isEmpty || result.text.isEmpty ? "" : result.text
                    let isWhole = !text.isEmpty && !Self.mayBeCut(result)
                    try await deliver(TurnUpdate(
                        sequence: lastSequence,
                        kind: .assistantText,
                        text: isWhole ? text : text + TurnUpdate.truncationMarker
                    ))
                }
                return (result, lastSequence, deliveredEnd)
            case .failed(let failure):
                _ = try await catchUp(turnEnded: true)
                throw failure.thrown
            case .cancelled: throw CancellationError()
            case nil: break
            }
        }
    }

    /// Replay pages one catch-up pass reads while a Turn is still running.
    private static let catchUpPagesPerPass = 64

    /// A result holds a bounded prefix, cut between two scalars. It does not say
    /// whether it was cut, so a text this long gets the marker.
    private static func mayBeCut(_ result: TurnResult) -> Bool {
        result.text.utf8.count > GnosticWirePayload.maximumTurnResultTextBytes - 4
    }

    /// The stop reason of a completed Turn, or `nil` when its last update is
    /// missing or records an idle without a stop reason that Gnostic knows.
    private static func stopReason(of end: TurnUpdate?) -> String? {
        guard let end else { return nil }
        guard end.updateKind == .completion else { return "end_turn" }
        return switch end.reasonCode {
        case TurnTerminalOutcome.endedUnspecified.rawValue: nil
        case "maxTokens": "max_tokens"
        case "maxTurnRequests": "max_turn_requests"
        default: "end_turn"
        }
    }

    fileprivate enum PromptWaitOutcome: Sendable {
        case completed(TurnResult)
        case failed(PromptFailure)
        case cancelled
    }

    /// A Turn failure kept in the shape the ACP client should see.
    ///
    /// ADR 0008 requires an orphaned prompt to surface `timelineUnavailable`
    /// with its `data.gnosticCode`, so a structured client error must survive
    /// the hop through the completion actor instead of being flattened into a
    /// description string.
    fileprivate enum PromptFailure: Sendable {
        case remote(RemoteTurnClientError)
        case message(String)

        static func of(_ error: any Error) -> Self {
            if let remote = error as? RemoteTurnClientError { return .remote(remote) }
            return .message((error as? LocalizedError)?.errorDescription ?? String(describing: error))
        }

        var thrown: any Error {
            switch self {
            case let .remote(error): error
            case let .message(detail): JSONRPCMethodError.invalidState(detail)
            }
        }
    }

    private func handlePermissionUpdate(
        _ update: TurnUpdate,
        sessionID: String,
        timelineID: UUID,
        turnID: String,
        providerID: String,
        skipping skipped: Set<String> = [],
        isWithdrawn: @escaping @Sendable (String) async -> Bool
    ) async throws {
        let states = [update.permissionState].compactMap { $0 } + update.permissionStates
        for pending in states where pending.status == "pending" && !skipped.contains(pending.correlationID) {
            guard requestedPermissionIDs.insert(pending.correlationID).inserted else { continue }
            defer { requestedPermissionIDs.remove(pending.correlationID) }
            guard let state = await wholeRequest(
                pending, sequence: update.sequence, timelineID: timelineID, turnID: turnID, providerID: providerID
            ) else { continue }
            // Asked after the read, which can outlast the request.
            guard await !isWithdrawn(state.correlationID) else { continue }
            let permissionToken = UUID()
            let permissionTask = Task {
                try await requestPermission(
                    ACPPermissionBridge.parameters(sessionID: sessionID, state: state)
                )
            }
            activePermissionRequests[sessionID] = ActivePermissionRequest(
                token: permissionToken,
                task: permissionTask
            )
            defer {
                permissionTask.cancel()
                if activePermissionRequests[sessionID]?.token == permissionToken {
                    activePermissionRequests.removeValue(forKey: sessionID)
                }
            }
            do {
                guard let response = try await ACPPermissionBridge.answerUnlessWithdrawn(
                    from: permissionTask, isWithdrawn: { await isWithdrawn(state.correlationID) }
                ) else { continue }
                guard let answer = ACPPermissionBridge.answer(from: response, to: state) else {
                    try await withholdPermission(state, timelineID: timelineID, turnID: turnID, reason: "clientRequestFailed")
                    continue
                }
                // Only a client's explicit choice is a decision (ADR 0019 §4).
                guard answer != .undecided else {
                    try await withholdPermission(state, timelineID: timelineID, turnID: turnID, reason: "clientCancelled")
                    continue
                }
                let decision = if case let .chose(option) = answer {
                    TurnPermissionResponse(permission: state, option: option, timelineID: timelineID, clientTurnID: turnID)
                } else {
                    TurnPermissionResponse(
                        correlationID: state.correlationID, timelineID: timelineID, clientTurnID: turnID,
                        approved: answer == .approved
                    )
                }
                // One-way: ACP has no message that tells a client what became of
                // its answer. The updates of the Turn say what the Runtime did.
                try client.respondToPermission(decision, providerID: try await currentRuntime().providerID)
            } catch ACPClientRequestError.remote {
                // The client could not ask. That is no decision, and the Turn goes on.
                try? await withholdPermission(state, timelineID: timelineID, turnID: turnID, reason: "clientRequestFailed")
            } catch {
                let reason = error is CancellationError ? "sessionClosed" : "clientRequestFailed"
                try? await withholdPermission(state, timelineID: timelineID, turnID: turnID, reason: reason)
                if error is CancellationError {
                    throw JSONRPCMethodError.invalidState("ACP session was closed")
                }
                throw error
            }
        }
    }

    /// The pending request with its options and names as the Node recorded them,
    /// or `nil` when the replay shows that it is settled. When the replay cannot
    /// supply them, the client is asked with what `state` has.
    private func wholeRequest(
        _ state: TurnPermissionState,
        sequence: Int,
        timelineID: UUID,
        turnID: String,
        providerID: String
    ) async -> TurnPermissionState? {
        guard ACPPermissionBridge.hasCutOptions(state) else { return state }
        var whole = state
        var after = max(0, sequence - 1)
        // A large request can fill a page, so its resolution can be on a later one.
        for _ in 0..<Self.catchUpPagesPerPass {
            guard let page = try? await client.replay(
                timelineID: timelineID, clientTurnID: turnID, afterSequence: after, providerID: providerID
            ) else { break }
            // The live resolution can be lost, so the replay decides too.
            if page.terminal || ACPReplayCatchUp.permissionsToSkip(in: page.updates, turnEnded: false)
                .contains(state.correlationID) { return nil }
            whole = page.updates.lazy
                .flatMap { [$0.permissionState].compactMap { $0 } + $0.permissionStates }
                .first { $0.correlationID == state.correlationID && $0.options != nil } ?? whole
            guard let next = page.nextSequence, next > after else { break }
            after = next
        }
        return whole
    }

    /// Tells the Node that the client made no decision. It is not a denial.
    private func withholdPermission(
        _ state: TurnPermissionState,
        timelineID: UUID,
        turnID: String,
        reason: String
    ) async throws {
        let providerID = try await currentRuntime().providerID
        try client.respondToPermission(TurnPermissionResponse(
            correlationID: state.correlationID,
            timelineID: timelineID,
            clientTurnID: turnID,
            approved: false,
            unavailableReason: reason
        ), providerID: providerID)
    }

    private func publishUserMessage(
        sessionID: String,
        messageID: String,
        text: String,
        turnID: String
    ) {
        publish("session/update", .dictionary([
            "sessionId": .string(sessionID),
            "update": .dictionary([
                "sessionUpdate": .string("user_message"),
                "messageId": .string(messageID),
                "content": .array([
                    .dictionary(["type": .string("text"), "text": .string(text)]),
                ]),
                "_meta": .dictionary(["clientTurnID": .string(turnID)]),
            ]),
        ]))
    }

    private func publishState(
        sessionID: String,
        state: String,
        stopReason: String?,
        turnID: String
    ) {
        var update: [String: GnosticJSONValue] = [
            "sessionUpdate": .string("state_update"),
            "state": .string(state),
            "_meta": .dictionary(["clientTurnID": .string(turnID)]),
        ]
        if let stopReason {
            update["stopReason"] = .string(stopReason)
        }
        publish("session/update", .dictionary([
            "sessionId": .string(sessionID),
            "update": .dictionary(update),
        ]))
    }

    private func publishUpdate(
        sessionID: String,
        turnID: String,
        update: TurnUpdate,
        replayed: Bool
    ) {
        for notification in ACPUpdateRenderer.updates(
            sessionID: sessionID,
            turnID: turnID,
            update: update,
            replayed: replayed
        ) {
            publish(notification.method, notification.params)
        }
    }

    private func resolveRuntime() async throws -> RuntimeInstance {
        do {
            let selected = try await client.selectRuntime(
                id: requestedRuntimeID,
                providerID: requestedProviderID,
                nodeID: requestedNodeID
            )
            return RuntimeInstance(
                runtimeID: selected.runtimeID,
                name: selected.name,
                providerID: selected.providerID,
                nodeID: selected.nodeID ?? requestedNodeID
            )
        } catch let error as RemoteTurnClientError {
            throw JSONRPCMethodError.invalidState(
                RemoteTurnClient.discoveryFailureDescription(
                    error: error,
                    diagnostics: client.runtimeDiscoveryDiagnostics
                )
            )
        }
    }

    /// Returns the cached Runtime instance, re-resolving it when a provider eviction
    /// cleared the selection.
    private func currentRuntime() async throws -> RuntimeInstance {
        if let runtime { return runtime }
        let resolved = try await resolveRuntime()
        runtime = resolved
        return resolved
    }

    /// Finds the process that serves the record's Node now, and checks the binding.
    private func followProvider(of record: ACPSessionRecord) async throws {
        if let cached = runtime, requestedProviderID == nil,
           isBound(record, to: cached), let nodeID = cached.nodeID ?? record.nodeID {
            guard let selected = try? await client.promptRuntime(id: cached.runtimeID, nodeID: nodeID) else {
                // A missing or ambiguous replacement does not prove Timeline loss.
                throw RemoteTurnClientError.providerOffline(cached.providerID)
            }
            runtime = RuntimeInstance(
                runtimeID: selected.runtimeID, name: selected.name,
                providerID: selected.providerID, nodeID: nodeID
            )
        }
        try await requireBinding(of: record)
        configObservation.rebind(record.timelineID, providerID: try await boundProviderID(for: record))
    }

    private func requireSession(id: String, cwd: String?) async throws -> ACPSessionRecord {
        let record = try await knownSession(id: id, cwd: cwd)
        try await requireBinding(of: record)
        return record
    }

    /// Reclassifies a failed session operation against live discovery.
    ///
    /// ADR 0008 requires an orphaned session to surface `timelineUnavailable`
    /// and never a binding or provider error: across a serve restart the
    /// per-process provider ID changes (#247), so the binding check fails
    /// first and would otherwise mask the real cause. The probe runs only
    /// after something has already failed, which keeps a healthy request free
    /// of an extra discovery round. Confirmed absence also ends the registry
    /// record; any other outcome keeps the original error and leaves the
    /// record open.
    ///
    /// An evicted provider is never an orphan. Its catalog entries are gone
    /// (#249), so the Timeline would probe as absent next to any other live
    /// Node — exactly the false positive ADR 0008 forbids. A typed
    /// `providerOffline` says the Node left, not that the Timeline died, so it
    /// passes through untouched.
    private func orphanAwareError(_ error: any Error, for record: ACPSessionRecord) async -> any Error {
        if case RemoteTurnClientError.providerOffline = error { return error }
        guard await client.timelinePresence(of: record.timelineID, ownedBy: record.nodeID) == .absent else { return error }
        _ = try? await registry.markEnded(id: record.id)
        return RemoteTurnClientError.timelineUnavailable(record.timelineID)
    }

    private func knownSession(id: String, cwd: String?) async throws -> ACPSessionRecord {
        guard let record = try await registry.record(id: id) else {
            throw JSONRPCMethodError.invalidParams("unknown ACP session")
        }
        if let cwd, cwd != record.cwd {
            throw JSONRPCMethodError.invalidParams("session cwd does not match its original binding")
        }
        return record
    }

    private func requireBinding(of record: ACPSessionRecord) async throws {
        guard isBound(record, to: try await currentRuntime()) else {
            throw JSONRPCMethodError.invalidState("session is bound to a different Runtime instance, Node, or namespace")
        }
    }

    /// Whether a persisted record belongs to this process's Runtime instance.
    ///
    /// The binding is namespace, Runtime instance, and Node. It never includes the
    /// provider identity, which changes with every serve process, so a record
    /// stays valid across a restart of its Node.
    private func isBound(_ record: ACPSessionRecord, to runtime: RuntimeInstance) -> Bool {
        guard record.runtimeInstanceID == runtime.runtimeID else { return false }
        if let recorded = record.nodeID, let current = runtime.nodeID, recorded != current { return false }
        return acceptsFingerprint(record.profileFingerprint, for: runtime)
    }

    /// Accepts this process's fingerprint and the shapes written before it.
    ///
    /// A record written before this contract carries a per-process provider
    /// identity in its middle segment. The namespace and Runtime instance are the
    /// parts that ever bound it, and the Node is checked separately, so an
    /// existing record keeps loading instead of failing on a stale provider.
    private func acceptsFingerprint(_ fingerprint: String, for runtime: RuntimeInstance) -> Bool {
        let runtimeID = runtime.runtimeID.uuidString.lowercased()
        if fingerprint == "\(client.namespace):\(runtimeID)" { return true }
        return fingerprint.hasPrefix("\(client.namespace):") && fingerprint.hasSuffix(":\(runtimeID)")
    }

    private func profileFingerprint(for runtime: RuntimeInstance) -> String {
        let runtimeID = runtime.runtimeID.uuidString.lowercased()
        guard let nodeID = runtime.nodeID else { return "\(client.namespace):\(runtimeID)" }
        return "\(client.namespace):node:\(nodeID.uuidString.lowercased()):\(runtimeID)"
    }

    /// The provider that currently answers for a record's Runtime instance.
    ///
    /// The record itself is not bound to a provider; this is the live serve
    /// process behind its Node, re-resolved after an eviction.
    private func boundProviderID(for record: ACPSessionRecord) async throws -> String {
        try await currentRuntime().providerID
    }

    private func canonicalCWD(_ cwd: String) throws -> String {
        guard !cwd.isEmpty, URL(fileURLWithPath: cwd).path.hasPrefix("/") else {
            throw JSONRPCMethodError.invalidParams("cwd must be an absolute path")
        }
        return URL(fileURLWithPath: cwd).standardizedFileURL.path
    }

    /// The client's original folder and the Timeline's Workspace attachments
    /// are independent of the Project selected on the Runtime's Node.
    private func sessionMetadata(
        cwd: String, status: TimelineStatus, omittedMCPServerCount: Int = 0
    ) -> [String: GnosticJSONValue] {
        var metadata: [String: GnosticJSONValue] = [
            "gnosticCWD": .string(cwd),
            "gnosticWorkspaceAttachmentState": .string(
                status.attachedWorkspaceIDs.isEmpty ? "none" : "attached"
            ),
            "gnosticAttachedWorkspaceIDs": .array(
                status.attachedWorkspaceIDs.map { .string($0.uuidString.lowercased()) }
            ),
        ]
        if omittedMCPServerCount > 0 {
            metadata["gnosticOmittedMCPServerCount"] = .integer(Int64(omittedMCPServerCount))
        }
        return metadata
    }

    private func omittedMCPServerCount(_ servers: [GnosticJSONValue]?) throws -> Int {
        let count = servers?.count ?? 0
        guard count == 0 || omitClientMCPServers else {
            throw JSONRPCMethodError.invalidParams("client-supplied MCP servers are not supported by gnostic acp yet")
        }
        return count
    }

    private func decode<T: Decodable>(_ params: GnosticJSONValue?) throws -> T {
        guard let params,
              let data = try? JSONEncoder().encode(params),
              let value = try? JSONDecoder().decode(T.self, from: data) else {
            throw JSONRPCMethodError.invalidParams("invalid ACP method parameters")
        }
        return value
    }

    private static func iso8601(_ date: Date) -> String {
        ISO8601DateFormatter().string(from: date)
    }
}

private actor TurnUpdateInbox {
    private var updates: [TurnUpdate] = []
    private var resolvedPermissions: Set<String> = []

    func append(_ update: TurnUpdate) {
        updates.append(update)
        resolvedPermissions.formUnion(ACPReplayCatchUp.permissionsToSkip(in: [update], turnEnded: false))
    }

    /// Whether a live update has closed the permission request, delivered or not.
    func hasResolved(_ correlationID: String) -> Bool { resolvedPermissions.contains(correlationID) }

    func drain(afterSequence: Int) -> [TurnUpdate] {
        let ready = updates.filter { $0.sequence > afterSequence }.sorted { $0.sequence < $1.sequence }
        updates.removeAll { $0.sequence <= (ready.last?.sequence ?? afterSequence) }
        return ready
    }
}

private actor PromptCompletion {
    private var outcome: ACPDispatcher.PromptWaitOutcome?

    func set(_ outcome: ACPDispatcher.PromptWaitOutcome) {
        self.outcome = outcome
    }

    func value() -> ACPDispatcher.PromptWaitOutcome? { outcome }
}
