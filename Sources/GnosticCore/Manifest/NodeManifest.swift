// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticProtocol

/// The backend-owned configuration envelope attached to one Runtime instance.
public struct RuntimeBackendConfiguration: Codable, Equatable, Sendable {
    public static let maxJSONBytes = 64 * 1024
    public static let maxNestingDepth = 8
    public static let maxEntryCount = 256

    public var kind: String
    public var schemaVersion: Int
    public var settings: [String: ManifestJSONValue]
    public var secrets: [String: ManifestJSONValue]

    public init(
        kind: String,
        schemaVersion: Int = 1,
        settings: [String: ManifestJSONValue] = [:],
        secrets: [String: ManifestJSONValue] = [:]
    ) {
        self.kind = kind
        self.schemaVersion = schemaVersion
        self.settings = settings
        self.secrets = secrets
    }

    func validate() -> Bool {
        guard !kind.isEmpty, schemaVersion >= 1 else { return false }
        guard settings.keys.allSatisfy({ !$0.isEmpty }), secrets.keys.allSatisfy({ !$0.isEmpty }) else { return false }
        guard settings.count + secrets.count <= Self.maxEntryCount else { return false }
        let values = Array(settings.values) + Array(secrets.values)
        guard values.allSatisfy({ $0.isWithinLimits(maxDepth: Self.maxNestingDepth, maxEntries: Self.maxEntryCount) }) else { return false }
        let bytes = (try? JSONEncoder().encode(self).count) ?? Int.max
        return bytes <= Self.maxJSONBytes
    }
}

/// The versioned, graph-shaped configuration persisted by Gnostic.
public struct NodeManifest: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 2
    public typealias BackendConfiguration = RuntimeBackendConfiguration

    public struct Broker: Codable, Equatable, Sendable {
        public var host: String
        public var port: Int
        public var namespace: String
        public var username: String?
        public var password: String?
        public var transport: GnosticTransport?

        public init(
            host: String, port: Int, namespace: String, username: String? = nil,
            password: String? = nil, transport: GnosticTransport? = nil
        ) {
            self.host = host; self.port = port; self.namespace = namespace
            self.username = username; self.password = password; self.transport = transport
        }

        /// Returns a copy with empty credential strings cleared to `nil`.
        ///
        /// MQTT treats a present-but-empty password as a credential on the wire,
        /// which brokers reject when no username is present. Empty values carry
        /// no authentication intent, so the canonical manifest never stores
        /// them.
        public func normalized() -> Self {
            var copy = self
            if copy.username?.isEmpty == true { copy.username = nil }
            if copy.password?.isEmpty == true { copy.password = nil }
            return copy
        }
    }

    public struct Node: Codable, Equatable, Sendable {
        public var id: UUID
        public var label: String?
        public var kind: String
        public var logLevel: String
        /// How long the Node waits for an answer to a permission request, from 1
        /// to 3,600 seconds. The default is 120 seconds.
        public var permissionTimeoutSeconds: Int?
        /// Absolute host paths that no Workspace of this Node may share. The
        /// Node refuses a Workspace that is one of them, lies inside one, or
        /// contains one.
        public var cordonedPaths: [String]?

        public init(id: UUID, kind: String = "node", logLevel: String = "info") {
            self.id = id; self.kind = kind; self.logLevel = logLevel
        }
    }

    public struct RuntimeInstance: Codable, Equatable, Sendable {
        public typealias BackendConfiguration = RuntimeBackendConfiguration
        public var id: UUID
        public var kind: String
        public var name: String
        public var description: String
        public var metadata: [String: String]
        public var backend: RuntimeBackendConfiguration
        public var defaultTimelineID: UUID

        public init(
            id: UUID,
            name: String,
            defaultTimelineID: UUID,
            kind: String = "acp-client",
            description: String = "",
            metadata: [String: String] = [:],
            backend: RuntimeBackendConfiguration? = nil
        ) {
            self.id = id; self.kind = kind; self.name = name; self.description = description
            self.metadata = metadata; self.defaultTimelineID = defaultTimelineID
            self.backend = backend ?? .init(kind: kind)
        }

        public init(id: UUID, name: String, defaultTimelineID: UUID, backend: RuntimeBackendConfiguration, kind: String? = nil, description: String = "", metadata: [String: String] = [:]) {
            self.init(id: id, name: name, defaultTimelineID: defaultTimelineID, kind: kind ?? backend.kind, description: description, metadata: metadata, backend: backend)
        }

        public var timelineID: UUID { get { defaultTimelineID } set { defaultTimelineID = newValue } }

        enum CodingKeys: String, CodingKey {
            case id, kind, name, description, metadata, backend, defaultTimelineID
            case removedTimelineID = "timelineID"
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(UUID.self, forKey: .id)
            try container.refuse(.removedTimelineID, in: "runtimeInstances[\(id.uuidString.lowercased())].", replacedBy: .defaultTimelineID)
            kind = try container.decodeIfPresent(String.self, forKey: .kind) ?? "acp-client"
            name = try container.decode(String.self, forKey: .name)
            description = try container.decodeIfPresent(String.self, forKey: .description) ?? ""
            metadata = try container.decodeIfPresent([String: String].self, forKey: .metadata) ?? [:]
            backend = try container.decode(RuntimeBackendConfiguration.self, forKey: .backend)
            defaultTimelineID = try container.decode(UUID.self, forKey: .defaultTimelineID)
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(id, forKey: .id)
            try container.encode(kind, forKey: .kind)
            try container.encode(name, forKey: .name)
            try container.encode(description, forKey: .description)
            try container.encode(metadata, forKey: .metadata)
            try container.encode(backend, forKey: .backend)
            try container.encode(defaultTimelineID, forKey: .defaultTimelineID)
        }

        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.id == rhs.id && lhs.kind == rhs.kind && lhs.name == rhs.name
                && lhs.description == rhs.description && lhs.metadata == rhs.metadata
                && lhs.backend == rhs.backend && lhs.defaultTimelineID == rhs.defaultTimelineID
        }
    }

    public enum AttachmentScope: String, Codable, Equatable, Sendable { case local, network }

    public struct WorkspaceAttachment: Codable, Equatable, Sendable {
        public typealias Scope = AttachmentScope
        public var workspaceID: UUID
        public var scope: AttachmentScope
        public var uri: String?

        public init(workspaceID: UUID, scope: AttachmentScope, uri: String? = nil) {
            self.workspaceID = workspaceID; self.scope = scope; self.uri = uri
        }
        public static func local(_ id: UUID) -> Self { .init(workspaceID: id, scope: .local) }
        public static func network(_ id: UUID, uri: String) -> Self { .init(workspaceID: id, scope: .network, uri: uri) }
    }

    public struct Timeline: Codable, Equatable, Sendable {
        public var id: UUID
        public var kind: String
        public var title: String
        public var runtimeInstanceID: UUID?
        /// Marks a Timeline a client created while the Node ran, so that a backend
        /// built from recovered state still checks its Project. Never written to
        /// a manifest.
        package static let createdByClientFlag = "gnostic.created-by-client"
        public var flags: Set<String>
        public var attachments: [WorkspaceAttachment]
        /// Where a Runtime session for this Timeline starts.
        ///
        /// A Project is separate from attached Workspaces. It supplies only the
        /// ACP session `cwd`, never a gateway tool and never a sandbox claim.
        public var project: Project?

        public init(id: UUID, title: String, kind: String = "timeline", runtimeInstanceID: UUID? = nil, flags: Set<String> = [], attachments: [WorkspaceAttachment] = [], project: Project? = nil) {
            self.id = id; self.kind = kind; self.title = title
            self.runtimeInstanceID = runtimeInstanceID
            self.flags = flags; self.attachments = attachments; self.project = project
        }
        public init(id: UUID, name: String, kind: String = "timeline", workspaceIDs: [UUID] = [], project: Project? = nil) {
            self.init(
                id: id,
                title: name,
                kind: kind,
                attachments: workspaceIDs.map(WorkspaceAttachment.local),
                project: project
            )
        }
        public var name: String { get { title } set { title = newValue } }
        public var workspaceIDs: [UUID] { get { attachments.map(\.workspaceID) } set { attachments = newValue.map(WorkspaceAttachment.local) } }

        enum CodingKeys: String, CodingKey {
            case id, kind, title, runtimeInstanceID, flags, attachments, project
            case removedRuntimeInstanceID = "operatingAscendantID"
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(UUID.self, forKey: .id)
            try container.refuse(.removedRuntimeInstanceID, in: "timelines[\(id.uuidString.lowercased())].", replacedBy: .runtimeInstanceID)
            kind = try container.decodeIfPresent(String.self, forKey: .kind) ?? "timeline"
            title = try container.decode(String.self, forKey: .title)
            runtimeInstanceID = try container.decodeIfPresent(UUID.self, forKey: .runtimeInstanceID)
            flags = try container.decodeIfPresent(Set<String>.self, forKey: .flags) ?? []
            attachments = try container.decodeIfPresent([WorkspaceAttachment].self, forKey: .attachments) ?? []
            project = try container.decodeIfPresent(Project.self, forKey: .project)
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(id, forKey: .id)
            try container.encode(kind, forKey: .kind)
            try container.encode(title, forKey: .title)
            try container.encodeIfPresent(runtimeInstanceID, forKey: .runtimeInstanceID)
            try container.encode(flags, forKey: .flags)
            try container.encode(attachments, forKey: .attachments)
            try container.encodeIfPresent(project, forKey: .project)
        }
    }

    public struct Workspace: Codable, Equatable, Sendable {
        public var id: UUID
        public var kind: String
        public var name: String
        public var uri: String
        public init(id: UUID, name: String, uri: String, kind: String = "echo") {
            self.id = id; self.kind = kind; self.name = name; self.uri = uri
        }
    }

    public var schemaVersion: Int
    public var broker: Broker
    public var node: Node
    public var runtimeInstances: [RuntimeInstance]
    public var timelines: [Timeline]
    public var workspaces: [Workspace]

    public init(schemaVersion: Int = currentSchemaVersion, broker: Broker, node: Node, runtimeInstances: [RuntimeInstance] = [], timelines: [Timeline] = [], workspaces: [Workspace] = []) {
        self.schemaVersion = schemaVersion; self.broker = broker; self.node = node
        self.runtimeInstances = runtimeInstances; self.timelines = timelines; self.workspaces = workspaces
    }

    public static func makeDefault(broker: Broker) -> Self {
        let node = UUID.makeVersion4(), runtimeInstance = UUID.makeVersion4()
        let timeline = UUID.makeVersion4()
        return .init(broker: broker, node: .init(id: node), runtimeInstances: [.init(id: runtimeInstance, name: "Default Runtime", defaultTimelineID: timeline, backend: .init(kind: "acp-client"))], timelines: [.init(id: timeline, title: "Default Timeline", runtimeInstanceID: runtimeInstance)])
    }

    public static func empty(broker: Broker) -> Self { .init(broker: broker, node: .init(id: UUID.makeVersion4())) }

    public var allIDs: [UUID] { [node.id] + runtimeInstances.map(\.id) + timelines.map(\.id) + workspaces.map(\.id) }

    public func validate() throws {
        guard schemaVersion == Self.currentSchemaVersion else { throw NodeManifestError.unsupportedSchemaVersion(schemaVersion) }
        guard broker.port >= 1, broker.port <= 65_535, !broker.host.isEmpty, !broker.namespace.isEmpty else { throw NodeManifestError.invalidBroker }
        guard node.kind == "node" else { throw NodeManifestError.invalidKind(kind: node.kind, objectID: node.id) }
        if let label = node.label, !NodeDiagnostics.isValidLabel(label) { throw NodeManifestError.invalidNodeLabel }
        if let seconds = node.permissionTimeoutSeconds, !(1...3_600).contains(seconds) { throw NodeManifestError.invalidPermissionTimeout(seconds) }
        for (index, path) in (node.cordonedPaths ?? []).enumerated() where (try? ProjectFolderPolicy.normalized(path)) == nil {
            throw NodeManifestError.invalidCordonedPath(index)
        }
        guard ["trace", "debug", "info", "warning", "error"].contains(node.logLevel) else { throw NodeManifestError.invalidNodeSettings }
        var ids = Set<UUID>(); for id in allIDs { guard id.isVersion4 && id.isRFC4122Variant else { throw NodeManifestError.invalidUUID(id) }; guard ids.insert(id).inserted else { throw NodeManifestError.duplicateID(id) } }
        for runtimeInstance in runtimeInstances {
            guard !runtimeInstance.kind.isEmpty, !runtimeInstance.name.isEmpty else { throw NodeManifestError.invalidKind(kind: runtimeInstance.kind, objectID: runtimeInstance.id) }
            guard runtimeInstance.backend.validate() else { throw NodeManifestError.invalidBackend(runtimeInstance.id) }
            guard let timeline = timelines.first(where: { $0.id == runtimeInstance.defaultTimelineID }) else { throw NodeManifestError.missingReference(from: runtimeInstance.id, to: runtimeInstance.defaultTimelineID) }
            guard timeline.runtimeInstanceID == runtimeInstance.id else { throw NodeManifestError.invalidDefaultTimeline(runtimeInstance.id, timeline.id) }
        }
        for timeline in timelines {
            guard timeline.kind == "timeline", !timeline.title.isEmpty else { throw NodeManifestError.invalidKind(kind: timeline.kind, objectID: timeline.id) }
            if let project = timeline.project {
                do { try project.validate() } catch { throw NodeManifestError.invalidProject(timeline.id) }
            }
            if let operatorID = timeline.runtimeInstanceID, !runtimeInstances.contains(where: { $0.id == operatorID }) { throw NodeManifestError.missingReference(from: timeline.id, to: operatorID) }
            var attachmentIDs = Set<UUID>(); for attachment in timeline.attachments {
                guard attachment.workspaceID.isVersion4 && attachment.workspaceID.isRFC4122Variant else { throw NodeManifestError.invalidUUID(attachment.workspaceID) }
                guard attachmentIDs.insert(attachment.workspaceID).inserted else { throw NodeManifestError.duplicateAttachment(timeline.id, attachment.workspaceID) }
                switch attachment.scope {
                case .local:
                    guard workspaces.contains(where: { $0.id == attachment.workspaceID }), attachment.uri == nil else { throw NodeManifestError.invalidAttachment(timeline.id) }
                case .network:
                    guard let uri = attachment.uri, !uri.isEmpty else { throw NodeManifestError.invalidAttachment(timeline.id) }
                    guard !allIDs.contains(attachment.workspaceID) else { throw NodeManifestError.duplicateID(attachment.workspaceID) }
                }
            }
        }
        for workspace in workspaces where workspace.kind.isEmpty || workspace.name.isEmpty || workspace.uri.isEmpty { throw NodeManifestError.invalidKind(kind: workspace.kind, objectID: workspace.id) }
    }

    public func validate(against original: Self) throws {
        try validate(); let current = identityMap
        for (id, kind) in original.identityMap where current[id] != nil && current[id] != kind { throw NodeManifestError.immutableIdentity(id) }
    }

    /// Returns a copy with empty broker credential strings cleared.
    ///
    /// The store writes this form so the persisted manifest never records `""`
    /// where no credential was intended.
    public func normalized() -> Self {
        var copy = self
        copy.broker = copy.broker.normalized()
        return copy
    }

    /// Verifies that the selected transport can use the broker credentials.
    ///
    /// Zenoh uses none, so any credential is rejected instead of ignored.
    /// MQTT 3.1.1 §3.1.2.9 forbids the password flag when the username flag is
    /// clear, so a password without a username is rejected before a transport
    /// connects.
    public func validateBrokerCredentials() throws {
        let broker = broker.normalized()
        if broker.transport == .zenoh {
            guard broker.username == nil, broker.password == nil else { throw NodeManifestError.credentialsOverZenoh }
            _ = try GnosticTransport.zenohEndpoint(host: broker.host, port: broker.port)
            return
        }
        guard broker.password != nil else { return }
        guard broker.username != nil else { throw NodeManifestError.passwordWithoutUsername }
    }

    public func compileLaunchPlan() throws -> NodeLaunchPlan {
        try validate(); try validateBrokerCredentials()
        return NodeLaunchPlan(node: node, broker: broker.normalized(), runtimeInstances: runtimeInstances, timelines: timelines, workspaces: workspaces)
    }

    public func redactedDescription() -> String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(self), let object = try? JSONSerialization.jsonObject(with: data) else { return "{}" }
        func redact(_ value: Any) -> Any {
            if let dictionary = value as? [String: Any] {
                return dictionary.reduce(into: [String: Any]()) { result, pair in
                    result[pair.key] = ["secrets", "password"].contains(pair.key) ? "<redacted>" : redact(pair.value)
                }
            }
            if let array = value as? [Any] { return array.map(redact) }
            return value
        }
        guard let redacted = try? JSONSerialization.data(withJSONObject: redact(object), options: [.prettyPrinted, .sortedKeys]) else { return "{}" }
        return String(data: redacted, encoding: .utf8) ?? "{}"
    }

    private var identityMap: [UUID: String] {
        var map = [node.id: node.kind]
        // Keep the original discriminator. Workspace kinds are arbitrary strings
        // and changing it could alter the result of an identity comparison.
        for value in runtimeInstances { map[value.id] = "ascendant" }
        for value in timelines { map[value.id] = value.kind }
        for value in workspaces { map[value.id] = value.kind }
        return map
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion, broker, node, runtimeInstances, timelines, workspaces
        case removedRuntimeInstances = "ascendants"
    }

    /// Decodes a current-schema manifest. Any other schema version is
    /// rejected; the pre-reset v1 migration was retired after 0.4. A key that
    /// 0.7.0 removed is refused by name, because ignoring it would drop the
    /// value that it holds.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        guard schemaVersion == Self.currentSchemaVersion else {
            throw NodeManifestError.unsupportedSchemaVersion(schemaVersion)
        }
        try container.refuse(.removedRuntimeInstances, replacedBy: .runtimeInstances)
        broker = try container.decode(Broker.self, forKey: .broker)
        node = try container.decode(Node.self, forKey: .node)
        runtimeInstances = try container.decodeIfPresent([RuntimeInstance].self, forKey: .runtimeInstances) ?? []
        timelines = try container.decodeIfPresent([Timeline].self, forKey: .timelines) ?? []
        workspaces = try container.decodeIfPresent([Workspace].self, forKey: .workspaces) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.currentSchemaVersion, forKey: .schemaVersion)
        try container.encode(broker, forKey: .broker)
        try container.encode(node, forKey: .node)
        try container.encode(runtimeInstances, forKey: .runtimeInstances)
        try container.encode(timelines, forKey: .timelines)
        try container.encode(workspaces, forKey: .workspaces)
    }
}

private extension KeyedDecodingContainer {
    /// Fails when the object at `prefix` still has the removed `key`.
    func refuse(_ key: Key, in prefix: String = "", replacedBy replacement: Key) throws {
        guard contains(key) else { return }
        let path = prefix + key.stringValue
        // A rename would give the object the new key twice.
        guard !contains(replacement) else {
            throw NodeManifestError.removedKeyBesideReplacement(
                path: path, key: key.stringValue, replacement: replacement.stringValue
            )
        }
        throw NodeManifestError.removedKey(path: path, key: key.stringValue, replacement: replacement.stringValue)
    }
}

public struct NodeLaunchPlan: Codable, Equatable, Sendable {
    // The launch plan has its own Codable representation, distinct from manifest v2.
    private enum CodingKeys: String, CodingKey {
        case node, broker, timelines, workspaces
        case runtimeInstances = "ascendants"
    }

    public let node: NodeManifest.Node
    public let broker: NodeManifest.Broker
    public let runtimeInstances: [NodeManifest.RuntimeInstance]
    public let timelines: [NodeManifest.Timeline]
    public let workspaces: [NodeManifest.Workspace]

    public init(node: NodeManifest.Node, broker: NodeManifest.Broker, runtimeInstances: [NodeManifest.RuntimeInstance], timelines: [NodeManifest.Timeline], workspaces: [NodeManifest.Workspace]) {
        self.node = node; self.broker = broker; self.runtimeInstances = runtimeInstances; self.timelines = timelines; self.workspaces = workspaces
    }
    public init(nodeID: UUID, broker: NodeManifest.Broker, runtimeInstances: [NodeManifest.RuntimeInstance], timelines: [NodeManifest.Timeline], workspaces: [NodeManifest.Workspace]) { self.init(node: .init(id: nodeID), broker: broker, runtimeInstances: runtimeInstances, timelines: timelines, workspaces: workspaces) }
    public var nodeID: UUID { node.id }
    public func backend(for runtimeInstanceID: UUID) -> RuntimeBackendConfiguration? { runtimeInstances.first { $0.id == runtimeInstanceID }?.backend }
}
