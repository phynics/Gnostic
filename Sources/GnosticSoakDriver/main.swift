// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import ArgumentParser
import Foundation
import GnosticClient
import GnosticCore
import GnosticProtocol

extension GnosticTransport: ExpressibleByArgument {}

/// Drives scripted Turns against a running `gnostic serve` for the soak target
/// (GNO-PLAT-062, #454). It composes nothing: it is a consumer over the public
/// client API, exactly as an external client would be.
@main
struct GnosticSoakDriver: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "gnostic-soak-driver",
        abstract: "Run scripted Turns against a serve node for the soak target."
    )

    @Option(name: .long, help: "Network transport: zenoh or mqtt.")
    var transport = GnosticTransport.preferred

    @Option(name: .long, help: "Zenoh router or MQTT broker host.")
    var host = "127.0.0.1"

    @Option(name: .long, help: "Zenoh router or MQTT broker port. Defaults to the usual port of the transport.")
    var port: Int?

    @Option(name: .long, help: "Network namespace.")
    var namespace: String

    @Option(name: .long, help: "Timeline UUID to address.")
    var timeline: String

    @Option(name: .long, help: "Number of Turns to run.")
    var turns = 100

    @Option(name: .customLong("interval-ms"), help: "Delay between Turns in milliseconds.")
    var intervalMilliseconds = 0

    @Option(name: .customLong("turn-timeout"), help: "Seconds to wait for one Turn.")
    var turnTimeoutSeconds = 30

    @Option(name: .customLong("prompt-bytes"), help: "Fill each prompt up to this many UTF-8 bytes. 0 sends the short prompt.")
    var promptBytes = 0

    func validate() throws {
        guard (0...GnosticWirePayload.maximumTurnMessageBytes).contains(promptBytes) else {
            throw ValidationError("--prompt-bytes must be from 0 to \(GnosticWirePayload.maximumTurnMessageBytes).")
        }
    }

    private func prompt(_ index: Int) -> String {
        let text = "soak turn \(index)"
        guard promptBytes > text.utf8.count else { return text }
        return text + " " + String(repeating: "x", count: promptBytes - text.utf8.count - 1)
    }

    @MainActor
    func run() async throws {
        guard let timelineID = UUID(uuidString: timeline) else {
            throw ValidationError("--timeline must be a Timeline UUID.")
        }
        let session = try GnosticConsumerSession(
            broker: .init(host: host, port: port ?? transport.defaultPort, namespace: namespace, transport: transport),
            identityName: "gnostic-soak-\(UUID().uuidString.lowercased())"
        )
        try await session.start()
        try await session.discover()
        let client = try session.turnClient(
            timeout: .seconds(turnTimeoutSeconds),
            promptTimeout: .seconds(turnTimeoutSeconds)
        )

        if turns > 0 {
            for index in 1...turns {
                let clock = ContinuousClock()
                let started = clock.now
                let result = try await client.run(
                    message: prompt(index),
                    timelineID: timelineID,
                    clientTurnID: "soak-\(index)"
                )
                let elapsed = started.duration(to: clock.now).components
                let durationMilliseconds = Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1_000_000_000_000_000
                let line = "soak turn \(index) ok chars=\(result.text.count) replayed=\(result.replayed) duration_ms=\(durationMilliseconds)\n"
                try FileHandle.standardOutput.write(contentsOf: Data(line.utf8))
                if intervalMilliseconds > 0 {
                    try await Task.sleep(for: .milliseconds(intervalMilliseconds))
                }
            }
        }
        await session.stop()
    }
}
