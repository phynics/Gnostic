// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation

/// The TCP proxy of `Tests/Fixtures/ReconnectProxy`, in front of the MQTT broker
/// or the Zenoh router, so that a test can cut the connections of one client.
@MainActor
final class ConnectionProxy {
    struct DidNotStart: Error {}

    let port: Int
    private let directory: URL
    private let process: Process

    private init(port: Int, directory: URL, process: Process) {
        self.port = port
        self.directory = directory
        self.process = process
    }

    static func launch(upstream: Int) async throws -> ConnectionProxy {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("connection-proxy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/ReconnectProxy/proxy.cjs")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["node", script.path, directory.path, String(upstream)]
        try process.run()
        let portFile = directory.appendingPathComponent("port")
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline, process.isRunning {
            if let text = try? String(contentsOf: portFile, encoding: .utf8), let port = Int(text) {
                return ConnectionProxy(port: port, directory: directory, process: process)
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        kill(process.processIdentifier, SIGKILL)
        throw DidNotStart()
    }

    /// Cuts every connection, and lets no new one reach the server for a while.
    ///
    /// On Zenoh, Axoloty reports a lost router only after about 1 second, so a
    /// shorter outage changes no state.
    func dropConnections(for outage: Duration = .seconds(3)) {
        let milliseconds = outage.components.seconds * 1_000 + outage.components.attoseconds / 1_000_000_000_000_000
        try? String(milliseconds).write(to: directory.appendingPathComponent("drop"), atomically: true, encoding: .utf8)
    }

    /// Never waits with `Process.waitUntilExit()`, which can hang the main actor (#738).
    func terminate() {
        kill(process.processIdentifier, SIGKILL)
        try? FileManager.default.removeItem(at: directory)
    }
}
