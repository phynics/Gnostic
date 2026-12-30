// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import Foundation
import GnosticProtocol

/// Session configuration belongs to the bound Runtime. A read can establish
/// the Session. Page reads and live notices must never establish or change it.
@MainActor
package protocol RuntimeSessionConfiguring: AnyObject, Sendable {
    func sessionConfig(timelineID: UUID, change: SessionConfigChange?, existingOnly: Bool) async throws -> SessionConfigObservation
    var sessionConfigUpdated: (@MainActor @Sendable (UUID, SessionConfigObservation) -> Void)? { get set }
}

/// A generation identifies one binding in this Runtime adapter. Revisions
/// within the generation come from its ordered ACP input stream.
package struct SessionConfigObservation: Sendable {
    package let generation: UUID
    package let revision: UInt64
    // A cached page must never outlive its Runtime binding. This local
    // check cannot open a Session or repeat the operation behind the page.
    package var isCurrent: @MainActor @Sendable () -> Bool = { true }
    package let options: [GnosticJSONValue]?
    package let meta: [String: GnosticJSONValue]?

    package init(generation: UUID, revision: UInt64, options: [GnosticJSONValue]?, meta: [String: GnosticJSONValue]? = nil) {
        self.generation = generation
        self.revision = revision
        self.options = options
        self.meta = meta
    }
}

package struct SessionConfigChange: Codable, Sendable {
    package let configId: String
    package let value: GnosticJSONValue
    package let generation: UUID

    package init(configId: String, value: GnosticJSONValue, generation: UUID) {
        self.generation = generation
        self.configId = configId
        self.value = value
    }
}

package enum SessionConfigError: Error, Sendable {
    case unsupported, invalidOption, busy, unavailable, outcomeUnknown, tooLarge
    case openRefused, rejected(code: Int)
}

package struct SessionConfigTarget: Codable, Sendable, Equatable {
    package let timelineID: UUID
    package let runtimeID: UUID

    package init(timelineID: UUID, runtimeID: UUID) {
        self.timelineID = timelineID
        self.runtimeID = runtimeID
    }
}

package struct SessionConfigRequest: Codable, Sendable {
    package let protocolMajor: Int
    package let target: SessionConfigTarget
    package let change: SessionConfigChange?
    package let snapshot: UUID?
    package let offset: Int

    /// Recovery of a provisional editor ID cannot initiate a new open.
    package let existingOnly: Bool?

    package init(
        target: SessionConfigTarget, change: SessionConfigChange? = nil, snapshot: UUID? = nil,
        offset: Int = 0, existingOnly: Bool = false
    ) {
        self.existingOnly = existingOnly ? true : nil
        protocolMajor = GnosticProtocol.currentMajor
        self.target = target
        self.change = change
        self.snapshot = snapshot
        self.offset = offset
    }
}

package struct SessionConfigNotice: Codable, Sendable, Equatable {
    package let generation: UUID
    package let protocolMajor: Int
    package let target: SessionConfigTarget
    package let snapshot: UUID
    package let revision: UInt64
    package var retired: Bool?
}

package struct SessionConfigPage: Codable, Sendable {
    package static let maximumBytes = 65_536
    package static let pageBytes = 960

    package let notice: SessionConfigNotice
    package let offset: Int
    package let bytes: String
    package let more: Bool
}

/// A short-lived copy of each reply that needs more than one message.
/// Option lists can contain a single large group. Slice encoded bytes, not
/// options, so the largest group and unknown metadata survive unchanged.
@MainActor
package final class SessionConfigProvider {
    package nonisolated static let operation = "me.atkn.gnostic.session.config"
    package nonisolated static let updates = "me.atkn.gnostic.session.config.update"

    private struct Snapshot {
        let notice: SessionConfigNotice
        let data: Data
        let expires: ContinuousClock.Instant

        let isCurrent: @MainActor @Sendable () -> Bool

        @MainActor
        func page(at offset: Int) throws -> CallHandlerResult {
            guard isCurrent(), offset >= 0, offset < data.count, offset.isMultiple(of: SessionConfigPage.pageBytes) else {
                throw SessionConfigError.unavailable
            }
            let end = min(offset + SessionConfigPage.pageBytes, data.count)
            // No slash escapes in the outer JSON envelope.
            let bytes = data[offset..<end].base64EncodedString().replacingOccurrences(of: "/", with: "_")
            let page = SessionConfigPage(notice: notice, offset: offset, bytes: bytes, more: end != data.count)
            return try .encoded(page, context: "session.config result")
        }
    }

    private var snapshots: [Snapshot] = []
    private weak var manager: CommunicationManager?
    private weak var operations: (any NodeOperations)?

    init(operations: (any NodeOperations)?, manager: CommunicationManager) {
        self.operations = operations
        self.manager = manager
    }

    private func snapshot(_ observation: SessionConfigObservation, for target: SessionConfigTarget, live: Bool) throws -> Snapshot {
        let data: Data
        if let meta = observation.meta, let options = observation.options {
            data = try JSONEncoder().encode(GnosticJSONValue.dictionary([
                "configOptions": .array(options), "_meta": .dictionary(meta),
            ]))
        } else {
            data = try JSONEncoder().encode(observation.options)
        }
        guard data.count <= SessionConfigPage.maximumBytes else { throw SessionConfigError.tooLarge }
        let notice = SessionConfigNotice(
            generation: observation.generation, protocolMajor: GnosticProtocol.currentMajor,
            target: target, snapshot: UUID(), revision: observation.revision
        )
        let snapshot = Snapshot(
            notice: notice, data: data, expires: .now + .seconds(60), isCurrent: observation.isCurrent
        )
        if live || data.count > SessionConfigPage.pageBytes {
            if snapshots.count == 64 { snapshots.removeFirst() }
            snapshots.append(snapshot)
        }
        return snapshot
    }

    private func publish(_ options: SessionConfigObservation, for target: SessionConfigTarget) {
        guard let manager else { return }
        let notice: SessionConfigNotice
        if options.isCurrent() {
            guard let snapshot = try? snapshot(options, for: target, live: true) else { return }
            notice = snapshot.notice
        } else {
            // No snapshot is retained or fetched for a retirement.
            notice = SessionConfigNotice(
                generation: options.generation, protocolMajor: GnosticProtocol.currentMajor,
                target: target, snapshot: UUID(), revision: options.revision, retired: true
            )
        }
        guard let data = try? GnosticWirePayload.encode(notice, context: "session.config update"),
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
              request.snapshot == nil ? request.offset == 0 : request.change == nil else {
            return .failure(code: 400, reasonCode: "invalidSessionConfig", message: "Invalid Session configuration request.")
        }
        do {
            snapshots.removeAll { $0.expires <= .now }
            if let id = request.snapshot {
                guard let existing = snapshots.first(where: {
                    $0.notice.snapshot == id && $0.notice.target == request.target
                }) else { throw SessionConfigError.unavailable }
                return try existing.page(at: request.offset)
            }
            guard let operations else { throw SessionConfigError.unavailable }
            let options = try await operations.sessionConfig(
                request.target, change: request.change, existingOnly: request.existingOnly == true
            ) { [weak self] target, options in
                self?.publish(options, for: target)
            }
            return try snapshot(options, for: request.target, live: false).page(at: 0)
        } catch is CancellationError {
            throw CancellationError()
        } catch SessionConfigError.openRefused {
            return .failure(code: 409, reasonCode: "sessionOpenRefused", message: "The Runtime refused to open the Session.")
        } catch let SessionConfigError.rejected(code) {
            return .failure(code: 400, reasonCode: "runtimeConfigRejected.\(code)", message: "The Runtime refused the Session option.")
        } catch SessionConfigError.invalidOption, SessionConfigError.unsupported {
            return .failure(code: 400, reasonCode: "invalidOption", message: "The Runtime Session does not offer this option or value.")
        } catch SessionConfigError.busy {
            return .failure(code: 409, reasonCode: "sessionBusy", message: "The Runtime Session is busy.")
        } catch SessionConfigError.tooLarge {
            return .failure(code: 413, reasonCode: "configTooLarge", message: "Runtime configuration exceeds 65,536 bytes.")
        } catch SessionConfigError.unavailable {
            return .failure(code: 409, reasonCode: "configUnavailable", message: "Session configuration is unavailable or expired. Resume to refresh.")
        } catch {
            return .failure(code: 502, reasonCode: "configOutcomeUnknown", message: "Could not confirm the Runtime Session or its configuration. The outcome is unknown.")
        }
    }
}
