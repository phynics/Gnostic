// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import Foundation
import GnosticCore
import GnosticProtocol

/// One provider-addressed unary Call/Return exchange for the public consumer
/// clients.
///
/// The channel encodes the request within the wire payload budget, filters the
/// call to the addressed provider, ignores a response from any other provider,
/// and decodes the result. Failures are normalized into ``GnosticClientError``:
///
/// - a serve's ``GnosticProtocolFailure`` keeps its reason, status,
///   retryability, and message; a bare remote failure is `callFailed` with its status;
/// - a transport timeout is `callTimedOut` (504, retryable), a cancellation is
///   `callCancelled` (499), and any other transport failure is
///   `transportFailure` (503, retryable);
/// - a call that never left this client is `callNotSent` (503, retryable), or
///   400 and not retryable when the request itself was refused;
/// - an undecodable result is `invalidResponse` (502).
///
/// Request validation errors from ``GnosticWirePayload`` propagate unchanged.
@MainActor
struct GnosticCallChannel {
    let manager: CommunicationManager

    func call<Request: Encodable, Response: Decodable>(
        _ operation: String,
        request: Request,
        context: String,
        providerID: String,
        timeout: Duration,
        returning _: Response.Type = Response.self
    ) async throws -> Response {
        let payload = try GnosticWirePayload.encode(request, context: context)
        let response: UnaryCallResult
        do {
            response = try await manager.call(
                operation: operation,
                parameters: String(decoding: payload, as: UTF8.self),
                context: .provider(providerID),
                answeredBy: providerID,
                timeout: timeout
            )
        } catch let failure as RemoteCallFailure {
            throw Self.remoteFailure(failure)
        } catch let error as RequestNotSentError {
            throw Self.notSent(error)
        } catch let error as AxolotyError {
            throw Self.transportFailure(error)
        }
        guard response.sourceId?.lowercased() == providerID.lowercased() else {
            throw GnosticClientError.providerMismatch
        }
        do {
            return try JSONDecoder().decode(Response.self, from: Data(response.result.utf8))
        } catch {
            throw GnosticClientError.callFailed(reasonCode: "invalidResponse", statusCode: 502, retryable: false, message: nil)
        }
    }

    static func remoteFailure(_ failure: RemoteCallFailure) -> GnosticClientError {
        let decoded = try? JSONDecoder().decode(GnosticProtocolFailure.self, from: Data(failure.message.utf8))
        return .callFailed(
            reasonCode: decoded?.reasonCode ?? "callFailed",
            statusCode: decoded?.statusCode ?? failure.code,
            retryable: decoded?.retryable ?? false,
            message: decoded.flatMap { readable($0.message) }
        )
    }

    /// The Node's explanation as one bounded line without control characters.
    private static func readable(_ message: String) -> String? {
        let line = String(message.unicodeScalars.prefix(1_024).map { scalar in
            CharacterSet.controlCharacters.contains(scalar) ? " " : Character(scalar)
        }).trimmingCharacters(in: .whitespaces)
        return line.isEmpty ? nil : line
    }

    static func notSent(_ error: RequestNotSentError) -> GnosticClientError {
        .callFailed(reasonCode: "callNotSent", statusCode: error.retryable ? 503 : 400, retryable: error.retryable, message: nil)
    }

    static func transportFailure(_ error: AxolotyError) -> GnosticClientError {
        if case let .runtime(code, _) = error {
            switch code {
            case .timedOut:
                return .callFailed(reasonCode: "callTimedOut", statusCode: 504, retryable: true, message: nil)
            case .cancelled:
                return .callFailed(reasonCode: "callCancelled", statusCode: 499, retryable: false, message: nil)
            default:
                break
            }
        }
        return .callFailed(reasonCode: "transportFailure", statusCode: 503, retryable: true, message: nil)
    }
}

/// How a catalog lookup resolved one advertised object to its provider.
enum GnosticProviderResolution: Equatable {
    case provider(String)
    case unavailable
    case ambiguous
    case mismatch
}

/// The session catalog reads the public consumer clients share.
///
/// A lookup reads the catalog first and issues one active discover request
/// only when the object is absent.
@MainActor
struct GnosticCatalogLookup {
    let manager: CommunicationManager
    let catalog: NetworkCatalog
    let subscription: GnosticSubscription
    let timeout: Duration

    /// Issues one active discover request and ingests its responses.
    func refresh() async {
        await subscription.discover(using: manager, timeout: timeout)
    }

    /// The providers that answer the diagnostics call of a Node in time.
    func providersAnsweringDiagnostics(_ providers: [String], timeout: Duration) async -> [String] {
        guard let payload = try? GnosticWirePayload.encode(
            DiagnosticsPageRequest(id: nil, cursor: nil), context: "diagnostics page request"
        ) else { return [] }
        let parameters = String(decoding: payload, as: UTF8.self)
        let communication = manager
        let nodeID = await catalog.networkObjects()
            .filter { providers.contains($0.providerID) }.compactMap(\.nodeID).first
        return await withTaskGroup(of: String?.self) { group in
            for providerID in providers {
                group.addTask {
                    let reply = try? await communication.call(
                        operation: DiagnosticsProvider.nodeOperation, parameters: parameters,
                        context: .provider(providerID), answeredBy: providerID, timeout: timeout
                    )
                    guard let reply, reply.sourceId?.caseInsensitiveCompare(providerID) == .orderedSame,
                          let page = try? JSONDecoder().decode(
                              DiagnosticsPage<NodeDiagnostics>.self, from: Data(reply.result.utf8)
                          ), let snapshot = page.snapshot else { return nil }
                    if let nodeID, let named = snapshot.nodeID, named != nodeID { return nil }
                    return providerID
                }
            }
            var answered: [String] = []
            for await providerID in group {
                if let providerID { answered.append(providerID) }
            }
            return answered
        }
    }

    /// Whether the catalog snapshot holds an object of this type and identifier.
    func contains(_ objectType: String, id: UUID, in entries: [NetworkCatalogEntry]) -> Bool {
        entries.contains { $0.objectType == objectType && $0.objectID == id }
    }

    /// Resolves the provider of an object: the expected one when the caller names
    /// it and it advertises the object, or else the only one that does.
    static func provider(
        of objectType: String,
        id: UUID,
        in entries: [NetworkCatalogEntry],
        expected explicitProviderID: String? = nil
    ) -> GnosticProviderResolution {
        let matches = entries.filter { $0.objectType == objectType && $0.objectID == id }
        guard let first = matches.first?.providerID else { return .unavailable }
        if let explicitProviderID {
            let named = matches.first { $0.providerID.caseInsensitiveCompare(explicitProviderID) == .orderedSame }
            return named.map { .provider($0.providerID) } ?? .mismatch
        }
        guard Set(matches.map { $0.providerID.lowercased() }).count == 1 else { return .ambiguous }
        return .provider(first)
    }

    /// Returns the Runtime instance a provider reports as operating a Timeline,
    /// or `nil` unless exactly one is reported.
    static func runtimeInstanceID(
        ofTimeline timelineID: UUID,
        providerID: String,
        in entries: [NetworkCatalogEntry]
    ) -> UUID? {
        let runtimeInstanceIDs = Set(entries.compactMap { entry -> UUID? in
            guard entry.objectType == GnosticObjectType.timeline,
                  entry.objectID == timelineID,
                  entry.providerID.caseInsensitiveCompare(providerID) == .orderedSame
            else { return nil }
            return entry.runtimeInstanceID
        })
        return runtimeInstanceIDs.count == 1 ? runtimeInstanceIDs.first : nil
    }

    /// Reports whether a provider advertises a Runtime instance, optionally
    /// restricted to one instance.
    ///
    /// A provider offers a client operation when it advertises at least one
    /// Runtime instance: the Node that hosts the instance owns Timeline
    /// management and diagnostics, and ACP v2 requires `session/prompt`.
    static func advertisesRuntimeInstance(
        _ runtimeInstanceID: UUID? = nil,
        providerID: String,
        in entries: [NetworkCatalogEntry]
    ) -> Bool {
        entries.contains { entry in
            entry.objectType == GnosticObjectType.runtimeInstance
                && (runtimeInstanceID == nil || entry.objectID == runtimeInstanceID)
                && entry.providerID.caseInsensitiveCompare(providerID) == .orderedSame
        }
    }

    /// Returns the distinct provider identities that advertise a Runtime
    /// instance. Matching is case-insensitive; the first encountered spelling of
    /// each provider is returned.
    static func providersAdvertisingRuntimeInstance(
        in entries: [NetworkCatalogEntry]
    ) -> [String] {
        var providers: [String] = []
        var seen: Set<String> = []
        for entry in entries where entry.objectType == GnosticObjectType.runtimeInstance {
            let key = entry.providerID.lowercased()
            guard seen.insert(key).inserted else { continue }
            providers.append(entry.providerID)
        }
        return providers
    }
}

extension NetworkCatalogEntry {
    /// The Node that a Timeline or Runtime instance advertisement names.
    var nodeID: UUID? {
        guard case let .string(raw) = knownProperties["nodeID"] else { return nil }
        return UUID(uuidString: raw)
    }

    /// The Runtime instance a Timeline advertisement names as its operator.
    var runtimeInstanceID: UUID? {
        guard case let .string(raw) = knownProperties["runtimeInstanceID"] else { return nil }
        return UUID(uuidString: raw)
    }
}
