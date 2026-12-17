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
            let target = operation == Self.runtimeInstanceOperation ? request.id : nil
            return try await run {
                if let target {
                    return try page(await runtimeInstance(target), options: request.page, scope: target.uuidString, codec: codec)
                }
                return try page(await node(), options: request.page, scope: "node", codec: codec)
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

    private func page<Snapshot: PagedDiagnostics>(
        _ snapshot: Snapshot, options: DiagnosticsPageRequest.Options?, scope: String, codec: AxolotyPayloadCodec
    ) throws -> CallHandlerResult {
        try Task.checkCancellation()
        guard let options else { return try checkedResult(snapshot, codec: codec) }
        guard options.version == DiagnosticsPageRequest.version else {
            return .failure(code: 400, reasonCode: "invalidDiagnosticsPage", message: "Unsupported diagnostics page version.")
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var identity = Data("\(incarnation.uuidString)/\(scope)/".utf8)
        identity.append(try snapshot.pageIdentity(using: encoder))
        let generation = SHA256.hexDigest(Array(identity))
        func continuation(at offset: Int) -> String {
            let fingerprint = SHA256.hexDigest("\(generation):\(offset)")
            return "\(offset):\(fingerprint)"
        }

        let offset: Int
        if let cursor = options.cursor {
            let parts = cursor.split(separator: ":", maxSplits: 1)
            guard cursor.utf8.count <= DiagnosticsPageRequest.maximumCursorBytes, parts.count == 2,
                  let position = Int(parts[0]), position > 0, String(position) == parts[0] else {
                return .failure(code: 400, reasonCode: "invalidDiagnosticsCursor", message: "Invalid diagnostics cursor.")
            }
            guard position < snapshot.pageItemCount, cursor == continuation(at: position) else {
                return .failure(
                    code: 409, reasonCode: "staleDiagnosticsCursor",
                    message: "Diagnostics changed since the previous page. Restart the read.", retryable: true
                )
            }
            offset = position
        } else {
            offset = 0
        }

        let remaining = snapshot.pageItemCount - offset
        let limit = min(GnosticWirePayload.maximumListItems, remaining)
        if limit == 0 {
            return try checkedResult(DiagnosticsPage(snapshot: snapshot, nextCursor: nil), codec: codec)
        }
        for count in stride(from: limit, through: 1, by: -1) {
            let next = offset + count
            let nextCursor = next < snapshot.pageItemCount ? continuation(at: next) : nil
            let candidate = DiagnosticsPage(snapshot: snapshot.page(offset: offset, count: count), nextCursor: nextCursor)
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
