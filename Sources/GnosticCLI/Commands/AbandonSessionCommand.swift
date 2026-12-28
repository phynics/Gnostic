// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import ArgumentParser
import Foundation
import GnosticCore

/// Local recovery only. The same exclusive lock as serve covers both the
/// comparison with the operator's observation and the durable transition.
struct AbandonSessionCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "abandon-session",
        abstract: "Inspect or abandon an ambiguous Session on a stopped Node.",
        discussion: """
        Stop the owning Node and inspect with --node and --timeline first. To abandon the Session, \
        supply its exact ID, journal epoch, sequence and --acknowledge-context-loss. \
        The replacement starts without the previous Runtime context. \
        An old operation may still have executed. No prompt is retried.
        """
    )

    @Option(help: "Owning Node UUID from the serve configuration.")
    var node: String

    @Option(help: "Timeline UUID.")
    var timeline: String

    @Option(name: .customLong("turn-log"), help: "Use the same path as serve, overriding GNOSTIC_STATE_HOME.")
    var turnLogPath: String?

    @Option(help: "The JSON string from inspection, including its double quotes.")
    var expectedSession: String?

    @Option(help: "A regular file containing the exact JSON string from inspection, instead of --expected-session.")
    var expectedSessionFile: String?

    @Option(help: "The replay epoch UUID from inspection.")
    var atEpoch: String?

    @Option(help: "The journal sequence from inspection.")
    var atSequence: UInt64?

    @Flag(help: "Give up the old Runtime context and retain the Timeline.")
    var acknowledgeContextLoss = false

    func run() async throws {
        guard let nodeID = UUID(uuidString: node) else { throw ValidationError("Expected a Node UUID.") }
        guard let id = UUID(uuidString: timeline) else { throw ValidationError("Expected a Timeline UUID.") }
        let location = TurnLogLocation(turnLogPath: turnLogPath)
        guard let home = location.stateHome(), let root = location.timelineJournalDirectory() else {
            throw ValidationError("Pass --turn-log or set GNOSTIC_STATE_HOME to the owning Node's state folder.")
        }
        let directory = TimelineJournalStore.nodeDirectory(for: nodeID, in: root)
        let url = TimelineJournalStore.fileURL(for: id, in: directory)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw ValidationError("No journal for that Timeline in this state folder.")
        }
        let lock = try StateFolderLock(folder: home)
        defer { withExtendedLifetime(lock) {} }
        let (session, cursor) = try TimelineJournal.ambiguousSession(fileURL: url, timelineID: id)
        if expectedSession == nil, expectedSessionFile == nil, atEpoch == nil, atSequence == nil, !acknowledgeContextLoss {
            let quotedID = String(decoding: try JSONEncoder().encode(session.sessionID), as: UTF8.self)
            print("Ambiguous Session ID \(quotedID) at epoch \(cursor.replayEpoch.uuidString), sequence \(cursor.sequence).")
            print("Abandonment loses Runtime context. It cannot confirm that previous work stopped.")
            return
        }
        guard let atEpoch, let epoch = UUID(uuidString: atEpoch), let atSequence, acknowledgeContextLoss else {
            throw ValidationError("Confirmation requires --at-epoch, --at-sequence and --acknowledge-context-loss.")
        }
        guard cursor == TimelineReplayCursor(replayEpoch: epoch, sequence: atSequence),
              try matchesExpectedSession(session.sessionID) else {
            throw ValidationError("The Session or journal changed. Inspect again before confirming.")
        }
        let journal = try TimelineJournal(fileURL: url, timelineID: id)
        try await journal.append(.sessionTransition(
            sessionID: session.sessionID, runtimeInstanceID: session.runtimeInstanceID,
            state: .lost, projectKind: session.projectKind, cwd: session.cwd, operatorAbandoned: true
        ))
        print("Session abandoned. Restart the Node to use a new Session without the previous Runtime context.")
        print("Timeline history is preserved. No prompt was retried. Previous work may still have executed.")
    }

    private func matchesExpectedSession(_ id: String) throws -> Bool {
        switch (expectedSession, expectedSessionFile) {
        case let (argument?, nil):
            guard let expected = try? JSONDecoder().decode(String.self, from: Data(argument.utf8)) else {
                throw ValidationError("Supply the Session ID as a JSON string, including the double quotes.")
            }
            return id.utf8.elementsEqual(expected.utf8)
        case let (nil, path?):
            let url = URL(fileURLWithPath: path)
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw ValidationError("Supply a regular file containing the inspected JSON string.")
            }
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            // Bound the read by the journaled value. Permit one trailing LF.
            let displayed = try JSONEncoder().encode(id)
            guard var bytes = try file.read(upToCount: displayed.count + 2),
                  try file.read(upToCount: 1) == nil else { return false }
            if bytes.last == 10 { bytes.removeLast() }
            return bytes == displayed
        default:
            throw ValidationError("Supply exactly one of --expected-session or --expected-session-file.")
        }
    }
}
