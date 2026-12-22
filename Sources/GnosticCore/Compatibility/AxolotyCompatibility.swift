// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import AxolotyMQTT
import AxolotyProtocol
import AxolotyWire
#if Zenoh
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

public final class DiscoverResponderRegistration: @unchecked Sendable { // SAFETY: cancellation flag and closure are touched only by the owning actor.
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

public final class DiscoverResponderRequest: @unchecked Sendable { // SAFETY: snapshot is immutable; the resolve closure runs on the owning actor.
    public let snapshot: DiscoverEventSnapshot
    private let resolveAction: (CoatyObject) throws -> Void
    fileprivate init(snapshot: DiscoverEventSnapshot, resolve: @escaping (CoatyObject) throws -> Void) { self.snapshot = snapshot; resolveAction = resolve }
    public func resolve(object: CoatyObject) throws { try resolveAction(object) }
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

    func deadvertiseDiscoverableObjectAndWait(object: CoatyObject) async {
        await communication?.publishDeadvertiseAndWait(object)
    }
}

private actor CompatibilityDispatch {
    private struct CallHandler {
        let operation: String
        let providerID: String?
        let handler: @Sendable (CallEventSnapshot) async throws -> CallHandlerResult
    }

    private let codec: AxolotyPayloadCodec
    private var runtime: AxolotyRuntime?
    private var callHandlers: [UUID: CallHandler] = [:]
    private var discoverHandlers: [UUID: @Sendable (DiscoverResponderRequest) async throws -> Void] = [:]
    private var queryHandlers: [UUID: @Sendable (QueryResponderRequest) async throws -> Void] = [:]
    private var advertisedObjects: [String: [UInt8]] = [:]

    init(codec: AxolotyPayloadCodec) { self.codec = codec }

    func attach(runtime: AxolotyRuntime) { self.runtime = runtime }

    func addCallHandler(id: UUID, operation: String, providerID: String?, handler: @escaping @Sendable (CallEventSnapshot) async throws -> CallHandlerResult) {
        callHandlers[id] = CallHandler(operation: operation, providerID: providerID, handler: handler)
    }

    func removeCallHandler(id: UUID) { callHandlers[id] = nil }

    func addDiscoverHandler(id: UUID, handler: @escaping @Sendable (DiscoverResponderRequest) async throws -> Void) {
        discoverHandlers[id] = handler
    }

    func removeDiscoverHandler(id: UUID) { discoverHandlers[id] = nil }

    func storeAdvertisedObject(id: String, payload: [UInt8]) {
        advertisedObjects[id] = payload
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
        let json = try codec.object(delivery.payload, family: .call)
        let parameters = json["parameters"].flatMap(rawString)
        let filter = json["filter"].flatMap(rawString)
        let snapshot = CallEventSnapshot(
            sourceId: uuid(delivery.routingKey.sourceID).uuidString.lowercased(),
            correlationId: uuid(correlationID).uuidString.lowercased(),
            operation: operation,
            parameters: parameters,
            filter: filter
        )
        for entry in callHandlers.values {
            guard entry.operation == operation && matches(entry.providerID, filter: filter) else { continue }
            do {
                switch try await entry.handler(snapshot) {
                case let .success(result, executionInfo):
                    return .response(try codec.encodeReturn(result: result, executionInfo: executionInfo))
                case let .failure(code, message, _):
                    return .remoteError(code: UInt16(clamping: code), message: message)
                }
            } catch {
                throw error
            }
        }
        return .noResponse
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
        for handler in discoverHandlers.values {
            let request = DiscoverResponderRequest(snapshot: snapshot) { [codec] object in
                let objectPayload = try codec.encode(["object": JSONSerialization.jsonObject(with: Data(jsonRaw(object)))], family: .resolve)
                Task { _ = await runtime.respond(.resolve(correlationID: correlationID, payload: objectPayload)) }
            }
            try await handler(request)
        }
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
    private let runtime: AxolotyRuntime
    private let transport: any AxolotyRuntimeTransport
    let codec: AxolotyPayloadCodec
    private var startTask: Task<Void, Error>?
    private var stopTask: Task<Void, Never>?
    private var stateContinuations: [UUID: AsyncStream<CommunicationState>.Continuation] = [:]
    private var advertiseContinuations: [UUID: (objectType: String?, continuation: AsyncStream<AdvertiseEventSnapshot>.Continuation)] = [:]
    private var deadvertiseContinuations: [UUID: AsyncStream<DeadvertiseEventSnapshot>.Continuation] = [:]
    private var responseContinuations: [UUID: (correlationID: String, continuation: AsyncStream<ResponseEventSnapshot>.Continuation)] = [:]
    private var channelContinuations: [UUID: (channelID: String, continuation: AsyncStream<ChannelEventSnapshot>.Continuation)] = [:]
    private var rawEventContinuations: [UUID: AsyncStream<GnosticRawWireEvent>.Continuation] = [:]
    private let dispatch: CompatibilityDispatch
    private var eventTasks: [Task<Void, Never>] = []
    private static let reconnectInitialDelay: Duration = .milliseconds(250)
    private static let reconnectMaximumDelay: Duration = .seconds(10)
    private var supervisionTask: Task<Void, Never>?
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
    private var deferredPresenceIDs: Set<String> = []
    private var presenceCapacityGeneration = 0
    nonisolated static let zenohLeaseMS: UInt32 = 45_000
    private let zenohProjectionCapacity: Int
    private var isRuntimeReady = false
    private var isStarted = false

    /// The call operations a Node answers. The architecture fitness test reads
    /// this list, so it inspects what production registers rather than a copy.
    nonisolated static let registeredCallOperations = [
        GnosticWorkspaceProtocol.invocationOperation,
        AscendantTurnProvider.turnOperation,
        AscendantTurnProvider.replayOperation,
        AscendantTurnProvider.cancelOperation,
        AscendantPermissionProvider.responseOperation,
        WorkspaceOpsProvider.listOperation,
        WorkspaceOpsProvider.attachOperation,
        WorkspaceOpsProvider.detachOperation,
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
        AscendantPermissionProvider.responseChannel,
        AscendantTurnProvider.updateChannel,
    ]

    public convenience init(identity: Identity, communicationOptions: CommunicationOptions, commonOptions: CommonOptions?) throws {
        if let endpoint = communicationOptions.zenohEndpoint {
            try self.init(identity: identity, namespace: communicationOptions.namespace ?? "-", zenohEndpoint: endpoint)
            return
        }
        guard let mqtt = communicationOptions.mqttClientOptions else { throw AxolotyError.invalidArgument(argument: "mqttClientOptions", reason: "is required") }
        let transport = try MQTTBinding(configuration: .init(
            host: mqtt.host, port: mqtt.port, usesTLS: mqtt.enableSSL, username: mqtt.username, password: mqtt.password
        ))
        try self.init(identity: identity, namespace: communicationOptions.namespace ?? "-", transport: transport)
    }

    package convenience init(identity: Identity, namespace: String, zenohEndpoint: String) throws {
        #if Zenoh
        let transport = try ZenohBinding(connectEndpoint: zenohEndpoint)
        try self.init(identity: identity, namespace: namespace, transport: transport)
        #else
        throw AxolotyError.invalidConfiguration(option: "transport", reason: "Zenoh requires a build with the Zenoh trait")
        #endif
    }

    private init(identity: Identity, namespace: String, transport: any AxolotyRuntimeTransport) throws {
        self.identity = identity; self.namespace = namespace
        let codec = AxolotyPayloadCodec(profile: transport.wireProfile)
        self.codec = codec
        let dispatch = CompatibilityDispatch(codec: codec)
        self.dispatch = dispatch
        guard let objectUUID = UUID(uuidString: identity.objectId.string) else {
            throw AxolotyError.invalidArgument(argument: "identity", reason: "objectId is not a UUID")
        }
        let runtimeIdentity = try RuntimeIdentity(id: uuid16(objectUUID), name: identity.name)
        let capacities = try RuntimeCapacities(
            protocolMaximumPayloadBytes: GnosticWirePayload.maximumBytes,
            protocolMaximumTopicBytes: GnosticWirePayload.maximumTopicBytes
        )
        // The runtime uses one presence slot for its own identity.
        zenohProjectionCapacity = capacities.protocolMaximumObjects - 1
        var builder: RuntimeBuilder
        if codec.profile == .axoloty1CBOR {
            builder = try RuntimeBuilder(
                identity: runtimeIdentity, namespace: namespace, capacities: capacities,
                presence: RuntimePresenceConfiguration(leaseMS: Self.zenohLeaseMS)
            )
        } else {
            builder = try RuntimeBuilder(identity: runtimeIdentity, namespace: namespace, capacities: capacities)
        }
        for operation in Self.registeredCallOperations {
            try builder.respond(to: .call(operation: operation), maximumConcurrentInvocations: 16) { invocation in
                try await dispatch.handleCall(invocation)
            }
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
        let namedChannels = try Self.registeredChannelIdentifiers.map {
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
        self.transport = transport
        self.runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
        // The named channels follow the six leading families, in the order of
        // `registeredChannelIdentifiers`; `startEventPumps` reads them back.
        self.eventStreams = [advertise, deadvertise, resolve, retrieves, returns, calls]
            + namedChannels
            + [discovers, queries, updates, completes, allChannels]
    }

    private var eventStreams: [RuntimeEventStream]

    public func start() throws {
        guard !isStarted else { return }
        isStarted = true
        let runtime = self.runtime
        startTask = Task { @MainActor [self] in
            do {
                let diagnostics = await runtime.diagnostics()
                guard self.isStarted, !Task.isCancelled else { throw CancellationError() }
                await dispatch.attach(runtime: runtime)
                try await runtime.start()
                guard self.isStarted, !Task.isCancelled else { throw CancellationError() }
                self.isRuntimeReady = true
                self.emitState(.online)
                self.startEventPumps()
                if self.codec.profile == .axoloty1CBOR { self.observePresenceExpiries() }
                await self.flushPendingAdvertisements()
                guard self.isStarted else { return }
                self.supervisionTask = Task { @MainActor [weak self] in
                    for await diagnostic in diagnostics {
                        guard let self, !Task.isCancelled else { return }
                        guard self.isStarted else { continue }
                        if self.transport.capabilities.contains(.recoveryNotifications) {
                            switch diagnostic.kind {
                            case .transportFailed where self.isRuntimeReady:
                                self.isRuntimeReady = false
                                self.emitState(.offline)
                            case .reconnected where !self.isRuntimeReady:
                                self.isRuntimeReady = true
                                await self.flushPendingAdvertisements()
                                guard self.isStarted, !Task.isCancelled else { return }
                                self.emitState(.online)
                            default: break
                            }
                        } else if diagnostic.kind == .transportFailed {
                            await self.recoverConnection()
                        }
                    }
                }
            } catch {
                self.emitState(.offline)
                throw error
            }
        }
    }

    private func recoverConnection() async {
        recoveryActive = true
        defer { recoveryActive = false }
        guard await runtime.state() == .reconnecting, isStarted, !Task.isCancelled else { return }
        isRuntimeReady = false
        emitState(.offline)
        ServeLogging.warn("broker connection lost", component: "transport")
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

    private func startEventPumps() {
        guard eventTasks.isEmpty else { return }
        var entries: [(RuntimeEventFamily, String?, RuntimeEventStream)] = [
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
                for await value in stream { self.emit(value, family: family, channelID: channelID) }
            })
        }
    }

    private func observePresenceExpiries() {
        let runtime = self.runtime
        eventTasks.append(Task { @MainActor [weak self] in
            for await expiry in await runtime.presenceExpiries() {
                guard let self, !Task.isCancelled else { return }
                let event = DeadvertiseEventSnapshot(
                    sourceId: uuid(expiry.sourceID).uuidString.lowercased(),
                    objectIds: [uuid(expiry.objectID).uuidString.lowercased()]
                )
                self.emitDeadvertise(event)
            }
        })
    }

    public func startAndWaitUntilReady() async throws { try start(); try await startTask?.value }
    public func stop() {
        let runtimeWasReady = isRuntimeReady
        isRuntimeReady = false
        isStarted = false
        supervisionTask?.cancel()
        supervisionTask = nil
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
        phase("finished")
        presencePublications?.cancel()
        pendingPresenceIDs.removeAll()
        leasedAdvertisements.removeAll()
        deferredPresenceIDs.removeAll()
        eventTasks.forEach { $0.cancel() }
        eventTasks.removeAll()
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
    /// - Throws: ``RequestNotSentError`` when no peer has seen the Call,
    ///   ``RemoteCallFailure`` when the peer reports an error, and an
    ///   `AxolotyError` when no answer arrives in time.
    public func call(operation: String, parameters: String? = nil, context: ObjectFilter? = nil, timeout: Duration) async throws -> UnaryCallResult {
        var payload: [String: Any] = [:]
        if let parameters { payload["parameters"] = try JSONSerialization.jsonObject(with: Data(parameters.utf8)) }
        if let context { payload["filter"] = try filterObject(context) }
        let response = try await exchange(
            operation: operation, payload: try codec.encode(payload, family: .call), timeout: timeout
        )
        guard let envelope = response.decodePayload(ReturnEnvelope.self) else {
            return UnaryCallResult(result: response.payload, executionInfo: nil, sourceId: response.sourceId)
        }
        guard let error = envelope.error else {
            return UnaryCallResult(result: envelope.result ?? "null", executionInfo: envelope.executionInfo, sourceId: response.sourceId)
        }
        throw RemoteCallFailure(code: error.code, message: error.message)
    }

    private func exchange(operation: String, payload: [UInt8], timeout: Duration) async throws -> ResponseEventSnapshot {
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
            let response = try await firstResponse(from: responses, timeout: ContinuousClock.now.duration(to: deadline))
            await runtime.cancel(correlationID: uuid16(id))
            return response
        } catch {
            await runtime.cancel(correlationID: uuid16(id))
            throw error
        }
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
        guard let payload = stageAdvertisement(object) else { return }
        if usesZenoh {
            guard isRuntimeReady else { return }
            _ = schedulePresence(for: [object.objectId.string])
        } else {
            Task { [isRuntimeReady] in
                await dispatch.storeAdvertisedObject(id: object.objectId.string, payload: payload)
                if isRuntimeReady { _ = await runtime.publish(.advertise(payload)) }
            }
        }
    }

    func readvertiseDiscoverableObjectAndWait(_ object: CoatyObject) async {
        guard let payload = stageAdvertisement(object) else { return }
        if usesZenoh {
            guard isRuntimeReady else { return }
            await waitForPresence(schedulePresence(for: [object.objectId.string]))
        } else {
            await dispatch.storeAdvertisedObject(id: object.objectId.string, payload: payload)
            if isRuntimeReady { _ = await runtime.publish(.advertise(payload)) }
        }
    }
    private func stageAdvertisement(_ object: CoatyObject) -> [UInt8]? {
        let id = object.objectId.string
        if usesZenoh, currentAdvertisements[id] == nil, currentAdvertisements.count >= zenohProjectionCapacity {
            ServeLogging.warn("Zenoh projection limit (\(zenohProjectionCapacity)) reached for \(id)", component: "transport")
            return nil
        }
        do {
            let raw = try JSONSerialization.jsonObject(with: Data(jsonRaw(object)))
            var envelope = ["object": raw]
            if usesZenoh {
                // Reserve the largest owner epoch encoding before replacing a valid lease.
                envelope["leaseMS"] = Self.zenohLeaseMS
                envelope["ownerEpoch"] = Int.max
            }
            let payload = try codec.encode(envelope, family: .advertise)
            currentAdvertisements[id] = payload
            return payload
        } catch {
            if usesZenoh {
                ServeLogging.warn("Zenoh projection \(id) could not be encoded: \(error)", component: "transport")
            }
            return nil
        }
    }

    fileprivate func publishDeadvertise(_ object: CoatyObject) {
        currentAdvertisements[object.objectId.string] = nil
        Task { await dispatch.removeAdvertisedObject(id: object.objectId.string) }
        if codec.profile == .axoloty1CBOR {
            _ = schedulePresence(for: [object.objectId.string])
            return
        }
        guard let payload = try? codec.encode(["objectIds": [object.objectId.string]], family: .deadvertise) else { return }
        Task { _ = await runtime.publish(.deadvertise(payload)) }
    }

    fileprivate func publishDeadvertiseAndWait(_ object: CoatyObject) async {
        currentAdvertisements[object.objectId.string] = nil
        await dispatch.removeAdvertisedObject(id: object.objectId.string)
        if codec.profile == .axoloty1CBOR {
            await waitForPresence(schedulePresence(for: [object.objectId.string]))
            return
        }
        guard let payload = try? codec.encode(["objectIds": [object.objectId.string]], family: .deadvertise) else { return }
        _ = await runtime.publish(.deadvertise(payload))
    }
    public func publishChannel(_ event: ChannelEvent) { guard let payload = try? channelPayload(event, codec: codec) else { return }; Task { _ = await runtime.publish(.channel(identifier: event.channelId, payload: payload)) } }

    public func registerCallHandler(operation: String, context: CoatyObject? = nil, handler: @escaping @Sendable (CallEventSnapshot) async throws -> CallHandlerResult) async throws -> CallHandlerRegistration {
        let id = UUID()
        await dispatch.addCallHandler(id: id, operation: operation, providerID: context?.objectId.string, handler: handler)
        return CallHandlerRegistration { [dispatch] in Task { await dispatch.removeCallHandler(id: id) } }
    }

    public func registerDiscoverResponder(handler: @escaping @Sendable (DiscoverResponderRequest) async throws -> Void) async -> DiscoverResponderRegistration {
        let id = UUID()
        await dispatch.addDiscoverHandler(id: id, handler: handler)
        return DiscoverResponderRegistration { [dispatch] in Task { await dispatch.removeDiscoverHandler(id: id) } }
    }

    public func registerQueryResponder(handler: @escaping @Sendable (QueryResponderRequest) async throws -> Void) async -> QueryResponderRegistration {
        let id = UUID()
        await dispatch.addQueryHandler(id: id, handler: handler)
        return QueryResponderRegistration { [dispatch] in Task { await dispatch.removeQueryHandler(id: id) } }
    }

    private func emitState(_ state: CommunicationState) { stateContinuations.values.forEach { _ = $0.yield(state) } }

    private func flushPendingAdvertisements() async {
        if codec.profile == .axoloty1CBOR {
            let ids = Set(currentAdvertisements.keys).union(leasedAdvertisements.keys)
            await waitForPresence(schedulePresence(for: ids))
            return
        }
        let advertisements = currentAdvertisements
        for (id, payload) in advertisements {
            guard isStarted, isRuntimeReady, !Task.isCancelled else { return }
            // A withdrawal or replacement may have occurred while another
            // publication was suspended on the runtime actor.
            guard currentAdvertisements[id] == payload else { continue }
            _ = await runtime.publish(.advertise(payload))
        }
    }

    private func schedulePresence(for ids: Set<String>) -> Task<Void, Never> {
        pendingPresenceIDs.formUnion(ids)
        deferredPresenceIDs.subtract(ids)
        if let presencePublications { return presencePublications }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.drainPresence()
        }
        presencePublications = task
        return task
    }

    private func waitForPresence(_ task: Task<Void, Never>) async {
        _ = await BoundedWait.run(timeout: .seconds(1)) { await task.value }
    }

    private func drainPresence() async {
        defer { presencePublications = nil }
        while isRuntimeReady, !Task.isCancelled, !pendingPresenceIDs.isEmpty {
            let pending = pendingPresenceIDs
            pendingPresenceIDs.removeAll()
            var retry = false
            for id in pending {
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
        let desired = currentAdvertisements[id]
        let published = leasedAdvertisements[id]
        guard desired != published else { return false }
        if published != nil {
            guard let withdrawal = try? codec.encode(["objectIds": [id]], family: .deadvertise) else { return false }
            let receipt = await runtime.publish(.deadvertise(withdrawal))
            guard receipt == .accepted else { return await retryPresence(receipt) }
            guard !Task.isCancelled else { return false }
            leasedAdvertisements[id] = nil
            await dispatch.removeAdvertisedObject(id: id)
            presenceCapacityFreed()
        }
        guard isRuntimeReady, currentAdvertisements[id] == desired, !Task.isCancelled,
              let desired, let object = codec.advertisedObject(in: desired) else { return false }
        // A queued withdrawal may still own a slot while a new object waits.
        guard leasedAdvertisements.count < zenohProjectionCapacity else { return true }
        let receipt = await runtime.advertise(objectID: uuid16(objectID), object: object, leaseMS: Self.zenohLeaseMS)
        guard receipt == .accepted else { return await retryPresence(receipt, rejectedAdvertisementID: id) }
        if !Task.isCancelled {
            leasedAdvertisements[id] = desired
            if currentAdvertisements[id] == desired {
                await dispatch.storeAdvertisedObject(id: id, payload: desired)
            }
        }
        return false
    }

    private func retryPresence(_ receipt: RuntimeReceipt, rejectedAdvertisementID: String? = nil) async -> Bool {
        if receipt == .rejected(.capacityExceeded) {
            // A withdrawal does not reserve an object slot.
            guard let id = rejectedAdvertisementID else { return true }
            let generation = presenceCapacityGeneration
            let active = await runtime.diagnosticsSnapshot().activeObjects
            if active >= zenohProjectionCapacity + 1, generation == presenceCapacityGeneration {
                deferredPresenceIDs.insert(id)
                ServeLogging.warn("Zenoh presence table is full for projection \(id)", component: "transport")
                return false
            }
            return true
        }
        if case .rejected(.notRunning) = receipt { return true }
        ServeLogging.warn("Zenoh projection reconciliation rejected: \(receipt)", component: "transport")
        return false
    }

    private func presenceCapacityFreed() {
        presenceCapacityGeneration &+= 1
        guard isRuntimeReady, !deferredPresenceIDs.isEmpty else { return }
        _ = schedulePresence(for: deferredPresenceIDs)
    }

    private func emitDeadvertise(_ event: DeadvertiseEventSnapshot) {
        if usesZenoh { presenceCapacityFreed() }
        for continuation in deadvertiseContinuations.values { _ = continuation.yield(event) }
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

    private func subscribeResponse(
        correlationID: UUID, onEnd release: (@Sendable () async -> Void)? = nil
    ) -> AsyncStream<ResponseEventSnapshot> {
        let pair = AsyncStream<ResponseEventSnapshot>.makeStream(bufferingPolicy: .bufferingNewest(64)); let id = UUID()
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

    private func emit(_ value: RuntimeEventValue, family: RuntimeEventFamily, channelID: String? = nil) {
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
            if let event = convertAdvertise(value) { advertiseContinuations.values.forEach { if $0.objectType == nil || $0.objectType == event.object.objectType { _ = $0.continuation.yield(event) } } }
        case .deadvertise:
            if let event = convertDeadvertise(value) { emitDeadvertise(event) }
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
        guard let kind = GnosticRawWireEventKind(family: family), let payload = try? codec.json(value.value, family: family) else { return nil }
        let sourceId = uuid(value.context.sourceID).uuidString.lowercased()
        let correlationId = value.context.correlationID.map { uuid($0).uuidString.lowercased() }
        let channel = value.context.channelIdentifier ?? channelID
        var objectType: String?
        var targetObjectId: UUID?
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
        case .channel:
            if let channel, let event = convertChannel(value, channelID: channel),
               let object = event.object ?? event.objects?.first {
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
        guard let json = try? codec.object(value.value, family: .channel) else { return nil }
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

private func firstResponse(from stream: AsyncStream<ResponseEventSnapshot>, timeout: Duration) async throws -> ResponseEventSnapshot {
    try await withThrowingTaskGroup(of: ResponseEventSnapshot?.self) { group in
        group.addTask {
            for await response in stream {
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
    var value: [String: Any] = [:]
    if let object = event.object { value["object"] = try JSONSerialization.jsonObject(with: Data(jsonRaw(object))) }
    if let objects = event.objects { value["objects"] = try objects.map { try JSONSerialization.jsonObject(with: Data(jsonRaw($0))) } }
    if let privateData = event.privateData { value["privateData"] = privateData }
    return try codec.encode(value, family: .channel)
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
