// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation

#if os(Linux)
import Glibc
#else
import Darwin
#endif

/// Keeps a second Node out of a state folder.
///
/// Two Nodes that write the same Timeline journals damage them. The operating
/// system releases the lock when the process ends, also after a crash, so the
/// file itself can stay.
final class StateFolderLock: Sendable {
    static let fileName = ".gnostic-node.lock"

    private let descriptor: Int32

    init(folder: URL) throws {
        let file = folder.appendingPathComponent(Self.fileName)
        do {
            if !FileManager.default.fileExists(atPath: folder.path) {
                try FileManager.default.createDirectory(
                    at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
                )
            }
        } catch {
            throw StateFolderLockError.unusable(folder: folder.path, reason: error.localizedDescription)
        }
        // A Runtime must not inherit the lock. It can outlive a killed Node and
        // would then stop the restart of that Node.
        let descriptor = open(file.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else {
            throw StateFolderLockError.unusable(folder: folder.path, reason: String(cString: strerror(errno)))
        }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let failure = errno
            defer { close(descriptor) }
            guard failure == EWOULDBLOCK else {
                throw StateFolderLockError.unusable(folder: folder.path, reason: String(cString: strerror(failure)))
            }
            throw StateFolderLockError.inUse(folder: folder.path, processID: Self.processID(in: descriptor))
        }
        self.descriptor = descriptor
        // The lock holds without the process ID, which only improves the message.
        let text = Array("\(getpid())\n".utf8)
        if ftruncate(descriptor, 0) == 0 { _ = pwrite(descriptor, text, text.count, 0) }
    }

    deinit { close(descriptor) }

    private static func processID(in descriptor: Int32) -> Int32? {
        var buffer = [UInt8](repeating: 0, count: 32)
        let count = pread(descriptor, &buffer, buffer.count, 0)
        guard count > 0 else { return nil }
        return Int32(String(decoding: buffer.prefix(count), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

enum StateFolderLockError: Error, Equatable, LocalizedError {
    case inUse(folder: String, processID: Int32?)
    case unusable(folder: String, reason: String)

    var errorDescription: String? {
        switch self {
        case let .inUse(folder, processID):
            let owner = processID.map { " (process ID \($0))" } ?? ""
            return "Another Gnostic Node\(owner) uses the state folder \(folder). Stop that Node, or give this one another folder with GNOSTIC_STATE_HOME or --turn-log."
        case let .unusable(folder, reason):
            return "Gnostic cannot lock the state folder \(folder): \(reason)."
        }
    }
}
