// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticProtocol

/// The wire payload for Gnostic's generic remote workspace invocation.
public struct WorkspaceInvocation: Codable, Sendable {
    public let protocolMajor: Int
    /// The Timeline authorizing this invocation when it came from an MCP Session.
    public let timelineID: UUID?
    /// Whether the gateway approved a permission-required tool call.
    public let permissionApproved: Bool
    /// The stable identifier of the advertised workspace.
    public let workspaceID: UUID

    /// The catalog provider identity selected for this invocation.
    public let providerID: String?

    /// The advertised custom tool identifier.
    public let toolID: String

    /// The tool arguments supplied by the caller.
    public let arguments: [String: GnosticJSONValue]

    /// The URI that the Timeline was attached with, cut as an advertisement cuts
    /// it. Absent when the caller has none, as a 0.6.0 Node.
    public let workspaceURI: String?

    /// Creates an invocation payload.
    public init(timelineID: UUID? = nil, permissionApproved: Bool = false, workspaceID: UUID, providerID: String? = nil, toolID: String, arguments: [String: GnosticJSONValue] = [:], workspaceURI: String? = nil, protocolMajor: Int = GnosticProtocol.currentMajor) {
        self.protocolMajor = protocolMajor
        self.timelineID = timelineID
        self.permissionApproved = permissionApproved
        self.workspaceID = workspaceID
        self.providerID = providerID
        self.toolID = toolID
        self.arguments = arguments
        self.workspaceURI = workspaceURI
    }

    private enum CodingKeys: String, CodingKey { case protocolMajor, timelineID, permissionApproved, workspaceID, providerID, toolID, arguments, workspaceURI }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        protocolMajor = try GnosticProtocol.decodeMajor(from: container, key: .protocolMajor)
        timelineID = try container.decodeIfPresent(UUID.self, forKey: .timelineID)
        permissionApproved = try container.decodeIfPresent(Bool.self, forKey: .permissionApproved) ?? false
        workspaceID = try container.decode(UUID.self, forKey: .workspaceID)
        providerID = try container.decodeIfPresent(String.self, forKey: .providerID)
        toolID = try container.decode(String.self, forKey: .toolID)
        arguments = try container.decode([String: GnosticJSONValue].self, forKey: .arguments)
        workspaceURI = try container.decodeIfPresent(String.self, forKey: .workspaceURI)
    }

    /// Whether the folder that a Timeline was attached with is still the folder
    /// of the Workspace. An advertisement cuts a URI to 256 bytes, so both values
    /// are cut before the comparison. No attached URI means nothing to check.
    static func isSameFolder(attached: String?, current: String) -> Bool {
        guard let attached, !attached.isEmpty else { return true }
        return GnosticWirePayload.boundedLabel(attached) == GnosticWirePayload.boundedLabel(current)
    }
}
