// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import Foundation
import GnosticProtocol

/// The wire payload of `timeline.history`.
public struct TimelineHistoryRequest: Codable, Sendable {
    public let protocolMajor: Int
    public let timelineID: UUID
    public let anchor: TimelineHistoryAnchor
    public let limit: Int

    public init(
        timelineID: UUID,
        anchor: TimelineHistoryAnchor = .newest,
        limit: Int = GnosticWirePayload.maximumListItems,
        protocolMajor: Int = GnosticProtocol.currentMajor
    ) {
        self.protocolMajor = protocolMajor
        self.timelineID = timelineID
        self.anchor = anchor
        self.limit = limit
    }

    private enum CodingKeys: String, CodingKey { case protocolMajor, timelineID, from, cursor, limit }
    private enum Origin: String, Codable { case newest, oldest, before, after }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(protocolMajor, forKey: .protocolMajor)
        try container.encode(timelineID, forKey: .timelineID)
        try container.encode(limit, forKey: .limit)
        switch anchor {
        case .newest:
            try container.encode(Origin.newest, forKey: .from)
        case .oldest:
            try container.encode(Origin.oldest, forKey: .from)
        case let .before(cursor):
            try container.encode(Origin.before, forKey: .from)
            try container.encode(cursor, forKey: .cursor)
        case let .after(cursor):
            try container.encode(Origin.after, forKey: .from)
            try container.encode(cursor, forKey: .cursor)
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        protocolMajor = try GnosticProtocol.decodeMajor(from: container, key: .protocolMajor)
        timelineID = try container.decode(UUID.self, forKey: .timelineID)
        limit = try container.decodeIfPresent(Int.self, forKey: .limit) ?? GnosticWirePayload.maximumListItems
        switch try container.decodeIfPresent(Origin.self, forKey: .from) ?? .newest {
        case .newest: anchor = .newest
        case .oldest: anchor = .oldest
        case .before: anchor = .before(cursor: try container.decode(String.self, forKey: .cursor))
        case .after: anchor = .after(cursor: try container.decode(String.self, forKey: .cursor))
        }
    }
}

/// Hosts the `me.atkn.gnostic.timeline.history` unary Call/Return operation.
public struct TimelineHistoryProvider: Sendable {
    public static let historyOperation = "me.atkn.gnostic.timeline.history"

    public typealias HistoryExecutor = @Sendable (TimelineHistoryRequest) async throws -> TimelineHistoryPage

    private let executor: HistoryExecutor

    public init(execute: @escaping HistoryExecutor) {
        self.executor = execute
    }

    public func handle(parameters: String?) async throws -> CallHandlerResult {
        let invalidReasonCode = "invalidTimelineHistoryPayload"
        let invalidMessage = "Invalid timeline.history payload"
        if let failure = GnosticCallHandling.protocolFailure(
            parameters, invalidReasonCode: invalidReasonCode, invalidMessage: invalidMessage
        ) {
            return failure
        }
        guard let request = GnosticCallHandling.decode(TimelineHistoryRequest.self, from: parameters),
              request.limit > 0 else {
            return .failure(code: 400, reasonCode: invalidReasonCode, message: invalidMessage)
        }
        return try await GnosticCallHandling.run(
            fallbackReasonCode: "internalError",
            fallbackMessage: "The timeline history operation failed."
        ) {
            try .encoded(try await executor(request), context: "timeline.history result")
        }
    }

    @MainActor
    public func register(on communication: CommunicationManager, context: CoatyObject? = nil) async throws -> CallHandlerRegistration {
        try await communication.registerCallHandler(operation: Self.historyOperation, context: context) { [self] request in
            try await handle(parameters: request.parameters)
        }
    }
}
