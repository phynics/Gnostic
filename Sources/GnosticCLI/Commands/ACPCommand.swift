// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import ArgumentParser
import Foundation
import GnosticACPFrontend
import GnosticCore

/// `gnostic acp` — an ACP v2 adapter for one discovered Runtime instance.
struct ACPCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "acp",
        abstract: "Expose a selected Runtime instance through ACP over stdio."
    )

    @OptionGroup var broker: BrokerOptions

    @Option(name: .long, help: "Runtime instance UUID to pin for this ACP process.")
    var runtime: String?

    @Option(name: .long, help: "Provider identity to pin for this ACP process. Prefer --node.")
    var provider: String?

    @Option(name: .long, help: "Node UUID to pin for this ACP process.")
    var node: String?

    @Flag(name: .customLong("omit-client-mcp-servers"), help: "Allow ACP sessions to start without their client-supplied MCP servers.")
    var omitClientMCPServers = false

    @Flag(name: .customLong("use-client-cwd"), help: "Request the client's cwd as a local Project for new Sessions. The Runtime's Node must allow the folder.")
    var useClientCWD = false

    /// The same manifest selection `serve --config` uses.
    @OptionGroup var configOptions: ConfigPathOptions

    @MainActor
    func run() async throws {
        let store = configOptions.store()
        let connection = try broker.applied(to: store.load())
        let runtimeID = try runtime.map { value in
            guard let id = UUID(uuidString: value) else {
                throw ValidationError("--runtime must be a UUID")
            }
            return id
        }
        let nodeID = try node.map { value in
            guard let id = UUID(uuidString: value) else {
                throw ValidationError("--node must be a UUID")
            }
            return id
        }
        let client = try RemoteTurnClient(
            host: connection.mqttHost,
            port: connection.mqttPort,
            namespace: connection.mqttNamespace,
            transport: connection.effectiveTransport,
            username: connection.mqttUsername,
            password: connection.mqttPassword
        )
        try await ACPServer(
            client: client,
            runtimeID: runtimeID,
            providerID: provider,
            nodeID: nodeID,
            registry: ACPSessionRegistry(),
            omitClientMCPServers: omitClientMCPServers,
            useClientCWD: useClientCWD
        ).run()
    }
}
