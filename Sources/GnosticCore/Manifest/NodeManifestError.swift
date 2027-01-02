// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticProtocol

public enum NodeManifestError: Error, Sendable, Equatable, LocalizedError {
    case invalidNodeLabel
    case invalidPermissionTimeout(Int)
    /// The entry at this index of `node.cordonedPaths` is not an absolute path without `..`.
    case invalidCordonedPath(Int)
    /// The Workspace overlaps a cordoned path, or that could not be checked.
    case cordonedWorkspace(UUID)
    /// The manifest still has a key that 0.7.0 removed. `path` is where it is.
    case removedKey(path: String, key: String, replacement: String)
    /// As ``removedKey(path:key:replacement:)``, but the object also has the new key.
    case removedKeyBesideReplacement(path: String, key: String, replacement: String)
    case unsupportedSchemaVersion(Int), invalidBroker, passwordWithoutUsername, credentialsOverZenoh, invalidNodeSettings, invalidUUID(UUID), invalidKind(kind: String, objectID: UUID), invalidBackend(UUID), invalidAttachment(UUID), invalidProject(UUID), duplicateID(UUID), duplicateAttachment(UUID, UUID), missingReference(from: UUID, to: UUID), invalidDefaultTimeline(UUID, UUID), immutableIdentity(UUID)
    public var reasonCode: String { switch self { case .unsupportedSchemaVersion: "unsupportedSchemaVersion"; case .invalidBroker: "invalidBroker"; case .passwordWithoutUsername: "passwordWithoutUsername"; case .credentialsOverZenoh: "credentialsOverZenoh"; case .invalidNodeSettings: "invalidNodeSettings"; case .invalidNodeLabel: "invalidNodeLabel"; case .invalidPermissionTimeout: "invalidPermissionTimeout"; case .invalidCordonedPath: "invalidCordonedPath"; case .cordonedWorkspace: "cordonedWorkspace"; case .removedKey, .removedKeyBesideReplacement: "removedKey"; case .invalidUUID: "invalidUUID"; case .invalidKind: "invalidKind"; case .invalidBackend: "invalidBackend"; case .invalidAttachment: "invalidAttachment"; case .invalidProject: "invalidProject"; case .duplicateID: "duplicateID"; case .duplicateAttachment: "duplicateAttachment"; case .missingReference: "missingReference"; case .invalidDefaultTimeline: "invalidDefaultTimeline"; case .immutableIdentity: "immutableIdentity" } }
    public var errorDescription: String? {
        switch self {
        case let .unsupportedSchemaVersion(version) where version < NodeManifest.currentSchemaVersion:
            "Unsupported manifest schema version \(version). Gnostic 0.4 was the last release that migrated it; migrate with 0.4 or recreate the manifest with `gnostic config init`."
        case let .unsupportedSchemaVersion(version): "Unsupported manifest schema version \(version)."
        case let .removedKey(path, key, replacement):
            "The manifest key `\(key)` at \(path) was removed in Gnostic 0.7.0. Rename it to `\(replacement)`. Gnostic 0.6.0 can convert a 0.4.2 file with `gnostic config migrate`."
        case let .removedKeyBesideReplacement(path, key, replacement):
            "The manifest key `\(key)` at \(path) was removed in Gnostic 0.7.0, and `\(replacement)` is there too. Reconcile the two values in `\(replacement)`, then remove `\(key)`."
        case .invalidBroker: "The manifest broker configuration is invalid."
        case .passwordWithoutUsername: "A broker password requires a username. Set broker.username or remove broker.password."
        case .credentialsOverZenoh: "Zenoh does not use broker credentials. Remove broker.username and broker.password, or set broker.transport to mqtt."
        case .invalidNodeSettings: "The manifest node log level is invalid."
        case .invalidNodeLabel: "The Node label must be nonblank, contain no control characters and fit 64 bytes of escaped JSON content."
        case let .invalidPermissionTimeout(seconds): "The permission timeout must be from 1 to 3600 seconds, not \(seconds)."
        case let .invalidCordonedPath(index): "Entry \(index + 1) of node.cordonedPaths must be an absolute path without '..'."
        case let .cordonedWorkspace(id): "Workspace \(id.uuidString) overlaps a path in node.cordonedPaths, or a path could not be checked."
        case let .invalidUUID(id): "Manifest object \(id.uuidString) must be a version 4 RFC 4122 UUID."
        case let .invalidKind(kind, id): "Manifest object \(id.uuidString) has invalid kind '\(kind)'."
        case let .invalidBackend(id): "Runtime instance \(id.uuidString) has an invalid backend configuration envelope."
        case let .invalidAttachment(id): "Timeline \(id.uuidString) has an invalid Workspace attachment."
        case let .invalidProject(id): "Timeline \(id.uuidString) has an invalid Project placement."
        case let .duplicateID(id): "Manifest object ID \(id.uuidString) is not unique."
        case let .duplicateAttachment(timeline, workspace): "Timeline \(timeline.uuidString) attaches Workspace \(workspace.uuidString) more than once."
        case let .missingReference(from, to): "Manifest object \(from.uuidString) references missing object \(to.uuidString)."
        case let .invalidDefaultTimeline(runtimeInstance, timeline): "Runtime instance \(runtimeInstance.uuidString)'s default Timeline \(timeline.uuidString) is not operated by that Runtime instance."
        case let .immutableIdentity(id): "Manifest object \(id.uuidString) changed its immutable identity or kind."
        }
    }
}
