// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import Foundation
import GnosticProtocol

/// The options of a Session belong to its Runtime. Gnostic holds them in memory
/// only. A read can open the Session. Page reads and notices never do.
@MainActor
package protocol RuntimeSessionConfiguring: AnyObject, Sendable {
    func sessionConfig(timelineID: UUID, change: SessionConfigChange?) async throws -> SessionConfigSnapshot
    var sessionConfigUpdated: (@MainActor @Sendable (UUID, SessionConfigSnapshot) -> Void)? { get set }
}

/// The options that a Runtime reported, and their place in the order of its reports.
/// `options` is `nil` when the Runtime has none, or when Gnostic does not know them.
package struct SessionConfigSnapshot: Sendable {
    package let revision: UInt64
    package let options: [GnosticJSONValue]?
    /// The options in the form of a native client. `nil` when Gnostic does not
    /// know them, and empty when the Runtime has none.
    package let clientOptions: [GnosticSessionOption]?

    package init(revision: UInt64, options: [GnosticJSONValue]?, clientOptions: [GnosticSessionOption]? = nil) {
        self.revision = revision
        self.options = options
        self.clientOptions = clientOptions
    }

    /// The current value of each option.
    package var values: [String: GnosticJSONValue] {
        (options ?? []).reduce(into: [:]) { values, option in
            guard case let .dictionary(fields) = option, case let .string(id)? = fields["configId"] else { return }
            values[id] = fields["currentValue"]
        }
    }
}

package struct SessionConfigChange: Codable, Sendable {
    package let configId: String
    package let value: GnosticJSONValue

    package init(configId: String, value: GnosticJSONValue) {
        self.configId = configId
        self.value = value
    }
}

package enum SessionConfigError: Error, Sendable {
    case invalidOption, busy, unavailable, outcomeUnknown
    case rejected(code: Int, message: String)
}

package struct SessionConfigTarget: Codable, Sendable, Equatable {
    package let timelineID: UUID
    package let runtimeID: UUID

    package init(timelineID: UUID, runtimeID: UUID) {
        self.timelineID = timelineID
        self.runtimeID = runtimeID
    }
}

/// Reads or changes the options, or reads a page of the `revision` that a reply or notice named.
package struct SessionConfigRequest: Codable, Sendable {
    package let protocolMajor: Int
    package let target: SessionConfigTarget
    package let change: SessionConfigChange?
    package let revision: UInt64?
    package let offset: Int

    package init(target: SessionConfigTarget, change: SessionConfigChange? = nil, revision: UInt64? = nil, offset: Int = 0) {
        protocolMajor = GnosticProtocol.currentMajor
        self.target = target
        self.change = change
        self.revision = revision
        self.offset = offset
    }
}

package struct SessionConfigNotice: Codable, Sendable {
    package let protocolMajor: Int
    package let target: SessionConfigTarget
    package let revision: UInt64
}

package struct SessionConfigPage: Codable, Sendable {
    package static let maximumBytes = 65_536
    package static let pageBytes = 1_008

    package let notice: SessionConfigNotice
    package let offset: Int
    package let bytes: String
    package let more: Bool
}

/// Reads the options of a Timeline's Session, or changes one, for a native
/// client. The Node finds the Runtime instance of the Timeline.
package struct SessionOptionsRequest: Codable, Sendable, SessionOptionRequestPayload {
    package struct Change: Codable, Sendable {
        package let id: String
        package let value: GnosticSessionOptionValue

        package init(id: String, value: GnosticSessionOptionValue) {
            self.id = id
            self.value = value
        }
    }

    package let protocolMajor: Int
    package let timelineID: UUID
    package let change: Change?

    package init(timelineID: UUID, change: Change? = nil) {
        protocolMajor = GnosticProtocol.currentMajor
        self.timelineID = timelineID
        self.change = change
    }
}

/// The fields of ``GnosticSessionOptions``, in one message.
package struct SessionOptionsReply: Codable, Sendable {
    package let protocolMajor: Int
    package let timelineID: UUID
    package let revision: UInt64
    package let options: [GnosticSessionOption]?

    package init(timelineID: UUID, revision: UInt64, options: [GnosticSessionOption]?) {
        protocolMajor = GnosticProtocol.currentMajor
        self.timelineID = timelineID
        self.revision = revision
        self.options = options
    }
}

/// Serves options in pages, because a list can exceed one message. A page is a
/// slice of the encoded bytes, so one large option and unknown fields survive.
/// A native client gets its options in one message of the large budget.
@MainActor
package final class SessionConfigProvider {
    package nonisolated static let operation = "me.atkn.gnostic.session.config"
    package nonisolated static let updates = "me.atkn.gnostic.session.config.update"
    package nonisolated static let optionsOperation = "me.atkn.gnostic.session.options"
    private static let maximumStored = 64

    private var stored: [(notice: SessionConfigNotice, data: Data)] = []
    private weak var manager: CommunicationManager?
    private weak var operations: (any NodeOperations)?

    init(operations: (any NodeOperations)?, manager: CommunicationManager) {
        self.operations = operations
        self.manager = manager
    }

    private func store(_ snapshot: SessionConfigSnapshot, for target: SessionConfigTarget) throws -> SessionConfigNotice {
        let notice = SessionConfigNotice(
            protocolMajor: GnosticProtocol.currentMajor, target: target, revision: snapshot.revision
        )
        stored.removeAll { $0.notice.target == target && $0.notice.revision == snapshot.revision }
        if stored.count == Self.maximumStored { stored.removeFirst() }
        stored.append((notice, try JSONEncoder().encode(snapshot.options)))
        return notice
    }

    private func page(_ revision: UInt64, of target: SessionConfigTarget, at offset: Int) throws -> CallHandlerResult {
        guard let (notice, data) = stored.first(where: { $0.notice.target == target && $0.notice.revision == revision }),
              offset >= 0, offset < data.count, offset.isMultiple(of: SessionConfigPage.pageBytes) else {
            throw SessionConfigError.unavailable
        }
        let end = min(offset + SessionConfigPage.pageBytes, data.count)
        // No slash escapes in the outer JSON envelope.
        let bytes = data[offset..<end].base64EncodedString().replacingOccurrences(of: "/", with: "_")
        return try .encoded(
            SessionConfigPage(notice: notice, offset: offset, bytes: bytes, more: end != data.count),
            context: "session.config result"
        )
    }

    /// Announces the revision. A client that shows the Session reads its pages.
    func publish(_ snapshot: SessionConfigSnapshot, for target: SessionConfigTarget) {
        guard let manager, let notice = try? store(snapshot, for: target),
              let data = try? GnosticWirePayload.encode(notice, context: "session.config update"),
              let fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let event = try? ChannelEvent.with(
                  object: CoatyObject(coreType: .coatyObject, objectType: CoatyObject.objectType,
                                      objectId: CoatyUUID(), name: "Gnostic Session configuration"),
                  channelId: Self.updates, privateData: fields
              ) else { return }
        manager.publishChannel(event)
    }

    func handle(_ parameters: String?) async throws -> CallHandlerResult {
        if let failure = GnosticCallHandling.protocolFailure(
            parameters, invalidReasonCode: "invalidSessionConfig", invalidMessage: "Invalid Session configuration request."
        ) { return failure }
        guard let request = GnosticCallHandling.decode(SessionConfigRequest.self, from: parameters),
              request.revision == nil ? request.offset == 0 : request.change == nil else {
            return .failure(code: 400, reasonCode: "invalidSessionConfig", message: "Invalid Session configuration request.")
        }
        return try await Self.answeringSessionFailures {
            if let revision = request.revision { return try page(revision, of: request.target, at: request.offset) }
            guard let operations else { throw SessionConfigError.unavailable }
            let snapshot = try await operations.sessionConfig(request.target, change: request.change)
            return try page(store(snapshot, for: request.target).revision, of: request.target, at: 0)
        }
    }

    func handleOptions(_ parameters: String?) async throws -> CallHandlerResult {
        let invalidReasonCode = "invalidSessionConfig", invalidMessage = "Invalid Session options request."
        if let failure = GnosticCallHandling.protocolFailure(
            parameters, invalidReasonCode: invalidReasonCode, invalidMessage: invalidMessage
        ) { return failure }
        guard let request = GnosticCallHandling.decode(SessionOptionsRequest.self, from: parameters) else {
            return .failure(code: 400, reasonCode: invalidReasonCode, message: invalidMessage)
        }
        let status: TimelineStatus
        do {
            guard let operations else { throw NodeRuntimeError.notRunning }
            status = try await operations.timelineStatus(for: request.timelineID)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return .failure(GnosticProtocol.publicFailure(
                for: error, fallbackCode: 500, fallbackReasonCode: "internalError",
                fallbackMessage: "The Session options operation failed."
            ))
        }
        return try await Self.answeringSessionFailures {
            guard let operations, let runtimeID = status.runtimeInstanceID else { throw SessionConfigError.unavailable }
            let snapshot = try await operations.sessionConfig(
                .init(timelineID: request.timelineID, runtimeID: runtimeID),
                change: request.change.map { change in
                    switch change.value {
                    case let .choice(value): .init(configId: change.id, value: .string(value))
                    case let .toggle(value): .init(configId: change.id, value: .boolean(value))
                    }
                }
            )
            let data = try JSONEncoder().encode(SessionOptionsReply(
                timelineID: request.timelineID, revision: snapshot.revision, options: snapshot.clientOptions
            ))
            try GnosticWirePayload.validateEvent(
                data, context: "session.options result", maximumBytes: GnosticWirePayload.maximumLargeValueBytes
            )
            return .success(result: String(decoding: data, as: UTF8.self))
        }
    }

    /// The failures of both operations on the options of a Session.
    private static func answeringSessionFailures(
        _ body: () async throws -> CallHandlerResult
    ) async throws -> CallHandlerResult {
        do {
            return try await body()
        } catch is CancellationError {
            throw CancellationError()
        } catch let SessionConfigError.rejected(code, message) {
            return .failure(code: 400, reasonCode: "runtimeConfigRejected.\(code)", message: message)
        } catch SessionConfigError.invalidOption {
            return .failure(code: 400, reasonCode: "invalidOption", message: "The Runtime Session does not offer this option or value.")
        } catch SessionConfigError.busy {
            return .failure(code: 409, reasonCode: "timelineBusy", message: "Timeline is busy")
        } catch SessionConfigError.unavailable {
            return .failure(code: 409, reasonCode: "configUnavailable", message: "The Session options are unknown. Resume the Session to read them again.")
        } catch let RuntimeBackendError.terminal(failure) {
            return .failure(code: 502, reasonCode: "sessionUnavailable", message: failure.message)
        } catch {
            return .failure(code: 502, reasonCode: "configOutcomeUnknown", message: "The Runtime did not confirm the Session or its options. The outcome is unknown.")
        }
    }
}
