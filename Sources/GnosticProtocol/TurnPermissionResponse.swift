// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation

public struct TurnPermissionResponse: Codable, Sendable {
    public let protocolMajor: Int
    public let correlationID: String
    public let timelineID: UUID
    public let clientTurnID: String
    public let approved: Bool
    public let targetProviderID: String?
    /// Why the client made no decision. When set, the request resolves as
    /// unavailable, never as a denial, and `approved` must be `false`.
    public let unavailableReason: String?
    /// The option that the client chose. A Node that reads it selects exactly
    /// this option. An older Node reads ``approved`` only.
    public let selectedOptionID: String?

    public init(correlationID: String, timelineID: UUID, clientTurnID: String, approved: Bool, targetProviderID: String? = nil, unavailableReason: String? = nil, protocolMajor: Int = GnosticProtocol.currentMajor) {
        self.init(
            correlationID: correlationID, timelineID: timelineID, clientTurnID: clientTurnID, approved: approved,
            targetProviderID: targetProviderID, unavailableReason: unavailableReason, selectedOptionID: nil,
            protocolMajor: protocolMajor
        )
    }

    /// Creates an answer that can name one option of the request.
    public init(
        correlationID: String, timelineID: UUID, clientTurnID: String, approved: Bool,
        targetProviderID: String? = nil, unavailableReason: String? = nil, selectedOptionID: String?,
        protocolMajor: Int = GnosticProtocol.currentMajor
    ) {
        self.selectedOptionID = selectedOptionID
        self.protocolMajor = protocolMajor
        self.correlationID = correlationID
        self.timelineID = timelineID
        self.clientTurnID = clientTurnID
        self.approved = approved
        self.targetProviderID = targetProviderID
        self.unavailableReason = unavailableReason
    }

    /// Creates the answer that chooses one option of a pending request.
    ///
    /// ``approved`` is `true` for `allow_once` and `allow_always`, and `false` for
    /// every other kind.
    public init(
        permission: TurnPermissionState, option: TurnPermissionOption, timelineID: UUID, clientTurnID: String,
        targetProviderID: String? = nil, protocolMajor: Int = GnosticProtocol.currentMajor
    ) {
        let approved = switch option.optionKind {
        case .allowOnce, .allowAlways: true
        case .rejectOnce, .rejectAlways, nil: false
        }
        self.init(
            correlationID: permission.correlationID, timelineID: timelineID, clientTurnID: clientTurnID,
            approved: approved, targetProviderID: targetProviderID, selectedOptionID: option.optionID,
            protocolMajor: protocolMajor
        )
    }

    private enum CodingKeys: String, CodingKey { case protocolMajor, correlationID, timelineID, clientTurnID, approved, targetProviderID, unavailableReason, selectedOptionID }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        protocolMajor = try GnosticProtocol.decodeMajor(from: container, key: .protocolMajor)
        correlationID = try container.decode(String.self, forKey: .correlationID)
        timelineID = try container.decode(UUID.self, forKey: .timelineID)
        clientTurnID = try container.decode(String.self, forKey: .clientTurnID)
        approved = try container.decode(Bool.self, forKey: .approved)
        targetProviderID = try container.decodeIfPresent(String.self, forKey: .targetProviderID)
        unavailableReason = try container.decodeIfPresent(String.self, forKey: .unavailableReason)
        selectedOptionID = try container.decodeIfPresent(String.self, forKey: .selectedOptionID)
    }

    package func targeted(to providerID: String?) -> Self {
        Self(
            correlationID: correlationID,
            timelineID: timelineID,
            clientTurnID: clientTurnID,
            approved: approved,
            targetProviderID: providerID,
            unavailableReason: unavailableReason,
            selectedOptionID: selectedOptionID,
            protocolMajor: protocolMajor
        )
    }
}
