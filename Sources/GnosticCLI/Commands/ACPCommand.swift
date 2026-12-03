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

    @Argument(help: "Optional operation (`profiles`).")
    var operation: String?

    @Flag(name: .long, help: "Emit a versioned profile source as JSON.")
    var json = false

    @Flag(name: .long, help: "Refresh the short-lived cached profile discovery.")
    var refresh = false

    @Option(name: .long, help: "MQTT broker host (overrides config).")
    var host: String?

    @Option(name: .long, help: "MQTT broker port (overrides config).")
    var port: Int?

    @Option(name: .long, help: "MQTT namespace (overrides config).")
    var namespace: String?

    @Option(name: .long, help: "Network transport: mqtt or zenoh (overrides config).")
    var transport: String?

    @Option(name: .long, help: "Runtime instance UUID to pin for this ACP process.")
    var runtime: String?

    @Option(name: .long, help: "Provider identity to pin for this ACP process. Prefer --node.")
    var provider: String?

    @Option(name: .long, help: "Node UUID to pin for this ACP process.")
    var node: String?

    @Flag(name: .customLong("omit-client-mcp-servers"), help: "Allow ACP sessions to start without their client-supplied MCP servers.")
    var omitClientMCPServers = false

    /// The same manifest selection `serve --config` uses.
    @OptionGroup var configOptions: ConfigPathOptions

    @MainActor
    func run() async throws {
        let store = configOptions.store()
        let stored = try store.load()
        let carrier: GnosticTransport
        if let transport {
            guard let selection = GnosticTransport(rawValue: transport) else {
                throw ValidationError("--transport must be mqtt or zenoh")
            }
            carrier = selection
        } else {
            carrier = stored.transport ?? .mqtt
        }
        if let operation {
            guard operation == "profiles" else {
                throw ValidationError("unknown acp operation: \(operation)")
            }
            guard json else { throw ValidationError("profiles requires --json") }
            guard !omitClientMCPServers else {
                throw ValidationError("--omit-client-mcp-servers applies to an ACP session, not profiles")
            }
            try await printProfiles(using: stored, transport: carrier, refresh: refresh)
            return
        }
        guard !json else { throw ValidationError("--json requires the profiles operation") }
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
            host: host ?? stored.mqttHost,
            port: port ?? stored.mqttPort,
            namespace: namespace ?? stored.mqttNamespace,
            transport: carrier,
            username: stored.mqttUsername,
            password: stored.mqttPassword,
            // ACP prompts may wait on an interactive permission decision.
            // Keep discovery calls bounded while allowing the authoritative
            // unary turn enough time to survive that interaction.
            promptTimeout: .seconds(300)
        )
        try await ACPServer(
            client: client,
            runtimeID: runtimeID,
            providerID: provider,
            nodeID: nodeID,
            registry: ACPSessionRegistry(),
            omitClientMCPServers: omitClientMCPServers
        ).run()
    }

    @MainActor
    private func printProfiles(using stored: CLIConfiguration, transport: GnosticTransport, refresh: Bool) async throws {
        let brokerKey = ACPProfileCacheKey(
            host: host ?? stored.mqttHost,
            port: port ?? stored.mqttPort,
            namespace: namespace ?? stored.mqttNamespace,
            transport: transport
        )
        let cache = ACPProfileCache()
        if !refresh,
           let cached = cache.load(for: brokerKey),
           cached.isRestartStable,
           cached.profiles.allSatisfy({ $0.args.contains("--runtime") }) {
            try writeProfiles(cached)
            return
        }
        let client = try RemoteTurnClient(
            host: brokerKey.host,
            port: brokerKey.port,
            namespace: brokerKey.namespace,
            transport: transport,
            username: stored.mqttUsername,
            password: stored.mqttPassword
        )
        // Every exit path stops the client: a throwing connect, cache
        // store, or profile write must not leak the manager and its
        // subscription.
        do {
            try await client.connect()
            let entries = await client.listNetworkObjects().filter { $0.objectType == GnosticObjectType.runtimeInstance }
            let profiles = Self.profiles(
                from: entries,
                host: host ?? stored.mqttHost,
                port: port ?? stored.mqttPort,
                namespace: namespace ?? stored.mqttNamespace,
                transport: transport
            )
            // Dynamic profile sources may emit only their executable profiles;
            // profile selection remains owned by pi-acp-client's trusted config.
            let bundle = ACPProfileBundle(
                version: ACPProfileBundle.currentVersion,
                defaultProfile: nil,
                profiles: profiles
            )
            try cache.store(bundle, for: brokerKey)
            try writeProfiles(bundle)
        } catch {
            await client.stop()
            throw error
        }
        await client.stop()
    }

    /// Builds one profile per served Runtime instance, per node.
    ///
    /// A profile carries a disambiguating selector only when more than one node
    /// advertises the same Runtime instance identifier, and that selector is the node
    /// identity. The provider identity changes with every serve process, so
    /// pinning it would invalidate the profile at the next restart. It remains
    /// the fallback selector for a serve that advertises no node identity.
    static func profiles(
        from entries: [NetworkCatalogEntry],
        host: String,
        port: Int,
        namespace: String,
        transport: GnosticTransport = .mqtt
    ) -> [ACPProfile] {
        var profiles: [ACPProfile] = []
        let runtimes = entries.filter { $0.objectType == GnosticObjectType.runtimeInstance }
        for (runtimeID, advertised) in Dictionary(grouping: runtimes, by: \.objectID) {
            var byNode: [String: NetworkCatalogEntry] = [:]
            for entry in advertised.sorted(by: { $0.providerID < $1.providerID }) {
                let key = RemoteTurnClient.nodeID(of: entry)?.uuidString.lowercased()
                    ?? "provider:\(entry.providerID.lowercased())"
                if byNode[key] == nil { byNode[key] = entry }
            }
            let needsSelector = byNode.count > 1
            for entry in byNode.values {
                var identifier = "gnostic-\(runtimeID.uuidString.lowercased())"
                var args = [
                    "acp",
                    "--host", host,
                    "--port", String(port),
                    "--namespace", namespace,
                    "--transport", transport.rawValue,
                    "--runtime", runtimeID.uuidString.lowercased(),
                ]
                if needsSelector {
                    if let nodeID = RemoteTurnClient.nodeID(of: entry)?.uuidString.lowercased() {
                        identifier += "-\(nodeID)"
                        args += ["--node", nodeID]
                    } else {
                        identifier += "-\(entry.providerID.lowercased())"
                        args += ["--provider", entry.providerID.lowercased()]
                    }
                }
                profiles.append(ACPProfile(
                    id: identifier,
                    name: entry.name,
                    command: "gnostic",
                    args: args,
                    env: [:]
                ))
            }
        }
        return profiles.sorted { $0.id < $1.id }
    }

    private func writeProfiles(_ bundle: ACPProfileBundle) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        FileHandle.standardOutput.write(try encoder.encode(bundle) + Data([0x0A]))
    }
}
