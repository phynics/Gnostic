// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import AxolotyMQTT
import AxolotyProtocol
import AxolotyWire
#if Zenoh && (os(Linux) || os(macOS))
import AxolotyZenoh
#endif
import Foundation
import GnosticProtocol

// This file is the single compatibility boundary for the pre-0.7 API names
// still used by Gnostic's public seams. The implementation is backed entirely
// by Axoloty 1.0's bounded runtime and wire values.
//
// Nothing here is part of Gnostic's intended API. These declarations are
// `public` only because GnosticCLI and the test targets
// consume them across the module boundary, and because the Gnostic*Object
// types inherit CoatyObject. Retiring the Coaty object model is recorded as
// an architecture exception in Documentation/Architecture/exceptions.json
// rather than attempted piecemeal here.

public struct CoatyObjectSnapshot: Codable, Equatable, Sendable {
    public let objectId: String
    public let coreType: CoreType
    public let objectType: String
    public let name: String
    public let externalId: String?
    public let parentObjectId: String?
    public let locationId: String?
    public let isDeactivated: Bool?
    public let payload: String?

    public init(objectId: String, coreType: CoreType, objectType: String, name: String, externalId: String? = nil, parentObjectId: String? = nil, locationId: String? = nil, isDeactivated: Bool? = nil, payload: String? = nil) {
        self.objectId = objectId; self.coreType = coreType; self.objectType = objectType; self.name = name
        self.externalId = externalId; self.parentObjectId = parentObjectId; self.locationId = locationId
        self.isDeactivated = isDeactivated; self.payload = payload
    }

    public func withPayload(_ payload: String?) -> Self {
        .init(objectId: objectId, coreType: coreType, objectType: objectType, name: name, externalId: externalId, parentObjectId: parentObjectId, locationId: locationId, isDeactivated: isDeactivated, payload: payload)
    }
}

public struct AdvertiseEventSnapshot: Codable, Equatable, Sendable {
    public let sourceId: String?
    public let eventTypeFilter: String?
    public let object: CoatyObjectSnapshot
    public let privateData: String?
    public init(sourceId: String? = nil, eventTypeFilter: String? = nil, object: CoatyObjectSnapshot, privateData: String? = nil) {
        self.sourceId = sourceId; self.eventTypeFilter = eventTypeFilter; self.object = object; self.privateData = privateData
    }
}

public struct AdvertiseEvent: @unchecked Sendable { // SAFETY: wraps an immutable CoatyObject reference.
    public let object: CoatyObject

    public static func with(object: CoatyObject) throws -> Self { .init(object: object) }
    private init(object: CoatyObject) { self.object = object }
}

public struct DeadvertiseEventSnapshot: Codable, Equatable, Sendable {
    public let sourceId: String?
    public let objectIds: [String]
    public init(sourceId: String? = nil, objectIds: [String]) { self.sourceId = sourceId; self.objectIds = objectIds }
}

public struct ResponseEventSnapshot: Codable, Equatable, Sendable {
    public let eventType: String
    public let sourceId: String?
    public let correlationId: String?
    public let payload: String
    public let object: CoatyObjectSnapshot?
    public let objects: [CoatyObjectSnapshot]?
    public init(eventType: String, sourceId: String?, correlationId: String?, payload: String, object: CoatyObjectSnapshot? = nil, objects: [CoatyObjectSnapshot]? = nil) {
        self.eventType = eventType; self.sourceId = sourceId; self.correlationId = correlationId; self.payload = payload; self.object = object; self.objects = objects
    }
    public func decodePayload<T: Decodable>(_ type: T.Type) -> T? { try? JSONDecoder().decode(type, from: Data(payload.utf8)) }
}

public struct DiscoverEventSnapshot: Codable, Equatable, Sendable {
    public let sourceId: String?
    public let correlationId: String?
    public let externalId: String?
    public let objectId: String?
    public let objectTypes: [String]?
    public let coreTypes: [CoreType]?

    public init(sourceId: String? = nil, correlationId: String? = nil, externalId: String? = nil, objectId: String? = nil, objectTypes: [String]? = nil, coreTypes: [CoreType]? = nil) {
        self.sourceId = sourceId; self.correlationId = correlationId; self.externalId = externalId
        self.objectId = objectId; self.objectTypes = objectTypes; self.coreTypes = coreTypes
    }
}

public struct QueryEventSnapshot: Codable, Equatable, Sendable {
    public let sourceId: String?
    public let correlationId: String?
    public let objectTypes: [String]?
    public let coreTypes: [CoreType]?
    public let objectFilter: String?

    public init(sourceId: String? = nil, correlationId: String? = nil, objectTypes: [String]? = nil, coreTypes: [CoreType]? = nil, objectFilter: String? = nil) {
        self.sourceId = sourceId; self.correlationId = correlationId; self.objectTypes = objectTypes
        self.coreTypes = coreTypes; self.objectFilter = objectFilter
    }
}

public struct ChannelEventSnapshot: Codable, Equatable, Sendable {
    public let sourceId: String?
    public let object: CoatyObjectSnapshot?
    public let objects: [CoatyObjectSnapshot]?
    public let channelId: String
    public let eventTypeFilter: String?
    public let privateData: String?
    public init(sourceId: String? = nil, object: CoatyObjectSnapshot? = nil, objects: [CoatyObjectSnapshot]? = nil, channelId: String, eventTypeFilter: String? = nil, privateData: String? = nil) {
        self.sourceId = sourceId; self.object = object; self.objects = objects; self.channelId = channelId; self.eventTypeFilter = eventTypeFilter; self.privateData = privateData
    }
}

public enum CommunicationState: Sendable, Equatable { case offline, online }

public final class Identity: CoatyObject, @unchecked Sendable { // SAFETY: Axoloty-compatible identity reference; immutable after construction.
    override public class var objectType: String { "coaty.Identity" }
    public init(name: String = "IdentityObject", objectType: String = Identity.objectType, objectId: CoatyUUID = .init()) {
        super.init(coreType: .identity, objectType: objectType, objectId: objectId, name: name)
    }
    public required init(from decoder: Decoder) throws { try super.init(from: decoder) }
}

public final class MQTTClientOptions {
    public var host: String
    public var port: UInt16
    public var username: String?
    public var password: String?
    public var shouldTryMDNSDiscovery: Bool
    public var autoReconnect: Bool
    public var enableSSL: Bool
    public init(host: String = "localhost", port: UInt16 = 1883, enableSSL: Bool = false, shouldTryMDNSDiscovery: Bool = false, username: String? = nil, password: String? = nil, autoReconnect: Bool = true) {
        self.host = host; self.port = port; self.enableSSL = enableSSL; self.shouldTryMDNSDiscovery = shouldTryMDNSDiscovery; self.username = username; self.password = password; self.autoReconnect = autoReconnect
    }
}

public final class CommonOptions {
    public var agentIdentity: [String: Any]?
    public init(agentIdentity: [String: Any]? = nil) { self.agentIdentity = agentIdentity }
}

public final class CommunicationOptions {
    public var namespace: String?
    public var shouldEnableCrossNamespacing: Bool
    public var mqttClientOptions: MQTTClientOptions?
    package var zenohEndpoint: String?
    public var shouldAutoStart: Bool
    public init(namespace: String? = nil, shouldEnableCrossNamespacing: Bool = false, mqttClientOptions: MQTTClientOptions? = nil, shouldAutoStart: Bool = false) {
        self.namespace = namespace; self.shouldEnableCrossNamespacing = shouldEnableCrossNamespacing; self.mqttClientOptions = mqttClientOptions; self.shouldAutoStart = shouldAutoStart
    }
}

public final class Configuration {
    public let common: CommonOptions?
    public let communication: CommunicationOptions
    public init(common: CommonOptions? = nil, communication: CommunicationOptions) { self.common = common; self.communication = communication }
}

public final class Components {
    public let controllers: [String: ObjectLifecycleController.Type]
    public let objectTypes: [CoatyObject.Type]
    public init(controllers: [String: ObjectLifecycleController.Type] = [:], objectTypes: [CoatyObject.Type] = []) { self.controllers = controllers; self.objectTypes = objectTypes }
}

public enum CallHandlerResult: Sendable {
    case success(result: String, executionInfo: String? = nil)
    case failure(code: Int, message: String, executionInfo: String? = nil)
}

public struct CallEventSnapshot: Codable, Equatable, Sendable {
    public let sourceId: String?
    public let correlationId: String?
    public let operation: String
    public let parameters: String?
    public let filter: String?
    public init(sourceId: String? = nil, correlationId: String? = nil, operation: String, parameters: String? = nil, filter: String? = nil) {
        self.sourceId = sourceId; self.correlationId = correlationId; self.operation = operation; self.parameters = parameters; self.filter = filter
    }
}

public final class CallHandlerRegistration: @unchecked Sendable { // SAFETY: cancellation flag and closure are touched only by the owning actor.
    private let onCancel: () -> Void
    private(set) public var isCancelled = false
    fileprivate init(onCancel: @escaping () -> Void) { self.onCancel = onCancel }
    public func cancel() { guard !isCancelled else { return }; isCancelled = true; onCancel() }
}

public final class QueryResponderRegistration: @unchecked Sendable { // SAFETY: cancellation flag and closure are touched only by the owning actor.
    private let onCancel: () -> Void
    private(set) public var isCancelled = false
    fileprivate init(onCancel: @escaping () -> Void) { self.onCancel = onCancel }
    public func cancel() { guard !isCancelled else { return }; isCancelled = true; onCancel() }
}

public struct DiscoverEvent: Sendable {
    fileprivate let payload: [UInt8]
    fileprivate init(payload: [UInt8]) { self.payload = payload }
    public static func with(objectTypes: [String]) -> Self {
        let data = (try? JSONSerialization.data(withJSONObject: ["objectTypes": objectTypes], options: [.sortedKeys])) ?? Data("{}".utf8)
        return .init(payload: Array(data))
    }
}

public struct QueryEvent: Sendable {
    fileprivate let payload: [UInt8]
    fileprivate init(payload: [UInt8]) { self.payload = payload }

    public static func with(objectTypes: [String], objectFilter: [String: Any]? = nil) -> Self {
        var value: [String: Any] = ["objectTypes": objectTypes]
        if let objectFilter { value["objectFilter"] = objectFilter }
        let data = (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])) ?? Data("{}".utf8)
        return .init(payload: Array(data))
    }
}

public final class QueryResponderRequest: @unchecked Sendable { // SAFETY: snapshot is immutable; the dispatch awaits the handler, and handlers call retrieve before returning, so the closure never runs concurrently with the dispatch that reads its results.
    public let snapshot: QueryEventSnapshot
    private let retrieveAction: ([CoatyObject]) throws -> Void
    fileprivate init(snapshot: QueryEventSnapshot, retrieve: @escaping ([CoatyObject]) throws -> Void) {
        self.snapshot = snapshot; retrieveAction = retrieve
    }
    /// Answers the query. An empty list is an explicit answer: the responder
    /// owns the queried scope and has nothing (more) to return, which lets the
    /// querier stop without waiting for the query timeout.
    public func retrieve(objects: [CoatyObject]) throws { try retrieveAction(objects) }
    public func retrieve(object: CoatyObject) throws { try retrieve(objects: [object]) }
}

public struct ChannelEvent: @unchecked Sendable { // SAFETY: immutable compatibility value holding decoded CoatyObject references.
    fileprivate let channelId: String
    fileprivate let object: CoatyObject?
    fileprivate let objects: [CoatyObject]?
    fileprivate let privateData: [String: Any]?
    public static func with(object: CoatyObject, channelId: String, privateData: [String: Any]? = nil) throws -> Self { .init(channelId: channelId, object: object, objects: nil, privateData: privateData) }
    public static func with(objects: [CoatyObject], channelId: String, privateData: [String: Any]? = nil) throws -> Self { .init(channelId: channelId, object: nil, objects: objects, privateData: privateData) }
}

private func uuid16(_ uuid: UUID) -> UUID16 {
    let bytes = uuid.uuid
    return UUID16(bytes: bytes)
}

private func uuid(_ value: UUID16) -> UUID { UUID(uuid: value.bytes) }

private func jsonRaw(_ object: CoatyObject) throws -> [UInt8] { Array(try JSONEncoder().encode(object)) }
private func rawString(_ value: Any?) -> String? {
    guard let value else { return nil }
    guard JSONSerialization.isValidJSONObject(value), let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) else { return nil }
    return String(decoding: data, as: UTF8.self)
}

@MainActor
public final class ObjectLifecycleController {
    fileprivate weak var communication: CommunicationManager?
    fileprivate init(communication: CommunicationManager) { self.communication = communication }
    public func advertiseDiscoverableObject(object: CoatyObject, shouldSetParentObjectId: Bool = true) {
        if shouldSetParentObjectId { object.parentObjectId = communication?.identity.objectId }
        communication?.publishAdvertise(object)
    }
    public func readvertiseDiscoverableObject(object: CoatyObject) { communication?.publishAdvertise(object) }
    func readvertiseDiscoverableObjectAndWait(object: CoatyObject) async {
        await communication?.readvertiseDiscoverableObjectAndWait(object)
    }
    public func deadvertiseDiscoverableObject(object: CoatyObject) { communication?.publishDeadvertise(object) }

    func withdrawForShutdown(_ objects: [CoatyObject]) async {
        await communication?.withdrawForShutdown(objects)
    }
}

actor CompatibilityDispatch {
    private struct CallHandler {
        let operation: String
        let providerID: String?
        let handler: @Sendable (CallEventSnapshot) async throws -> CallHandlerResult
    }

    private let codec: AxolotyPayloadCodec
    private let participantID: String
    private var answersUnsupportedOperations = false
    private var runtime: AxolotyRuntime?
    private var callHandlers: [UUID: CallHandler] = [:]
    private var queryHandlers: [UUID: @Sendable (QueryResponderRequest) async throws -> Void] = [:]
    private var advertisedObjects: [String: [UInt8]] = [:]
    private var waitingTurnRequests = 0

    init(codec: AxolotyPayloadCodec, participantID: String) {
        self.codec = codec
        self.participantID = participantID
    }

    func setAnswersUnsupportedOperations(_ enabled: Bool) { answersUnsupportedOperations = enabled }

    func attach(runtime: AxolotyRuntime) { self.runtime = runtime }

    func addCallHandler(id: UUID, operation: String, providerID: String?, handler: @escaping @Sendable (CallEventSnapshot) async throws -> CallHandlerResult) {
        callHandlers[id] = CallHandler(operation: operation, providerID: providerID, handler: handler)
    }

    func removeCallHandler(id: UUID) { callHandlers[id] = nil }

    func storeAdvertisedObject(id: String, payload: [UInt8]) {
        advertisedObjects[id] = payload
    }

    func removeAdvertisedObjects(ids: Set<String>) {
        for id in ids { advertisedObjects[id] = nil }
    }

    func removeAdvertisedObject(id: String) {
        advertisedObjects[id] = nil
    }

    func addQueryHandler(id: UUID, handler: @escaping @Sendable (QueryResponderRequest) async throws -> Void) {
        queryHandlers[id] = handler
    }

    func removeQueryHandler(id: UUID) { queryHandlers[id] = nil }

    func handleCall(_ invocation: RuntimeInvocation) async throws -> RuntimeHandlerResult {
        guard case let .deliver(delivery) = invocation.action else { return .noResponse }
        guard let operation = invocation.operation,
              let correlationID = delivery.routingKey.correlationID else {
            return .noResponse
        }
        let json = try codec.object(
            delivery.payload, family: .call,
            maximumBytes: AxolotyPayloadCodec.maximumBytes(forOperation: operation, family: .call)
        )
        let parameters = json["parameters"].flatMap(rawString)
        let filter = json["filter"].flatMap(rawString)
        // Every Node gets every Call. A Node that is not addressed stays silent,
        // also when it is full: the caller takes the first answer.
        guard let handler = callHandlers.values.first(where: {
            $0.operation == operation && matches($0.providerID, filter: filter)
        })?.handler else { return refusal(of: operation, filter: filter) }
        let isTurn = operation == TurnProvider.turnOperation
        if isTurn {
            guard waitingTurnRequests < CommunicationManager.turnRequestCapacity else {
                return .remoteError(code: 429, message: GnosticProtocol.failureMessage(
                    reasonCode: "turnCapacityExceeded",
                    message: "The Node already runs \(CommunicationManager.turnRequestCapacity) Turns. Try again later.",
                    statusCode: 429,
                    retryable: true
                ))
            }
            waitingTurnRequests += 1
        }
        defer { if isTurn { waitingTurnRequests -= 1 } }
        let snapshot = CallEventSnapshot(
            sourceId: uuid(delivery.routingKey.sourceID).uuidString.lowercased(),
            correlationId: uuid(correlationID).uuidString.lowercased(),
            operation: operation,
            parameters: parameters,
            filter: filter
        )
        switch try await Self.untilCancelled({ try await handler(snapshot) }) {
        case let .success(result, executionInfo):
            return .response(try codec.encodeReturn(
                result: result, executionInfo: executionInfo,
                maximumBytes: AxolotyPayloadCodec.maximumBytes(forOperation: operation, family: .returnEvent)
            ))
        case let .failure(code, message, _):
            return .remoteError(code: UInt16(clamping: code), message: message)
        }
    }

    /// The answer to a Call that has no handler (#1042). Only a Node that the
    /// Call names says so. A client session, and every other Node, stay silent.
    func refusal(of operation: String, filter: String?) -> RuntimeHandlerResult {
        guard answersUnsupportedOperations, filter != nil, matches(participantID, filter: filter) else {
            return .noResponse
        }
        return .remoteError(code: 501, message: GnosticProtocol.failureMessage(
            reasonCode: "unsupportedOperation",
            message: "This Node does not support the operation \(operation).",
            statusCode: 501
        ))
    }

    /// Runs `operation`, but returns at once when the caller is cancelled.
    ///
    /// Axoloty waits for every handler before a runtime stops. A Turn ignores
    /// this cancellation and goes on, so waiting for it would keep the Node
    /// offline until the Turn ends. A retry finds the Turn by its identity.
    private static func untilCancelled(
        _ operation: @escaping @Sendable () async throws -> CallHandlerResult
    ) async throws -> CallHandlerResult {
        let task = Task { try await operation() }
        let outcome = AsyncThrowingStream<CallHandlerResult, any Error>.makeStream()
        let relay = Task {
            do {
                outcome.continuation.yield(try await task.value)
                outcome.continuation.finish()
            } catch { outcome.continuation.finish(throwing: error) }
        }
        defer { relay.cancel() }
        return try await withTaskCancellationHandler {
            for try await result in outcome.stream { return result }
            throw CancellationError()
        } onCancel: { task.cancel() }
    }

    private func matches(_ providerID: String?, filter: String?) -> Bool {
        guard let providerID else { return true }
        guard let filter else { return true }
        guard
              let data = filter.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let conditions = root["conditions"] as? [Any],
              conditions.count == 2,
              let property = conditions[0] as? String,
              property == "objectId",
              let expression = conditions[1] as? [Any],
              expression.count == 2,
              let operatorCode = expression[0] as? Int,
              operatorCode == 7,
              let value = expression[1] as? String else { return false }
        return value.caseInsensitiveCompare(providerID) == .orderedSame
    }

    func handleDiscover(_ invocation: RuntimeInvocation) async throws -> RuntimeHandlerResult {
        guard case let .deliver(delivery) = invocation.action,
              let correlationID = delivery.routingKey.correlationID,
              let runtime else { return .noResponse }
        let json = try codec.object(delivery.payload, family: .discover)
        let snapshot = DiscoverEventSnapshot(
            sourceId: uuid(delivery.routingKey.sourceID).uuidString.lowercased(),
            correlationId: uuid(correlationID).uuidString.lowercased(),
            externalId: json["externalId"] as? String,
            objectId: json["objectId"] as? String,
            objectTypes: json["objectTypes"] as? [String]
        )
        for payload in advertisedObjects.values {
            guard let object = try codec.object(payload, family: .advertise)["object"] as? [String: Any],
                  let objectType = object["objectType"] as? String,
                  snapshot.objectTypes?.contains(objectType) != false else { continue }
            let objectPayload = try codec.encode(["object": object], family: .resolve)
            _ = await runtime.respond(.resolve(correlationID: correlationID, payload: objectPayload))
        }
        return .noResponse
    }

    func handleQuery(_ invocation: RuntimeInvocation) async throws -> RuntimeHandlerResult {
        guard case let .deliver(delivery) = invocation.action,
              let correlationID = delivery.routingKey.correlationID else { return .noResponse }
        let json = try codec.object(delivery.payload, family: .query)
        let snapshot = QueryEventSnapshot(
            sourceId: uuid(delivery.routingKey.sourceID).uuidString.lowercased(),
            correlationId: uuid(correlationID).uuidString.lowercased(),
            objectTypes: json["objectTypes"] as? [String],
            coreTypes: (json["coreTypes"] as? [String])?.compactMap(CoreType.init(rawValue:)),
            objectFilter: json["objectFilter"].flatMap(rawString)
        )
        // A handler that answers with objects wins. A handler that answers
        // with an empty list only produces an empty Retrieve when no other
        // handler has objects; a handler that never answers stays silent.
        var answeredEmpty = false
        for handler in queryHandlers.values {
            var answered = false
            var retrievedObjects: [CoatyObject] = []
            let request = QueryResponderRequest(snapshot: snapshot) { objects in
                answered = true
                retrievedObjects.append(contentsOf: objects)
            }
            try await handler(request)
            guard !retrievedObjects.isEmpty else {
                answeredEmpty = answeredEmpty || answered
                continue
            }
            let rawObjects = try retrievedObjects.map { try JSONSerialization.jsonObject(with: Data(jsonRaw($0))) }
            return .response(try codec.encode(["objects": rawObjects], family: .retrieve))
        }
        return answeredEmpty ? .response(try codec.encode(["objects": [Any]()], family: .retrieve)) : .noResponse
    }
}

@MainActor
public final class CommunicationManager {
    public let namespace: String
    public let identity: Identity
    /// One Axoloty runtime with its transport. Axoloty can't restart a runtime
    /// that ended, so a lost one is replaced as a whole.
    private struct Link {
        let runtime: AxolotyRuntime
        let transport: any AxolotyRuntimeTransport
        let eventStreams: [RuntimeEventStream]
    }

    private var link: Link
    private let makeLink: @MainActor () throws -> Link
    private var runtime: AxolotyRuntime { link.runtime }
    private var transport: any AxolotyRuntimeTransport { link.transport }
    let codec: AxolotyPayloadCodec
    private var startTask: Task<Void, Error>?
    private var stopTask: Task<Void, Never>?
    private var stateContinuations: [UUID: AsyncStream<CommunicationState>.Continuation] = [:]
    private var advertiseContinuations: [UUID: (objectType: String?, continuation: AsyncStream<AdvertiseEventSnapshot>.Continuation)] = [:]
    private var deadvertiseContinuations: [UUID: AsyncStream<DeadvertiseEventSnapshot>.Continuation] = [:]
    private var presenceContinuations: [UUID: AsyncStream<PresenceEvent>.Continuation] = [:]
    private var presenceOrder = PresenceOrder()
    private let objectCapacity: Int
    private var responseContinuations: [UUID: (correlationID: String, continuation: AsyncStream<ResponseEventSnapshot>.Continuation)] = [:]
    private var channelContinuations: [UUID: (channelID: String, continuation: AsyncStream<ChannelEventSnapshot>.Continuation)] = [:]
    private var rawEventContinuations: [UUID: AsyncStream<GnosticRawWireEvent>.Continuation] = [:]
    private let dispatch: CompatibilityDispatch
    private var eventTasks: [Task<Void, Never>] = []
    private static let reconnectInitialDelay: Duration = .milliseconds(250)
    private static let reconnectMaximumDelay: Duration = .seconds(10)
    private static let transportRecoveryLimit: Duration = .seconds(10)
    private var supervisionTask: Task<Void, Never>?
    /// How often ``noteLosses()`` runs without a report of a lost connection.
    nonisolated static let lossCheckInterval: Duration = .seconds(5)
    private var lossCheckTask: Task<Void, Never>?
    /// How many sent messages of all runtimes may be lost, as named in the log.
    private(set) var loggedLosses: UInt64 = 0
    /// The part of ``loggedLosses`` that the current runtime counted.
    private var loggedRuntimeLosses: UInt64 = 0
    /// The received messages that this runtime had dropped while it was connected.
    private var knownReceiveDrops: UInt64 = 0
    /// True from the moment the supervisor commits to a recovery until it has
    /// returned. Shutdown waits for the cancelled attempt to finish cleanup.
    private var recoveryActive = false
    /// How long shutdown waits for an in-flight reconnect attempt to return.
    var reconnectSettleTimeout: Duration = .seconds(5)
    /// How long `stopAndWait()` waits for the whole teardown. Every call it
    /// makes into Axoloty and MQTT (`transport.stop()`, `runtime.stop()`) can
    /// in principle suspend without end, so this bound does not depend on
    /// them returning. At the bound, `stopAndWait()` logs the phase that was
    /// running and returns; the teardown keeps running unowned.
    var shutdownTimeout: Duration = .seconds(10)
    /// The teardown phase that is running, for the log when the bound trips.
    private var drainPhase = "not started"
    private func phase(_ name: String) { drainPhase = name }
    /// Runs inside the teardown, where Axoloty's `runtime.stop()` runs. A test
    /// uses it to stand in for a call that never returns.
    var drainHookForTesting: (@MainActor () async -> Void)?
    /// The operations of one reconnect attempt, so a test can stand in for
    /// Axoloty's `reconnect()` and replay its suspensions deterministically.
    struct ReconnectAttemptControls {
        /// Axoloty's `reconnect()`.
        var reconnect: @MainActor () async -> Void
        /// Whether the runtime has finished stopping.
        var runtimeHasStopped: @MainActor () async -> Bool
    }
    var reconnectAttempt: @MainActor (ReconnectAttemptControls) async -> Void = { await $0.reconnect() }
    private var currentAdvertisements: [String: [UInt8]] = [:]
    private var leasedAdvertisements: [String: [UInt8]] = [:]
    private var presencePublications: Task<Void, Never>?
    private var pendingPresenceIDs: Set<String> = []
    nonisolated static let zenohLeaseMS: UInt32 = 45_000
    /// How many objects one participant advertises on Zenoh.
    ///
    /// Participants on Axoloty 1.4 or older see at most 64 objects of a
    /// namespace. Two Nodes with this many each leave them no more places.
    nonisolated static let zenohProjectionCapacity = 32
    /// How many objects the runtime tracks on MQTT. The identity of this
    /// participant takes one of the places. Axoloty allows 256, but the limit of
    /// a Node is part of its contract (ADR 0022).
    nonisolated static let mqttObjectTableSize = 64
    /// How many objects this participant advertises.
    private var projectionCapacity: Int { usesZenoh ? Self.zenohProjectionCapacity : Self.mqttObjectTableSize - 1 }
    /// Timelines that are not advertised, with their newest value. The newest
    /// Timelines are advertised, and clients reach the others through the Node.
    private var waitingTimelines: [String: [UInt8]] = [:]
    /// The last change or use of each Timeline of this Node. A Runtime instance
    /// or Workspace takes the place of the oldest Timeline when no place is
    /// free, because no Turn runs without them.
    private var timelineDates: [String: Date] = [:]
    /// The Timelines on which a Turn runs.
    private var runningTimelines: Set<String> = []
    private var isRuntimeReady = false
    private var isStarted = false

    /// The call operations a Node answers. The architecture fitness test reads
    /// this list, so it inspects what production registers rather than a copy.
    nonisolated static let registeredCallOperations = [
        GnosticWorkspaceProtocol.invocationOperation,
        TurnProvider.turnOperation,
        TurnProvider.replayOperation,
        TurnProvider.cancelOperation,
        PermissionProvider.responseOperation,
        WorkspaceOpsProvider.listOperation,
        WorkspaceOpsProvider.attachOperation,
        WorkspaceOpsProvider.detachOperation,
        SessionConfigProvider.operation,
        SessionConfigProvider.optionsOperation,
        TimelineStatusProvider.statusOperation,
        TimelineHistoryProvider.historyOperation,
        TimelineManagementProvider.createOperation,
        TimelineManagementProvider.listOperation,
        TimelineManagementProvider.updateOperation,
        TimelineManagementProvider.projectRootsOperation,
        DiagnosticsProvider.nodeOperation,
        DiagnosticsProvider.runtimeInstanceOperation,
        DiagnosticsProvider.timelineOperation,
    ]

    /// The channels a Node subscribes to for named events.
    nonisolated static let registeredChannelIdentifiers = [
        PermissionProvider.responseChannel,
        TurnProvider.updateChannel,
        SessionConfigProvider.updates,
    ]

    public convenience init(identity: Identity, communicationOptions: CommunicationOptions, commonOptions: CommonOptions?) throws {
        if let endpoint = communicationOptions.zenohEndpoint {
            try self.init(identity: identity, namespace: communicationOptions.namespace ?? "-", zenohEndpoint: endpoint)
            return
        }
        guard let mqtt = communicationOptions.mqttClientOptions else { throw AxolotyError.invalidArgument(argument: "mqttClientOptions", reason: "is required") }
        let configuration = try MQTTBindingConfiguration(
            maximumPayloadBytes: GnosticWirePayload.maximumBytes,
            base: .init(
                host: mqtt.host, port: mqtt.port, usesTLS: mqtt.enableSSL, username: mqtt.username, password: mqtt.password
            )
        )
        try self.init(identity: identity, namespace: communicationOptions.namespace ?? "-") {
            try MQTTBinding(configuration: configuration)
        }
    }

    package convenience init(identity: Identity, namespace: String, zenohEndpoint: String) throws {
        #if Zenoh && (os(Linux) || os(macOS))
        try self.init(identity: identity, namespace: namespace) {
            try ZenohBinding(configuration: .init(
                connectEndpoints: [zenohEndpoint], maximumPayloadBytes: GnosticWirePayload.maximumBytes
            ))
        }
        #else
        throw AxolotyError.invalidConfiguration(option: "transport", reason: "Zenoh requires a build with the Zenoh trait")
        #endif
    }

    init(
        identity: Identity, namespace: String, zenohObjectCapacity: Int? = nil,
        makeTransport: @escaping @MainActor () throws -> any AxolotyRuntimeTransport
    ) throws {
        self.identity = identity; self.namespace = namespace
        guard let objectUUID = UUID(uuidString: identity.objectId.string) else {
            throw AxolotyError.invalidArgument(argument: "identity", reason: "objectId is not a UUID")
        }
        let runtimeIdentity = try RuntimeIdentity(id: uuid16(objectUUID), name: identity.name)
        let transport = try makeTransport()
        let codec = AxolotyPayloadCodec(profile: transport.wireProfile)
        // On Zenoh the table also holds the objects of all other participants.
        let defaults = try RuntimeCapacities()
        let capacities = try RuntimeCapacities(
            hosted: RuntimeHostedLimits(maximumPayloadBytes: GnosticWirePayload.maximumBytes),
            base: RuntimeCapacities(
                handlersInFlight: Self.handlerCapacity,
                protocolMaximumTopicBytes: GnosticWirePayload.maximumTopicBytes,
                protocolMaximumObjects: codec.profile == .axoloty1CBOR
                    ? (zenohObjectCapacity ?? defaults.protocolMaximumObjects) : Self.mqttObjectTableSize
            )
        )
        objectCapacity = capacities.protocolMaximumObjects
        self.codec = codec
        let dispatch = CompatibilityDispatch(codec: codec, participantID: identity.objectId.string)
        self.dispatch = dispatch
        let build: @MainActor (any AxolotyRuntimeTransport) throws -> Link = { transport in
            try Self.link(
                transport: transport, identity: runtimeIdentity, namespace: namespace,
                capacities: capacities, dispatch: dispatch
            )
        }
        link = try build(transport)
        makeLink = { try build(try makeTransport()) }
    }

    /// How many inbound requests run at once.
    ///
    /// Axoloty drops a request that finds no free slot, and its sender waits
    /// for the whole deadline. A Turn holds its slot until it ends, so Turns
    /// may use only part of the slots: a cancel or a status request always
    /// finds one.
    ///
    /// Each running request also keeps its message in Axoloty, which holds a
    /// limited number of them. The others stay free for messages that arrive.
    nonisolated static let handlerCapacity = 32
    /// How many Turn requests may wait for their Turn at once.
    nonisolated static let turnRequestCapacity = 16
    /// Turn slots beyond ``turnRequestCapacity``, which answer that the Node is busy.
    nonisolated static let refusedTurnCapacity = 4

    private static func link(
        transport: any AxolotyRuntimeTransport, identity: RuntimeIdentity, namespace: String,
        capacities: RuntimeCapacities, dispatch: CompatibilityDispatch
    ) throws -> Link {
        var builder: RuntimeBuilder
        if transport.wireProfile == .axoloty1CBOR {
            builder = try RuntimeBuilder(
                identity: identity, namespace: namespace, capacities: capacities,
                presence: RuntimePresenceConfiguration(leaseMS: zenohLeaseMS)
            )
        } else {
            builder = try RuntimeBuilder(identity: identity, namespace: namespace, capacities: capacities)
        }
        for operation in registeredCallOperations {
            let limit = operation == TurnProvider.turnOperation ? turnRequestCapacity + refusedTurnCapacity : 16
            try builder.respond(to: .call(operation: operation), maximumConcurrentInvocations: limit) { invocation in
                try await dispatch.handleCall(invocation)
            }
        }
        // Every other operation. The first responder that matches takes a Call, and a
        // busy one has no fallback, so this one must come after the named operations.
        try builder.respond(to: .call(operation: nil), maximumConcurrentInvocations: 4) { invocation in
            try await dispatch.handleCall(invocation)
        }
        try builder.respond(to: .discover, maximumConcurrentInvocations: 16) { invocation in
            try await dispatch.handleDiscover(invocation)
        }
        try builder.respond(to: .query, maximumConcurrentInvocations: 16) { invocation in
            try await dispatch.handleQuery(invocation)
        }
        let advertise = try builder.events(matching: .family(.advertise), buffering: .dropOldest(capacity: 64))
        let deadvertise = try builder.events(matching: .family(.deadvertise), buffering: .dropOldest(capacity: 64))
        let resolve = try builder.events(matching: .family(.resolve), buffering: .dropOldest(capacity: 64))
        let retrieves = try builder.events(matching: .family(.retrieve), buffering: .dropOldest(capacity: 64))
        let returns = try builder.events(matching: .family(.returnEvent), buffering: .dropOldest(capacity: 64))
        let calls = try builder.events(matching: .family(.call), buffering: .dropOldest(capacity: 64))
        let namedChannels = try registeredChannelIdentifiers.map {
            try builder.events(matching: .channel(identifier: $0), buffering: .dropOldest(capacity: 64))
        }
        // The remaining families and a family-wide channel selector feed the
        // diagnostic raw stream. A consumer cannot know an arbitrary channel
        // identifier in advance, so the channel selector matches the family
        // instead of one identifier.
        let discovers = try builder.events(matching: .family(.discover), buffering: .dropOldest(capacity: 64))
        let queries = try builder.events(matching: .family(.query), buffering: .dropOldest(capacity: 64))
        let updates = try builder.events(matching: .family(.update), buffering: .dropOldest(capacity: 64))
        let completes = try builder.events(matching: .family(.complete), buffering: .dropOldest(capacity: 64))
        let allChannels = try builder.events(matching: .family(.channel), buffering: .dropOldest(capacity: 64))
        return Link(
            runtime: AxolotyRuntime(definition: try builder.finish(), transport: transport),
            transport: transport,
            // The named channels follow the six leading families, in the order of
            // `registeredChannelIdentifiers`; `startEventPumps` reads them back.
            eventStreams: [advertise, deadvertise, resolve, retrieves, returns, calls]
                + namedChannels
                + [discovers, queries, updates, completes, allChannels]
        )
    }

    /// An event with the time at which Axoloty delivered it.
    struct RelayedEvent: Sendable {
        let value: RuntimeEventValue
        /// PresenceOrder compares delivery with Axoloty's own expiry events.
        let deliveredAtMS: UInt32
        /// Catalog evidence predates both the runtime and relay queues.
        let receivedAt: SuspendingClock.Instant

        init(
            value: RuntimeEventValue, now: SuspendingClock.Instant = .now,
            uptimeNanoseconds: UInt64 = DispatchTime.now().uptimeNanoseconds
        ) {
            self.value = value
            deliveredAtMS = CommunicationManager.uptimeMS(uptimeNanoseconds)
            // Axoloty truncates uptime to wrapping milliseconds. Map the start
            // of its receipt tick, so even a same-tick dequeue cannot move
            // pre-loss evidence past a disconnect or a free-table sample.
            let ticks = deliveredAtMS &- value.context.receiptTimeMS
            receivedAt = now - .milliseconds(ticks) - .nanoseconds(uptimeNanoseconds % 1_000_000)
        }
    }

    private var relayedEvents: [AsyncStream<RelayedEvent>] = []
    private var relayTasks: [Task<Void, Never>] = []

    public func start() throws {
        guard !isStarted else { return }
        isStarted = true
        let runtime = self.runtime
        startTask = Task { @MainActor [self] in
            do {
                let diagnostics = await runtime.diagnostics()
                guard self.isStarted, !Task.isCancelled else { throw CancellationError() }
                await dispatch.attach(runtime: runtime)
                self.startEventRelays()
                try await runtime.start()
                guard self.isStarted, !Task.isCancelled else { throw CancellationError() }
                self.isRuntimeReady = true
                self.emitState(.online)
                self.startEventPumps()
                if self.codec.profile == .axoloty1CBOR { self.observePresenceExpiries() }
                await self.flushPendingAdvertisements()
                guard self.isStarted else { return }
                self.lossCheckTask = Task { @MainActor [weak self] in
                    while (try? await Task.sleep(for: Self.lossCheckInterval)) != nil {
                        guard let self else { return }
                        await self.noteLosses()
                    }
                }
                self.supervisionTask = Task { @MainActor [weak self] in
                    var diagnostics = diagnostics
                    while true {
                        guard await self?.supervise(diagnostics) == true,
                              let next = await self?.replaceEndedRuntime() else { return }
                        diagnostics = next
                    }
                }
            } catch {
                self.emitState(.offline)
                throw error
            }
        }
    }

    /// Follows one runtime's connection until that runtime cannot go on or
    /// shutdown began.
    ///
    /// - Returns: Whether a new runtime must take its place.
    private func supervise(_ diagnostics: AsyncStream<RuntimeDiagnostic>) async -> Bool {
        for await diagnostic in diagnostics {
            guard isStarted, !Task.isCancelled else { return false }
            if await runtimeHasEnded() { return true }
            if transport.capabilities.contains(.recoveryNotifications) {
                // Axoloty drops diagnostics that find their stream full, so the
                // state counts too, and not only a report of the change.
                var state = await runtime.state()
                if isRuntimeReady, diagnostic.kind == .transportFailed || state == .reconnecting {
                    isRuntimeReady = false
                    emitState(.offline)
                    ServeLogging.warn("broker connection lost", component: "transport")
                    await noteLosses()
                    guard isStarted, !Task.isCancelled else { return false }
                }
                if !isRuntimeReady, state == .reconnecting {
                    let recovers = await transportRecovers(after: diagnostic)
                    guard isStarted, !Task.isCancelled else { return false }
                    guard recovers else { return true }
                    // The transport survived these drops. Read them with the
                    // state: the next loss can come before `noteLosses()` does.
                    let snapshot = await runtime.diagnosticsSnapshot()
                    state = await runtime.state()
                    if snapshot.lifecycle.current == .running {
                        knownReceiveDrops = max(knownReceiveDrops, snapshot.receiveDrops)
                    }
                }
                if !isRuntimeReady, state == .running {
                    isRuntimeReady = true
                    await flushPendingAdvertisements()
                    guard isStarted, !Task.isCancelled else { return false }
                    emitState(.online)
                    ServeLogging.makeLogger(label: "\(ServeLogging.subsystem).transport").info("broker connection regained")
                    await noteLosses()
                    guard isStarted, !Task.isCancelled else { return false }
                }
            } else {
                let state = await runtime.state()
                guard diagnostic.kind == .transportFailed || state == .reconnecting else { continue }
                await recoverConnection()
                if await runtimeHasEnded() { return true }
            }
        }
        return await runtimeHasEnded()
    }

    /// Waits for a transport that restores a lost connection by itself.
    ///
    /// A Zenoh session finds a router that came back. It stays lost after its
    /// receive queue was full, or when its receive loop ended.
    private func transportRecovers(after diagnostic: RuntimeDiagnostic) async -> Bool {
        if case let .transportFailure(failure)? = diagnostic.observation, failure.code == .capacityExceeded { return false }
        // Axoloty can drop the diagnostic that names the full queue. It also counts
        // it, with damaged messages, so a new drop shortens the wait.
        let lostSamples = await runtime.diagnosticsSnapshot().receiveDrops > knownReceiveDrops
        let deadline = ContinuousClock.now + (lostSamples ? .seconds(1) : Self.transportRecoveryLimit)
        while await runtime.state() == .reconnecting {
            guard ContinuousClock.now < deadline else { return false }
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return false }
        }
        return await !runtimeHasEnded()
    }

    /// Whether the runtime stopped by itself. Axoloty ends a runtime whose
    /// queue of received frames overflows.
    private func runtimeHasEnded() async -> Bool {
        switch await runtime.state() {
        case .failed, .stopping, .stopped, .closed: true
        case .initialized, .starting, .running, .reconnecting: false
        }
    }

    /// Starts a new runtime in place of one that cannot go on, and retries
    /// until one runs. Turns, handlers and advertised objects live outside the
    /// runtime, so they continue.
    ///
    /// - Returns: The new runtime's diagnostics, or `nil` when shutdown began.
    private func replaceEndedRuntime() async -> AsyncStream<RuntimeDiagnostic>? {
        guard isStarted, !Task.isCancelled else { return nil }
        recoveryActive = true
        defer { recoveryActive = false }
        if isRuntimeReady {
            isRuntimeReady = false
            emitState(.offline)
        }
        await noteLosses()
        ServeLogging.warn("the Axoloty runtime cannot go on (for example, too many messages arrived at once); starting a new one", component: "transport")
        var delay = Self.reconnectInitialDelay
        while true {
            let ended = link
            await ended.runtime.stop()
            await ended.transport.stop()
            // The stop can count more messages.
            await noteLosses()
            do { try await Task.sleep(for: delay) } catch { return nil }
            guard isStarted, !Task.isCancelled else { return nil }
            endEventDelivery()
            leasedAdvertisements.removeAll()
            announcedPayloads.removeAll()
            do {
                let next = try makeLink()
                link = next
                loggedRuntimeLosses = 0
                knownReceiveDrops = 0
                let diagnostics = await next.runtime.diagnostics()
                await dispatch.attach(runtime: next.runtime)
                startEventRelays()
                try await next.runtime.start()
                guard isStarted, !Task.isCancelled else {
                    // Shutdown overtook the attempt and may have stopped only
                    // the runtime before this one.
                    await next.runtime.stop()
                    await next.transport.stop()
                    return nil
                }
                isRuntimeReady = true
                startEventPumps()
                if usesZenoh { observePresenceExpiries() }
                await flushPendingAdvertisements()
                guard isStarted, !Task.isCancelled else { return nil }
                emitState(.online)
                ServeLogging.makeLogger(label: "\(ServeLogging.subsystem).transport").info("a new Axoloty runtime is running")
                return diagnostics
            } catch {
                ServeLogging.warn("a new Axoloty runtime did not start: \(error)", component: "transport")
                delay = min(delay * 2, Self.reconnectMaximumDelay)
            }
        }
    }

    private func endEventDelivery() {
        (relayTasks + eventTasks).forEach { $0.cancel() }
        relayTasks.removeAll()
        eventTasks.removeAll()
        relayedEvents.removeAll()
        // The next runtime can count its receipt times from another start.
        presenceOrder = PresenceOrder()
    }

    /// Logs how many sent messages a lost connection may have taken.
    ///
    /// Axoloty gives no diagnostic when a router stalls and comes back at once.
    /// Only its counter shows that loss, so a timer calls this too.
    private func noteLosses() async {
        let runtime = self.runtime
        let snapshot = await runtime.diagnosticsSnapshot()
        guard runtime === self.runtime else { return }
        if snapshot.possiblyLostFrames > loggedRuntimeLosses {
            let losses = snapshot.possiblyLostFrames - loggedRuntimeLosses
            ServeLogging.warn("up to \(losses) sent messages may be lost", component: "transport")
            loggedLosses += losses
            loggedRuntimeLosses = snapshot.possiblyLostFrames
        }
        if snapshot.lifecycle.current == .running { knownReceiveDrops = max(knownReceiveDrops, snapshot.receiveDrops) }
    }

    private func recoverConnection() async {
        recoveryActive = true
        defer { recoveryActive = false }
        guard await runtime.state() == .reconnecting, isStarted, !Task.isCancelled else { return }
        isRuntimeReady = false
        emitState(.offline)
        ServeLogging.warn("broker connection lost", component: "transport")
        await noteLosses()
        var delay = Self.reconnectInitialDelay
        while isStarted && !Task.isCancelled {
            do { try await Task.sleep(for: delay) } catch { return }
            guard isStarted && !Task.isCancelled else { return }
            ServeLogging.makeLogger(label: "\(ServeLogging.subsystem).transport").info("broker reconnect attempt started")
            let runtime = self.runtime
            let transport = self.transport
            await reconnectAttempt(.init(
                reconnect: { await runtime.reconnect() },
                runtimeHasStopped: { await runtime.state() == .stopped }
            ))
            guard isStarted && !Task.isCancelled else {
                // Shutdown overtook the attempt. MQTTBinding.stop() joins an
                // in-flight connect before releasing the connection.
                await transport.stop()
                return
            }
            let state = await runtime.state()
            guard isStarted, !Task.isCancelled else { return }
            if await runtimeHasEnded() { return }
            if state == .running {
                isRuntimeReady = true
                await flushPendingAdvertisements()
                guard isStarted, !Task.isCancelled else { return }
                emitState(.online)
                ServeLogging.makeLogger(label: "\(ServeLogging.subsystem).transport").info("broker connection regained")
                return
            }
            ServeLogging.warn("broker reconnect attempt failed", component: "transport")
            delay = min(delay * 2, Self.reconnectMaximumDelay)
        }
    }

    /// Moves received events out of Axoloty as they arrive.
    ///
    /// The unread events of all streams share a limited number of bytes in
    /// Axoloty, and the main actor can be busy for a while. The relays don't run
    /// on it, so they free these bytes at once. A relay keeps the newest 64
    /// events, as a stream of Axoloty does, and more of those that describe the
    /// objects of peers. It also notes the delivery time, which must not include
    /// the time that the main actor was busy.
    private func startEventRelays() {
        guard relayedEvents.isEmpty else { return }
        for (index, stream) in link.eventStreams.enumerated() {
            // Axoloty reports an object that it tracks only once, so a lost
            // Advertise, Deadvertise or Resolve leaves the catalog incomplete.
            let relay = Self.relay(stream, capacity: index < 3 ? 1_024 : 64)
            relayedEvents.append(relay.events)
            relayTasks.append(relay.task)
        }
    }

    nonisolated static func relay(
        _ stream: some AsyncSequence<RuntimeEventValue, Never> & Sendable, capacity: Int = 64
    ) -> (events: AsyncStream<RelayedEvent>, task: Task<Void, Never>) {
        let relay = AsyncStream<RelayedEvent>.makeStream(bufferingPolicy: .bufferingNewest(capacity))
        let task = Task.detached {
            for await value in stream {
                relay.continuation.yield(RelayedEvent(value: value))
            }
            relay.continuation.finish()
        }
        return (relay.stream, task)
    }

    private func startEventPumps() {
        guard eventTasks.isEmpty else { return }
        let eventStreams = relayedEvents
        var entries: [(RuntimeEventFamily, String?, AsyncStream<RelayedEvent>)] = [
            (.advertise, nil, eventStreams[0]),
            (.deadvertise, nil, eventStreams[1]),
            (.resolve, nil, eventStreams[2]),
            (.retrieve, nil, eventStreams[3]),
            (.returnEvent, nil, eventStreams[4]),
            (.call, nil, eventStreams[5]),
        ]
        for (offset, identifier) in Self.registeredChannelIdentifiers.enumerated() {
            entries.append((.channel, identifier, eventStreams[6 + offset]))
        }
        let rest = 6 + Self.registeredChannelIdentifiers.count
        entries += [
            (.discover, nil, eventStreams[rest]),
            (.query, nil, eventStreams[rest + 1]),
            (.update, nil, eventStreams[rest + 2]),
            (.complete, nil, eventStreams[rest + 3]),
            (.channel, nil, eventStreams[rest + 4]),
        ]
        for (family, channelID, stream) in entries {
            eventTasks.append(Task { @MainActor [weak self] in
                guard let self else { return }
                for await event in stream {
                    self.emit(
                        event.value, family: family, channelID: channelID,
                        deliveredAtMS: event.deliveredAtMS, receivedAt: event.receivedAt
                    )
                }
            })
        }
    }

    private func observePresenceExpiries() {
        let runtime = self.runtime
        eventTasks.append(Task { @MainActor [weak self] in
            await Self.report(await runtime.presenceExpiries(), to: { self })
        })
    }

    /// - Parameter manager: Returns `nil` when the owner is gone, so that a stream
    ///   without an expiry does not keep it.
    static func report(
        _ expiries: AsyncStream<RuntimePresenceExpiry>, to manager: @MainActor () -> CommunicationManager?
    ) async {
        for await expiry in expiries {
            guard let manager = manager(), !Task.isCancelled else { return }
            await manager.settle(expiry)
        }
    }

    /// Reports an expired lease a moment later. An advertisement that Axoloty
    /// received before the expiry can still wait in its queue, and a Node that
    /// is lost for a moment ends the Turns that run on it. An advertisement that
    /// waits longer than this still reports a living Node as lost for a moment.
    private func settle(_ expiry: RuntimePresenceExpiry) async {
        let elapsed = max(0, Int32(bitPattern: Self.uptimeMS() &- expiry.atMS))
        // The time counts from the expiry, so many at once wait together.
        try? await Task.sleep(for: .milliseconds(max(0, Self.expirySettleMS - elapsed)), clock: .suspending)
        guard !Task.isCancelled else { return }
        emit(expiry)
    }

    private static let expirySettleMS: Int32 = 500

    /// The clock of Axoloty's receipt and expiry times. It wraps at 32 bits.
    nonisolated static func uptimeMS(_ nanoseconds: UInt64 = DispatchTime.now().uptimeNanoseconds) -> UInt32 {
        UInt32(truncatingIfNeeded: nanoseconds / 1_000_000)
    }

    /// Reports an expired lease, unless the peer advertised the object again
    /// since. The two arrive through separate streams, and Axoloty takes both
    /// times from one clock.
    func emit(_ expiry: RuntimePresenceExpiry) {
        let sourceID = uuid(expiry.sourceID).uuidString.lowercased()
        let objectID = uuid(expiry.objectID).uuidString.lowercased()
        guard presenceOrder.admitExpiry(of: objectID, from: sourceID, expiredAtMS: expiry.atMS) else { return }
        let event = DeadvertiseEventSnapshot(sourceId: sourceID, objectIds: [objectID])
        let renewed = sourceID == objectID
            ? presenceOrder.readvertisedObjects(from: sourceID, after: expiry.atMS) : []
        emitDeadvertise(event, as: .expired(event, preserving: renewed))
    }

    public func startAndWaitUntilReady() async throws { try start(); try await finishStart() }
    /// Waits for a start that already began, and throws the reason when it failed.
    package func finishStart() async throws { try await startTask?.value }
    public func stop() {
        let runtimeWasReady = isRuntimeReady
        isRuntimeReady = false
        isStarted = false
        supervisionTask?.cancel()
        supervisionTask = nil
        lossCheckTask?.cancel()
        lossCheckTask = nil
        emitState(.offline)
        // Coaty-era compatibility entry point: it must stay synchronous, so
        // it cannot await. The teardown handle is stored on `stopTask` instead
        // of being an unowned `Task`, and `stopAndWait()` joins it. #267 keeps
        // this site detached deliberately; an owner that controls teardown
        // awaits `stopAndWait()`.
        _ = beginStop(runtimeWasReady: runtimeWasReady)
    }

    func stopAndWait() async {
        let runtimeWasReady = isRuntimeReady
        isRuntimeReady = false
        isStarted = false
        supervisionTask?.cancel()
        supervisionTask = nil
        lossCheckTask?.cancel()
        lossCheckTask = nil
        emitState(.offline)
        let teardown = beginStop(runtimeWasReady: runtimeWasReady)
        let finished = await BoundedWait.run(timeout: shutdownTimeout) { () -> Bool in
            await teardown.value
            return true
        }
        if finished == nil {
            let phase = drainPhase
            ServeLogging.warn("shutdown did not finish within \(shutdownTimeout); abandoning it while in phase \"\(phase)\"", component: "transport")
        }
    }

    /// Starts one shared teardown or joins the in-flight one. The handle is
    /// owned here so the synchronous `stop()` compatibility path never strands
    /// an unowned task.
    @discardableResult
    private func beginStop(runtimeWasReady: Bool) -> Task<Void, Never> {
        if let stopTask { return stopTask }
        let task = Task { @MainActor in
            await self.drain(runtimeWasReady: runtimeWasReady)
        }
        stopTask = task
        return task
    }

    private func drain(runtimeWasReady: Bool) async {
        // A ready runtime with no reconnect in flight owns shutdown ordering:
        // it must drain its deadvertisements before the transport
        // disconnects. Otherwise the runtime has no lifecycle to drain, so
        // close the transport first to release a pending start. MQTTBinding
        // fails that continuation before it awaits socket teardown, so a
        // broker handshake cannot hold the lifecycle owner until its
        // deadline.
        if runtimeWasReady && !recoveryActive {
            phase("runtime stop begin")
            await drainHookForTesting?()
            await runtime.stop()
            phase("runtime stop end")
        } else {
            phase("first transport stop begin")
            await transport.stop()
            phase("first transport stop end")
            phase("runtime stop begin")
            await drainHookForTesting?()
            await runtime.stop()
            phase("runtime stop end")
            phase("waiting for the reconnect attempt begin")
            await settleReconnectAttempt()
            phase("waiting for the reconnect attempt end (recoveryActive \(recoveryActive))")
        }
        // The MQTT close barrier drains an in-flight connect.
        phase("final transport stop begin")
        await transport.stop()
        phase("final transport stop end")
        // The timer ended before, and the stop can count more messages.
        await noteLosses()
        phase("finished")
        presencePublications?.cancel()
        announcer?.cancel()
        pendingAnnouncements.removeAll()
        announcedPayloads.removeAll()
        unplacedAnnouncements.removeAll()
        advertisedAt.removeAll()
        pendingPresenceIDs.removeAll()
        leasedAdvertisements.removeAll()
        channelEvents.removeAll()
        endEventDelivery()
    }

    /// Waits for the supervisor to leave `recoverConnection()`.
    ///
    /// The wait is bounded by `reconnectSettleTimeout`. At the bound,
    /// shutdown logs a warning and returns; the attempt then closes the
    /// transport itself when it returns, because `recoverConnection()` sees
    /// that shutdown began.
    private func settleReconnectAttempt() async {
        let deadline = ContinuousClock.now + reconnectSettleTimeout
        while recoveryActive {
            guard ContinuousClock.now < deadline else {
                ServeLogging.warn("reconnect attempt still running at shutdown; it closes the transport when it returns", component: "transport")
                return
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    public func observeCommunicationStateStream() async -> AsyncStream<CommunicationState> {
        let id = UUID(); let pair = AsyncStream<CommunicationState>.makeStream(bufferingPolicy: .bufferingNewest(8)); stateContinuations[id] = pair.continuation
        pair.continuation.onTermination = { [weak self] _ in Task { @MainActor in self?.stateContinuations[id] = nil } }
        return pair.stream
    }

    public func observeAdvertiseStream(withObjectType objectType: String) async throws -> AsyncStream<AdvertiseEventSnapshot> { subscribeAdvertise(objectType: objectType) }
    public func observeAdvertiseStream() async -> AsyncStream<AdvertiseEventSnapshot> { subscribeAdvertise(objectType: nil) }
    public func observeDeadvertiseStream() async -> AsyncStream<DeadvertiseEventSnapshot> { subscribeDeadvertise() }
    public func observeChannelStream(channelId: String) async throws -> AsyncStream<ChannelEventSnapshot> { subscribeChannel(channelID: channelId) }

    /// Observes every raw wire event this manager receives, projected into a
    /// bounded, latest-biased diagnostic envelope.
    ///
    /// The stream is best-effort: it drops the oldest pending event when an
    /// observer falls behind, never blocks the runtime, and never persists or
    /// replays an event. It does not end with the manager, so callers cancel
    /// their iteration at shutdown.
    public func observeRawEventStream() async -> AsyncStream<GnosticRawWireEvent> {
        let pair = AsyncStream<GnosticRawWireEvent>.makeStream(bufferingPolicy: .bufferingNewest(64))
        let id = UUID()
        rawEventContinuations[id] = pair.continuation
        pair.continuation.onTermination = { [weak self] _ in Task { @MainActor in self?.rawEventContinuations[id] = nil } }
        return pair.stream
    }

    var usesZenoh: Bool { codec.profile == .axoloty1CBOR }

    public func publishDiscover(_ event: DiscoverEvent) async -> AsyncStream<ResponseEventSnapshot> {
        await publishDiscover(event, timeoutMS: nil)
    }

    func publishDiscover(_ event: DiscoverEvent, timeoutMS: UInt32?) async -> AsyncStream<ResponseEventSnapshot> {
        guard let payload = try? codec.encode(Data(event.payload), family: .discover) else { return .init { $0.finish() } }
        let id = UUID()
        return await openResponses(
            to: .discover(correlationID: uuid16(id), payload: payload, timeoutMS: timeoutMS), correlationID: id
        )
    }

    public func publishQuery(_ event: QueryEvent, timeout: Duration = .seconds(5)) async -> AsyncStream<ResponseEventSnapshot> {
        guard let payload = try? codec.encode(Data(event.payload), family: .query) else { return .init { $0.finish() } }
        let id = UUID()
        return await openResponses(
            to: .query(correlationID: uuid16(id), payload: payload, timeoutMS: Self.milliseconds(timeout)), correlationID: id
        )
    }

    /// Sends a Discover or Query. Its stream gives the request's slot back
    /// when the reader stops, and has already ended if Axoloty refused it.
    private func openResponses(
        to request: RuntimeRequest, correlationID id: UUID
    ) async -> AsyncStream<ResponseEventSnapshot> {
        let responses = subscribeResponse(correlationID: id) { [runtime] in
            await runtime.cancel(correlationID: uuid16(id))
        }
        let receipt = await runtime.request(request)
        guard receipt == .accepted else {
            ServeLogging.warn("request not sent: \(receipt)", component: "transport")
            return .init { $0.finish() }
        }
        return responses
    }

    /// Sends one Call and waits for its answer.
    ///
    /// Axoloty refuses a Call while the connection recovers or its request
    /// table is full. Nothing was sent then, so the Call is offered again
    /// until `timeout`.
    ///
    /// - Parameter provider: The identity whose answer counts, or `nil` for the
    ///   first answer of any peer. An answer of another peer is ignored.
    /// - Throws: ``RequestNotSentError`` when no peer has seen the Call,
    ///   ``RemoteCallFailure`` when the peer reports an error, and an
    ///   `AxolotyError` when no answer arrives in time.
    public func call(
        operation: String, parameters: String? = nil, context: ObjectFilter? = nil, answeredBy provider: String? = nil,
        timeout: Duration
    ) async throws -> UnaryCallResult {
        var payload: [String: Any] = [:]
        if let parameters { payload["parameters"] = try JSONSerialization.jsonObject(with: Data(parameters.utf8)) }
        if let context { payload["filter"] = try filterObject(context) }
        let response = try await exchange(
            operation: operation,
            payload: try codec.encode(
                payload, family: .call, maximumBytes: AxolotyPayloadCodec.maximumBytes(forOperation: operation, family: .call)
            ),
            answeredBy: provider,
            timeout: timeout
        )
        guard let envelope = response.decodePayload(ReturnEnvelope.self) else {
            return UnaryCallResult(result: response.payload, executionInfo: nil, sourceId: response.sourceId)
        }
        guard let error = envelope.error else {
            return UnaryCallResult(result: envelope.result ?? "null", executionInfo: envelope.executionInfo, sourceId: response.sourceId)
        }
        throw RemoteCallFailure(code: error.code, message: error.message)
    }

    private func exchange(
        operation: String, payload: [UInt8], answeredBy provider: String?, timeout: Duration
    ) async throws -> ResponseEventSnapshot {
        let id = UUID()
        let responses = subscribeResponse(correlationID: id)
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while true {
            // Checked before every offer, so a Call whose caller has given up
            // isn't offered again.
            try Task.checkCancellation()
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else {
                ServeLogging.warn("Call \(operation) not sent before its deadline", component: "transport")
                throw RequestNotSentError(retryable: true)
            }
            guard isStarted else { throw RequestNotSentError(retryable: true) }
            // Axoloty refuses every Call while the connection recovers. On MQTT
            // nothing reads its diagnostics until recovery ends, so refusals
            // would fill them. Zenoh recovers on its own and leaves this false.
            if !recoveryActive {
                let receipt = await runtime.request(.call(
                    correlationID: uuid16(id), operation: operation, payload: payload, timeoutMS: Self.milliseconds(remaining)
                ))
                if receipt == .accepted { break }
                let refusal = RequestRefusal(receipt)
                guard refusal == .transient else {
                    ServeLogging.warn("Call \(operation) not sent: \(receipt)", component: "transport")
                    throw RequestNotSentError(retryable: refusal != .invalid)
                }
            }
            try await Task.sleep(for: min(remaining, Self.refusedCallInterval))
        }
        // Axoloty holds the slot until it is cancelled, answered or not.
        do {
            let response = try await firstResponse(
                from: responses, answeredBy: provider, timeout: ContinuousClock.now.duration(to: deadline)
            )
            await runtime.cancel(correlationID: uuid16(id))
            return response
        } catch {
            await runtime.cancel(correlationID: uuid16(id))
            throw error
        }
    }

    /// A full table can deliver peer objects without a corresponding expiry.
    func isObjectTableFull() async -> Bool {
        await runtime.diagnosticsSnapshot().activeObjects >= objectCapacity
    }

    /// Axoloty's request counters, so a test can wait for a full table or a refusal.
    func runtimeDiagnosticsForTesting() async -> RuntimeDiagnostics { await runtime.diagnosticsSnapshot() }

    private static let refusedCallInterval: Duration = .milliseconds(100)

    private static func milliseconds(_ duration: Duration) -> UInt32 {
        let (seconds, attoseconds) = duration.components
        return UInt32(clamping: max(1, seconds * 1_000 + attoseconds / 1_000_000_000_000_000))
    }

    public func publishAdvertise(_ event: AdvertiseEvent) {
        publishAdvertise(event.object)
    }

    public func publishAdvertise(_ object: CoatyObject) {
        _ = publishProjections(stageAdvertisement(object))
    }

    func readvertiseDiscoverableObjectAndWait(_ object: CoatyObject) async {
        await waitForPresence(publishProjections(stageAdvertisement(object)))
    }

    /// Advertises each of these objects with its newest value, or withdraws it
    /// if this Node does not advertise it any more.
    private func publishProjections(_ ids: Set<String>) -> Task<Void, Never> {
        guard !ids.isEmpty else { return Task {} }
        if usesZenoh { return schedulePresence(for: ids) }
        return Task {
            for id in ids {
                if let payload = currentAdvertisements[id] {
                    await dispatch.storeAdvertisedObject(id: id, payload: payload)
                } else {
                    await dispatch.removeAdvertisedObject(id: id)
                }
            }
            await announce(ids).value
        }
    }

    /// Publishes the newest projection of each object on MQTT, or withdraws the
    /// object if it is gone. One task does this, so the changes of an object
    /// cannot overtake each other.
    @discardableResult
    private func announce(_ ids: Set<String>) -> Task<Void, Never> {
        pendingAnnouncements.formUnion(ids)
        if let announcer { return announcer }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.sendAnnouncements()
        }
        announcer = task
        return task
    }

    private var pendingAnnouncements: Set<String> = []
    private var announcer: Task<Void, Never>?
    /// The objects that Axoloty holds for this Node on MQTT, with what peers
    /// know of them. The value is `nil` if a lost connection makes that unknown.
    private var announcedPayloads: [String: [UInt8]?] = [:]
    /// Objects that found no place among those that Axoloty holds.
    private var unplacedAnnouncements: Set<String> = []
    /// Counts connections, so that a receipt from an earlier one is not recorded.
    private var announcementEpoch = 0

    private func sendAnnouncements() async {
        defer { announcer = nil }
        // Withdrawals free places, so they go first.
        while isRuntimeReady, !Task.isCancelled,
              let id = pendingAnnouncements.first(where: { currentAdvertisements[$0] == nil }) ?? pendingAnnouncements.first {
            pendingAnnouncements.remove(id)
            guard await sendAnnouncement(of: id) else {
                // The next connection announces every object.
                pendingAnnouncements.insert(id)
                return
            }
        }
    }

    /// Finishes one object before the next one starts. Otherwise another object
    /// could take the place of a changed one between its two halves.
    ///
    /// - Returns: `false` when the connection ended first.
    private func sendAnnouncement(of id: String) async -> Bool {
        unplacedAnnouncements.remove(id)
        var isDuplicate = false
        var leftPlace = false
        var refusals = 0
        var isInDoubt = false
        while isRuntimeReady, !Task.isCancelled {
            let desired = currentAdvertisements[id]
            let held = announcedPayloads[id]
            // Axoloty refuses a second Advertise of an object that was not withdrawn.
            let withdraws: Bool
            switch (desired, held) {
            case (nil, nil):
                // A removed object leaves its place to one that waits.
                if leftPlace, let next = unplacedAnnouncements.popFirst() { pendingAnnouncements.insert(next) }
                return true
            case (nil, _): withdraws = true
            case (_, nil): withdraws = isDuplicate
            case (_, .some(nil)): withdraws = isDuplicate || isInDoubt
            case let (desired?, .some(known?)):
                if desired == known { return true }
                withdraws = true
            }
            let receipt: RuntimeReceipt
            if withdraws {
                guard await waitToWithdraw(id) else { return false }
                guard currentAdvertisements[id] == desired else { continue }
                guard let withdrawal = try? codec.encode(["objectIds": [id]], family: .deadvertise) else { return true }
                receipt = await runtime.publish(.deadvertise(withdrawal))
            } else if let desired {
                let epoch = announcementEpoch
                receipt = await runtime.publish(.advertise(desired))
                if receipt == .accepted {
                    advertisedAt[id] = .now
                    announcedPayloads[id] = .some(epoch == announcementEpoch ? desired : nil)
                }
            } else {
                return true
            }
            switch receipt {
            case .accepted:
                if withdraws {
                    announcedPayloads[id] = nil
                    isDuplicate = false
                    leftPlace = true
                }
            case .rejected(.protocol(.duplicate)) where !withdraws:
                isDuplicate = true
            case .rejected(.protocol(.malformedFrame)) where withdraws && !isDuplicate:
                // Axoloty does not hold the object, for example in a new runtime.
                announcedPayloads[id] = nil
            case .rejected(.notRunning):
                return false
            case .rejected(.capacityExceeded) where held == nil && announcedPayloads.count >= projectionCapacity:
                // The identity of this Node takes a place too.
                unplacedAnnouncements.insert(id)
                ServeLogging.warn("object \(id) is not advertised until another one goes: a Node can advertise \(projectionCapacity)", component: "transport")
                return true
            case .rejected(.capacityExceeded), .rejected(.staleTransport):
                // Axoloty can drop an object that it accepted during an outage.
                // With more objects than places, one of them has none. The
                // answer to a withdrawal tells whether it is this one.
                refusals += 1
                isInDoubt = refusals >= 50 && announcedPayloads.count > projectionCapacity
                // A full send queue drains soon.
                do { try await Task.sleep(for: .milliseconds(20)) } catch { return false }
            default:
                ServeLogging.warn("the change of object \(id) was not announced: \(receipt)", component: "transport")
                return true
            }
        }
        return false
    }

    private var advertisedAt: [String: ContinuousClock.Instant] = [:]
    /// The least time between an Advertise of an object and its withdrawal.
    /// Peers read a withdrawal that arrives in the same millisecond as an
    /// Advertise as the first half of a change. See ``PresenceOrder``.
    private static let withdrawalDelay: Duration = .milliseconds(50)

    /// - Returns: `false` when the connection ended first.
    private func waitToWithdraw(_ id: String) async -> Bool {
        if let sentAt = advertisedAt.removeValue(forKey: id), .now - sentAt < Self.withdrawalDelay {
            do { try await Task.sleep(until: sentAt + Self.withdrawalDelay, clock: .continuous) } catch { return false }
        }
        return isRuntimeReady && !Task.isCancelled
    }

    /// - Returns: The objects to publish or withdraw.
    private func stageAdvertisement(_ object: CoatyObject) -> Set<String> {
        let id = object.objectId.string
        do {
            let raw = try JSONSerialization.jsonObject(with: Data(jsonRaw(object)))
            var envelope = ["object": raw]
            if usesZenoh {
                // Reserve the largest owner epoch encoding before replacing a valid lease.
                envelope["leaseMS"] = Self.zenohLeaseMS
                envelope["ownerEpoch"] = Int.max
            }
            let payload = try advertisementPayload(envelope, of: object)
            if object.objectType == GnosticObjectType.timeline {
                let changedAt = (object as? GnosticTimelineObject)?.updatedAt ?? .now
                timelineDates[id] = max(changedAt, timelineDates[id] ?? .distantPast)
            }
            return place(payload, for: id)
        } catch {
            if usesZenoh {
                ServeLogging.warn("Zenoh projection \(id) could not be encoded: \(error)", component: "transport")
            }
            return []
        }
    }

    /// The contract revision is information (#1042). A Runtime instance whose
    /// advertisement has no room for it goes without it, and stays discoverable.
    private func advertisementPayload(_ envelope: [String: Any], of object: CoatyObject) throws -> [UInt8] {
        do {
            return try codec.encode(envelope, family: .advertise)
        } catch {
            guard object.objectType == GnosticObjectType.runtimeInstance,
                  var fields = envelope["object"] as? [String: Any],
                  fields.removeValue(forKey: "contractRevision") != nil else { throw error }
            var smaller = envelope
            smaller["object"] = fields
            return try codec.encode(smaller, family: .advertise)
        }
    }

    /// Gives an object a place among the advertised ones. A Timeline waits if
    /// all places belong to newer Timelines or to other objects.
    ///
    /// - Returns: The objects to publish or withdraw.
    private func place(_ payload: [UInt8], for id: String) -> Set<String> {
        var changed: Set = [id]
        if currentAdvertisements[id] == nil, currentAdvertisements.count >= projectionCapacity {
            if let displaced = displaceOldestTimeline(for: id) {
                changed.insert(displaced)
            } else if timelineDates[id] != nil {
                waitingTimelines[id] = payload
                return []
            } else if usesZenoh {
                ServeLogging.warn("Zenoh projection limit (\(projectionCapacity)) reached for \(id)", component: "transport")
                return []
            }
        }
        waitingTimelines[id] = nil
        currentAdvertisements[id] = payload
        return changed
    }

    private func isOlder(_ first: String, than second: String) -> Bool {
        func rank(_ id: String) -> (Int, Date, String) {
            (runningTimelines.contains(id) ? 1 : 0, timelineDates[id] ?? .distantPast, id)
        }
        return rank(first) < rank(second)
    }

    /// Takes the place of the oldest advertised Timeline, which then waits.
    ///
    /// - Parameter id: The object that needs the place. A Timeline takes only
    ///   the place of an older one on which no Turn runs.
    /// - Returns: The Timeline to withdraw.
    private func displaceOldestTimeline(for id: String) -> String? {
        let candidates = timelineDates.keys.filter { currentAdvertisements[$0] != nil }
        guard let oldest = candidates.min(by: isOlder),
              timelineDates[id] == nil || (!runningTimelines.contains(oldest) && isOlder(oldest, than: id))
        else { return nil }
        waitingTimelines[oldest] = currentAdvertisements.removeValue(forKey: oldest)
        return oldest
    }

    /// Gives free places to the newest Timelines that wait for one.
    private func advertiseWaitingTimelines() -> Set<String> {
        let free = max(0, projectionCapacity - currentAdvertisements.count)
        let ids = waitingTimelines.keys.sorted { isOlder($1, than: $0) }.prefix(free)
        for id in ids { currentAdvertisements[id] = waitingTimelines.removeValue(forKey: id) }
        return Set(ids)
    }

    /// The objects that this Node advertises, or will advertise once it connects.
    var advertisedObjectIDs: Set<String> { Set(currentAdvertisements.keys) }

    /// Counts a Timeline as the newest one when a Turn starts on it. It keeps
    /// its place during the Turn: a Workspace on another Node accepts calls only
    /// for a Timeline that is advertised.
    ///
    /// Returns when a Timeline that was hidden is advertised, so that the first
    /// call of the Turn cannot arrive before it.
    func turnStarts(on timelineID: UUID) async {
        let id = timelineID.uuidString.lowercased()
        runningTimelines.insert(id)
        guard timelineDates[id] != nil else { return }
        timelineDates[id] = .now
        guard let payload = waitingTimelines[id] else { return }
        await waitForPresence(publishProjections(place(payload, for: id)))
    }

    /// Counts a Timeline as the newest one when its Turn ends. Another Timeline
    /// can now take its place, also one whose Turn found no place at its start.
    func turnEnds(on timelineID: UUID) {
        let id = timelineID.uuidString.lowercased()
        runningTimelines.remove(id)
        if timelineDates[id] != nil { timelineDates[id] = .now }
        guard let next = waitingTimelines.keys.max(by: isOlder), runningTimelines.contains(next),
              let payload = waitingTimelines[next] else { return }
        _ = publishProjections(place(payload, for: next))
    }

    /// Keeps a stop from advertising the objects that wait for a place, and those
    /// that have a place but are not sent yet.
    func dropWaitingObjects() {
        currentAdvertisements = currentAdvertisements.filter { id, _ in
            usesZenoh ? leasedAdvertisements[id] != nil : announcedPayloads.keys.contains(id)
        }
        waitingTimelines.removeAll()
        unplacedAnnouncements.removeAll()
    }

    /// Stage every withdrawal before yielding, then spend one shared presence budget.
    func withdrawForShutdown(_ objects: [CoatyObject]) async {
        dropWaitingObjects()
        let ids = Set(objects.map { $0.objectId.string })
        guard !ids.isEmpty else { return }
        for id in ids {
            timelineDates[id] = nil
            currentAdvertisements[id] = nil
        }
        await dispatch.removeAdvertisedObjects(ids: ids)
        await waitForPresence(publishProjections(ids))
    }

    func publishDeadvertise(_ object: CoatyObject) {
        let changed = unstageAdvertisement(of: object.objectId.string)
        Task { await dispatch.removeAdvertisedObject(id: object.objectId.string) }
        _ = publishProjections(changed)
    }

    func publishDeadvertiseAndWait(_ object: CoatyObject) async {
        let changed = unstageAdvertisement(of: object.objectId.string)
        await dispatch.removeAdvertisedObject(id: object.objectId.string)
        await waitForPresence(publishProjections(changed))
    }

    /// - Returns: The objects to publish or withdraw.
    private func unstageAdvertisement(of id: String) -> Set<String> {
        timelineDates[id] = nil
        waitingTimelines[id] = nil
        currentAdvertisements[id] = nil
        return advertiseWaitingTimelines().union([id])
    }

    /// Publishes channel events one at a time, in the order of these calls.
    public func publishChannel(_ event: ChannelEvent) {
        guard let payload = try? channelPayload(event, codec: codec) else { return }
        if channelEvents.count >= Self.channelEventCapacity {
            // Channel events are best effort: a Turn's reader replays what it missed.
            channelEvents.removeFirst()
            ServeLogging.warn("channel event dropped: \(Self.channelEventCapacity) events wait to be sent", component: "transport")
        }
        channelEvents.append(.channel(identifier: event.channelId, payload: payload))
        guard channelPublisher == nil else { return }
        channelPublisher = Task { @MainActor [weak self] in await self?.sendChannelEvents() }
    }

    private var channelEvents: [RuntimeOneWayOperation] = []
    private var channelPublisher: Task<Void, Never>?
    private static let channelEventCapacity = 1_024

    private func sendChannelEvents() async {
        defer { channelPublisher = nil }
        while !channelEvents.isEmpty {
            let event = channelEvents.removeFirst()
            // A full outbound queue clears as the transport sends. Any other
            // refusal, such as a lost connection, drops the event.
            var attempts = 0
            while await runtime.publish(event) == .rejected(.capacityExceeded), attempts < 100 {
                attempts += 1
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
    }

    public func registerCallHandler(operation: String, context: CoatyObject? = nil, handler: @escaping @Sendable (CallEventSnapshot) async throws -> CallHandlerResult) async throws -> CallHandlerRegistration {
        let id = UUID()
        await dispatch.addCallHandler(id: id, operation: operation, providerID: context?.objectId.string, handler: handler)
        return CallHandlerRegistration { [dispatch] in Task { await dispatch.removeCallHandler(id: id) } }
    }

    /// Makes this participant refuse a Call that names it and has no handler.
    /// A Node turns it on once it registered its operations, and off before it
    /// removes them.
    func setAnswersUnsupportedOperations(_ enabled: Bool) async {
        await dispatch.setAnswersUnsupportedOperations(enabled)
    }

    public func registerQueryResponder(handler: @escaping @Sendable (QueryResponderRequest) async throws -> Void) async -> QueryResponderRegistration {
        let id = UUID()
        await dispatch.addQueryHandler(id: id, handler: handler)
        return QueryResponderRegistration { [dispatch] in Task { await dispatch.removeQueryHandler(id: id) } }
    }

    private func emitState(_ state: CommunicationState) { stateContinuations.values.forEach { _ = $0.yield(state) } }

    private func flushPendingAdvertisements() async {
        if codec.profile == .axoloty1CBOR {
            _ = advertiseWaitingTimelines()
            let ids = Set(currentAdvertisements.keys).union(leasedAdvertisements.keys)
            await waitForPresence(schedulePresence(for: ids))
            return
        }
        // Peers can have dropped every object during an outage.
        announcementEpoch += 1
        announcedPayloads = announcedPayloads.mapValues { _ in nil }
        unplacedAnnouncements.removeAll()
        await waitForPresence(announce(Set(currentAdvertisements.keys)))
    }

    private func schedulePresence(for ids: Set<String>) -> Task<Void, Never> {
        pendingPresenceIDs.formUnion(ids)
        if let presencePublications { return presencePublications }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.drainPresence()
        }
        presencePublications = task
        return task
    }

    var waitForPresence: @MainActor (Task<Void, Never>) async -> Void = { task in
        _ = await BoundedWait.run(timeout: .seconds(1)) { await task.value }
    }

    private func drainPresence() async {
        defer { presencePublications = nil }
        while isRuntimeReady, !Task.isCancelled, !pendingPresenceIDs.isEmpty {
            let pending = pendingPresenceIDs
            pendingPresenceIDs.removeAll()
            var retry = false
            // Withdrawals free slots, so they go first. Timelines go last, the
            // newest before the others.
            func rank(_ id: String) -> Int {
                if currentAdvertisements[id] == nil { return 0 }
                return timelineDates[id] == nil ? 1 : 2
            }
            for id in pending.sorted(by: { rank($0) == rank($1) ? isOlder($1, than: $0) : rank($0) < rank($1) }) {
                guard isRuntimeReady, !Task.isCancelled else {
                    pendingPresenceIDs.formUnion(pending)
                    return
                }
                if await reconcilePresence(for: id) {
                    pendingPresenceIDs.insert(id)
                    retry = true
                }
            }
            if retry { try? await Task.sleep(for: .milliseconds(100)) }
        }
    }

    /// A changed projection withdraws its old lease before publishing the new
    /// bytes. Queue saturation is transient. Keep the desired ID pending until
    /// Axoloty accepts it or the binding goes offline.
    private func reconcilePresence(for id: String) async -> Bool {
        guard let objectID = UUID(uuidString: id) else { return false }
        if let published = leasedAdvertisements[id], currentAdvertisements[id] != published {
            guard await waitToWithdraw(id) else { return true }
        }
        let desired = currentAdvertisements[id]
        let published = leasedAdvertisements[id]
        guard desired != published else { return false }
        if published != nil {
            guard let withdrawal = try? codec.encode(["objectIds": [id]], family: .deadvertise) else { return false }
            let receipt = await runtime.publish(.deadvertise(withdrawal))
            guard receipt == .accepted else { return shouldRetryPresence(receipt) }
            guard !Task.isCancelled else { return false }
            leasedAdvertisements[id] = nil
            await dispatch.removeAdvertisedObject(id: id)
            // A changed object takes its own slot again.
            if currentAdvertisements[id] == nil { _ = schedulePresence(for: advertiseWaitingTimelines()) }
        }
        guard isRuntimeReady, currentAdvertisements[id] == desired, !Task.isCancelled,
              let desired, let object = codec.advertisedObject(in: desired) else { return false }
        // A queued withdrawal may still own a slot while a new object waits.
        guard leasedAdvertisements.count < Self.zenohProjectionCapacity else { return true }
        let receipt = await runtime.advertise(objectID: uuid16(objectID), object: object, leaseMS: Self.zenohLeaseMS)
        guard receipt == .accepted else { return shouldRetryPresence(receipt) }
        if !Task.isCancelled {
            leasedAdvertisements[id] = desired
            advertisedAt[id] = .now
            if currentAdvertisements[id] == desired {
                await dispatch.storeAdvertisedObject(id: id, payload: desired)
            }
        }
        return false
    }

    /// A new object of this participant takes the place of an object of another
    /// one when the table is full. A capacity refusal is therefore a full send
    /// queue, which drains soon.
    private func shouldRetryPresence(_ receipt: RuntimeReceipt) -> Bool {
        switch receipt {
        case .rejected(.capacityExceeded), .rejected(.notRunning): return true
        default:
            ServeLogging.warn("Zenoh projection reconciliation rejected: \(receipt)", component: "transport")
            return false
        }
    }

    private func emitDeadvertise(_ event: DeadvertiseEventSnapshot, as presence: PresenceEvent) {
        for continuation in deadvertiseContinuations.values { _ = continuation.yield(event) }
        for continuation in presenceContinuations.values { _ = continuation.yield(presence) }
    }

    private func subscribeAdvertise(objectType: String?) -> AsyncStream<AdvertiseEventSnapshot> {
        let pair = AsyncStream<AdvertiseEventSnapshot>.makeStream(bufferingPolicy: .bufferingNewest(64)); let id = UUID()
        advertiseContinuations[id] = (objectType, pair.continuation)
        pair.continuation.onTermination = { [weak self] _ in Task { @MainActor in self?.advertiseContinuations[id] = nil } }
        return pair.stream
    }

    private func subscribeDeadvertise() -> AsyncStream<DeadvertiseEventSnapshot> {
        let pair = AsyncStream<DeadvertiseEventSnapshot>.makeStream(bufferingPolicy: .bufferingNewest(64)); let id = UUID()
        deadvertiseContinuations[id] = pair.continuation
        pair.continuation.onTermination = { [weak self] _ in Task { @MainActor in self?.deadvertiseContinuations[id] = nil } }
        return pair.stream
    }

    /// Delivers advertisements and withdrawals in one queue, so that an
    /// observer applies them in the order in which they took effect.
    func observePresenceStream() -> AsyncStream<PresenceEvent> {
        let pair = AsyncStream<PresenceEvent>.makeStream(bufferingPolicy: .bufferingNewest(1_024)); let id = UUID()
        presenceContinuations[id] = pair.continuation
        pair.continuation.onTermination = { [weak self] _ in Task { @MainActor in self?.presenceContinuations[id] = nil } }
        return pair.stream
    }

    func subscribeResponse(
        correlationID: UUID, onEnd release: (@Sendable () async -> Void)? = nil
    ) -> AsyncStream<ResponseEventSnapshot> {
        // A Discover gets one answer for each object, and they can arrive at once.
        let pair = AsyncStream<ResponseEventSnapshot>.makeStream(bufferingPolicy: .bufferingNewest(1_024)); let id = UUID()
        responseContinuations[id] = (correlationID.uuidString.lowercased(), pair.continuation)
        pair.continuation.onTermination = { [weak self] _ in
            Task { @MainActor in
                self?.responseContinuations[id] = nil
                await release?()
            }
        }
        return pair.stream
    }

    private func subscribeChannel(channelID: String) -> AsyncStream<ChannelEventSnapshot> {
        let pair = AsyncStream<ChannelEventSnapshot>.makeStream(bufferingPolicy: .bufferingNewest(64)); let id = UUID()
        channelContinuations[id] = (channelID, pair.continuation)
        pair.continuation.onTermination = { [weak self] _ in Task { @MainActor in self?.channelContinuations[id] = nil } }
        return pair.stream
    }

    func emit(
        _ value: RuntimeEventValue, family: RuntimeEventFamily, channelID: String? = nil,
        deliveredAtMS: UInt32, receivedAt: SuspendingClock.Instant = .now
    ) {
        // A channel event reaches both the identifier-scoped pump and the
        // family-wide pump. Project the raw diagnostic once, from the
        // family-wide pump (no identifier), so an event is not duplicated.
        if family != .channel || channelID == nil {
            emitRaw(value, family: family, channelID: channelID)
        }
        // The typed stream conversion is kept below the transport/runtime
        // boundary. Unsupported family values are simply not projected.
        switch family {
        case .advertise:
            if let event = convertAdvertise(value),
               presenceOrder.admitAdvertisement(
                   of: event.object.objectId, from: event.sourceId,
                   receivedAtMS: value.context.receiptTimeMS, deliveredAtMS: deliveredAtMS
               ) {
                advertiseContinuations.values.forEach { if $0.objectType == nil || $0.objectType == event.object.objectType { _ = $0.continuation.yield(event) } }
                presenceContinuations.values.forEach { _ = $0.yield(.advertised(event, receivedAt: receivedAt)) }
            }
        case .deadvertise:
            if let event = convertDeadvertise(value) {
                let current = event.objectIds.filter {
                    presenceOrder.admitWithdrawal(
                        of: $0, from: event.sourceId,
                        receivedAtMS: value.context.receiptTimeMS, deliveredAtMS: deliveredAtMS
                    )
                }
                if !current.isEmpty {
                    let event = DeadvertiseEventSnapshot(sourceId: event.sourceId, objectIds: current)
                    emitDeadvertise(event, as: .withdrawn(event))
                }
            }
        case .resolve, .retrieve, .returnEvent:
            if let event = convertResponse(value, family: family) {
                responseContinuations.values.forEach { if $0.correlationID == event.correlationId { _ = $0.continuation.yield(event) } }
            }
        case .channel:
            if let channelID, let event = convertChannel(value, channelID: channelID) { channelContinuations.values.forEach { if $0.channelID == channelID { _ = $0.continuation.yield(event) } } }
        default: break
        }
    }

    /// Projects one normalized runtime event into the bounded diagnostic
    /// envelope. Nothing is computed when no raw observer is registered, so an
    /// unobserved session pays no projection cost.
    private func emitRaw(_ value: RuntimeEventValue, family: RuntimeEventFamily, channelID: String?) {
        guard !rawEventContinuations.isEmpty else { return }
        guard let event = rawEvent(value, family: family, channelID: channelID) else { return }
        for continuation in rawEventContinuations.values { _ = continuation.yield(event) }
    }

    private func rawEvent(_ value: RuntimeEventValue, family: RuntimeEventFamily, channelID: String?) -> GnosticRawWireEvent? {
        guard let kind = GnosticRawWireEventKind(family: family) else { return nil }
        let sourceId = uuid(value.context.sourceID).uuidString.lowercased()
        let correlationId = value.context.correlationID.map { uuid($0).uuidString.lowercased() }
        let channel = value.context.channelIdentifier ?? channelID
        var objectType: String?
        var targetObjectId: UUID?
        let payload: Data
        if family == .channel {
            guard let decoded = try? codec.decodeChannel(value.value, channelID: channel) else { return nil }
            payload = decoded.json
            let objects = decoded.envelope["objects"] as? [[String: Any]]
            if let object = snapshotObject(decoded.envelope["object"]) ?? objects?.lazy.compactMap(snapshotObject).first {
                objectType = object.objectType
                targetObjectId = UUID(uuidString: object.objectId)
            }
        } else {
            guard let json = try? codec.json(value.value, family: family) else { return nil }
            payload = json
        }
        switch family {
        case .advertise:
            if let object = objectSnapshot(value.value) {
                objectType = object.objectType
                targetObjectId = UUID(uuidString: object.objectId)
            }
        case .resolve, .retrieve, .returnEvent:
            if let object = convertResponse(value, family: family).flatMap({ $0.object ?? $0.objects?.first }) {
                objectType = object.objectType
                targetObjectId = UUID(uuidString: object.objectId)
            }
        case .call:
            targetObjectId = Self.filterTargetObjectID(convertCall(value)?.filter)
        default:
            break
        }
        return GnosticRawWireEvent(
            kind: kind,
            sourceId: sourceId,
            correlationId: correlationId,
            objectType: objectType,
            targetObjectId: targetObjectId,
            channelId: channel,
            payload: String(decoding: payload, as: UTF8.self)
        )
    }

    /// Reads the addressed object identity from an Axoloty object filter.
    private static func filterTargetObjectID(_ filter: String?) -> UUID? {
        guard let filter,
              let data = filter.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let conditions = root["conditions"] as? [Any],
              conditions.count == 2,
              let property = conditions[0] as? String,
              property == "objectId",
              let expression = conditions[1] as? [Any],
              expression.count == 2,
              let operatorCode = expression[0] as? Int,
              operatorCode == 7,
              let value = expression[1] as? String else { return nil }
        return UUID(uuidString: value)
    }

    private func convertAdvertise(_ value: RuntimeEventValue) -> AdvertiseEventSnapshot? { guard let object = objectSnapshot(value.value) else { return nil }; return .init(sourceId: uuid(value.context.sourceID).uuidString.lowercased(), object: object) }
    private func convertDeadvertise(_ value: RuntimeEventValue) -> DeadvertiseEventSnapshot? { guard let json = try? codec.object(value.value, family: .deadvertise), let ids = json["objectIds"] as? [String] else { return nil }; return .init(sourceId: uuid(value.context.sourceID).uuidString.lowercased(), objectIds: ids) }
    private func convertResponse(_ value: RuntimeEventValue, family: RuntimeEventFamily) -> ResponseEventSnapshot? {
        guard let data = try? codec.json(value.value, family: family) else { return nil }
        let payload = String(decoding: data, as: UTF8.self)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let objects = (json?["objects"] as? [[String: Any]])?.compactMap(snapshotObject)
        let eventType: String = switch family { case .resolve: "RSV"; case .retrieve: "RTV"; default: "RTN" }
        return .init(eventType: eventType, sourceId: uuid(value.context.sourceID).uuidString.lowercased(), correlationId: value.context.correlationID.map { uuid($0).uuidString.lowercased() }, payload: payload, object: snapshotObject(json?["object"]), objects: objects)
    }
    private func convertCall(_ value: RuntimeEventValue) -> CallEventSnapshot? { guard let json = try? codec.object(value.value, family: .call) else { return nil }; return .init(sourceId: uuid(value.context.sourceID).uuidString.lowercased(), correlationId: value.context.correlationID.map { uuid($0).uuidString.lowercased() }, operation: "", parameters: rawString(json["parameters"]), filter: rawString(json["filter"])) }
    private func convertChannel(_ value: RuntimeEventValue, channelID: String) -> ChannelEventSnapshot? {
        guard let json = try? codec.channelObject(value.value, channelID: channelID) else { return nil }
        let object = snapshotObject(json["object"])
        let objects = (json["objects"] as? [[String: Any]])?.compactMap(snapshotObject)
        let privateData = json["privateData"].flatMap(rawString)
        return .init(sourceId: uuid(value.context.sourceID).uuidString.lowercased(), object: object, objects: objects, channelId: channelID, eventTypeFilter: channelID, privateData: privateData)
    }
    private func objectSnapshot(_ bytes: [UInt8]) -> CoatyObjectSnapshot? { guard let envelope = try? codec.object(bytes, family: .advertise), let raw = envelope["object"] else { return nil }; return snapshotObject(raw) }
    private func snapshotObject(_ raw: Any?) -> CoatyObjectSnapshot? {
        guard let raw, let data = try? JSONSerialization.data(withJSONObject: raw), let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let id = json["objectId"] as? String, let type = json["objectType"] as? String, let name = json["name"] as? String else { return nil }
        return .init(objectId: id, coreType: CoreType(rawValue: json["coreType"] as? String ?? "CoatyObject") ?? .coatyObject, objectType: type, name: name, externalId: json["externalId"] as? String, parentObjectId: json["parentObjectId"] as? String, locationId: json["locationId"] as? String, isDeactivated: json["isDeactivated"] as? Bool, payload: String(decoding: data, as: UTF8.self))
    }
}


public struct UnaryCallResult: Equatable, Sendable { public let result: String; public let executionInfo: String?; public let sourceId: String? }
public struct RemoteCallFailure: Error, Equatable, Sendable { public let code: Int; public let message: String; public init(code: Int, message: String) { self.code = code; self.message = message } }

/// Axoloty refused a request before sending it, so no peer has seen it.
public struct RequestNotSentError: Error, Equatable, LocalizedError, Sendable {
    /// Whether the same request can succeed later. A full request table or a
    /// lost connection can recover; an invalid request can't.
    public let retryable: Bool
    public init(retryable: Bool) { self.retryable = retryable }

    public var errorDescription: String? {
        retryable
            ? "The request was not sent, so it did not run. Try again."
            : "The request was not sent because it is not valid."
    }
}

/// What a refused request can expect from another try.
private enum RequestRefusal {
    /// A full table or a recovering connection can clear within the deadline.
    case transient
    /// This connection has stopped, or never started.
    case disconnected
    /// The request itself is not valid.
    case invalid

    init(_ receipt: RuntimeReceipt) {
        self = switch receipt {
        case .rejected(.capacityExceeded), .rejected(.staleTransport),
             .rejected(.notRunning(.starting)), .rejected(.notRunning(.reconnecting)): .transient
        case .rejected(.notRunning): .disconnected
        default: .invalid
        }
    }
}

private struct ReturnEnvelope: Decodable {
    let result: String?
    let executionInfo: String?
    let error: ErrorEnvelope?

    private enum CodingKeys: String, CodingKey { case result, executionInfo, error }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let string = try? container.decode(String.self, forKey: .result) {
            result = string
        } else if let value = try? container.decode(NetworkDynamicValue.self, forKey: .result),
                  let data = try? JSONEncoder().encode(value) {
            result = String(decoding: data, as: UTF8.self)
        } else {
            result = nil
        }
        if let string = try? container.decode(String.self, forKey: .executionInfo) {
            executionInfo = string
        } else if let value = try? container.decode(NetworkDynamicValue.self, forKey: .executionInfo),
                  let data = try? JSONEncoder().encode(value) {
            executionInfo = String(decoding: data, as: UTF8.self)
        } else {
            executionInfo = nil
        }
        error = try container.decodeIfPresent(ErrorEnvelope.self, forKey: .error)
    }
}
private struct ErrorEnvelope: Decodable { let code: Int; let message: String }

private func firstResponse(
    from stream: AsyncStream<ResponseEventSnapshot>, answeredBy provider: String?, timeout: Duration
) async throws -> ResponseEventSnapshot {
    try await withThrowingTaskGroup(of: ResponseEventSnapshot?.self) { group in
        group.addTask {
            for await response in stream {
                if let provider, response.sourceId?.caseInsensitiveCompare(provider) != .orderedSame { continue }
                return response
            }
            return nil
        }
        group.addTask {
            try await Task.sleep(for: timeout)
            return nil
        }
        defer { group.cancelAll() }
        guard let response = try await group.next() ?? nil else {
            throw AxolotyError.runtime(code: .timedOut, reason: "The unary call timed out after \(timeout)")
        }
        return response
    }
}

private func channelPayload(_ event: ChannelEvent, codec: AxolotyPayloadCodec) throws -> [UInt8] {
    try codec.encodeChannel(channelEnvelope(event), channelID: event.channelId)
}

/// The complete envelope of a Channel event, as the wire carries it.
func channelEnvelope(_ event: ChannelEvent) throws -> [String: Any] {
    var value: [String: Any] = [:]
    if let object = event.object { value["object"] = try JSONSerialization.jsonObject(with: Data(jsonRaw(object))) }
    if let objects = event.objects { value["objects"] = try objects.map { try JSONSerialization.jsonObject(with: Data(jsonRaw($0))) } }
    if let privateData = event.privateData { value["privateData"] = privateData }
    return value
}

public struct ObjectFilter: Sendable {
    public let condition: ObjectFilterCondition
    public init(condition: ObjectFilterCondition) { self.condition = condition }
}

public struct ObjectFilterCondition: Sendable {
    public let property: ObjectFilterProperty
    public let expression: FilterExpression
    public init(property: ObjectFilterProperty, expression: FilterExpression) { self.property = property; self.expression = expression }
}

public struct ObjectFilterProperty: Sendable {
    public let name: String
    public init(_ name: String) { self.name = name }
}

public enum FilterExpression: Sendable { case equals(FilterOperand) }
public struct FilterOperand: Sendable { public let value: String; public init(_ value: String) { self.value = value } }

extension ObjectFilter {
    /// A call context that addresses one provider identity.
    public static func provider(_ providerID: String) -> ObjectFilter {
        ObjectFilter(condition: ObjectFilterCondition(
            property: ObjectFilterProperty("objectId"),
            expression: .equals(FilterOperand(providerID.lowercased()))
        ))
    }
}

private func filterObject(_ context: ObjectFilter) throws -> [String: Any] {
    let expression: [Any]
    switch context.condition.expression {
    case let .equals(operand): expression = [7, operand.value]
    }
    return ["conditions": [context.condition.property.name, expression]]
}

@MainActor
public final class Container {
    public private(set) var identity: Identity?
    public private(set) var communicationManager: CommunicationManager?
    private var lifecycleController: ObjectLifecycleController?
    private init(identity: Identity, communication: CommunicationManager, lifecycle: ObjectLifecycleController) { self.identity = identity; communicationManager = communication; lifecycleController = lifecycle }
    public static func resolve(components: Components, configuration: Configuration) throws -> Container {
        let name = configuration.common?.agentIdentity?["name"] as? String ?? "IdentityObject"
        let identity = Identity(name: name); let communication = try CommunicationManager(identity: identity, communicationOptions: configuration.communication, commonOptions: configuration.common); let lifecycle = ObjectLifecycleController(communication: communication); return Container(identity: identity, communication: communication, lifecycle: lifecycle)
    }
    /// Resolves a lifecycle controller by its registered name.
    ///
    /// - Parameter name: The controller name, as registered in ``Components``.
    /// - Returns: The controller, or `nil` when no controller has that name.
    public func controller(named name: String) -> ObjectLifecycleController? {
        name == "ObjectLifecycleController" ? lifecycleController : nil
    }
    public func startAndWaitUntilReady() async throws { try await communicationManager?.startAndWaitUntilReady() }
    public func shutdown() { communicationManager?.stop() }
    func shutdownAndWait() async { await communicationManager?.stopAndWait() }
}

private extension GnosticRawWireEventKind {
    /// Maps an Axoloty runtime family to its diagnostic kind. Families Gnostic
    /// does not observe are not projected.
    init?(family: RuntimeEventFamily) {
        switch family {
        case .advertise: self = .advertise
        case .deadvertise: self = .deadvertise
        case .discover: self = .discover
        case .resolve: self = .resolve
        case .query: self = .query
        case .retrieve: self = .retrieve
        case .update: self = .update
        case .complete: self = .complete
        case .call: self = .call
        case .returnEvent: self = .returnEvent
        case .channel: self = .channel
        case .associate, .ioValue: return nil
        }
    }
}
