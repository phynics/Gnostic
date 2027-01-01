// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
@testable import GnosticACPFrontend
import Testing
#if os(Linux)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

@Suite("Shared ACP Session registry")
struct ACPSessionRegistryTests {
    private func create(in registry: ACPSessionRegistry, title: String) async throws -> ACPSessionRecord {
        try await registry.create(
            profileFingerprint: "profile", runtimeInstanceID: UUID(), timelineID: UUID(), cwd: "/work", title: title
        )
    }

    @Test("A v1 editor can still read both Session bindings after a restart and title edit")
    func v1SessionBindings() async throws {
        // Keep the old reader independent of ACPSessionRecord and its coding keys.
        struct V1Record: Decodable, Equatable {
            let id: String
            let profileFingerprint: String
            let ascendantID: UUID
            let timelineID: UUID
            let nodeID: UUID?
            let providerID: String?
            let cwd: String
            var title: String
            let createdAt: Date
            var updatedAt: Date
            let closedAt: Date?
        }

        let folder = try TemporaryFolder().url
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("acp-sessions-v1.json")
        let fixture = Data("""
        [
          {
            "id":"a", "profileFingerprint":"first", "cwd":"/one", "title":"A",
            "ascendantID":"11111111-1111-4111-8111-111111111111",
            "timelineID":"22222222-2222-4222-8222-222222222222",
            "nodeID":"33333333-3333-4333-8333-333333333333",
            "createdAt":100, "updatedAt":110
          },
          {
            "id":"b", "profileFingerprint":"second", "cwd":"/two", "title":"B",
            "ascendantID":"44444444-4444-4444-8444-444444444444",
            "timelineID":"55555555-5555-4555-8555-555555555555",
            "providerID":"provider", "createdAt":200, "updatedAt":210, "closedAt":220
          }
        ]
        """.utf8)
        try fixture.write(to: url)
        var expected = try JSONDecoder().decode([V1Record].self, from: fixture)
        let reopened = ACPSessionRegistry(url: url)
        for binding in expected {
            let record = try #require(try await reopened.record(id: binding.id))
            #expect(record.runtimeInstanceID == binding.ascendantID)
            #expect(record.timelineID == binding.timelineID)
            #expect(record.nodeID == binding.nodeID)
            #expect(record.providerID == binding.providerID)
            #expect(record.profileFingerprint == binding.profileFingerprint)
            #expect(record.cwd == binding.cwd)
        }

        try await reopened.touch(id: "a", title: "Edited")
        let saved = try JSONDecoder().decode([V1Record].self, from: Data(contentsOf: url))
            .sorted { $0.id < $1.id }
        let edited = try #require(saved.first)
        #expect(edited.updatedAt > expected[0].updatedAt)
        expected[0].title = "Edited"
        expected[0].updatedAt = edited.updatedAt
        #expect(saved == expected)
    }

    @Test("Two existing windows keep both Sessions across restart")
    func staleWriters() async throws {
        let folder = try TemporaryFolder().url
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("acp-sessions-v1.json")
        let windowA = ACPSessionRegistry(url: url)
        let windowB = ACPSessionRegistry(url: url)
        let a = try await create(in: windowA, title: "A")
        let b = try await create(in: windowB, title: "B")
        let restored = ACPSessionRegistry(url: url)
        #expect(try await restored.record(id: a.id)?.timelineID == a.timelineID)
        #expect(try await restored.record(id: b.id)?.timelineID == b.timelineID)
        #expect(try await windowA.record(id: b.id)?.timelineID == b.timelineID)
    }

    @Test("A stale writer cannot undo reconciliation or replace a newer title")
    func concurrentMetadata() async throws {
        let folder = try TemporaryFolder().url
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("acp-sessions-v1.json")
        let a = ACPSessionRegistry(url: url)
        let original = try await create(in: a, title: "old")
        let b = ACPSessionRegistry(url: url)
        try await a.touch(id: original.id, title: "new")
        let ended = try #require(try await b.markEnded(id: original.id))
        #expect(ended.title == "new")
        #expect(ended.closedAt != nil)
        try await a.touch(id: original.id)
        let restored = ACPSessionRegistry(url: url)
        let current = try #require(try await restored.record(id: original.id))
        #expect(current.closedAt == ended.closedAt)
        #expect(current.title == "new")
    }

    @Test("Malformed bytes survive a subsequent create outside the active registry")
    func quarantineMalformedFile() async throws {
        let folder = try TemporaryFolder().url
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("acp-sessions-v1.json")
        let malformed = Data("[{".utf8)
        try malformed.write(to: url)
        let record = try await create(in: ACPSessionRegistry(url: url), title: "new")
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        #expect(files.contains { $0 != url && (try? Data(contentsOf: $0)) == malformed })
        let restored = ACPSessionRegistry(url: url)
        #expect(try await restored.record(id: record.id)?.timelineID == record.timelineID)
    }

    @Test("Overlapping creates retain every binding")
    func overlappingCreates() async throws {
        let folder = try TemporaryFolder().url
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("acp-sessions-v1.json")
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<12 {
                group.addTask {
                    _ = try await ACPSessionRegistry(url: url).create(
                        profileFingerprint: "profile", runtimeInstanceID: UUID(), timelineID: UUID(),
                        cwd: "/work", title: String(index)
                    )
                }
            }
            try await group.waitForAll()
        }
        let records = try await ACPSessionRegistry(url: url).list(cwd: "/work")
        #expect(Set(records.map(\.title)) == Set((0..<12).map(String.init)))
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect(attributes[.posixPermissions] as? Int == 0o600)
    }

    @Test("Duplicate IDs are quarantined without picking a binding")
    func duplicateIDs() async throws {
        let folder = try TemporaryFolder().url
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("acp-sessions-v1.json")
        let registry = ACPSessionRegistry(url: url)
        let a = try await create(in: registry, title: "A")
        let bytes = try JSONEncoder().encode([a, a])
        try bytes.write(to: url)
        #expect(try await registry.record(id: a.id) == nil)
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        #expect(files.contains { $0 != url && (try? Data(contentsOf: $0)) == bytes })
    }

    #if os(Linux)
    @Test("A full stderr cannot turn a successful quarantine into a crash")
    func warningWriteFailure() async {
        // Redirect only the exit-test child. /dev/full rejects writes with ENOSPC.
        await #expect(processExitsWith: .success) {
            let folder = try TemporaryFolder().url
            defer { try? FileManager.default.removeItem(at: folder) }
            let url = folder.appendingPathComponent("acp-sessions-v1.json")
            try Data("[{".utf8).write(to: url)
            let full = try FileHandle(forWritingTo: URL(fileURLWithPath: "/dev/full"))
            guard dup2(full.fileDescriptor, STDERR_FILENO) == STDERR_FILENO else {
                throw POSIXError(.EBADF)
            }
            let records = try await ACPSessionRegistry(url: url).list(cwd: nil)
            guard records.isEmpty, !FileManager.default.fileExists(atPath: url.path) else {
                throw POSIXError(.EIO)
            }
        }
    }
    #endif

    @Test("A quarantine survives a stderr whose reader has gone")
    func warningToClosedPipe() async {
        await #expect(processExitsWith: .success) {
            _ = signal(SIGPIPE, SIG_DFL)
            let folder = try TemporaryFolder().url
            defer { try? FileManager.default.removeItem(at: folder) }
            let url = folder.appendingPathComponent("acp-sessions-v1.json")
            try Data("[{".utf8).write(to: url)
            // The test library writes to stderr after this body, so put it back.
            let original = dup(STDERR_FILENO)
            defer { _ = dup2(original, STDERR_FILENO) }
            let pipe = Pipe()
            guard dup2(pipe.fileHandleForWriting.fileDescriptor, STDERR_FILENO) == STDERR_FILENO else {
                throw POSIXError(.EBADF)
            }
            try pipe.fileHandleForReading.close()
            let records = try await ACPSessionRegistry(url: url).list(cwd: nil)
            guard records.isEmpty, !FileManager.default.fileExists(atPath: url.path) else {
                throw POSIXError(.EIO)
            }
        }
    }

    private static func canAcquireLock(for url: URL) -> Bool {
        let lock = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).lock")
        let descriptor = open(lock.path, O_RDWR)
        guard descriptor >= 0 else { return false }
        defer { _ = close(descriptor) }
        return flock(descriptor, LOCK_EX | LOCK_NB) == 0
    }

    @Test("Quarantine warns after unlock on a read or a failed create", arguments: [false, true])
    func quarantineWarningAfterUnlock(failCreate: Bool) async throws {
        let folder = try TemporaryFolder().url
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("acp-sessions-v1.json")
        try Data("[{".utf8).write(to: url)
        try await confirmation("quarantine warning") { warned in
            let registry = ACPSessionRegistry(url: url, publish: { _, _ in
                throw POSIXError(.ENOSPC)
            }, warn: { _ in
                warned()
                #expect(Self.canAcquireLock(for: url))
            })
            if failCreate {
                await #expect(throws: POSIXError(.ENOSPC)) { try await create(in: registry, title: "A") }
            } else {
                let records = try await registry.list(cwd: nil)
                #expect(records.isEmpty)
            }
        }
    }

    @Test("Failed publication preserves the original bytes and releases the lock for another window")
    func failedPublication() async throws {
        let folder = try TemporaryFolder().url
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("acp-sessions-v1.json")
        let window = ACPSessionRegistry(url: url)
        let original = try await create(in: window, title: "original")
        let bytes = try Data(contentsOf: url)
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        let failing = ACPSessionRegistry(url: url, publish: { temporary, destination in
            #expect(destination == url)
            let staged = try JSONDecoder().decode([ACPSessionRecord].self, from: Data(contentsOf: temporary))
            #expect(staged.map(\.id) == [original.id])
            #expect(staged.map(\.title) == ["attempt"])
            throw POSIXError(.ENOSPC)
        }, warn: { _ in Issue.record("A valid registry was quarantined") })

        await #expect(throws: POSIXError(.ENOSPC)) {
            try await failing.touch(id: original.id, title: "attempt")
        }
        #expect(try Data(contentsOf: url) == bytes)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == files)
        try #require(Self.canAcquireLock(for: url))
        try await window.touch(id: original.id, title: "retry")
        #expect(try await failing.record(id: original.id)?.title == "retry")
    }

    @Test("An I/O error cannot turn an unreadable registry into an empty file")
    func unreadableRegistry() async throws {
        let folder = try TemporaryFolder().url
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("acp-sessions-v1.json")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let registry = ACPSessionRegistry(url: url)
        await #expect(throws: (any Error).self) { try await registry.list(cwd: nil) }
        await #expect(throws: (any Error).self) { try await create(in: registry, title: "A") }
        #expect(try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true)
    }
}
