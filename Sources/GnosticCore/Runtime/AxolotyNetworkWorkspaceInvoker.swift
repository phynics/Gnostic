// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import Foundation
import GnosticProtocol

/// Routes a Workspace invocation to the Node that advertises its Workspace.
///
/// The owner remains authoritative: its registered handler rechecks Timeline
/// attachment, effective status, tool membership, and permission immediately
/// before invoking the local Workspace.
@MainActor
struct AxolotyNetworkWorkspaceInvoker: NetworkWorkspaceInvoking {
    private struct ToolResult: Decodable {
        let protocolMajor: Int
        let isSuccess: Bool
        let output: String
        let error: String?

        private enum CodingKeys: String, CodingKey { case protocolMajor, isSuccess, output, error }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            protocolMajor = try GnosticProtocol.decodeMajor(from: container, key: .protocolMajor)
            isSuccess = try container.decode(Bool.self, forKey: .isSuccess)
            output = try container.decodeIfPresent(String.self, forKey: .output) ?? ""
            error = try container.decodeIfPresent(String.self, forKey: .error)
        }
    }

    private let catalog: NetworkCatalog
    private let communication: CommunicationManager
    private let timeout: Duration

    init(
        catalog: NetworkCatalog,
        communication: CommunicationManager,
        timeout: Duration = .seconds(5)
    ) {
        self.catalog = catalog
        self.communication = communication
        self.timeout = timeout
    }

    private static func isBindingChanged(_ failure: RemoteCallFailure) -> Bool {
        let decoded = try? JSONDecoder().decode(GnosticProtocolFailure.self, from: Data(failure.message.utf8))
        return decoded?.reasonCode == WorkspaceInvocation.bindingChangedReasonCode
    }

    func invoke(_ invocation: BackendWorkspaceInvocation) async throws -> BackendWorkspaceResult {
        guard case let .available(providerID, uri) = await catalog.workspaceAttachmentStatus(id: invocation.workspaceID) else {
            throw WorkspaceServiceError.workspaceNotFound
        }
        let folderDigest = invocation.workspaceURI.flatMap { $0.isEmpty ? nil : WorkspaceInvocation.folderDigest(of: $0) }
        // A 0.6.0 owner does not check the folder, so the caller does too.
        if let folderDigest, folderDigest != WorkspaceInvocation.folderDigest(of: uri) {
            throw WorkspaceServiceError.bindingChanged
        }

        let request = WorkspaceInvocation(
            timelineID: invocation.timelineID,
            permissionApproved: invocation.permissionApproved,
            workspaceID: invocation.workspaceID,
            providerID: providerID,
            toolID: invocation.toolID,
            arguments: invocation.arguments,
            folderDigest: folderDigest
        )
        let payload = try JSONEncoder().encode(request)
        // The digest takes nothing from the room that a 0.6.0 request had.
        let limit = GnosticWirePayload.maximumEmbeddedValueBytes
            + (folderDigest == nil ? 0 : WorkspaceInvocation.folderDigestMemberBytes)
        guard payload.count <= limit else {
            throw GnosticWirePayload.Error.tooLarge(
                context: "workspace.invoke request", actualBytes: payload.count, maximumBytes: limit
            )
        }
        let response: UnaryCallResult
        do {
            response = try await communication.call(
                operation: GnosticWorkspaceProtocol.invocationOperation,
                parameters: String(decoding: payload, as: UTF8.self),
                context: .provider(providerID),
                answeredBy: providerID,
                timeout: timeout
            )
        } catch let failure as RemoteCallFailure where Self.isBindingChanged(failure) {
            throw WorkspaceServiceError.bindingChanged
        }
        guard response.sourceId?.caseInsensitiveCompare(providerID) == .orderedSame else {
            throw WorkspaceServiceError.connectionFailed
        }

        let data = Data(response.result.utf8)
        try GnosticWirePayload.validateEvent(
            data, context: "workspace.invoke response", maximumBytes: GnosticWirePayload.maximumLargeValueBytes
        )
        let result = try JSONDecoder().decode(ToolResult.self, from: data)
        return BackendWorkspaceResult(
            value: result.isSuccess ? .string(result.output) : nil,
            message: result.isSuccess ? nil : result.error,
            isSuccess: result.isSuccess
        )
    }
}
