// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticProtocol

/// The broker identity is part of the cache key so a profile cannot leak from
/// one local Gnostic namespace into another.
public struct ACPProfileCacheKey: Codable, Equatable, Sendable {
    public let host: String
    public let port: Int
    public let namespace: String
    public let transport: GnosticTransport

    public init(host: String, port: Int, namespace: String, transport: GnosticTransport = .mqtt) {
        self.host = host
        self.port = port
        self.namespace = namespace
        self.transport = transport
    }
}

/// A short-lived cache for dynamic ACP profile sources. Profile discovery is
/// metadata, not a live-session operation, so a bounded cache avoids opening a
/// new transport connection for every Pi startup/configuration evaluation.
public struct ACPProfileCache: Sendable {
    public static let maxAge: TimeInterval = 30

    private struct Entry: Codable, Sendable {
        let version: Int
        let key: ACPProfileCacheKey
        let generatedAt: Date
        let bundle: ACPProfileBundle
    }

    private let url: URL

    public init(url: URL? = nil) {
        self.url = url ?? Self.defaultURL()
    }

    public func load(for key: ACPProfileCacheKey, now: Date = Date()) -> ACPProfileBundle? {
        guard let data = try? Data(contentsOf: url),
              let entry = try? JSONDecoder().decode(Entry.self, from: data),
              entry.version == 1,
              entry.key == key,
              entry.bundle.version == ACPProfileBundle.currentVersion,
              !entry.bundle.profiles.isEmpty else { return nil }
        let age = now.timeIntervalSince(entry.generatedAt)
        guard age >= 0, age <= Self.maxAge else { return nil }
        return entry.bundle
    }

    public func store(
        _ bundle: ACPProfileBundle,
        for key: ACPProfileCacheKey,
        generatedAt: Date = Date()
    ) throws {
        // Do not cache an empty discovery result: a serve process may come up
        // between Pi's initial probes, and that result should not be sticky.
        guard !bundle.profiles.isEmpty else { return }
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let entry = Entry(version: 1, key: key, generatedAt: generatedAt, bundle: bundle)
        try JSONEncoder().encode(entry).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private static func defaultURL() -> URL {
        ACPSessionRegistry.defaultURL()
            .deletingLastPathComponent()
            .appendingPathComponent("acp-profiles-v1.json")
    }
}

extension ACPProfileBundle {
    /// Whether every profile survives a `gnostic serve` restart.
    ///
    /// A profile that pins `--provider` names one serve process, so it stops
    /// resolving as soon as that process is replaced. Bundles cached before the
    /// node-bound contract have that shape and are discarded on load.
    public var isRestartStable: Bool {
        profiles.allSatisfy { !$0.args.contains("--provider") }
    }
}
