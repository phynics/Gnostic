// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import Foundation
import GnosticProtocol

public struct PermissionProvider: Sendable {
    public static let responseOperation = "me.atkn.gnostic.permission.respond"
    public static let responseChannel = "me.atkn.gnostic.permission.response"

    private let coordinator: PermissionCoordinator

    public init(coordinator: PermissionCoordinator) {
        self.coordinator = coordinator
    }

    public func handle(parameters: String?) async throws -> CallHandlerResult {
        guard let parameters else {
            return .failure(GnosticProtocolError.missing)
        }
        let response: TurnPermissionResponse
        do {
            response = try JSONDecoder().decode(TurnPermissionResponse.self, from: Data(parameters.utf8))
        } catch let error as GnosticProtocolError {
            return .failure(error)
        } catch {
            return .failure(code: 400, reasonCode: "invalidPermissionResponse", message: "Invalid permission response")
        }
        guard !response.correlationID.isEmpty, !response.clientTurnID.isEmpty else {
            return .failure(code: 400, reasonCode: "invalidPermissionResponse", message: "Invalid permission response")
        }
        return Self.reply(to: await coordinator.settle(response))
    }

    /// The reason code of each refusal tells a client whether the decision was
    /// recorded.
    private static func reply(to outcome: PermissionAnswerOutcome) -> CallHandlerResult {
        switch outcome {
        case .recorded:
            // 0.6.0 sends `accepted` also when it could not record an answer
            // without a decision, so `recorded` confirms the record.
            .success(result: "{\"protocolMajor\":\(GnosticProtocol.currentMajor),\"accepted\":true,\"recorded\":true}")
        case .notPending:
            .failure(code: 409, reasonCode: "permissionNotPending", message: "The permission request is not pending")
        case .unknownOption:
            .failure(code: 400, reasonCode: "permissionOptionUnknown", message: "The permission request does not offer this option")
        case .optionRequired:
            .failure(code: 409, reasonCode: "permissionOptionRequired", message: "The permission request ended because the answer must name an option")
        case .journalFailed:
            .failure(code: 503, reasonCode: "journalUnavailable", message: "The decision could not be recorded")
        case .stopped:
            .failure(code: 503, reasonCode: "permissionMediationStopped", message: "The Node stopped before it took the answer")
        case .stoppedAfterRecord:
            .failure(code: 503, reasonCode: "permissionOutcomeUnknown", message: "The Node stopped after it recorded the decision")
        }
    }

    @MainActor
    public func register(on communication: CommunicationManager, context: CoatyObject? = nil) async throws -> CallHandlerRegistration {
        try await communication.registerCallHandler(operation: Self.responseOperation, context: context) { [self] request in
            try await handle(parameters: request.parameters)
        }
    }

    /// Observes one-way permission responses without competing with an active
    /// `turn` Call/Return handler on the same communication manager.
    @MainActor
    public func observeResponses(on communication: CommunicationManager, providerID: String? = nil) async throws -> Task<Void, Never> {
        let stream = try await communication.observeChannelStream(channelId: Self.responseChannel)
        return Task { [coordinator] in
            for await snapshot in stream {
                guard !Task.isCancelled else { break }
                guard let raw = snapshot.privateData,
                      let response = try? JSONDecoder().decode(
                          TurnPermissionResponse.self,
                          from: Data(raw.utf8)
                      ) else { continue }
                if let target = response.targetProviderID,
                   let providerID,
                   target.lowercased() != providerID.lowercased() { continue }
                guard !Task.isCancelled else { break }
                _ = await coordinator.respond(response)
            }
        }
    }

    /// Creates a generic Axoloty Channel event carrying one permission decision.
    public static func responseEvent(_ response: TurnPermissionResponse) throws -> ChannelEvent {
        let data = try GnosticWirePayload.encode(response, context: "permission.response event")
        guard let privateData = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CocoaError(.coderInvalidValue)
        }
        let marker = CoatyObject(
            coreType: .coatyObject,
            objectType: CoatyObject.objectType,
            objectId: CoatyUUID(),
            name: "Gnostic permission response"
        )
        return try ChannelEvent.with(
            object: marker,
            channelId: responseChannel,
            privateData: privateData
        )
    }
}
