// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
@testable import GnosticCLI
import Testing

#if os(Linux)
import Glibc
#else
import Darwin
#endif

@Suite("State folder lock")
struct StateFolderLockTests {
    private let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("gnostic-state-lock-\(UUID().uuidString)", isDirectory: true)

    @Test("one Node at a time uses a state folder")
    func secondLockFails() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        var first: StateFolderLock? = try StateFolderLock(folder: folder)
        let pid = ProcessInfo.processInfo.processIdentifier
        let error = #expect(throws: StateFolderLockError.self) { _ = try StateFolderLock(folder: folder) }
        let message = try #require(error?.errorDescription)
        #expect(message.contains("(process ID \(pid)\(StateFolderLock.isInContainer ? " in a container" : "") on "), Comment(rawValue: message))
        #expect(message.contains("state folder \(folder.path)."), Comment(rawValue: message))
        #expect(message.hasSuffix(
            "its own state folder: the folder of the --turn-log file if you use that option, otherwise GNOSTIC_STATE_HOME."
        ), Comment(rawValue: message))
        withExtendedLifetime(first) {}
        first = nil
        _ = try StateFolderLock(folder: folder)
    }

    @Test("the owner text says when the process ID belongs to a container")
    func ownerText() {
        #expect(StateFolderLock.ownerText(processID: 7, isInContainer: false, host: "a") == "process ID 7 on a")
        #expect(StateFolderLock.ownerText(processID: 7, isInContainer: true, host: "a") == "process ID 7 in a container on a")
    }

    @Test("a child process does not keep the lock")
    func childDoesNotInheritLock() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["30"]
        do {
            let lock = try StateFolderLock(folder: folder)
            try child.run()
            withExtendedLifetime(lock) {}
        }
        defer {
            kill(child.processIdentifier, SIGKILL)
            child.waitUntilExit()
        }
        #expect(child.isRunning)
        _ = try StateFolderLock(folder: folder)
    }

    @Test("a folder that cannot be locked stops the start with a reason")
    func unusableFolder() throws {
        try Data().write(to: folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect {
            _ = try StateFolderLock(folder: folder)
        } throws: { error in
            guard case let .unusable(path, _) = error as? StateFolderLockError else { return false }
            return path == folder.path
        }
    }

    @Test("gnostic serve stops at start when another Node uses its state folder", .timeLimit(.minutes(1)))
    func serveStops() throws {
        let binary = try #require(ProcessInfo.processInfo.environment["GNOSTIC_SERVE_BINARY"])
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = CLIConfigurationStore(baseDirectory: folder.appendingPathComponent("config"), environment: [:])
        _ = try store.initializeManifest()
        let state = folder.appendingPathComponent("state", isDirectory: true)
        let lock = try StateFolderLock(folder: state)
        defer { withExtendedLifetime(lock) {} }

        let serve = Process()
        serve.executableURL = URL(fileURLWithPath: binary)
        serve.arguments = ["serve", "--config", store.path().path]
        serve.environment = ProcessInfo.processInfo.environment.merging(["GNOSTIC_STATE_HOME": state.path]) { $1 }
        let output = Pipe()
        serve.standardOutput = output
        serve.standardError = output
        try serve.run()
        // Without the lock, `serve` could stay online and never close its output.
        let deadline = DispatchWorkItem { [pid = serve.processIdentifier] in kill(pid, SIGKILL) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 20, execute: deadline)
        defer { deadline.cancel() }
        let data = try output.fileHandleForReading.readToEnd() ?? Data()
        serve.waitUntilExit()

        let text = String(decoding: data, as: UTF8.self)
        #expect(serve.terminationStatus != 0)
        #expect(text.contains(state.path), Comment(rawValue: text))
        #expect(text.contains("process ID \(ProcessInfo.processInfo.processIdentifier)"), Comment(rawValue: text))
        #expect(!FileManager.default.fileExists(atPath: state.appendingPathComponent("timeline-journals").path))
    }
}
