// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticProtocol

/// The actor-isolated source of truth for a node's local identity graph.
///
/// Configuration is copied into the registry at launch. Runtime-created state
/// lives only here, so it can never be written back to the manifest.
public actor NodeRegistry {
    public enum WorkspaceEffectiveStatus: String, Codable, Sendable, Equatable {
        case available
        case unavailable
        case unsupported
    }

    public enum Provenance: String, Sendable, Equatable {
        case configured
        case runtime
    }

    public struct TimelineRecord: Sendable, Equatable {
        public let timeline: RuntimeInstanceTimeline
        public let operatorID: UUID?
        public let provenance: Provenance

        public var id: UUID { timeline.id }
    }

    public struct WorkspaceAttachmentTarget: Sendable, Equatable {
        public let timelineID: UUID
        public let runtimeInstanceID: UUID

        public init(timelineID: UUID, runtimeInstanceID: UUID) {
            self.timelineID = timelineID
            self.runtimeInstanceID = runtimeInstanceID
        }
    }

    /// The authoritative input used to reconstruct one Runtime backend.
    ///
    /// The revision and the Timeline configurations are captured by the same
    /// actor turn. A reconstruction must compare the revision again before it
    /// installs its candidate so a backend cannot replace a newer registry
    /// projection.
    public struct BackendReconstructionState: Sendable, Equatable {
        public let revision: UInt64
        public let timelines: [NodeManifest.Timeline]

        public init(revision: UInt64, timelines: [NodeManifest.Timeline]) {
            self.revision = revision
            self.timelines = timelines
        }
    }

    /// An attachment whose URI differs from the URI the Node records for the
    /// same Workspace: recovered at launch, or older than a new attach.
    struct WorkspaceAttachmentConflict: Sendable, Equatable {
        enum Source: Sendable, Equatable {
            case configuration
            case recoveredAttachment
            case newAttachment
        }

        let timelineID: UUID
        let workspaceID: UUID
        let attachedURI: String
        let recordedURI: String
        let recordedBy: Source

        /// The operator-facing warning. It names no Runtime content.
        var warning: String {
            let winner = switch recordedBy {
            case .configuration: "the configured URI"
            case .recoveredAttachment: "another recovered attachment's URI"
            case .newAttachment: "the URI of a newer attachment"
            }
            // A URI can carry credentials, so the warning shows only its log form.
            return "Workspace \(workspaceID.uuidString) is attached to Timeline \(timelineID.uuidString) with URI "
                + "\(WorkspaceURILogForm.redacted(attachedURI)), which differs from \(winner) "
                + "\(WorkspaceURILogForm.redacted(recordedURI)). The Node ignores the "
                + "attachment and its tool calls fail. Detach the Workspace from the Timeline, or correct the URI."
        }
    }

    public struct WorkspaceRecord: Sendable, Equatable {
        public let id: UUID
        public let uri: String
        public let status: WorkspaceEffectiveStatus
        public let isAvailable: Bool
        public let toolIDs: [String]

        public init(id: UUID, uri: String, status: WorkspaceEffectiveStatus, toolIDs: [String]) {
            self.id = id
            self.uri = uri
            self.status = status
            self.isAvailable = status == .available
            self.toolIDs = toolIDs
        }

        /// Compatibility initializer for callers that only know a boolean
        /// health projection.
        public init(id: UUID, uri: String, isAvailable: Bool, toolIDs: [String]) {
            self.init(id: id, uri: uri, status: isAvailable ? .available : .unavailable, toolIDs: toolIDs)
        }
    }

    /// What a client's new attach did to a Workspace record that has another URI.
    enum WorkspaceRebind: Sendable, Equatable {
        case rebound
        case configuredURIWins
        case superseded
    }

    struct WorkspaceAdmissionSnapshot: Sendable, Equatable {
        let workspaceID: UUID
        let status: WorkspaceEffectiveStatus
        let revision: UInt64
        let lifecycleGeneration: UInt64
    }

    /// Whether two URIs have the same bytes. Swift string equality calls a
    /// precomposed and a decomposed spelling equal, and on Linux they name two folders.
    static func isSameURI(_ lhs: String, _ rhs: String) -> Bool { lhs.utf8.elementsEqual(rhs.utf8) }

    private let nodeID: UUID
    private let runtimeInstanceIDs: Set<UUID>
    private let configuredRuntimeInstanceIDs: [UUID]
    private let configuredWorkspaceIDs: [UUID]
    private var timelines: [UUID: TimelineRecord]
    private var workspaces: [UUID: WorkspaceRecord]
    private var workspaceAdmissionRevisions: [UUID: UInt64]
    private var attachmentIntents: [UUID: [NodeManifest.WorkspaceAttachment]]
    private var timelineMetadata: [UUID: (kind: String, flags: Set<String>, project: Project?)]
    private var backendRevisions: [UUID: UInt64]
    private var backendLeases: [UUID: UUID]
    private let timelineJournals: TimelineJournalStore?
    private var timelineMutationLocks: Set<UUID> = []
    private var timelineMutationWaiters: [UUID: [CheckedContinuation<Void, Never>]] = [:]
    private var lifecycleGeneration: UInt64 = 0
    private var attachmentConflicts: [WorkspaceAttachmentConflict] = []
    /// The Workspaces whose URI the configuration gave at launch.
    private let configuredURIWorkspaceIDs: Set<UUID>

    public init(
        plan: NodeLaunchPlan,
        operatedTimelines: [RuntimeInstanceTimeline],
        backendLeases: [UUID: UUID] = [:],
        timelineJournals: TimelineJournalStore? = nil,
        timelineJournalProjections: [UUID: TimelineJournalTimelineProjection] = [:]
    ) throws {
        nodeID = plan.nodeID
        configuredRuntimeInstanceIDs = plan.runtimeInstances.map(\.id)
        runtimeInstanceIDs = Set(configuredRuntimeInstanceIDs)
        configuredWorkspaceIDs = plan.workspaces.map(\.id)
        timelines = [:]
        workspaces = [:]
        workspaceAdmissionRevisions = [:]
        timelineMetadata = [:]
        backendRevisions = [:]
        self.backendLeases = backendLeases
        self.timelineJournals = timelineJournals
        var intents: [UUID: [NodeManifest.WorkspaceAttachment]] = [:]
        for timeline in plan.timelines {
            intents[timeline.id] = timeline.attachments
            timelineMetadata[timeline.id] = (timeline.kind, timeline.flags, timeline.project)
            if let runtimeInstanceID = timeline.runtimeInstanceID {
                backendRevisions[runtimeInstanceID] = 0
            }
        }
        attachmentIntents = intents

        var projected: [UUID: RuntimeInstanceTimeline] = [:]
        for timeline in operatedTimelines {
            guard projected.updateValue(timeline, forKey: timeline.id) == nil else {
                throw NodeRuntimeError.missingTimeline(timeline.id)
            }
        }

        // Restore Runtime-created Timeline projections from the owning Node's
        // journal. Backend-private persistence is not needed to recover their
        // Gnostic identity or attachment intent.
        for (timelineID, projection) in timelineJournalProjections where projected[timelineID] == nil {
            guard let runtimeInstanceID = projection.runtimeInstanceID,
                  runtimeInstanceIDs.contains(runtimeInstanceID) else { continue }
            let attachments = try projection.attachments.map(Self.manifestAttachment(from:))
            attachmentIntents[timelineID] = attachments
            projected[timelineID] = RuntimeInstanceTimeline(
                id: timelineID,
                title: projection.title,
                attachedWorkspaceIDs: attachments.map(\.workspaceID),
                runtimeInstanceID: runtimeInstanceID,
                isArchived: false,
                isPrivate: false,
                createdAt: projection.createdAt,
                updatedAt: projection.updatedAt
            )
        }
        let configuredOperatedIDs = Set(plan.timelines.filter { $0.runtimeInstanceID != nil }.map(\.id))
        guard configuredOperatedIDs.isSubset(of: Set(projected.keys)) else {
            let missing = configuredOperatedIDs.subtracting(projected.keys).first!
            throw NodeRuntimeError.missingTimeline(missing)
        }
        for configuration in plan.timelines {
            let timeline: RuntimeInstanceTimeline
            if let operatorID = configuration.runtimeInstanceID {
                guard runtimeInstanceIDs.contains(operatorID), let value = projected[configuration.id] else {
                    throw NodeRuntimeError.missingTimeline(configuration.id)
                }
                guard value.runtimeInstanceID == operatorID else {
                    throw NodeRuntimeError.unknownRuntimeInstance(value.runtimeInstanceID ?? operatorID)
                }
                let journalState = timelineJournalProjections[configuration.id]
                if let recordedRuntimeID = journalState?.runtimeInstanceID, recordedRuntimeID != operatorID {
                    throw NodeRuntimeError.unknownRuntimeInstance(recordedRuntimeID)
                }
                let attachments = try journalState?.attachments.map(Self.manifestAttachment(from:))
                    ?? configuration.attachments
                attachmentIntents[configuration.id] = attachments
                timeline = .init(
                    id: value.id,
                    title: journalState?.title ?? value.title,
                    attachedWorkspaceIDs: attachments.map(\.workspaceID),
                    runtimeInstanceID: value.runtimeInstanceID,
                    isArchived: value.isArchived,
                    isPrivate: value.isPrivate,
                    createdAt: journalState?.createdAt ?? value.createdAt,
                    updatedAt: journalState?.updatedAt ?? value.updatedAt
                )
            } else {
                let journalState = timelineJournalProjections[configuration.id]
                let attachments = try journalState?.attachments.map(Self.manifestAttachment(from:))
                    ?? configuration.attachments
                let now = Date()
                attachmentIntents[configuration.id] = attachments
                timeline = .init(
                    id: configuration.id,
                    title: journalState?.title ?? configuration.title,
                    attachedWorkspaceIDs: attachments.map(\.workspaceID),
                    runtimeInstanceID: nil,
                    isArchived: false,
                    isPrivate: false,
                    createdAt: journalState?.createdAt ?? now,
                    updatedAt: journalState?.updatedAt ?? now
                )
            }
            timelines[configuration.id] = .init(timeline: timeline, operatorID: configuration.runtimeInstanceID, provenance: .configured)
        }

        // Adopt Timelines a durable backend persisted but the launch plan does
        // not list: a runtime Timeline created before a restart. Adoption makes
        // it routable again without rewriting the plan.
        for (id, value) in projected where !configuredOperatedIDs.contains(id) {
            guard let operatorID = value.runtimeInstanceID, runtimeInstanceIDs.contains(operatorID) else {
                throw NodeRuntimeError.unknownRuntimeInstance(value.runtimeInstanceID ?? id)
            }
            let journalState = timelineJournalProjections[id]
            if let recordedRuntimeID = journalState?.runtimeInstanceID, recordedRuntimeID != operatorID {
                throw NodeRuntimeError.unknownRuntimeInstance(recordedRuntimeID)
            }
            let attachments = try journalState?.attachments.map(Self.manifestAttachment(from:)) ?? []
            attachmentIntents[id] = attachments
            timelines[id] = .init(
                timeline: .init(
                    id: value.id,
                    title: journalState?.title ?? value.title,
                    attachedWorkspaceIDs: attachments.map(\.workspaceID),
                    runtimeInstanceID: value.runtimeInstanceID,
                    isArchived: value.isArchived,
                    isPrivate: value.isPrivate,
                    createdAt: journalState?.createdAt ?? value.createdAt,
                    updatedAt: journalState?.updatedAt ?? value.updatedAt
                ),
                operatorID: operatorID,
                provenance: .runtime
            )
            timelineMetadata[id] = ("timeline", [NodeManifest.Timeline.createdByClientFlag], nil)
            backendRevisions[operatorID] = backendRevisions[operatorID] ?? 0
        }

        for workspace in plan.workspaces {
            workspaces[workspace.id] = .init(id: workspace.id, uri: workspace.uri, status: .available, toolIDs: [])
        }

        // Manifest attachments are configuration. Two of them that name one
        // Workspace with different URIs are an error the operator fixes in the
        // manifest, so they fail startup.
        var configuredURIs = Dictionary(uniqueKeysWithValues: plan.workspaces.map { ($0.id, $0.uri) })
        for timeline in plan.timelines {
            for attachment in timeline.attachments where attachment.scope == .network {
                guard let uri = attachment.uri else { continue }
                // A manifest attachment the journal later detached configures
                // nothing, so it cannot conflict with anything either. Decide
                // that before comparing, so the order of the Timelines in the
                // manifest does not matter.
                guard attachmentIntents[timeline.id]?.contains(attachment) == true else { continue }
                if let existing = configuredURIs[attachment.workspaceID], !Self.isSameURI(existing, uri) {
                    throw NodeRuntimeError.invalidWorkspaceURI(attachment.workspaceID)
                }
                configuredURIs[attachment.workspaceID] = uri
            }
        }

        // Seed one unresolved record for each network attachment the Node now
        // holds: manifest attachments, and attachments rebuilt from the journal
        // for Timelines a Runtime created or a client attached after launch.
        // Resolution fetches their tool pages once the owning Node is
        // discoverable. A detached Workspace has no intent and gets no record.
        //
        // A recovered attachment is stored data, not configuration, so one that
        // names a different URI than the Workspace's record must not stop the
        // Node: the operator needs a running Node to detach it. The configured
        // URI wins. Between recovered attachments the first one wins, in
        // Timeline UUID order, then attachment order. The loser keeps its
        // intent so a detach can remove it, but it never resolves.
        configuredURIWorkspaceIDs = Set(configuredURIs.keys)
        var recordedURIs = configuredURIs
        for (timelineID, intents) in attachmentIntents.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
            for attachment in intents where attachment.scope == .network {
                guard let uri = attachment.uri else { continue }
                if let recorded = recordedURIs[attachment.workspaceID], !Self.isSameURI(recorded, uri) {
                    attachmentConflicts.append(.init(
                        timelineID: timelineID,
                        workspaceID: attachment.workspaceID,
                        attachedURI: uri,
                        recordedURI: recorded,
                        recordedBy: configuredURIs[attachment.workspaceID] == nil ? .recoveredAttachment : .configuration
                    ))
                    continue
                }
                recordedURIs[attachment.workspaceID] = uri
                if let existing = workspaces[attachment.workspaceID], existing.status != .available { continue }
                workspaces[attachment.workspaceID] = .init(id: attachment.workspaceID, uri: uri, status: .unavailable, toolIDs: [])
            }
        }
    }

    public func snapshot() -> NodeRuntimeSnapshot {
        let records = sortedTimelineRecords()
        return .init(nodeID: nodeID, runtimeInstanceIDs: configuredRuntimeInstanceIDs, timelineIDs: records.map(\.id), operatedTimelineIDs: records.compactMap { $0.operatorID == nil ? nil : $0.id }, workspaceIDs: configuredWorkspaceIDs + workspaces.values.filter { !configuredWorkspaceIDs.contains($0.id) }.map(\.id).sorted { $0.uuidString < $1.uuidString })
    }

    public func listTimelines() -> [RuntimeInstanceTimeline] { sortedTimelineRecords().map(\.timeline) }
    func diagnosticsTimelines(runtimeID: UUID? = nil, privateTimelineID: UUID? = nil) -> [DiagnosticsTimelineSummary] {
        sortedTimelineRecords().compactMap { record in
            if let runtimeID, record.id != privateTimelineID, record.timeline.runtimeInstanceID != runtimeID {
                return nil
            }
            return DiagnosticsTimelineSummary(id: record.id, title: record.timeline.title, runtimeInstanceID: record.operatorID)
        }
    }

    public func timeline(id: UUID) -> TimelineRecord? { timelines[id] }

    /// A Timeline and the Workspaces that its status may name. A backend's
    /// projection can name a Workspace whose attach is not committed, so only a
    /// committed attachment intent counts.
    func timelineForStatus(id: UUID) -> (timeline: RuntimeInstanceTimeline, attachedWorkspaceIDs: [UUID])? {
        guard let timeline = timelines[id]?.timeline else { return nil }
        let committed = Set(attachmentIntents[id, default: []].map(\.workspaceID))
        return (timeline, timeline.attachedWorkspaceIDs.filter { committed.contains($0) })
    }

    public func discoverableTimelineIDs() -> [UUID] { sortedTimelineRecords().map(\.id) }
    public func operatorID(forTimeline id: UUID) -> UUID? { timelines[id]?.operatorID }

    public func requireOperatingRuntimeInstance(for timelineID: UUID) throws -> UUID {
        guard let record = timelines[timelineID] else { throw NodeRuntimeError.missingTimeline(timelineID) }
        guard let operatorID = record.operatorID else { throw NodeRuntimeError.noOperatingRuntimeInstance(timelineID) }
        return operatorID
    }

    /// Replaces the lease accepted by canonical mutation methods. Updating the
    /// lease and checking it both happen on this actor, closing the suspension
    /// window between a service-side backend check and a registry write.
    func setLifecycleGeneration(_ generation: UInt64) {
        lifecycleGeneration = max(lifecycleGeneration, generation)
    }

    /// Replaces the lease accepted by canonical mutation methods.
    ///
    /// This overload preserves the public registry seam. Runtime lifecycle
    /// code uses the generation-aware overload below when publishing a
    /// reconstructed backend.
    public func activateBackendLease(_ lease: UUID, for runtimeInstanceID: UUID) {
        backendLeases[runtimeInstanceID] = lease
    }

    func fenceBackendLeases(at generation: UInt64) {
        lifecycleGeneration = max(lifecycleGeneration, generation)
        backendLeases.removeAll()
    }

    @discardableResult
    func activateBackendLease(_ lease: UUID, for runtimeInstanceID: UUID, generation: UInt64) -> Bool {
        guard lifecycleGeneration == generation else { return false }
        backendLeases[runtimeInstanceID] = lease
        return true
    }

    @discardableResult
    func resolveLazyWorkspace(
        id: UUID,
        uri: String,
        toolIDs: [String],
        generation: UInt64
    ) throws -> Bool {
        guard lifecycleGeneration == generation else { throw NodeRuntimeError.notRunning }
        return try resolveLazyWorkspace(id: id, uri: uri, toolIDs: toolIDs)
    }

    public func invalidateBackendLease(for runtimeInstanceID: UUID) {
        backendLeases.removeValue(forKey: runtimeInstanceID)
    }

    public func registerRuntimeTimeline(
        _ timeline: RuntimeInstanceTimeline,
        runtimeInstanceID: UUID,
        backendLease: UUID? = nil,
        project: Project? = nil
    ) async throws -> TimelineRecord {
        try requireBackendLease(backendLease, for: runtimeInstanceID)
        guard runtimeInstanceIDs.contains(runtimeInstanceID) else { throw NodeRuntimeError.unknownRuntimeInstance(runtimeInstanceID) }
        await acquireTimelineMutation(timeline.id)
        defer { releaseTimelineMutation(timeline.id) }
        try requireBackendLease(backendLease, for: runtimeInstanceID)
        guard timelines[timeline.id] == nil else { throw NodeRuntimeError.missingTimeline(timeline.id) }
        guard timeline.runtimeInstanceID == runtimeInstanceID else { throw NodeRuntimeError.unknownRuntimeInstance(timeline.runtimeInstanceID ?? runtimeInstanceID) }
        // The Project comes first: without the creation event there is no
        // Timeline, so an interrupted create cannot leave one in scratch.
        // Scratch is the default and needs no record. Replaying one would drop
        // a Session that an attach opened during the create.
        var events: [TimelineJournalPayload] = []
        if let project, project.kind == .local { events.append(.projectChanged(project: project)) }
        events.append(.timelineCreated(title: timeline.title, runtimeInstanceID: runtimeInstanceID, attachments: []))
        try await appendJournalEvents(timelineID: timeline.id, payloads: events)
        let record = TimelineRecord(timeline: timeline, operatorID: runtimeInstanceID, provenance: .runtime)
        timelines[timeline.id] = record
        attachmentIntents[timeline.id] = []
        // With a journal, the journal is the record of the current Project.
        timelineMetadata[timeline.id] = (
            "timeline", [NodeManifest.Timeline.createdByClientFlag], timelineJournals == nil ? project : nil
        )
        bumpRevision(for: runtimeInstanceID)
        return record
    }

    func registerRuntimeTimeline(
        _ timeline: RuntimeInstanceTimeline,
        runtimeInstanceID: UUID,
        backendLease: UUID?,
        generation: UInt64,
        project: Project? = nil
    ) async throws -> TimelineRecord {
        guard lifecycleGeneration == generation else { throw NodeRuntimeError.notRunning }
        return try await registerRuntimeTimeline(
            timeline, runtimeInstanceID: runtimeInstanceID, backendLease: backendLease, project: project
        )
    }

    /// Atomically verifies backend ownership and commits one Timeline plus its
    /// optional attachment-intent mutation. A retired backend can therefore
    /// never write canonical state after its lease changes.
    public func commitBackendTimeline(
        _ timeline: RuntimeInstanceTimeline,
        runtimeInstanceID: UUID,
        backendLease: UUID?,
        upserting attachment: NodeManifest.WorkspaceAttachment? = nil,
        removingWorkspaceID: UUID? = nil
    ) async throws -> TimelineRecord {
        try requireBackendLease(backendLease, for: runtimeInstanceID)
        await acquireTimelineMutation(timeline.id)
        defer { releaseTimelineMutation(timeline.id) }
        try requireBackendLease(backendLease, for: runtimeInstanceID)
        guard let current = timelines[timeline.id] else { throw NodeRuntimeError.missingTimeline(timeline.id) }
        guard current.operatorID == runtimeInstanceID,
              timeline.runtimeInstanceID == runtimeInstanceID else {
            throw NodeRuntimeError.noOperatingRuntimeInstance(timeline.id)
        }
        var events: [TimelineJournalPayload] = []
        if current.timeline.title != timeline.title {
            events.append(.timelineRenamed(title: timeline.title))
        }
        if let attachment {
            events.append(.workspaceAttached(
                workspaceID: attachment.workspaceID,
                uri: attachment.uri ?? "",
                scope: attachment.scope
            ))
        }
        if let removingWorkspaceID {
            events.append(.workspaceDetached(workspaceID: removingWorkspaceID))
        }
        try await appendJournalEvents(timelineID: timeline.id, payloads: events)
        let record = TimelineRecord(timeline: timeline, operatorID: runtimeInstanceID, provenance: current.provenance)
        timelines[timeline.id] = record
        if let attachment {
            var intents = attachmentIntents[timeline.id] ?? []
            intents.removeAll { $0.workspaceID == attachment.workspaceID }
            intents.append(attachment)
            attachmentIntents[timeline.id] = intents
            attachmentConflicts.removeAll { $0.timelineID == timeline.id && $0.workspaceID == attachment.workspaceID }
        }
        if let removingWorkspaceID {
            attachmentIntents[timeline.id, default: []].removeAll { $0.workspaceID == removingWorkspaceID }
            attachmentConflicts.removeAll { $0.timelineID == timeline.id && $0.workspaceID == removingWorkspaceID }
        }
        bumpRevision(for: runtimeInstanceID)
        return record
    }

    func commitBackendTimeline(
        _ timeline: RuntimeInstanceTimeline,
        runtimeInstanceID: UUID,
        backendLease: UUID?,
        generation: UInt64,
        upserting attachment: NodeManifest.WorkspaceAttachment? = nil,
        removingWorkspaceID: UUID? = nil
    ) async throws -> TimelineRecord {
        guard lifecycleGeneration == generation else { throw NodeRuntimeError.notRunning }
        return try await commitBackendTimeline(
            timeline,
            runtimeInstanceID: runtimeInstanceID,
            backendLease: backendLease,
            upserting: attachment,
            removingWorkspaceID: removingWorkspaceID
        )
    }

    /// Commits a Timeline replacement and emits its required projection as one
    /// actor-isolated transition. A projection failure restores the prior
    /// authoritative record before the error escapes. Internal because no
    /// runtime path uses it; it exists so the projection-rollback contract can
    /// be characterized without a live backend lease.
    func replaceTimeline(
        _ timeline: RuntimeInstanceTimeline,
        projecting: @MainActor @Sendable (TimelineRecord) throws -> Void
    ) async throws -> TimelineRecord {
        await acquireTimelineMutation(timeline.id)
        defer { releaseTimelineMutation(timeline.id) }
        guard let previous = timelines[timeline.id] else { throw NodeRuntimeError.missingTimeline(timeline.id) }
        guard timeline.runtimeInstanceID == previous.operatorID else { throw NodeRuntimeError.noOperatingRuntimeInstance(timeline.id) }
        if previous.timeline.title != timeline.title {
            try await appendJournalEvents(timelineID: timeline.id, payloads: [.timelineRenamed(title: timeline.title)])
        }
        let record = TimelineRecord(timeline: timeline, operatorID: previous.operatorID, provenance: previous.provenance)
        timelines[timeline.id] = record
        do {
            try await projecting(record)
            if let runtimeInstanceID = previous.operatorID { bumpRevision(for: runtimeInstanceID) }
            return record
        } catch {
            if timelines[timeline.id] == record { timelines[timeline.id] = previous }
            throw error
        }
    }

    public func workspace(id: UUID) -> WorkspaceRecord? { workspaces[id] }
    public func effectiveWorkspaceStatus(id: UUID) -> WorkspaceEffectiveStatus? { workspaces[id]?.status }

    func workspaceAdmissionSnapshot(id: UUID) -> WorkspaceAdmissionSnapshot? {
        guard let workspace = workspaces[id] else { return nil }
        return WorkspaceAdmissionSnapshot(
            workspaceID: id,
            status: workspace.status,
            revision: workspaceAdmissionRevisions[id, default: 0],
            lifecycleGeneration: lifecycleGeneration
        )
    }

    func isCurrent(_ snapshot: WorkspaceAdmissionSnapshot) -> Bool {
        guard let workspace = workspaces[snapshot.workspaceID] else { return false }
        return workspace.status == snapshot.status
            && workspaceAdmissionRevisions[snapshot.workspaceID, default: 0] == snapshot.revision
            && lifecycleGeneration == snapshot.lifecycleGeneration
    }

    func admitsWorkspaceInvocation(
        id: UUID,
        authorizeOwnerAndAttachment: @MainActor @Sendable () async -> WorkspaceCallAdmission
    ) async -> WorkspaceCallAdmission {
        guard let snapshot = workspaceAdmissionSnapshot(id: id), snapshot.status == .available else {
            return .notAttached
        }
        let admission = await authorizeOwnerAndAttachment()
        guard admission == .admitted else { return admission }
        return isCurrent(snapshot) ? .admitted : .notAttached
    }

    func authorizesLocalWorkspaceCall(sourceID: String?, expectedSourceID: UUID, workspaceID: UUID, timelineID: UUID) -> Bool {
        guard let sourceID, UUID(uuidString: sourceID) == expectedSourceID,
              timelines[timelineID] != nil else { return false }
        return attachmentIntents[timelineID, default: []].contains { $0.workspaceID == workspaceID }
    }

    /// Returns the authoritative attachment intent. Runtime health changes
    /// never remove this relationship; explicit attach/detach mutations do.
    public func attachmentIntent(for timelineID: UUID) -> [NodeManifest.WorkspaceAttachment] {
        guard timelines[timelineID] != nil else { return [] }
        return attachmentIntents[timelineID] ?? []
    }

    /// Adds or replaces one Workspace attachment intent after a backend has
    /// accepted the corresponding operation.
    public func upsertAttachmentIntent(_ attachment: NodeManifest.WorkspaceAttachment, for timelineID: UUID) async throws {
        await acquireTimelineMutation(timelineID)
        defer { releaseTimelineMutation(timelineID) }
        guard timelines[timelineID] != nil else { return }
        try await appendJournalEvents(timelineID: timelineID, payloads: [
            .workspaceAttached(
                workspaceID: attachment.workspaceID,
                uri: attachment.uri ?? "",
                scope: attachment.scope
            )
        ])
        var intents = attachmentIntents[timelineID] ?? []
        intents.removeAll { $0.workspaceID == attachment.workspaceID }
        intents.append(attachment)
        attachmentIntents[timelineID] = intents
        attachmentConflicts.removeAll { $0.timelineID == timelineID && $0.workspaceID == attachment.workspaceID }
        if let runtimeInstanceID = timelines[timelineID]?.operatorID { bumpRevision(for: runtimeInstanceID) }
    }

    /// Removes one Workspace attachment intent after a backend has accepted a
    /// detach operation.
    public func removeAttachmentIntent(workspaceID: UUID, from timelineID: UUID) async throws {
        await acquireTimelineMutation(timelineID)
        defer { releaseTimelineMutation(timelineID) }
        guard timelines[timelineID] != nil else { return }
        guard attachmentIntents[timelineID]?.contains(where: { $0.workspaceID == workspaceID }) == true else { return }
        try await appendJournalEvents(timelineID: timelineID, payloads: [.workspaceDetached(workspaceID: workspaceID)])
        attachmentIntents[timelineID, default: []].removeAll { $0.workspaceID == workspaceID }
        attachmentConflicts.removeAll { $0.timelineID == timelineID && $0.workspaceID == workspaceID }
        if let runtimeInstanceID = timelines[timelineID]?.operatorID { bumpRevision(for: runtimeInstanceID) }
    }

    /// Captures the current Gnostic-owned Timeline state and attachment intent
    /// for one Runtime instance atomically. Runtime-created Timelines and explicit
    /// post-launch attachment mutations are therefore included in a backend's
    /// next reconstruction.
    public func backendReconstructionState(for runtimeInstanceID: UUID) -> BackendReconstructionState {
        let configurations = timelines.values
            .filter { $0.operatorID == runtimeInstanceID }
            .map { record in
                let metadata = timelineMetadata[record.id] ?? ("timeline", [], nil)
                return NodeManifest.Timeline(
                    id: record.id,
                    title: record.timeline.title,
                    kind: metadata.kind,
                    runtimeInstanceID: runtimeInstanceID,
                    flags: metadata.flags,
                    attachments: attachmentIntents[record.id] ?? [],
                    project: metadata.project
                )
            }
            .sorted { $0.id.uuidString < $1.id.uuidString }
        return .init(revision: backendRevisions[runtimeInstanceID] ?? 0, timelines: configurations)
    }

    /// Returns only the current revision for callers that already captured a
    /// reconstruction state and need a cheap staleness check.
    public func backendRevision(for runtimeInstanceID: UUID) -> UInt64 {
        backendRevisions[runtimeInstanceID] ?? 0
    }

    /// Returns the current runtime targets for a network Workspace intent.
    /// This includes process-only Timelines and excludes stale launch-plan
    /// relationships that were explicitly detached after startup.
    public func attachmentTargets(for workspaceID: UUID) -> [WorkspaceAttachmentTarget] {
        timelines.values.compactMap { record in
            guard let runtimeInstanceID = record.operatorID,
                  !hasAttachmentConflict(timelineID: record.id, workspaceID: workspaceID),
                  attachmentIntents[record.id]?.contains(where: {
                      $0.workspaceID == workspaceID && $0.scope == .network
                  }) == true else { return nil }
            return WorkspaceAttachmentTarget(timelineID: record.id, runtimeInstanceID: runtimeInstanceID)
        }
        .sorted {
            ($0.timelineID.uuidString, $0.runtimeInstanceID.uuidString)
                < ($1.timelineID.uuidString, $1.runtimeInstanceID.uuidString)
        }
    }

    /// The attachments that conflict with the Node's Workspace records.
    func recoveredAttachmentConflicts() -> [WorkspaceAttachmentConflict] { attachmentConflicts }

    func attachmentConflict(timelineID: UUID, workspaceID: UUID) -> WorkspaceAttachmentConflict? {
        attachmentConflicts.first { $0.timelineID == timelineID && $0.workspaceID == workspaceID }
    }

    func hasAttachmentConflict(timelineID: UUID, workspaceID: UUID) -> Bool {
        attachmentConflict(timelineID: timelineID, workspaceID: workspaceID) != nil
    }

    public func unresolvedWorkspaceIDs() -> [UUID] {
        workspaces.values.filter { !$0.isAvailable }.map(\.id).sorted { $0.uuidString < $1.uuidString }
    }

    /// Resolves a configured lazy reference only when its URI matches, or
    /// records an unambiguous dynamically discovered Workspace.
    @discardableResult
    public func resolveLazyWorkspace(id: UUID, uri: String, toolIDs: [String]) throws -> Bool {
        guard let current = workspaces[id] else {
            workspaces[id] = .init(id: id, uri: uri, status: .available, toolIDs: toolIDs.sorted())
            advanceWorkspaceAdmissionRevision(id)
            return true
        }
        guard Self.isSameURI(current.uri, uri) else { return false }
        workspaces[id] = .init(id: id, uri: current.uri, status: .available, toolIDs: toolIDs.sorted())
        advanceWorkspaceAdmissionRevision(id)
        return true
    }

    func hasConfiguredURI(workspaceID: UUID) -> Bool { configuredURIWorkspaceIDs.contains(workspaceID) }

    /// Replaces the recorded URI of a Workspace for a client's new attach,
    /// unless the configuration gave that URI. Each Timeline that holds another
    /// URI gets an attachment conflict. Nothing is journaled: a restart builds
    /// the record and the conflicts again from the attachments.
    func rebindWorkspace(id: UUID, uri: String, toolIDs: [String], generation: UInt64) -> WorkspaceRebind {
        guard lifecycleGeneration == generation else { return .superseded }
        guard !configuredURIWorkspaceIDs.contains(id) else { return .configuredURIWins }
        workspaces[id] = .init(id: id, uri: uri, status: .available, toolIDs: toolIDs.sorted())
        advanceWorkspaceAdmissionRevision(id)
        attachmentConflicts.removeAll { $0.workspaceID == id }
        for (timelineID, intents) in attachmentIntents {
            for attachment in intents where attachment.workspaceID == id && attachment.scope == .network {
                guard let attached = attachment.uri, !Self.isSameURI(attached, uri) else { continue }
                attachmentConflicts.append(.init(
                    timelineID: timelineID, workspaceID: id,
                    attachedURI: attached, recordedURI: uri, recordedBy: .newAttachment
                ))
            }
        }
        return .rebound
    }

    /// Updates effective runtime status while retaining the record and its
    /// Timeline attachment intent.
    @discardableResult
    public func setWorkspaceStatus(id: UUID, status: WorkspaceEffectiveStatus) -> Bool {
        guard let current = workspaces[id] else { return false }
        workspaces[id] = .init(id: id, uri: current.uri, status: status, toolIDs: current.toolIDs)
        advanceWorkspaceAdmissionRevision(id)
        return true
    }

    @discardableResult
    func setWorkspaceStatus(
        id: UUID,
        status: WorkspaceEffectiveStatus,
        generation: UInt64
    ) -> Bool {
        guard lifecycleGeneration == generation else { return false }
        _ = setWorkspaceStatus(id: id, status: status)
        return true
    }

    private func sortedTimelineRecords() -> [TimelineRecord] {
        timelines.values.sorted { $0.id.uuidString < $1.id.uuidString }
    }

    private func advanceWorkspaceAdmissionRevision(_ id: UUID) {
        workspaceAdmissionRevisions[id, default: 0] &+= 1
    }

    private func appendJournalEvents(timelineID: UUID, payloads: [TimelineJournalPayload]) async throws {
        guard !payloads.isEmpty, let timelineJournals else { return }
        let journal = try await timelineJournals.journal(for: timelineID)
        for payload in payloads {
            try await journal.append(payload)
        }
    }

    private func acquireTimelineMutation(_ timelineID: UUID) async {
        guard timelineMutationLocks.contains(timelineID) else {
            timelineMutationLocks.insert(timelineID)
            return
        }
        await withCheckedContinuation { continuation in
            timelineMutationWaiters[timelineID, default: []].append(continuation)
        }
    }

    private func releaseTimelineMutation(_ timelineID: UUID) {
        if var waiters = timelineMutationWaiters[timelineID], !waiters.isEmpty {
            let next = waiters.removeFirst()
            if waiters.isEmpty {
                timelineMutationWaiters.removeValue(forKey: timelineID)
            } else {
                timelineMutationWaiters[timelineID] = waiters
            }
            next.resume()
        } else {
            timelineMutationLocks.remove(timelineID)
        }
    }

    private static func manifestAttachment(
        from attachment: TimelineJournalWorkspaceAttachment
    ) throws -> NodeManifest.WorkspaceAttachment {
        if attachment.scope == .network {
            guard let uri = attachment.uri, !uri.isEmpty else {
                throw NodeRuntimeError.invalidWorkspaceURI(attachment.workspaceID)
            }
            return .network(attachment.workspaceID, uri: uri)
        }
        return .local(attachment.workspaceID)
    }

    private func bumpRevision(for runtimeInstanceID: UUID) {
        backendRevisions[runtimeInstanceID, default: 0] &+= 1
    }

    private func requireBackendLease(_ lease: UUID?, for runtimeInstanceID: UUID) throws {
        guard let lease else { return }
        guard backendLeases[runtimeInstanceID] == lease else { throw NodeRuntimeError.notRunning }
    }
}
