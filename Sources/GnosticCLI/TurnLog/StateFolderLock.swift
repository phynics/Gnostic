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
            throw StateFolderLockError.inUse(folder: folder.path, owner: Self.owner(in: descriptor))
        }
        self.descriptor = descriptor
        // The lock holds without this text, which only improves the message.
        let owner = Self.ownerText(processID: getpid(), isInContainer: Self.isInContainer, host: Self.hostName())
        let text = Array((owner + "\n").utf8)
        if ftruncate(descriptor, 0) == 0 { _ = pwrite(descriptor, text, text.count, 0) }
    }

    deinit { close(descriptor) }

    static func ownerText(processID: Int32, isInContainer: Bool, host: String) -> String {
        "process ID \(processID)\(isInContainer ? " in a container" : "") on \(host)"
    }

    /// A process ID in a container means nothing outside it. The host name does
    /// not show the difference, because a container can use that of the machine.
    static var isInContainer: Bool {
        ["/run/.containerenv", "/.dockerenv"].contains { FileManager.default.fileExists(atPath: $0) }
    }

    private static func hostName() -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        guard gethostname(&buffer, buffer.count - 1) == 0 else { return "an unknown host" }
        return String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    }

    private static func owner(in descriptor: Int32) -> String? {
        var buffer = [UInt8](repeating: 0, count: 512)
        let count = pread(descriptor, &buffer, buffer.count, 0)
        guard count > 0 else { return nil }
        let text = String(decoding: buffer.prefix(count), as: UTF8.self)
        return text.split(whereSeparator: \.isNewline).first.map(String.init)
    }
}

enum StateFolderLockError: Error, Equatable, LocalizedError {
    case inUse(folder: String, owner: String?)
    case unusable(folder: String, reason: String)

    var errorDescription: String? {
        switch self {
        case let .inUse(folder, owner):
            return "Another Gnostic Node\(owner.map { " (\($0))" } ?? "") uses the state folder \(folder). Stop that Node, or give this one its own state folder: the folder of the --turn-log file if you use that option, otherwise GNOSTIC_STATE_HOME."
        case let .unusable(folder, reason):
            return "Gnostic cannot lock the state folder \(folder): \(reason)."
        }
    }
}
