// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticProtocol
import Synchronization

/// Runs one ACP agent process over LF-delimited JSON-RPC stdio.
@MainActor
public struct ACPServer: Sendable {
    private let session: JSONRPCSession
    private let client: RemoteTurnClient
    private let requestBroker: ACPClientRequestBroker

    public init(
        client: RemoteTurnClient,
        runtimeID: UUID?,
        providerID: String? = nil,
        nodeID: UUID? = nil,
        registry: ACPSessionRegistry,
        output: @escaping JSONRPCSession.Output = { data in
        FileHandle.standardOutput.write(data)
        }
    ) {
        self.init(
            client: client, runtimeID: runtimeID, providerID: providerID, nodeID: nodeID,
            registry: registry, omitClientMCPServers: false, output: output
        )
    }

    package init(
        client: RemoteTurnClient,
        runtimeID: UUID?,
        providerID: String? = nil,
        nodeID: UUID?,
        registry: ACPSessionRegistry,
        omitClientMCPServers: Bool,
        useClientCWD: Bool = false,
        output: @escaping JSONRPCSession.Output = { data in
        FileHandle.standardOutput.write(data)
        }
    ) {
        self.client = client
        let output = Self.wholeFrames(output)
        let requestBroker = ACPClientRequestBroker(output: output)
        self.requestBroker = requestBroker
        let dispatcher = ACPDispatcher(
            client: client,
            registry: registry,
            requestedRuntimeID: runtimeID,
            requestedProviderID: providerID,
            requestedNodeID: nodeID,
            omitClientMCPServers: omitClientMCPServers,
            useClientCWD: useClientCWD,
            publish: { method, params in
                let request = JSONRPCRequest(id: nil, method: method, params: params)
                guard let data = try? JSONEncoder().encode(request) else { return }
                output(data + Data([0x0A]))
            },
            requestPermission: { params in
                try await requestBroker.request(method: "session/request_permission", params: params)
            }
        )
        session = JSONRPCSession(
            handler: { request in try await dispatcher.handle(request) },
            output: output,
            initialize: { try await dispatcher.initialize() },
            notification: output,
            response: { response in await requestBroker.receive(response) },
            replied: { id in await dispatcher.replied(to: id) }
        )
    }

    /// Replies, notices and permission requests share one pipe. A frame larger
    /// than `PIPE_BUF` can take several writes, which another frame must not split.
    nonisolated static func wholeFrames(_ output: @escaping JSONRPCSession.Output) -> JSONRPCSession.Output {
        let lock = Mutex<Void>(())
        return { frame in lock.withLock { _ in output(frame) } }
    }

    public func run() async throws {
        try await client.connect()
        do {
            while true {
                switch await readInputOrLoss() {
                case let .data(data):
                    guard !data.isEmpty else {
                        await requestBroker.finish()
                        await session.finish()
                        await client.stop()
                        return
                    }
                    await session.receive(data)
                    if await session.currentState() == .stopped {
                        await requestBroker.finish()
                        await session.finish()
                        await client.stop()
                        return
                    }
                case .brokerLost:
                    await requestBroker.finish()
                    await session.finish()
                    await client.stop()
                    throw ACPServerError.brokerLost(client.transport)
                case .eof:
                    await requestBroker.finish()
                    await session.finish()
                    await client.stop()
                    return
                }
            }
        }
    }

    private enum InputResult: Sendable {
        case data(Data)
        case eof
        case brokerLost
    }

    private func readInputOrLoss() async -> InputResult {
        await withTaskGroup(of: InputResult.self) { group in
            group.addTask {
                let data = await Self.readInput()
                return data.isEmpty ? .eof : .data(data)
            }
            group.addTask {
                while !Task.isCancelled {
                    if await MainActor.run(body: { client.hasLostConnection }) { return .brokerLost }
                    try? await Task.sleep(for: .milliseconds(50))
                }
                return .eof
            }
            let result = await group.next() ?? .eof
            group.cancelAll()
            return result
        }
    }

    private nonisolated static let inputQueue = DispatchQueue(label: "me.atkn.gnostic.acp.input")

    /// Waits for the next input and reads it once. Empty data means the end of
    /// the input or a cancelled read.
    ///
    /// This does not use `FileHandle.readabilityHandler`. A handler can run again
    /// after it is removed, and that extra read lost input (#1014).
    static func readInput(from descriptor: Int32 = STDIN_FILENO) async -> Data {
        while !Task.isCancelled {
            let data = await withCheckedContinuation { continuation in
                inputQueue.async { continuation.resume(returning: readIfReady(descriptor)) }
            }
            if let data { return data }
        }
        return Data()
    }

    /// Returns `nil` when no input arrives in 100 ms, so that a cancelled read
    /// can end.
    private nonisolated static func readIfReady(_ descriptor: Int32) -> Data? {
        var request = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        guard poll(&request, 1, 100) > 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: 65_536)
        let count = read(descriptor, &bytes, bytes.count)
        if count < 0, errno == EINTR || errno == EAGAIN { return nil }
        return Data(bytes.prefix(max(count, 0)))
    }
}

enum ACPServerError: Error, LocalizedError, Sendable {
    case brokerLost(GnosticTransport)

    var errorDescription: String? {
        switch self {
        case .brokerLost(.mqtt): "The MQTT broker connection was lost."
        case .brokerLost(.zenoh): "The Zenoh router connection was lost."
        }
    }
}
