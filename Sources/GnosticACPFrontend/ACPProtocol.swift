// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticACPWire
import GnosticProtocol

/// The small stable ACP v2 surface implemented by `gnostic acp`.
///
/// The wire structs intentionally keep unknown ACP extension fields out of the
/// Gnostic domain model. They are decoded at the adapter boundary and never
/// become Timeline or Workspace state.
public enum ACPProtocol {
    public static let version = ACPv2Protocol.protocolVersion
    public static let turnIDMetadataKey = "dev.phynics.pi-acp-client/clientTurnID"
}

struct ACPPromptParameters: Codable, Sendable {
    let sessionID: String
    let prompt: [ACPPromptContent]
    let mcpServers: [GnosticJSONValue]?
    let metadata: [String: GnosticJSONValue]?

    enum CodingKeys: String, CodingKey {
        case sessionID = "sessionId"
        case prompt
        case mcpServers
        case metadata = "_meta"
    }
}

struct ACPPromptContent: Codable, Sendable {
    let type: String
    let text: String?
}

struct ACPSessionParameters: Codable, Sendable {
    let cwd: String
    let mcpServers: [GnosticJSONValue]?
}

struct ACPResumeParameters: Codable, Sendable {
    let sessionID: String
    let cwd: String
    let mcpServers: [GnosticJSONValue]?

    enum CodingKeys: String, CodingKey {
        case sessionID = "sessionId"
        case cwd
        case mcpServers
    }
}

struct ACPListParameters: Codable, Sendable {
    let cwd: String?
    let cursor: String?
}

struct ACPCloseParameters: Codable, Sendable {
    let sessionID: String

    enum CodingKeys: String, CodingKey {
        case sessionID = "sessionId"
    }
}

public struct ACPProfile: Codable, Sendable {
    public let id: String
    public let name: String
    public let command: String
    public let args: [String]
    public let env: [String: String]

    public init(id: String, name: String, command: String, args: [String], env: [String: String]) {
        self.id = id
        self.name = name
        self.command = command
        self.args = args
        self.env = env
    }
}

public struct ACPProfileBundle: Codable, Sendable {
    /// The profile bundle format version.
    ///
    /// The bundle is a profile-file format for the Pi client, not the ACP wire
    /// protocol. Its version therefore moves independently of
    /// `ACPProtocol.version`, and a cached bundle stays valid when the ACP
    /// protocol version changes.
    public static let currentVersion = 1

    public let version: Int
    public let defaultProfile: String?
    public let profiles: [ACPProfile]

    public init(version: Int, defaultProfile: String?, profiles: [ACPProfile]) {
        self.version = version
        self.defaultProfile = defaultProfile
        self.profiles = profiles
    }
}

/// The editor's durable binding between an ACP Session and a Timeline.
///
/// This registry entry identifies the namespace, the Runtime instance, and
/// the owning Node when advertised. A provider ID changes on every restart.
/// Keep `providerID` only to decode entries written before Node binding.
struct ACPSessionRecord: Codable, Sendable, Identifiable {
    // Keep the v1 editor registry readable across upgrades and restarts.
    private enum CodingKeys: String, CodingKey {
        case id, profileFingerprint
        case runtimeInstanceID = "ascendantID"
        case timelineID, nodeID, providerID, cwd, title, createdAt, updatedAt, closedAt
    }

    let id: String
    let profileFingerprint: String
    let runtimeInstanceID: UUID
    let timelineID: UUID
    let nodeID: UUID?
    let providerID: String?
    let cwd: String
    var title: String
    let createdAt: Date
    var updatedAt: Date
    var closedAt: Date?
}

extension ACPPromptParameters {
    var text: String? {
        let parts = prompt.compactMap { part -> String? in
            guard part.type == "text" else { return nil }
            return part.text
        }
        guard parts.count == prompt.count else { return nil }
        let value = parts.joined()
        return value.isEmpty ? nil : value
    }

    var clientTurnID: String? {
        guard let value = metadata?[ACPProtocol.turnIDMetadataKey] else { return nil }
        guard case let .string(id) = value, !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return id
    }
}
