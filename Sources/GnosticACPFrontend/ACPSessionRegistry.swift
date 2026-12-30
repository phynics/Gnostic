// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
#if os(Linux)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// Durable metadata for ACP sessions. Conversation content remains in the
/// remote Timeline; this file only lets a restarted ACP child recover its
/// identity and validate the original client workspace.
public actor ACPSessionRegistry {
    private let url: URL
    private let publish: @Sendable (URL, URL) throws -> Void
    private let warn: @Sendable (String) -> Void

    public init(url: URL? = nil) {
        self.init(url: url ?? Self.defaultURL(), publish: Self.replaceFile) { warning in
            try? FileHandle.standardError.write(contentsOf: Data(warning.utf8))
        }
    }

    init(
        url: URL,
        publish: @escaping @Sendable (URL, URL) throws -> Void,
        warn: @escaping @Sendable (String) -> Void
    ) {
        self.url = url
        self.publish = publish
        self.warn = warn
    }

    func create(
        profileFingerprint: String,
        ascendantID: UUID,
        timelineID: UUID,
        cwd: String,
        title: String,
        nodeID: UUID? = nil, pendingOpen: Bool = false
    ) throws -> ACPSessionRecord {
        let now = Date()
        let record = ACPSessionRecord(
            id: UUID().uuidString.lowercased(),
            profileFingerprint: profileFingerprint,
            ascendantID: ascendantID,
            timelineID: timelineID,
            nodeID: nodeID,
            providerID: nil,
            cwd: cwd,
            title: title,
            createdAt: now,
            updatedAt: now,
            closedAt: nil, pendingOpen: pendingOpen ? true : nil
        )
        return try withRegistry { records in
            records[record.id] = record
            try persist(records)
            return record
        }
    }

    func record(id: String) throws -> ACPSessionRecord? {
        try withRegistry { $0[id] }
    }

    /// Runtime choices can first arrive after the opening reply. Mark
    /// that transition under the same lock as a concurrent close.
    func recordForUpdate(id: String, hasOptions: Bool) throws -> ACPSessionRecord? {
        try withRegistry { records in
            guard var record = records[id], record.closedAt == nil else { return nil }
            if hasOptions && record.requiresConfigResume != true {
                record.requiresConfigResume = true
                records[id] = record
                try persist(records)
            }
            return record
        }
    }

    func list(cwd: String?) throws -> [ACPSessionRecord] {
        try withRegistry { records in
            records.values
                .filter { cwd == nil || $0.cwd == cwd }
                .sorted { $0.updatedAt > $1.updatedAt }
        }
    }

    @discardableResult
    func close(id: String) throws -> ACPSessionRecord? {
        try updateOpenRecord(id: id) { record in
            record.updatedAt = Date()
            record.closedAt = record.updatedAt
            record.orphaned = false
        }
    }

    /// A refused reservation was never a usable editor Session. Unlike an
    /// orphaned Timeline there is no previous binding to retain for diagnosis.
    func discardRefusedOpen(_ reservation: ACPSessionRecord) throws {
        try withRegistry { records in
            guard let current = records[reservation.id], current.timelineID == reservation.timelineID,
                  current.pendingOpen == true else { return }
            records.removeValue(forKey: reservation.id)
            try persist(records)
        }
    }

    /// Only a confirmed explicit resume can undo a client close. Re-read
    /// under the file lock so a close or reconciliation during the RPC wins.
    func confirmBinding(_ expected: ACPSessionRecord, hasOptions: Bool = false) throws {
        try withRegistry { records in
            guard var record = records[expected.id], record.timelineID == expected.timelineID,
                  record.ascendantID == expected.ascendantID, record.closedAt == expected.closedAt,
                  !record.endedWithoutClose else {
                throw JSONRPCMethodError.invalidState("The Session changed while resuming.")
            }
            record.closedAt = nil
            record.orphaned = nil
            record.pendingOpen = nil
            if hasOptions { record.requiresConfigResume = true }
            record.updatedAt = Date()
            records[record.id] = record
            try persist(records)
        }
    }

    /// Ends a record whose remote Timeline is confirmed absent.
    ///
    /// ADR 0008 keeps the on-disk record for diagnostics and only marks it
    /// ended, so a restarted ACP child stops offering an orphaned session
    /// without losing its provenance. The first end wins: re-running
    /// reconciliation must not keep moving `closedAt` forward, and it never
    /// counts as client activity, so `updatedAt` stays put.
    @discardableResult
    func markEnded(id: String) throws -> ACPSessionRecord? {
        try withRegistry { records in
            guard var record = records[id], record.orphaned != true else { return records[id] }
            if record.closedAt == nil { record.closedAt = Date() }
            record.orphaned = true
            records[id] = record
            try persist(records)
            return record
        }
    }

    func touch(id: String, title: String? = nil) throws {
        _ = try updateOpenRecord(id: id) { record in
            record.updatedAt = Date()
            if let title { record.title = title }
        }
    }

    private typealias Records = [String: ACPSessionRecord]

    private func updateOpenRecord(
        id: String, _ update: (inout ACPSessionRecord) -> Void
    ) throws -> ACPSessionRecord? {
        try withRegistry { records in
            guard var record = records[id], record.closedAt == nil else { return records[id] }
            update(&record)
            records[id] = record
            try persist(records)
            return record
        }
    }

    /// Every editor window can have its own process. Lock the stable sibling,
    /// since each commit replaces the registry inode. Never suspend under the lock.
    private func withRegistry<T>(_ operation: (inout Records) throws -> T) throws -> T {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        let lock = directory.appendingPathComponent(".\(url.lastPathComponent).lock")
        let descriptor = open(lock.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var quarantined = false
        defer {
            // Release the lock before a potentially blocking stderr write, even on failure.
            try? handle.close()
            if quarantined {
                warn("Warning: Moved an invalid ACP session registry aside for recovery.\n")
            }
        }
        while flock(descriptor, LOCK_EX) != 0 {
            if errno != EINTR { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        defer { _ = flock(descriptor, LOCK_UN) }
        var records: Records
        if let loaded = try load() {
            records = loaded
        } else {
            let backup = url.appendingPathExtension("corrupt-\(UUID().uuidString)")
            try FileManager.default.moveItem(at: url, to: backup)
            quarantined = true
            records = [:]
        }
        return try operation(&records)
    }

    private func persist(_ records: Records) throws {
        let data = try JSONEncoder().encode(Array(records.values))
        let temporary = url.appendingPathExtension(UUID().uuidString)
        let descriptor = open(temporary.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { try? FileManager.default.removeItem(at: temporary) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.close()
        try publish(temporary, url)
    }

    private static func replaceFile(_ temporary: URL, _ destination: URL) throws {
        guard rename(temporary.path, destination.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    /// A missing file is empty. Only malformed data returns nil for quarantine.
    private func load() throws -> Records? {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            return [:]
        }
        var records: Records = [:]
        do {
            for record in try JSONDecoder().decode([ACPSessionRecord].self, from: data) {
                guard records.updateValue(record, forKey: record.id) == nil else {
                    return nil
                }
            }
        } catch is DecodingError {
            return nil
        }
        return records
    }

    static func defaultURL(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        if let configured = environment["GNOSTIC_STATE_HOME"], !configured.isEmpty {
            return URL(fileURLWithPath: configured, isDirectory: true)
                .appendingPathComponent("acp-sessions-v1.json")
        }
        #if os(macOS)
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("Gnostic", isDirectory: true)
            .appendingPathComponent("acp-sessions-v1.json")
        #else
        let base: URL
        if let configured = environment["XDG_STATE_HOME"], !configured.isEmpty {
            base = URL(fileURLWithPath: configured, isDirectory: true)
        } else {
            base = homeDirectory.appendingPathComponent(".local/state", isDirectory: true)
        }
        return base.appendingPathComponent("gnostic", isDirectory: true)
            .appendingPathComponent("acp-sessions-v1.json")
        #endif
    }
}
