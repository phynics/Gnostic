// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import ArgumentParser
import Foundation
import GnosticCore
import GnosticProtocol
import Testing

@testable import GnosticCLI

@Suite("Operator abandonment of a Runtime Session")
struct AbandonSessionCommandTests {
    private func run(_ arguments: [String]) async throws {
        let parsed = try GnosticCLI.parseAsRoot(["abandon-session"] + arguments)
        var command = try #require(parsed as? any AsyncParsableCommand)
        try await command.run()
    }

    @Test("Only an acknowledged, matching ambiguous Session in a stopped Node can be abandoned",
          arguments: ["old", "opaque\u{0}\"\n"])
    func abandonAmbiguousSession(_ sessionID: String) async throws {
        let encodedID = String(decoding: try JSONEncoder().encode(sessionID), as: UTF8.self)
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let node = UUID()
        let directory = home.appendingPathComponent("timeline-journals", isDirectory: true)
            .appendingPathComponent(node.uuidString.lowercased(), isDirectory: true)
        let timeline = UUID(), runtime = UUID()
        let store = TimelineJournalStore(directoryURL: directory)
        try await store.ensureTimelineCreated(timelineID: timeline, title: "Preserved", runtimeInstanceID: runtime, attachments: [])
        let recorder = TimelineJournalRecorder(journals: store)
        try await recorder.appendSessionTransition(
            timelineID: timeline, sessionID: sessionID, runtimeInstanceID: runtime, state: .ambiguous,
            projectKind: .local, cwd: "/work"
        )
        let url = TimelineJournalStore.fileURL(for: timeline, in: directory)
        let before = try Data(contentsOf: url)
        let selection = ["--turn-log", home.appendingPathComponent("turn-events-v1.jsonl").path, "--timeline", timeline.uuidString]
        let base = selection + ["--node", node.uuidString]
        let ack = "--acknowledge-context-loss"
        let journal = try await store.journal(for: timeline)
        let cursor = try #require(await journal.currentCursor())
        let position = ["--at-epoch", cursor.replayEpoch.uuidString, "--at-sequence", String(cursor.sequence)]
        let arguments = base + position + ["--expected-session", encodedID, ack]
        await #expect(throws: (any Error).self) { try await run(selection + ["--node", UUID().uuidString]) }
        try await run(base)
        #expect(try Data(contentsOf: url) == before)
        await #expect(throws: (any Error).self) {
            try await run(base + ["--expected-session", encodedID, "--at-epoch", cursor.replayEpoch.uuidString, "--at-sequence", "1", ack])
        }
        await #expect(throws: (any Error).self) { try await run(base + position + ["--expected-session", encodedID]) }
        await #expect(throws: (any Error).self) { try await run(base + position + ["--expected-session", "wrong", ack]) }
        await #expect(throws: (any Error).self) { try await run(base + position + ["--expected-session", #""wrong""#, ack]) }
        do {
            let lock = try StateFolderLock(folder: home)
            defer { withExtendedLifetime(lock) {} }
            await #expect(throws: (any Error).self) { try await run(arguments) }
        }
        #expect(try Data(contentsOf: url) == before)
        try await run(arguments)
        let committed = try Data(contentsOf: url)
        #expect(committed.starts(with: before))
        #expect(String(decoding: committed, as: UTF8.self).contains("operatorAbandoned"))
        // A retry names the position from before the append, and changes nothing.
        await #expect(throws: (any Error).self) { try await run(arguments) }
        #expect(try Data(contentsOf: url) == committed)
        let restored = TimelineJournalStore(directoryURL: directory)
        let projection = try #require(try await restored.timelineProjection(for: timeline))
        #expect(projection.latestSession?.state == .lost)
        #expect(projection.latestSession?.sessionID == sessionID)
        #expect(projection.latestSession?.runtimeInstanceID == runtime)
        #expect(projection.project == .local("/work"))
        #expect(projection.title == "Preserved")
    }

    @Test("An opaque Session ID larger than an argument can be confirmed from a file")
    func oversizedSessionConfirmation() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let node = UUID(), timeline = UUID(), runtime = UUID()
        let directory = TimelineJournalStore.nodeDirectory(for: node, in: home.appendingPathComponent("timeline-journals"))
        let store = TimelineJournalStore(directoryURL: directory)
        try await store.ensureTimelineCreated(timelineID: timeline, title: "Large", runtimeInstanceID: runtime, attachments: [])
        let id = String(repeating: "x", count: 160 * 1024)
        let journal = try await store.journal(for: timeline)
        let transition = try await journal.append(.sessionTransition(
            sessionID: id, runtimeInstanceID: runtime, state: .ambiguous, projectKind: .local, cwd: "/work"
        ))
        let file = home.appendingPathComponent("id.json")
        let args = ["--turn-log", home.appendingPathComponent("turn-events-v1.jsonl").path,
                    "--node", node.uuidString, "--timeline", timeline.uuidString,
                    "--expected-session-file", file.path, "--at-epoch", transition.replayEpoch.uuidString,
                    "--at-sequence", String(transition.sequence),
                    "--acknowledge-context-loss"]
        let json = try JSONEncoder().encode(id)
        try (json + Data(" extra".utf8)).write(to: file)
        await #expect(throws: (any Error).self) { try await run(args) }
        try (json + Data([10])).write(to: file)
        await #expect(throws: (any Error).self) { try await run(args + ["--expected-session", #""other""#]) }
        try await run(args)
        let restored = TimelineJournalStore(directoryURL: directory)
        #expect(try await restored.timelineProjection(for: timeline)?.hasAbandonedSession == true)
    }

    @Test("Restoring a backup invalidates confirmation even if the Session ID and sequence recur")
    func restoredJournalRefusesStaleConfirmation() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let node = UUID(), timeline = UUID(), runtime = UUID()
        let directory = TimelineJournalStore.nodeDirectory(for: node, in: home.appendingPathComponent("timeline-journals"))
        let store = TimelineJournalStore(directoryURL: directory)
        try await store.ensureTimelineCreated(timelineID: timeline, title: "Restore", runtimeInstanceID: runtime, attachments: [])
        let url = TimelineJournalStore.fileURL(for: timeline, in: directory)
        let backup = try Data(contentsOf: url)
        func reopen() async throws -> TimelineJournalRecord {
            let journal = try TimelineJournal(fileURL: url, timelineID: timeline)
            return try await journal.append(.sessionTransition(
                sessionID: "reused", runtimeInstanceID: runtime, state: .ambiguous, projectKind: .local, cwd: "/work"
            ))
        }
        let inspected = try await reopen()
        let base = ["--turn-log", home.appendingPathComponent("turn-events-v1.jsonl").path,
                    "--node", node.uuidString, "--timeline", timeline.uuidString]
        try await run(base)
        try backup.write(to: url, options: .atomic)
        let restored = try await reopen()
        try #require(restored.sequence == inspected.sequence)
        try #require(restored.replayEpoch != inspected.replayEpoch)
        let before = try Data(contentsOf: url)
        let confirmation = base + ["--at-sequence", String(inspected.sequence),
                                   "--expected-session", #""reused""#, "--acknowledge-context-loss"]
        await #expect(throws: (any Error).self) { try await run(confirmation) }
        await #expect(throws: (any Error).self) {
            try await run(confirmation + ["--at-epoch", inspected.replayEpoch.uuidString])
        }
        #expect(try Data(contentsOf: url) == before)
        try await run(confirmation + ["--at-epoch", restored.replayEpoch.uuidString])
        let fresh = TimelineJournalStore(directoryURL: directory)
        #expect(try await fresh.timelineProjection(for: timeline)?.hasAbandonedSession == true)
    }

    @Test("An abandonment that stopped inside a record can be run again", arguments: [0, 1])
    func interruptedAbandonment(completeRecords: Int) async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let node = UUID(), timeline = UUID(), runtime = UUID()
        let directory = TimelineJournalStore.nodeDirectory(for: node, in: home.appendingPathComponent("timeline-journals"))
        let store = TimelineJournalStore(directoryURL: directory)
        try await store.ensureTimelineCreated(timelineID: timeline, title: "Interrupted", runtimeInstanceID: runtime, attachments: [])
        try await TimelineJournalRecorder(journals: store).appendSessionTransition(
            timelineID: timeline, sessionID: "old", runtimeInstanceID: runtime, state: .ambiguous,
            projectKind: .local, cwd: "/work"
        )
        let url = TimelineJournalStore.fileURL(for: timeline, in: directory)
        let ambiguous = try Data(contentsOf: url)
        let abandoned = TimelineJournalPayload.sessionTransition(
            sessionID: "old", runtimeInstanceID: runtime, state: .lost, projectKind: .local, cwd: "/work",
            operatorAbandoned: true
        )
        // A real epoch record and abandon record, as the command writes them.
        try await TimelineJournal(fileURL: url, timelineID: timeline).append(abandoned)
        let written = try Data(contentsOf: url).dropFirst(ambiguous.count).split(separator: 0x0A)
        try #require(written.count == 2)
        // The process stopped halfway through the epoch record, or through the abandon record.
        var prefix = ambiguous
        for line in written.prefix(completeRecords) { prefix += line + [0x0A] }
        let damaged = prefix + written[completeRecords].prefix(40)
        try damaged.write(to: url)

        let cursor = try #require(await TimelineJournal(fileURL: url, timelineID: timeline).currentCursor())
        let selection = ["--turn-log", home.appendingPathComponent("turn-events-v1.jsonl").path,
                         "--node", node.uuidString, "--timeline", timeline.uuidString]
        let confirmation = selection + ["--at-epoch", cursor.replayEpoch.uuidString,
                                        "--at-sequence", String(cursor.sequence), "--expected-session", #""old""#]
        try await run(selection)
        await #expect(throws: (any Error).self) { try await run(confirmation) }
        #expect(try Data(contentsOf: url) == damaged)
        try await run(confirmation + ["--acknowledge-context-loss"])

        #expect(try Data(contentsOf: url).starts(with: prefix))
        let journal = try TimelineJournal(fileURL: url, timelineID: timeline)
        #expect(await journal.status() == .writable)
        #expect(try await journal.replay(after: cursor).map(\.payload) == [
            .replayEpochStarted(previousEpoch: cursor.replayEpoch, afterSequence: cursor.sequence),
            abandoned,
        ])
    }

    @Test("A journal with a damaged complete record is preserved and refused")
    func damagedJournalRefusesAbandonment() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let node = UUID()
        let directory = home.appendingPathComponent("timeline-journals", isDirectory: true)
            .appendingPathComponent(node.uuidString.lowercased(), isDirectory: true)
        let timeline = UUID(), runtime = UUID()
        let store = TimelineJournalStore(directoryURL: directory)
        try await store.ensureTimelineCreated(timelineID: timeline, title: "Test", runtimeInstanceID: runtime, attachments: [])
        try await TimelineJournalRecorder(journals: store).appendSessionTransition(
            timelineID: timeline, sessionID: "old", runtimeInstanceID: runtime, state: .ambiguous,
            projectKind: .local, cwd: "/work"
        )
        let journal = try await store.journal(for: timeline)
        let cursor = try #require(await journal.currentCursor())
        let url = TimelineJournalStore.fileURL(for: timeline, in: directory)
        var damaged = try Data(contentsOf: url)
        damaged.append(Data("0000000000000000 1700000000000 {}\n".utf8))
        try damaged.write(to: url)
        let arguments = [
            "--turn-log", home.appendingPathComponent("turn-events-v1.jsonl").path,
            "--node", node.uuidString, "--timeline", timeline.uuidString, "--expected-session", #""old""#,
            "--at-epoch", cursor.replayEpoch.uuidString, "--at-sequence", String(cursor.sequence), "--acknowledge-context-loss",
        ]
        await #expect(throws: TimelineJournalError.self) { try await run(arguments) }
        #expect(try Data(contentsOf: url) == damaged)
    }
}
