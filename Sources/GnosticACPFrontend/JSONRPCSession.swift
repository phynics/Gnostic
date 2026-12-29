// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticACPWire
import GnosticProtocol
import GnosticCore

/// A single JSON-RPC session. It owns framing, lifecycle state, and request
/// cancellation; the injected handler owns domain semantics.
public actor JSONRPCSession {
    public enum State: Sendable, Equatable {
        case awaitingInitialize
        case initialized
        case stopped
    }

    public typealias RequestHandler = @Sendable (JSONRPCRequest) async throws -> GnosticJSONValue
    public typealias InitializeHandler = @Sendable () async throws -> GnosticJSONValue
    public typealias ResponseHandler = @Sendable (JSONRPCResponse) async -> Void
    public typealias Output = @Sendable (Data) -> Void

    private var framer = LFMessageFramer()
    private var state: State = .awaitingInitialize
    private var requests: [JSONRPCIdentifier: Task<Void, Never>] = [:]
    /// The `session/cancel` notifications that still run. The session waits for
    /// them, because the end of their prompt would hide its Turn from them.
    private var cancelNotifications: [UUID: Task<Void, Never>] = [:]
    /// An ordered reply makes its final selection and writes it in one
    /// synchronous step. A live update cannot slip between those operations.
    enum Reply: Sendable {
        case value(GnosticJSONValue)
        case ordered(@Sendable ((GnosticJSONValue) -> Void) throws -> Void)
    }

    typealias OrderedHandler = @Sendable (JSONRPCRequest) async throws -> Reply
    private let handler: OrderedHandler
    private let initializeHandler: InitializeHandler
    private let responseHandler: ResponseHandler?
    private let output: Output

    public init(handler: @escaping RequestHandler, output: @escaping Output) {
        self.init(handler: handler, output: output, initialize: {
            .dictionary([
                "protocolVersion": .integer(2),
                "capabilities": .dictionary(["cancellation": .boolean(true)]),
            ])
        })
    }

    public init(
        handler: @escaping RequestHandler,
        output: @escaping Output,
        initialize: @escaping InitializeHandler,
        notification: @escaping Output = { _ in },
        response: ResponseHandler? = nil
    ) {
        self.init(
            orderedHandler: { request in .value(try await handler(request)) },
            output: output, initialize: initialize, notification: notification, response: response
        )
    }

    init(
        orderedHandler: @escaping OrderedHandler,
        output: @escaping Output,
        initialize: @escaping InitializeHandler,
        notification: @escaping Output = { _ in },
        response: ResponseHandler? = nil
    ) {
        self.handler = orderedHandler
        initializeHandler = initialize
        self.output = output
        self.notification = notification
        responseHandler = response
    }

    private let notification: Output

    public func currentState() -> State { state }

    /// Accepts arbitrary stdin chunks; complete LF-delimited messages are
    /// dispatched while partial messages remain buffered.
    public func receive(_ data: Data) async {
        for frame in framer.append(data) {
            await receiveFrame(frame)
        }
    }

    /// Finishes the stream and emits a parse error for an incomplete frame.
    ///
    /// Shutdown runs under a cancellation shield: a cancelled caller must not
    /// skip framing teardown, cancellation of in-flight requests, or the
    /// terminal state transition. In-flight handlers are awaited so the
    /// session does not report stopped while domain cleanup is still running.
    public func finish() async {
        await withCancellationShield {
            do {
                try framer.finish()
            } catch {
                emit(JSONRPCResponse(id: nil, error: errorObject(code: .parseError, message: "Incomplete JSON-RPC frame")))
            }
            await cancelAllAndWait()
            state = .stopped
        }
    }

    /// Emits a JSON-RPC notification without an id. ACP uses notifications for
    /// streamed session updates while the prompt request remains in flight.
    public func sendNotification(method: String, params: GnosticJSONValue? = nil) {
        let request = JSONRPCRequest(id: nil, method: method, params: params)
        guard let data = try? JSONEncoder().encode(request) else { return }
        notification(data + Data([0x0A]))
    }

    private func receiveFrame(_ frame: Data) async {
        if let response = try? JSONDecoder().decode(JSONRPCResponse.self, from: frame) {
            await responseHandler?(response)
            return
        }
        let request: JSONRPCRequest
        do {
            request = try JSONDecoder().decode(JSONRPCRequest.self, from: frame)
        } catch let error as JSONRPCProtocolError {
            emit(JSONRPCResponse(id: nil, error: errorObject(code: .invalidRequest, message: String(describing: error))))
            return
        } catch {
            emit(JSONRPCResponse(id: nil, error: errorObject(code: .parseError, message: "Invalid JSON")))
            return
        }

        switch request.method {
        case "initialize":
            await initialize(request)
        case "shutdown":
            await shutdown(request)
        case "exit":
            await exit(request)
        case "$/cancel_request":
            cancel(request, respond: true)
        default:
            guard state == .initialized else {
                respondIfNeeded(to: request, error: errorObject(code: .invalidState, message: "initialize must complete first"))
                return
            }
            guard request.id != nil else {
                let id = UUID()
                let task = Task { [handler] in
                    _ = try? await handler(request)
                    cancelNotifications[id] = nil
                }
                if request.method == "session/cancel" { cancelNotifications[id] = task }
                return
            }
            await start(request)
        }
    }

    private func initialize(_ request: JSONRPCRequest) async {
        guard state == .awaitingInitialize else {
            respondIfNeeded(to: request, error: errorObject(code: .invalidState, message: "session is already initialized"))
            return
        }
        // Strict ACP v1 rejection (ADR 0019 T1): reject incoming v1 initialize cleanly.
        // Every ACP client sends `protocolVersion`, so a missing or unreadable
        // value is invalid params instead of an assumed v2.
        let requested: [String: ACPValue]? = request.params
            .flatMap { try? JSONEncoder().encode($0) }
            .flatMap { try? JSONDecoder().decode([String: ACPValue].self, from: $0) }
        let verInt: Int?
        switch requested?["protocolVersion"] {
        case let .int(i)?: verInt = Int(i)
        case let .string(s)?: verInt = Int(s)
        case let .double(d)?: verInt = Int(exactly: d)
        default: verInt = nil
        }
        guard let verInt else {
            respondIfNeeded(to: request, error: errorObject(
                code: .invalidParams,
                message: "initialize requires an integer protocolVersion"
            ))
            return
        }
        if verInt < 2 {
            respondIfNeeded(to: request, error: JSONRPCErrorObject(
                code: ACPv2Protocol.ErrorCode.unsupportedProtocolVersion,
                message: "ACP v1 is not supported. Gnostic requires ACP v2 or higher."
            ))
            return
        }
        do {
            let result = try await initializeHandler()
            state = .initialized
            respondIfNeeded(to: request, result: result)
        } catch let error as JSONRPCMethodError {
            respondIfNeeded(to: request, error: errorObject(for: error))
        } catch {
            respondIfNeeded(to: request, error: JSONRPCErrorObject(
                code: JSONRPCErrorCode.internalError.rawValue,
                message: "Initialization failed"
            ))
        }
    }

    private func shutdown(_ request: JSONRPCRequest) async {
        guard state == .initialized else {
            respondIfNeeded(to: request, error: errorObject(code: .invalidState, message: "session is not initialized"))
            return
        }
        await withCancellationShield {
            state = .stopped
            await cancelAllAndWait()
        }
        respondIfNeeded(to: request, result: .dictionary([:]))
    }

    private func exit(_ request: JSONRPCRequest) async {
        await withCancellationShield {
            await cancelAllAndWait()
            state = .stopped
        }
        respondIfNeeded(to: request, result: .dictionary([:]))
    }

    private func cancel(_ request: JSONRPCRequest, respond: Bool) {
        guard let params = request.params,
              case let .dictionary(fields) = params,
              let idValue = fields["id"],
              let id = identifier(from: idValue) else {
            respondIfNeeded(to: request, error: errorObject(code: .invalidParams, message: "cancel request requires an id"))
            return
        }
        guard let task = requests.removeValue(forKey: id) else { return }
        task.cancel()
        if respond {
            emit(JSONRPCResponse(
                id: id,
                error: JSONRPCErrorObject(code: -32800, message: "Request cancelled")
            ))
        }
    }

    private func start(_ request: JSONRPCRequest) async {
        guard let id = request.id else { return }
        guard requests[id] == nil else {
            respondIfNeeded(to: request, error: errorObject(code: .invalidRequest, message: "request id is already in flight"))
            return
        }
        let task = Task.detached { [handler, weak self] in
            do {
                let result = try await handler(request)
                guard !Task.isCancelled else { return }
                try await self?.complete(id: id, reply: result)
            } catch is CancellationError {
                await self?.complete(id: id, response: nil)
            } catch let error as JSONRPCMethodError {
                guard !Task.isCancelled else { return }
                await self?.complete(id: id, response: JSONRPCResponse(id: id, error: self?.errorObject(for: error) ?? JSONRPCErrorObject(code: JSONRPCErrorCode.internalError.rawValue, message: "Internal error")))
            } catch let SessionConfigError.rejected(code) {
                guard !Task.isCancelled else { return }
                let refusal = JSONRPCErrorObject(code: code, message: "The Runtime refused the Session option.")
                await self?.complete(id: id, response: JSONRPCResponse(id: id, error: refusal))
            } catch let error as ProjectSelectionError {
                guard !Task.isCancelled else { return }
                let refusal = JSONRPCErrorObject(
                    code: JSONRPCErrorCode.invalidParams.rawValue,
                    message: error.localizedDescription,
                    data: .dictionary(["gnosticCode": .string(error.reasonCode)])
                )
                await self?.complete(id: id, response: JSONRPCResponse(id: id, error: refusal))
            } catch let error as RemoteTurnClientError {
                guard !Task.isCancelled else { return }
                await self?.complete(id: id, response: JSONRPCResponse(id: id, error: self?.errorObject(for: error) ?? JSONRPCErrorObject(code: JSONRPCErrorCode.internalError.rawValue, message: "Internal error")))
            } catch {
                guard !Task.isCancelled else { return }
                await self?.complete(id: id, response: JSONRPCResponse(id: id, error: JSONRPCErrorObject(code: JSONRPCErrorCode.internalError.rawValue, message: "Internal error")))
            }
        }
        requests[id] = task
    }

    private func complete(id: JSONRPCIdentifier, reply: Reply) throws {
        guard requests[id] != nil, !Task.isCancelled else { return }
        switch reply {
        case let .value(result):
            emit(JSONRPCResponse(id: id, result: result))
        case let .ordered(write):
            try write { emit(JSONRPCResponse(id: id, result: $0)) }
        }
        requests[id] = nil
    }

    private func complete(id: JSONRPCIdentifier, response: JSONRPCResponse?) {
        requests[id] = nil
        if let response { emit(response) }
    }

    /// Cancels every in-flight request and waits for each handler to unwind.
    ///
    /// Delivery of cancellation stays synchronous; the shield only protects
    /// the join that follows. Handlers are expected to honour cancellation,
    /// which every production handler does before it completes.
    private func cancelAllAndWait() async {
        let cancelling = Array(cancelNotifications.values)
        await withCancellationShield {
            for task in cancelling { await task.value }
        }
        let tasks = Array(requests.values)
        requests.removeAll()
        tasks.forEach { $0.cancel() }
        await withCancellationShield {
            for task in tasks { await task.value }
        }
    }

    private func respondIfNeeded(to request: JSONRPCRequest, result: GnosticJSONValue) {
        guard let id = request.id else { return }
        emit(JSONRPCResponse(id: id, result: result))
    }

    private func respondIfNeeded(to request: JSONRPCRequest, error: JSONRPCErrorObject) {
        guard let id = request.id else { return }
        emit(JSONRPCResponse(id: id, error: error))
    }

    private func emit(_ response: JSONRPCResponse) {
        guard let data = try? JSONEncoder().encode(response) else { return }
        output(data + Data([0x0A]))
    }

    private func errorObject(code: JSONRPCErrorCode, message: String) -> JSONRPCErrorObject {
        JSONRPCErrorObject(code: code.rawValue, message: message)
    }

    private func errorObject(for error: JSONRPCMethodError) -> JSONRPCErrorObject {
        switch error {
        case let .invalidParams(message): errorObject(code: .invalidParams, message: message)
        case let .methodNotFound(message): errorObject(code: .methodNotFound, message: message)
        case let .invalidState(message): errorObject(code: .invalidState, message: message)
        case let .recoverSession(id, message):
            JSONRPCErrorObject(code: JSONRPCErrorCode.invalidState.rawValue, message: message, data: .dictionary(["sessionId": .string(id)]))
        case let .internalError(message): errorObject(code: .internalError, message: message)
        }
    }

    private func errorObject(for error: RemoteTurnClientError) -> JSONRPCErrorObject {
        // ADR 0021: a busy Timeline answers with the structured error the Turn
        // semantics define, not with a Gnostic-specific envelope.
        if case .timelineBusy = error {
            return JSONRPCErrorObject(
                code: ACPv2Protocol.ErrorCode.timelineBusy,
                message: "Timeline is busy",
                data: .dictionary(["code": .string("timelineBusy"), "retryable": .boolean(true)])
            )
        }
        let code: JSONRPCErrorCode = switch error {
        case .brokerUnreachable: .internalError
        case .noRuntime, .workspaceUnavailable, .workspaceAmbiguous, .timelineNotAttached,
             .ambiguousRuntime, .runtimeUnavailable, .providerUnavailable, .providerOffline,
             .nodeUnavailable, .timelineUnavailable, .timelineAmbiguous, .providerMismatch,
             .insertionUnknown, .timelineQuarantined, .timelineBusy: .invalidState
        case .approvalRequired, .toolNotAdvertised, .invalidWorkspaceURI, .promptTooLarge: .invalidParams
        }
        return JSONRPCErrorObject(
            code: code.rawValue,
            message: error.errorDescription ?? "Gnostic operation failed",
            data: .dictionary(["gnosticCode": .string(error.gnosticCode)])
        )
    }

    private func identifier(from value: GnosticJSONValue) -> JSONRPCIdentifier? {
        switch value {
        case let .string(value): return .string(value)
        case let .integer(value): return .number(value)
        case let .unsignedInteger(value) where value <= UInt64(Int64.max): return .number(Int64(value))
        case let .number(value):
            let signedUpperBound = -Double(Int64.min)
            guard value.isFinite, value.rounded() == value,
                  value >= Double(Int64.min), value < signedUpperBound else { return nil }
            return .number(Int64(value))
        default: return nil
        }
    }
}
