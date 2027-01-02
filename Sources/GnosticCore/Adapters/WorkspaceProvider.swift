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

    /// The digest of the URI that the Timeline was attached with, from
    /// ``folderDigest(of:)``. Absent when the caller has none, as a 0.6.0 Node.
    public let folderDigest: String?

    /// Creates an invocation payload.
    public init(timelineID: UUID? = nil, permissionApproved: Bool = false, workspaceID: UUID, providerID: String? = nil, toolID: String, arguments: [String: GnosticJSONValue] = [:], folderDigest: String? = nil, protocolMajor: Int = GnosticProtocol.currentMajor) {
        self.protocolMajor = protocolMajor
        self.timelineID = timelineID
        self.permissionApproved = permissionApproved
        self.workspaceID = workspaceID
        self.providerID = providerID
        self.toolID = toolID
        self.arguments = arguments
        self.folderDigest = folderDigest
    }

    private enum CodingKeys: String, CodingKey { case protocolMajor, timelineID, permissionApproved, workspaceID, providerID, toolID, arguments, folderDigest }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        protocolMajor = try GnosticProtocol.decodeMajor(from: container, key: .protocolMajor)
        timelineID = try container.decodeIfPresent(UUID.self, forKey: .timelineID)
        permissionApproved = try container.decodeIfPresent(Bool.self, forKey: .permissionApproved) ?? false
        workspaceID = try container.decode(UUID.self, forKey: .workspaceID)
        providerID = try container.decodeIfPresent(String.self, forKey: .providerID)
        toolID = try container.decode(String.self, forKey: .toolID)
        arguments = try container.decode([String: GnosticJSONValue].self, forKey: .arguments)
        folderDigest = try container.decodeIfPresent(String.self, forKey: .folderDigest)
    }

    /// What the `folderDigest` key and its value add to an encoded request.
    static let folderDigestMemberBytes = 50

    static let bindingChangedReasonCode = "workspaceBindingChanged"
    static let outcomeUnknownReasonCode = "workspaceOutcomeUnknown"

    /// The first 128 bits of the SHA-256 digest of a Workspace URI, as 32
    /// hexadecimal digits.
    ///
    /// It covers the UTF-8 bytes of the URI as an advertisement carries it, so of
    /// at most its first 256 bytes: the Node of a Timeline knows no more of it.
    static func folderDigest(of uri: String) -> String {
        String(SHA256.hexDigest(GnosticWirePayload.boundedLabel(uri)).prefix(32))
    }
}
