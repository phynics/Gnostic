// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import ArgumentParser
import GnosticProtocol

extension GnosticTransport: ExpressibleByArgument {}

/// The connection options every command that joins the network accepts.
struct BrokerOptions: ParsableArguments {
    @Option(name: .long, help: "Network transport: zenoh or mqtt (overrides config).")
    var transport: GnosticTransport?

    @Option(name: .long, help: "Zenoh router or MQTT broker host (overrides config).")
    var host: String?

    @Option(name: .long, help: "Zenoh router or MQTT broker port (overrides config).")
    var port: Int?

    @Option(name: .long, help: "Network namespace (overrides config).")
    var namespace: String?

    func applied(to configuration: CLIConfiguration) -> CLIConfiguration {
        configuration.connecting(transport: transport, host: host, port: port, namespace: namespace)
    }
}
