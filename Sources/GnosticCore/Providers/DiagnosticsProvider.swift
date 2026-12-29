// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import AxolotyWire
import Foundation
import GnosticProtocol

/// Hosts the read-only diagnostics unary operations.
///
/// Three operations: `diagnostics.node`, `diagnostics.runtimeInstance`, and
/// `diagnostics.timeline`. Every executor returns payload-free runtime state;
/// the provider never mutates the Node.
public struct DiagnosticsProvider: Sendable {
    public static let nodeOperation = "me.atkn.gnostic.diagnostics.node"
    public static let runtimeInstanceOperation = "me.atkn.gnostic.diagnostics.runtimeInstance"
    public static let timelineOperation = "me.atkn.gnostic.diagnostics.timeline"

    public typealias NodeExecutor = @Sendable () async throws -> NodeDiagnostics
    public typealias RuntimeInstanceExecutor = @Sendable (UUID) async throws -> RuntimeInstanceDiagnostics
    public typealias TimelineExecutor = @Sendable (UUID) async throws -> TimelineDiagnostics

    private let node: NodeExecutor
    private let runtimeInstance: RuntimeInstanceExecutor
    private let timeline: TimelineExecutor
    private let incarnation = UUID()

    public init(
        node: @escaping NodeExecutor,
        runtimeInstance: @escaping RuntimeInstanceExecutor,
        timeline: @escaping TimelineExecutor
    ) {
        self.node = node
        self.runtimeInstance = runtimeInstance
        self.timeline = timeline
    }

    public func handle(operation: String, parameters: String?) async throws -> CallHandlerResult {
        try await handle(operation: operation, parameters: parameters, codec: .init(profile: .coaty3JSON))
    }

    func handle(operation: String, parameters: String?, codec: AxolotyPayloadCodec) async throws -> CallHandlerResult {
        guard [Self.nodeOperation, Self.runtimeInstanceOperation, Self.timelineOperation].contains(operation) else {
            return .failure(code: 404, reasonCode: "unknownDiagnosticsOperation", message: "Unknown diagnostics operation")
        }
        if let failure = GnosticCallHandling.protocolFailure(
            parameters,
            invalidReasonCode: "invalidDiagnosticsPayload",
            invalidMessage: "Invalid diagnostics payload"
        ) {
            return failure
        }
        switch operation {
        case Self.nodeOperation, Self.runtimeInstanceOperation:
            guard let request = GnosticCallHandling.decode(DiagnosticsPageRequest.self, from: parameters),
                  operation == Self.nodeOperation || request.id != nil else {
                return .failure(code: 400, reasonCode: "invalidDiagnosticsPayload", message: "Invalid diagnostics request")
            }
            let pagination: Pagination
            if let options = request.page {
                guard options.version == DiagnosticsPageRequest.version else {
                    return .failure(
                        code: 400, reasonCode: "invalidDiagnosticsPage",
                        message: "Unsupported diagnostics page version."
                    )
                }
                if let token = options.cursor {
                    guard let cursor = Cursor(token) else {
                        return .failure(code: 400, reasonCode: "invalidDiagnosticsCursor", message: "Invalid diagnostics cursor.")
                    }
                    pagination = .page(after: cursor)
                } else {
                    pagination = .page(after: nil)
                }
            } else {
                pagination = .legacy
            }
            let target = operation == Self.runtimeInstanceOperation ? request.id : nil
            return try await run {
                if let target {
                    let snapshot = try await runtimeInstance(target)
                    return try page(snapshot, pagination: pagination, scope: target.uuidString, codec: codec)
                }
                let snapshot = try await node()
                do {
                    return try page(snapshot, pagination: pagination, scope: "node", codec: codec)
                } catch where error is GnosticWirePayload.Error || error is ResultTooLarge {
                    // Try the complete legacy snapshot or the smallest first
                    // page without the label. The cursor must still bind it.
                    guard snapshot.label != nil else { throw error }
                    if case .page(.some) = pagination { throw error }
                    let original = NodeDiagnostics(
                        nodeID: snapshot.nodeID, runtimeInstances: snapshot.runtimeInstances,
                        timelines: snapshot.timelines, workspaces: snapshot.workspaces,
                        turns: snapshot.turns, observer: snapshot.observer, protocolMajor: snapshot.protocolMajor
                    )
                    return try page(original, pagination: pagination, scope: "node", codec: codec, identitySource: snapshot)
                }
            }
        default:
            guard let request = GnosticCallHandling.decode(DiagnosticsTargetRequest.self, from: parameters) else {
                return .failure(code: 400, reasonCode: "invalidDiagnosticsPayload", message: "Invalid diagnostics.timeline payload")
            }
            return try await run {
                let snapshot = try await self.timeline(request.id)
                return try checkedResult(snapshot, codec: codec)
            }
        }
    }

    private struct Cursor {
        let token: String
        let offset: Int

        init?(_ token: String) {
            guard token.utf8.count <= DiagnosticsPageRequest.maximumCursorBytes else { return nil }
            let fields = token.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard fields.count == 2, let offset = Int(fields[0]), offset > 0, String(offset) == fields[0],
                  fields[1].utf8.count == 64,
                  fields[1].utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
            self.token = token
            self.offset = offset
        }
    }

    private enum Pagination {
        case legacy
        case page(after: Cursor?)
    }

    private func page<Snapshot: PagedDiagnostics>(
        _ snapshot: Snapshot, pagination: Pagination, scope: String, codec: AxolotyPayloadCodec,
        identitySource: Snapshot? = nil
    ) throws -> CallHandlerResult {
        try Task.checkCancellation()
        guard case let .page(cursor) = pagination else { return try checkedResult(snapshot, codec: codec) }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var identity = Data("\(incarnation.uuidString)/\(scope)/".utf8)
        identity.append(try (identitySource ?? snapshot).pageIdentity(using: encoder))
        let generation = SHA256.hexDigest(Array(identity))
        func continuation(at offset: Int) -> String {
            let fingerprint = SHA256.hexDigest("\(generation):\(offset)")
            return "\(offset):\(fingerprint)"
        }

        let total = snapshot.pageItemCount
        let offset = cursor?.offset ?? 0
        if let cursor, offset >= total || cursor.token != continuation(at: offset) {
            return .failure(
                code: 409, reasonCode: "staleDiagnosticsCursor",
                message: "Diagnostics changed since the previous page. Restart the read.", retryable: true
            )
        }

        let remaining = total - offset
        let limit = min(GnosticWirePayload.maximumListItems, remaining)
        if limit == 0 {
            return try checkedResult(DiagnosticsPage(snapshot: snapshot, totalItems: total, nextCursor: nil), codec: codec)
        }
        for count in stride(from: limit, through: 1, by: -1) {
            let next = offset + count
            let nextCursor = next < total ? continuation(at: next) : nil
            let candidate = DiagnosticsPage(
                snapshot: snapshot.page(offset: offset, count: count), totalItems: total, nextCursor: nextCursor
            )
            do {
                return try checkedResult(candidate, codec: codec)
            } catch where error is GnosticWirePayload.Error || error is ResultTooLarge {
                // The next candidate contains fewer items.
            }
        }
        throw ResultTooLarge()
    }

    private struct ResultTooLarge: Error {}

    private func checkedResult<Value: Encodable>(
        _ value: Value, codec: AxolotyPayloadCodec
    ) throws -> CallHandlerResult {
        let data = try GnosticWirePayload.encode(value, context: "diagnostics result")
        let result = String(decoding: data, as: UTF8.self)
        do {
            _ = try codec.encodeReturn(result: result)
        } catch WireEncodeError.bufferOverflow {
            throw ResultTooLarge()
        }
        return .success(result: result)
    }

    private func run(_ body: () async throws -> CallHandlerResult) async throws -> CallHandlerResult {
        try await GnosticCallHandling.run(
            fallbackReasonCode: "diagnosticsOperationFailed",
            fallbackMessage: "The diagnostics operation failed."
        ) {
            do {
                return try await body()
            } catch where error is GnosticWirePayload.Error || error is ResultTooLarge {
                ServeLogging.warn("A diagnostics result exceeded its encoded payload budget.", component: "diagnostics")
                return .failure(
                    code: 413, reasonCode: "diagnosticsResultTooLarge",
                    message: "The diagnostics result exceeds the encoded payload budget."
                )
            }
        }
    }

    @MainActor
    public func register(on communication: CommunicationManager, context: CoatyObject? = nil) async throws -> [CallHandlerRegistration] {
        let codec = communication.codec
        return try await GnosticCallHandling.register(
            operations: [Self.nodeOperation, Self.runtimeInstanceOperation, Self.timelineOperation],
            on: communication,
            context: context
        ) { [self] operation, parameters in
            try await handle(operation: operation, parameters: parameters, codec: codec)
        }
    }
}
