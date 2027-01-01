// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
#if os(Linux)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
import GnosticHost

/// A process-safe, atomically persisted manifest store.
public struct CLIConfigurationStore: Sendable {
    static let defaultFileName = "config.json"

    public let baseDirectory: URL
    private let explicitConfigURL: URL?
    public let environment: [String: String]

    /// Creates a store. An explicit config path wins over `GNOSTIC_CONFIG`.
    public init(
        baseDirectory: URL? = nil,
        configPath: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        if let configPath {
            self.baseDirectory = configPath.deletingLastPathComponent()
            self.explicitConfigURL = configPath
        } else if let baseDirectory {
            self.baseDirectory = baseDirectory
            self.explicitConfigURL = nil
        } else if let custom = environment["GNOSTIC_CONFIG"], !custom.isEmpty {
            let url = URL(fileURLWithPath: custom)
            self.baseDirectory = url.deletingLastPathComponent()
            self.explicitConfigURL = url
        } else {
            self.baseDirectory = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".gnostic", isDirectory: true)
            self.explicitConfigURL = nil
        }
        self.environment = environment
    }

    /// Compatibility spelling for callers that model the command-line flag as an explicit path.
    public init(explicitPath: URL, environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.init(configPath: explicitPath, environment: environment)
    }

    public init(path: URL, environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.init(configPath: path, environment: environment)
    }

    public init(configPath: String, environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.init(configPath: URL(fileURLWithPath: configPath), environment: environment)
    }

    public init(explicitPath: String, environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.init(configPath: URL(fileURLWithPath: explicitPath), environment: environment)
    }

    public func path() -> URL {
        explicitConfigURL ?? baseDirectory.appendingPathComponent(Self.defaultFileName)
    }

    /// Loads the current manifest.
    public func loadManifest() throws -> NodeManifest {
        guard FileManager.default.fileExists(atPath: path().path) else {
            throw CLIConfigurationError.missingFile(path())
        }
        // Atomic replacement gives readers a complete snapshot. Only a
        // normalization write needs the lock, and must re-read under it.
        guard let snapshot = try readSnapshot() else { throw CLIConfigurationError.missingFile(path()) }
        guard snapshot.needsNormalization else { return snapshot.manifest }
        return try ManifestStoreLock.withLock(at: path(), readOnly: { snapshot.manifest }) {
            guard let manifest = try loadManifestUnlocked(allowReadOnly: true) else {
                throw CLIConfigurationError.missingFile(path())
            }
            return manifest
        }
    }

    /// Creates the default resource graph, refusing to replace any existing
    /// file (including an empty or malformed one).
    @discardableResult
    public func initializeManifest() throws -> NodeManifest {
        try ManifestStoreLock.withLock(at: path()) {
            guard !FileManager.default.fileExists(atPath: path().path) else {
                throw CLIConfigurationError.fileAlreadyExists(path())
            }
            let manifest = NodeManifest.makeDefault(broker: defaultBroker)
            try manifest.validate()
            try writeManifestUnlocked(manifest)
            return manifest
        }
    }

    /// Loads the current manifest, or an empty manifest when none exists.
    ///
    /// A preview needs a before-image even when the file does not exist yet,
    /// so `config init --dry-run` can show what it would create.
    ///
    /// - Returns: The manifest, or an empty graph for the default broker.
    public func loadManifestOrEmpty() throws -> NodeManifest {
        guard FileManager.default.fileExists(atPath: path().path) else {
            return NodeManifest.empty(broker: defaultBroker)
        }
        return try loadManifest()
    }

    /// Creates an isolated, writable copy of this store for a dry run.
    ///
    /// The preview copies the current manifest into a temporary directory and
    /// returns a store rooted there. A mutation applied to the preview store
    /// writes only to the copy, so the caller can compare before and after and
    /// then discard the copy. The lock and atomic-write behavior are unchanged.
    ///
    /// - Returns: A preview store and its cleanup handle.
    /// - Throws: A write error when the temporary copy cannot be created.
    public func previewManifest() throws -> ManifestPreview {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("gnostic-config-preview-\(UUID.makeVersion4().uuidString)", isDirectory: true)
        guard mkdir(directory.path, 0o700) == 0 else { throw CLIConfigurationError.writeFailed(directory) }
        do {
            guard chmod(directory.path, 0o700) == 0 else { throw CLIConfigurationError.writeFailed(directory) }
            if FileManager.default.fileExists(atPath: path().path) {
                let destination = directory.appendingPathComponent(Self.defaultFileName)
                try Self.writePrivate(Data(contentsOf: path()), to: destination)
            }
            return ManifestPreview(
                store: CLIConfigurationStore(baseDirectory: directory, environment: environment),
                directory: directory
            )
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw CLIConfigurationError.writeFailed(directory)
        }
    }

    /// Mutates the manifest under the writer lock and atomically replaces the file.
    @discardableResult
    public func mutateManifest(_ mutation: (inout NodeManifest) throws -> Void) throws -> NodeManifest {
        try ManifestStoreLock.withLock(at: path()) {
            var manifest = try existingManifestOrEmptyUnlocked()
            let original = manifest
            try mutation(&manifest)
            manifest = manifest.normalized()
            try manifest.validate(against: original)
            try writeManifestUnlocked(manifest)
            return manifest
        }
    }

    /// Loads the effective compatibility configuration with environment overrides.
    public func load() throws -> CLIConfiguration {
        guard FileManager.default.fileExists(atPath: path().path) else {
            return try applyEnvironmentOverrides(to: .defaults)
        }
        if let data = try? Data(contentsOf: path()), data.isEmpty {
            return try applyEnvironmentOverrides(to: .defaults)
        }
        return try effectiveConfiguration(for: loadManifest())
    }

    /// Derives compatibility settings from an already-loaded manifest snapshot.
    ///
    /// Commands that need both the resource graph and the legacy broker
    /// overrides use this to avoid reading the manifest a second time.
    public func effectiveConfiguration(for manifest: NodeManifest) throws -> CLIConfiguration {
        try applyEnvironmentOverrides(to: configuration(from: manifest))
    }

    private func applyEnvironmentOverrides(to initial: CLIConfiguration) throws -> CLIConfiguration {
        var configuration = initial
        for key in ConfigurationKey.allCases {
            guard let variable = key.environmentVariable, let value = environment[variable] else { continue }
            configuration = try configuration.setting(value, for: key)
        }
        return configuration
    }

    /// Sets a broker compatibility key in the manifest, preserving all unrelated graph data.
    public func setValue(_ value: String, for key: ConfigurationKey) throws {
        let validated = try key.validatedValue(value)
        try ManifestStoreLock.withLock(at: path()) {
            var manifest = try existingManifestOrEmptyUnlocked()
            var configuration = configuration(from: manifest)
            configuration = try configuration.setting(validated, for: key)
            manifest = try manifestApplying(configuration, to: manifest)
            try manifest.validate()
            try writeManifestUnlocked(manifest)
        }
    }

    public func redactedDescription(for configuration: CLIConfiguration) -> String {
        configuration.redactedDescription()
    }

    public func redactedDescription(for manifest: NodeManifest) -> String {
        manifest.redactedDescription()
    }

    private func loadManifestUnlocked(allowReadOnly: Bool = false) throws -> NodeManifest? {
        guard let snapshot = try readSnapshot() else { return nil }
        if snapshot.needsNormalization {
            try writeManifestUnlocked(snapshot.manifest, allowReadOnly: allowReadOnly)
        }
        return snapshot.manifest
    }

    /// The removed key that the manifest still has, with what to say about it.
    ///
    /// The decoder ignores the key, and the next write drops it, so read this
    /// before any other access.
    func removedKeyNotice() -> (path: String, message: String)? {
        struct Probe: Decodable {
            struct Node: Decodable { let approvalMode: String? }
            let node: Node
        }
        guard let data = try? Data(contentsOf: path()),
              (try? JSONDecoder().decode(Probe.self, from: data))?.node.approvalMode != nil else { return nil }
        return ("node.approvalMode", "The manifest key node.approvalMode has no effect. Gnostic 0.6.0 removed it.")
    }

    func warnAboutRemovedKeys() {
        guard let notice = removedKeyNotice() else { return }
        FileHandle.standardError.write(Data("warning: \(notice.message)\n".utf8))
    }

    private func readSnapshot() throws -> (manifest: NodeManifest, needsNormalization: Bool)? {
        let url = path()
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }

        let data: Data
        do { data = try Data(contentsOf: url) } catch { throw CLIConfigurationError.malformedFile(url) }
        if data.isEmpty {
            throw CLIConfigurationError.malformedFile(url)
        }

        do {
            let manifest = try JSONDecoder().decode(NodeManifest.self, from: data)
            let canonical = manifest.normalized()
            try canonical.validate()
            return (canonical, canonical != manifest)
        } catch let error as NodeManifestError {
            throw CLIConfigurationError.invalidManifest(error, url)
        } catch {
            throw CLIConfigurationError.malformedFile(url)
        }
    }

    private func existingManifestOrEmptyUnlocked() throws -> NodeManifest {
        if FileManager.default.fileExists(atPath: path().path) {
            let data = try Data(contentsOf: path())
            if data.isEmpty { throw CLIConfigurationError.malformedFile(path()) }
        }
        return try loadManifestUnlocked() ?? NodeManifest.empty(broker: defaultBroker)
    }

    private var defaultBroker: NodeManifest.Broker {
        let defaults = CLIConfiguration.defaults
        return .init(
            host: defaults.mqttHost, port: defaults.mqttPort, namespace: defaults.mqttNamespace,
            transport: defaults.transport
        )
    }

    private func writeManifestUnlocked(_ manifest: NodeManifest, allowReadOnly: Bool = false) throws {
        let url = path()
        do {
            let directory = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(manifest)
            let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID.makeVersion4().uuidString).tmp")
            try Self.writePrivate(data, to: temporary)
            guard rename(temporary.path, url.path) == 0 else {
                let code = errno
                try? FileManager.default.removeItem(at: temporary)
                // Linux rejects replacement of a bind mount even with a writable parent.
                if allowReadOnly && code == EBUSY { return }
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
        } catch let error as POSIXError where allowReadOnly && [.EROFS, .EACCES, .EPERM].contains(error.code) {
            // The locked snapshot is already normalized and validated.
            return
        } catch {
            throw CLIConfigurationError.writeFailed(url)
        }
    }

    /// Create privately and restore any owner bits masked by umask before writing.
    private static func writePrivate(_ data: Data, to file: URL) throws {
        let fd = open(file.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            guard fchmod(fd, 0o600) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
        } catch {
            try? handle.close()
            try? FileManager.default.removeItem(at: file)
            throw error
        }
    }

    private func configuration(from manifest: NodeManifest) -> CLIConfiguration {
        let broker = manifest.broker.normalized()
        var result = CLIConfiguration(
            mqttHost: broker.host,
            mqttPort: broker.port,
            mqttNamespace: broker.namespace,
            mqttUsername: broker.username,
            mqttPassword: broker.password
        )
        result.transport = broker.transport
        return result
    }

    private func manifestApplying(_ configuration: CLIConfiguration, to manifest: NodeManifest) throws -> NodeManifest {
        var result = manifest
        result.broker = .init(host: configuration.mqttHost, port: configuration.mqttPort, namespace: configuration.mqttNamespace, username: configuration.mqttUsername, password: configuration.mqttPassword, transport: configuration.transport).normalized()
        return result
    }
}

/// A writable manifest copy for `config --dry-run`.
///
/// The handle owns the temporary directory. Call ``discard()`` when the diff
/// is complete so a dry run leaves no state behind.
public struct ManifestPreview: Sendable {
    /// The store rooted at the temporary copy.
    public let store: CLIConfigurationStore
    private let directory: URL

    init(store: CLIConfigurationStore, directory: URL) {
        self.store = store
        self.directory = directory
    }

    /// Removes the temporary copy.
    public func discard() {
        try? FileManager.default.removeItem(at: directory)
    }
}

enum ManifestStoreLock {
    static func withLock<T>(
        at file: URL, readOnly: (() -> T)? = nil, _ operation: () throws -> T
    ) throws -> T {
        let directory = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        let lockURL = directory.appendingPathComponent(".\(file.lastPathComponent).lock")
        let descriptor = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else {
            if let readOnly, errno == EROFS || errno == EACCES { return readOnly() }
            throw CLIConfigurationError.writeFailed(lockURL)
        }
        defer { close(descriptor) }
        while flock(descriptor, LOCK_EX) != 0 {
            guard errno == EINTR else { throw CLIConfigurationError.writeFailed(lockURL) }
        }
        defer { _ = flock(descriptor, LOCK_UN) }
        return try operation()
    }
}
