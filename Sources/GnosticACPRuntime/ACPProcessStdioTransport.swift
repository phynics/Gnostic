// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticACPWire
import GnosticCore
import GnosticProtocol

/// Nonblocking ACP transport for a child process's stdin and stdout pipes.
final class ACPProcessStdioTransport: ACPTransport, @unchecked Sendable { // SAFETY: The lock guards lifecycle state. After start, each I/O task owns and closes its own pipe endpoint.
    let messages: AsyncStream<ACPJSONRPCMessage>

    private let messageContinuation: AsyncStream<ACPJSONRPCMessage>.Continuation
    private let sendStream: AsyncStream<ACPJSONRPCMessage>
    private let sendContinuation: AsyncStream<ACPJSONRPCMessage>.Continuation
    private let input: FileHandle
    private let output: FileHandle
    /// A local refusal. No bytes from this request entered the write queue.
    struct ConfigurationPending: Error {}

    /// Whether the prompt depends on the observed configuration.
    private let checkPrompt: @MainActor @Sendable (String) throws -> Bool
    private let checkResume: @MainActor @Sendable (String, ACPRequestId) throws -> ACPRequestId?
    private let resumeEnqueued: @MainActor @Sendable (String) -> Void
    private let checkSetter: @MainActor @Sendable (String, ACPRequestId) throws -> TimelineJournal.WriteAdmission?
    private let onDiscardedResponse: @Sendable (ACPRequestId) async throws -> Bool
    private let onPromptWritten: @Sendable (String, ACPRequestId, UInt64) -> Void
    private let onResponse: @Sendable (ACPJSONRPCResponse, UInt64) async throws -> Void
    private let onSessionUpdate: @Sendable (String, ReceivedACPUpdate, UInt64) async throws -> Void
    private let onSkippedConfiguration: @Sendable (String) async throws -> Void
    private let onFailure: @Sendable () -> Void
    private let onDiagnostic: @Sendable (String) -> Void
    private let lock = NSLock()
    // One serial reader handles the frame through journal commit and publication.
    // The lock orders that interval against queue admission for the same Session.
    private var pendingConfigSessionID: String?
    private var pendingConfigReply: ACPRequestId?

    private func receivingReply(_ id: ACPRequestId?) {
        withLock { pendingConfigReply = id }
    }
    private var started = false
    private var closed = false
    private var reader: Task<Void, Never>?
    private var writer: Task<Void, Never>?

    init(
        input: FileHandle,
        output: FileHandle,
        checkPrompt: @escaping @MainActor @Sendable (String) throws -> Bool = { _ in false },
        checkResume: @escaping @MainActor @Sendable (String, ACPRequestId) throws -> ACPRequestId? = { _, _ in nil },
        resumeEnqueued: @escaping @MainActor @Sendable (String) -> Void = { _ in },
        checkSetter: @escaping @MainActor @Sendable (String, ACPRequestId) throws -> TimelineJournal.WriteAdmission? = { _, _ in nil },
        onDiscardedResponse: @escaping @Sendable (ACPRequestId) async throws -> Bool = { _ in false },
        onPromptWritten: @escaping @Sendable (String, ACPRequestId, UInt64) -> Void = { _, _, _ in },
        onResponse: @escaping @Sendable (ACPJSONRPCResponse, UInt64) async throws -> Void = { _, _ in },
        onSessionUpdate: @escaping @Sendable (String, ReceivedACPUpdate, UInt64) async throws -> Void,
        onSkippedConfiguration: @escaping @Sendable (String) async throws -> Void = { _ in },
        onFailure: @escaping @Sendable () -> Void,
        onDiagnostic: @escaping @Sendable (String) -> Void = { ServeLogging.warn($0, component: "acp.transport") }
    ) {
        self.input = input
        self.output = output
        self.checkPrompt = checkPrompt
        self.checkResume = checkResume
        self.resumeEnqueued = resumeEnqueued
        self.checkSetter = checkSetter
        self.onDiscardedResponse = onDiscardedResponse
        self.onPromptWritten = onPromptWritten
        self.onResponse = onResponse
        self.onSessionUpdate = onSessionUpdate
        self.onSkippedConfiguration = onSkippedConfiguration
        self.onFailure = onFailure
        self.onDiagnostic = onDiagnostic
        (messages, messageContinuation) = AsyncStream.makeStream()
        (sendStream, sendContinuation) = AsyncStream.makeStream()
    }

    func start() async throws {
        try withLock {
            guard !started, !closed else { throw ACPTransportError.transportClosed }
            let order = ACPProcessPipe.FrameOrder()
            let readPipe = try ACPProcessPipe(input, order: order)
            let writePipe = try ACPProcessPipe(output, order: order)
            started = true
            BrokenPipeSignal.disable(onWriteEnd: output.fileDescriptor)
            let readerTask = Task.detached(
                executorPreference: BlockingIOTaskExecutor(label: "me.atkn.gnostic.acp.stdout")
            ) { [weak self, messageContinuation, onDiscardedResponse, onResponse, onSessionUpdate, onSkippedConfiguration, onDiagnostic] in
                defer {
                    readPipe.close()
                    messageContinuation.finish()
                }
                var lines = ACPLineReader()
                do {
                    while !Task.isCancelled {
                        guard let line = try lines.readLine(from: readPipe) else {
                            self?.fail()
                            return
                        }
                        // The text is a Runtime's. Check it before anything recursive decodes it.
                        let bytes = Data(line.utf8)
                        let safe = JSONNesting.isSafeToDecode(bytes)
                        if !safe {
                            onDiagnostic("Ignored a message that has a NUL byte or nests deeper than \(JSONNesting.maximumDecodedDepth) levels.")
                        }
                        // A byte order mark stays in the frame text, but the decoder does not need it.
                        let decodable = bytes.starts(with: [0xEF, 0xBB, 0xBF]) ? Data(bytes.dropFirst(3)) : bytes
                        guard safe, let message = try? JSONDecoder().decode(ACPJSONRPCMessage.self, from: decodable) else {
                            // Retain only the order of an identifiable configuration
                            // reply. Never interpret the discarded body as a result.
                            switch Self.discardedEnvelope(in: decodable) {
                            case let .response(response):
                                self?.receivingReply(response.id)
                                if try await onDiscardedResponse(response.id) {
                                    messageContinuation.yield(.response(.init(id: response.id, result: nil)))
                                }
                                self?.receivingReply(nil)
                            case let .notification(notification) where notification.method == ACPv2Protocol.ClientMethod.sessionUpdate:
                                guard let id = Self.skippedConfigurationSession(in: decodable) else { continue }
                                self?.beginConfigurationUpdate(id)
                                try await onSkippedConfiguration(id)
                                self?.endConfigurationUpdate()
                            default:
                                break
                            }
                            continue
                        }
                        if case let .response(response) = message {
                            // A later frame must not overtake its response while the caller resumes.
                            if response.carriesResumeOptions { self?.receivingReply(response.id) }
                            try await onResponse(response, lines.completedWrites)
                            self?.receivingReply(nil)
                        } else if case .notification(let notification) = message,
                           notification.method == ACPv2Protocol.ClientMethod.sessionUpdate {
                            // The journal keeps the text of the line. A frame with a usable
                            // sessionId is journaled even when its update does not decode.
                            if let sessionID = Self.sessionID(in: notification.params) {
                                // Fence as soon as the envelope identifies a replacement,
                                // before projecting its possibly malformed payload.
                                let changing = Self.changesConfiguration(notification.params)
                                if changing { self?.beginConfigurationUpdate(sessionID) }
                                try await onSessionUpdate(sessionID, ReceivedACPUpdate(frame: line), lines.completedWrites)
                                if changing { self?.endConfigurationUpdate() }
                            } else {
                                onDiagnostic("Ignored a session/update without a usable sessionId; it cannot belong to a Timeline.")
                            }
                        }
                        messageContinuation.yield(message)
                    }
                } catch {
                    self?.fail()
                }
            }
            let writerTask = Task.detached(
                executorPreference: BlockingIOTaskExecutor(label: "me.atkn.gnostic.acp.stdin")
            ) { [weak self, sendStream, onPromptWritten] in
                defer { writePipe.close() }
                do {
                    for await message in sendStream {
                        let data = try JSONEncoder().encode(message)
                        try writePipe.writeAll(data + Data([0x0A])) { sequence in
                            if case let .request(request) = message,
                               request.method == ACPv2Protocol.AgentMethod.sessionPrompt,
                               let id = Self.sessionID(in: request.params) {
                                onPromptWritten(id, request.id, sequence)
                            }
                        }
                    }
                } catch {
                    self?.fail()
                }
            }
            reader = readerTask
            writer = writerTask
        }
    }

    /// The notification's `sessionId`, when it is a non-empty string.
    private static func sessionID(in params: ACPValue?) -> String? {
        guard case let .object(fields)? = params,
              case let .string(sessionID)? = fields["sessionId"],
              !sessionID.isEmpty else { return nil }
        return sessionID
    }

    private static func changesConfiguration(_ params: ACPValue?) -> Bool {
        guard case let .object(fields)? = params, case let .object(update)? = fields["update"] else { return false }
        return update["sessionUpdate"] == .string("config_option_update")
    }

    /// Use the wire decoder's envelope rules even when the body was
    /// discarded. A mixed response and notification has no routing effect.
    private static func discardedEnvelope(in bytes: Data) -> ACPJSONRPCMessage? {
        guard !bytes.contains(0) else { return nil }
        let outer = JSONNesting.outerFields(in: bytes, through: 1)
        guard JSONNesting.isSafeToDecode(outer) else { return nil }
        return try? JSONDecoder().decode(ACPJSONRPCMessage.self, from: outer)
    }

    /// Inspect only the three routing levels. The discarded body may nest
    /// arbitrarily or contain numbers that ACPValue cannot represent.
    private static func skippedConfigurationSession(in bytes: Data) -> String? {
        struct Envelope: Decodable {
            struct Params: Decodable {
                struct Update: Decodable { let sessionUpdate: String }
                let sessionId: String
                let update: Update
            }
            let params: Params
        }
        let outer = JSONNesting.outerFields(in: bytes, through: 3)
        guard JSONNesting.isSafeToDecode(outer),
              let frame = try? JSONDecoder().decode(Envelope.self, from: outer),
              frame.params.update.sessionUpdate == "config_option_update",
              !frame.params.sessionId.isEmpty else { return nil }
        return frame.params.sessionId
    }

    private func beginConfigurationUpdate(_ sessionID: String) {
        withLock { pendingConfigSessionID = sessionID }
    }

#if DEBUG
    var testHasPendingConfiguration: Bool { withLock { pendingConfigSessionID != nil } }
#endif

    func endConfigurationUpdate() {
        withLock { pendingConfigSessionID = nil }
    }

    func send(_ message: ACPJSONRPCMessage) async throws {
        if case let .request(request) = message,
           request.method == ACPv2Protocol.AgentMethod.sessionPrompt ||
           request.method == ACPv2Protocol.AgentMethod.sessionResume ||
           request.method == ACPv2Protocol.AgentMethod.sessionSetConfigOption,
           let id = Self.sessionID(in: request.params) {
            // Once queued, a request may execute. Keep the admission check
            // and the handoff together, without holding the transport lock
            // while consulting the backend.
            try await MainActor.run {
                if request.method == ACPv2Protocol.AgentMethod.sessionPrompt {
                    let configured = try checkPrompt(id)
                    try enqueue(message, unlessUpdating: configured ? id : nil)
                } else if request.method == ACPv2Protocol.AgentMethod.sessionResume {
                    let retry = try checkResume(id, request.id)
                    try enqueue(message, unlessUpdating: retry != nil ? id : nil, retrying: retry)
                    if retry != nil { resumeEnqueued(id) }
                } else if let admission = try checkSetter(id, request.id) {
                    let sent = try admission.ifWritable { try enqueue(message, unlessUpdating: id) }
                    guard sent else { throw ConfigurationPending() }
                } else {
                    try enqueue(message, unlessUpdating: id)
                }
            }
        } else {
            try enqueue(message)
        }
    }

    private func enqueue(_ message: ACPJSONRPCMessage, unlessUpdating sessionID: String? = nil, retrying: ACPRequestId? = nil) throws {
        try withLock {
            guard started, !closed else { throw ACPTransportError.transportClosed }
            if let retrying, pendingConfigReply == retrying { throw ConfigurationPending() }
            if let sessionID, pendingConfigSessionID?.utf8.elementsEqual(sessionID.utf8) == true {
                throw ConfigurationPending()
            }
            sendContinuation.yield(message)
        }
    }

    func close() async {
        stop()
        let (reader, writer) = withLock { (reader, writer) }
        if let reader { await reader.value }
        if let writer { await writer.value }
    }

    private func fail() {
        if stop() { onFailure() }
    }

    @discardableResult
    private func stop() -> Bool {
        let snapshot = withLock { () -> (Task<Void, Never>?, Task<Void, Never>?)? in
            guard !closed else { return nil }
            closed = true
            if !started {
                try? input.close()
                try? output.close()
            }
            return (reader, writer)
        }
        guard let (reader, writer) = snapshot else { return false }
        sendContinuation.finish()
        reader?.cancel()
        writer?.cancel()
        messageContinuation.finish()
        return true
    }

    private func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
}

private struct ACPLineReader {
    private var unread = Data()
    // All frames already in the buffer predate any later prompt, even
    // when the reader suspends to journal the first frame in that batch.
    private(set) var completedWrites: UInt64 = 0

    mutating func readLine(from pipe: ACPProcessPipe) throws -> String? {
        var line = Data()
        while true {
            if let newline = unread.firstIndex(of: 0x0A) {
                line.append(unread[..<newline])
                unread = unread.suffix(from: unread.index(after: newline))
                return Self.text(of: line)
            }
            line.append(unread)
            guard let chunk = try pipe.readChunk() else {
                unread = Data()
                return line.isEmpty ? nil : Self.text(of: line)
            }
            unread = chunk.data
            completedWrites = chunk.completedWrites
        }
    }

    /// The UTF-8 text of `data`, or `nil` when `data` is not valid UTF-8.
    ///
    /// `String(data:encoding:)` drops a leading byte order mark, so it only decides
    /// validity. The returned text keeps every byte, and invalid input is never repaired.
    private static func text(of data: Data) -> String? {
        guard String(data: data, encoding: .utf8) != nil else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}

extension ACPJSONRPCResponse {
    var carriesResumeOptions: Bool {
        guard case let .object(fields)? = result else { return false }
        return fields["configOptions"] != nil
    }
}
