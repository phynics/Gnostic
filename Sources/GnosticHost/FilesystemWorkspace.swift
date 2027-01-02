// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// A configuration failure or protocol violation of the filesystem Workspace.
///
/// Messages name the Workspace or the tool, never a filesystem path.
enum FilesystemWorkspaceError: Error, Equatable, Sendable, LocalizedError {
    /// The manifest `uri` is not an absolute path or a local `file:` URL.
    case invalidRootURI(UUID)
    /// The configured root does not exist or cannot be resolved.
    case rootNotFound(UUID)
    /// The configured root exists but is not a directory.
    case rootNotDirectory(UUID)
    /// The invoked tool is not advertised by this Workspace.
    case unknownTool(String)

    var errorDescription: String? {
        switch self {
        case let .invalidRootURI(id):
            "Filesystem Workspace \(id.uuidString) needs an absolute directory path or file URL as its uri."
        case let .rootNotFound(id):
            "The root directory of filesystem Workspace \(id.uuidString) does not exist."
        case let .rootNotDirectory(id):
            "The root of filesystem Workspace \(id.uuidString) is not a directory."
        case let .unknownTool(tool):
            "The filesystem Workspace has no tool '\(tool)'."
        }
    }

    var reasonCode: String {
        switch self {
        case .invalidRootURI: "filesystemWorkspaceInvalidRootURI"
        case .rootNotFound: "filesystemWorkspaceRootNotFound"
        case .rootNotDirectory: "filesystemWorkspaceRootNotDirectory"
        case .unknownTool: "filesystemWorkspaceUnknownTool"
        }
    }
}

/// A read-only local filesystem Workspace confined to one root directory.
///
/// The manifest entry has `kind` `"filesystem"` and a `uri` that names the
/// root: an absolute path or a `file:` URL. The root must exist and be a
/// directory when the Node starts.
///
/// The Workspace advertises two tools, `list_directory` and `read_file`. Both
/// take a Workspace-relative `path`, and `read_file` also takes a byte `offset`
/// and `limit`. Neither requires permission, because attaching the Workspace is
/// the consent to read it (ADR 0023). The gateway does not validate arguments against the declared
/// schema, so the adapter does.
///
/// Containment rests on three checks, applied to every call:
/// 1. A path that is absolute, or has a `..` component, is rejected before it
///    touches the filesystem.
/// 2. The path is resolved with `realpath`, which follows every symlink, and
///    the result must be the root or lie below it. The comparison is on whole
///    path components, so `/data/root-other` is not inside `/data/root`.
/// 3. The path is opened without following a final symlink, and the opened
///    descriptor's own path is checked against the root again. That closes the
///    window in which a directory is swapped for a symlink after step 2.
///
/// Results are bounded so that the encoded result fits the Gnostic wire
/// payload, and say so when they are cut.
///
/// A file call can block for a long time, so the tools and the health probe run
/// on ``BoundedBlockingWork``, not on the main actor. At most four tool calls
/// that have not returned are admitted, and a further one fails with
/// ``WorkspaceServiceError/busy``. The root is resolved synchronously when the
/// Node starts.
@MainActor
final class FilesystemWorkspace: LocalWorkspace, LocalWorkspaceHealth {
    /// The manifest `workspaces[].kind` this adapter serves.
    nonisolated static let kind = "filesystem"

    nonisolated static let listToolID = "list_directory"
    nonisolated static let readToolID = "read_file"

    /// The most bytes of text in one result, without its marker line. JSON can
    /// spend six bytes on one, so the result fits a large event
    /// (``GnosticWirePayload/maximumBytes``).
    nonisolated private static let maximumTextBytes = 65_536
    /// The longest UTF-8 character. A smaller read could return no text.
    nonisolated private static let minimumReadBytes = 4
    nonisolated private static let maximumPathBytes = 1_024
    nonisolated private static let maximumEnumeratedEntries = 4_096
    private static let maximumOutstandingCalls = 4
    private static let healthTimeout = Duration.milliseconds(500)

    /// The resolved root, as the file work sees it.
    private struct Root: Sendable {
        let path: String
        let prefix: String
    }

    let reference: BackendWorkspaceReference
    private let root: Root
    private let beforeFileAccess: @Sendable () -> Void
    private let fileWork = BoundedBlockingWork(
        label: "me.atkn.gnostic.filesystem-workspace.files", maximumOutstanding: maximumOutstandingCalls
    )
    /// Apart from ``fileWork``, so that busy tools do not delay the health probe.
    private let healthWork = BoundedBlockingWork(
        label: "me.atkn.gnostic.filesystem-workspace.health", maximumOutstanding: 1
    )
    /// The one bounded wait on the outstanding health probe. It ends at the
    /// deadline or with the probe, and it is cleared when the probe ends.
    private var healthWait: Task<Void, Never>?
    /// The detached tasks that wait for a health probe to end. A timeout does
    /// not end one, so each probe gets only one.
    private(set) var healthWaiterCount = 0
    /// The root was a directory when the Workspace was created.
    private var lastKnownHealth = true

    /// Registers the kind in a Workspace registry.
    nonisolated static func register(in registry: inout WorkspaceAdapterRegistry) {
        registry.registerProduct(kind: kind) { configuration in
            try FilesystemWorkspace(configuration: configuration)
        }
    }

    /// Creates the Workspace from its manifest entry.
    ///
    /// - Parameters:
    ///   - configuration: The manifest entry.
    ///   - beforeFileAccess: Runs on the thread of each tool call and health
    ///     probe, before it touches the filesystem. Tests delay the volume here.
    /// - Throws: ``FilesystemWorkspaceError`` when the root is missing, is not
    ///   an absolute path or `file:` URL, or is not a directory.
    init(configuration: NodeManifest.Workspace, beforeFileAccess: @escaping @Sendable () -> Void = {}) throws {
        self.beforeFileAccess = beforeFileAccess
        guard let path = configuration.localPath else {
            throw FilesystemWorkspaceError.invalidRootURI(configuration.id)
        }
        guard let resolved = Self.realPath(path) else {
            throw FilesystemWorkspaceError.rootNotFound(configuration.id)
        }
        var info = stat()
        guard stat(resolved, &info) == 0 else {
            throw FilesystemWorkspaceError.rootNotFound(configuration.id)
        }
        guard Self.isKind(info, S_IFDIR) else {
            throw FilesystemWorkspaceError.rootNotDirectory(configuration.id)
        }
        root = Root(path: resolved, prefix: resolved == "/" ? "/" : resolved + "/")
        reference = BackendWorkspaceReference(
            id: configuration.id,
            uri: configuration.uri,
            status: .available,
            tools: Self.tools
        )
    }

    /// Whether the root is still a directory.
    ///
    /// A probe that does not answer in time gives the last known health, until
    /// it ends. A slow volume is not an unhealthy one, and nothing sets an
    /// unavailable local Workspace back.
    var isHealthy: Bool {
        get async {
            await (healthWait ?? startHealthProbe()).value
            return lastKnownHealth
        }
    }

    /// Starts the one outstanding probe and the one wait on it. The tasks only
    /// wait: the file call runs on ``healthWork``.
    private func startHealthProbe() -> Task<Void, Never> {
        let probe = Task { [path = root.path, healthWork, beforeFileAccess] in
            let answer = try? await healthWork.run {
                beforeFileAccess()
                var info = stat()
                return stat(path, &info) == 0 && Self.isKind(info, S_IFDIR)
            }
            if let answer { lastKnownHealth = answer }
            healthWait = nil
        }
        healthWaiterCount += 1
        let wait = Task {
            _ = await BoundedWait.run(timeout: Self.healthTimeout) { @MainActor in
                await probe.value
                self.healthWaiterCount -= 1
            }
        }
        healthWait = wait
        return wait
    }

    func listTools() async throws -> [BackendWorkspaceTool] { Self.tools }

    func executeTool(id: String, parameters: [String: GnosticJSONValue]) async throws -> BackendWorkspaceResult {
        guard let accepted = Self.argumentNames[id] else { throw FilesystemWorkspaceError.unknownTool(id) }
        guard accepted.isSuperset(of: parameters.keys) else {
            return .failure("Only these arguments are accepted: \(accepted.sorted().joined(separator: ", ")).")
        }
        let work: @Sendable () -> BackendWorkspaceResult
        do {
            let path = try Self.pathArgument(parameters, required: id == Self.readToolID).get()
            if id == Self.readToolID {
                let offset = try Self.integerArgument("offset", in: parameters, minimum: 0, default: 0).get()
                let limit = try Self.integerArgument(
                    "limit", in: parameters, minimum: Self.minimumReadBytes, default: Self.maximumTextBytes
                ).get()
                work = { [root] in Self.readFile(path, offset: offset, limit: min(limit, Self.maximumTextBytes), in: root) }
            } else {
                work = { [root] in Self.listDirectory(path, in: root) }
            }
        } catch {
            return .failure(error.message)
        }
        do {
            return try await fileWork.run { [beforeFileAccess] in
                beforeFileAccess()
                return work()
            }
        } catch BoundedBlockingWork.Failure.busy {
            throw WorkspaceServiceError.busy
        }
    }

    // MARK: - Tool catalog

    private static let argumentNames: [String: Set<String>] = [
        listToolID: ["path"],
        readToolID: ["path", "offset", "limit"],
    ]

    private static var tools: [BackendWorkspaceTool] {
        func argument(_ type: String, _ description: String, _ bounds: [String: Int64] = [:]) -> GnosticJSONValue {
            var fields = bounds.mapValues { GnosticJSONValue.integer($0) }
            fields["type"] = .string(type)
            fields["description"] = .string(description)
            return .dictionary(fields)
        }
        func schema(_ properties: [String: GnosticJSONValue], required: [String] = []) -> GnosticJSONValue {
            var fields: [String: GnosticJSONValue] = [
                "type": .string("object"),
                "properties": .dictionary(properties),
                "additionalProperties": .boolean(false),
            ]
            if !required.isEmpty { fields["required"] = .array(required.map { .string($0) }) }
            return .dictionary(fields)
        }
        return [
            BackendWorkspaceTool(
                id: listToolID,
                name: "List directory",
                description: "List the entries of a directory in the Workspace, with their kind. Output is bounded and says when it is cut.",
                parametersSchema: schema([
                    "path": argument("string", "Workspace-relative directory path. Omit or use '.' for the Workspace root."),
                ]),
                requiresPermission: false
            ),
            BackendWorkspaceTool(
                id: readToolID,
                name: "Read file",
                description: "Read a UTF-8 text file in the Workspace. One call returns up to \(maximumTextBytes) bytes. "
                    + "A partial read ends with a line that gives the file size, the modification time and the offset to continue with.",
                parametersSchema: schema([
                    "path": argument("string", "Workspace-relative file path."),
                    "offset": argument("integer", "Byte to start at. Omit to start at the beginning.", ["minimum": 0]),
                    "limit": argument(
                        "integer", "The most bytes of text to return. Omit for the maximum.",
                        ["minimum": Int64(minimumReadBytes), "maximum": Int64(maximumTextBytes)]
                    ),
                ], required: ["path"]),
                requiresPermission: false
            ),
        ]
    }

    // MARK: - Arguments

    private static func pathArgument(
        _ parameters: [String: GnosticJSONValue],
        required: Bool
    ) -> Result<String, ToolFailure> {
        guard let value = parameters["path"] else {
            return required ? .failure(ToolFailure("The 'path' argument is required.")) : .success("")
        }
        guard case let .string(path) = value else {
            return .failure(ToolFailure("The 'path' argument must be a string."))
        }
        if required, path.isEmpty { return .failure(ToolFailure("The 'path' argument must not be empty.")) }
        return .success(path)
    }

    private static func integerArgument(
        _ name: String,
        in parameters: [String: GnosticJSONValue],
        minimum: Int,
        default defaultValue: Int
    ) -> Result<Int, ToolFailure> {
        let number: Int? = switch parameters[name] {
        case nil: defaultValue
        case let .integer(value): Int(exactly: value)
        case let .unsignedInteger(value): Int(exactly: value)
        case let .number(value): Int(exactly: value)
        default: nil
        }
        // The upper bound keeps the arithmetic on offsets from overflowing.
        guard let number, number >= minimum, number <= Int.max / 2 else {
            return .failure(ToolFailure("The '\(name)' argument must be a whole number of at least \(minimum)."))
        }
        return .success(number)
    }

    // MARK: - Tools

    nonisolated private static func listDirectory(_ relative: String, in root: Root) -> BackendWorkspaceResult {
        let resolved: String
        switch resolve(relative, in: root) {
        case let .failure(failure): return .failure(failure.message)
        case let .success(path): resolved = path
        }
        guard let descriptor = openContained(resolved, directory: true, in: root) else {
            return .failure("The path is not a readable directory in the Workspace.")
        }
        guard let stream = fdopendir(descriptor) else {
            close(descriptor)
            return .failure("The directory could not be read.")
        }
        defer { closedir(stream) } // Closes the descriptor.

        var entries: [(name: String, kind: String)] = []
        var enumerationCapped = false
        let directoryDescriptor = dirfd(stream)
        while let entry = readdir(stream) {
            let name = Self.name(of: entry)
            if name == "." || name == ".." { continue }
            if entries.count >= Self.maximumEnumeratedEntries { enumerationCapped = true; break }
            var info = stat()
            let kind: String
            if fstatat(directoryDescriptor, name, &info, AT_SYMLINK_NOFOLLOW) != 0 { kind = "other" }
            else if Self.isKind(info, S_IFDIR) { kind = "directory" }
            else if Self.isKind(info, S_IFREG) { kind = "file" }
            else if Self.isKind(info, S_IFLNK) { kind = "symlink" }
            else { kind = "other" }
            entries.append((Self.display(name), kind))
        }
        entries.sort { ($0.name, $0.kind) < ($1.name, $1.kind) }

        var lines: [String] = []
        var spent = 0
        for entry in entries {
            let line = "\(entry.kind) \(entry.name)"
            let cost = line.utf8.count + 1
            if spent + cost > Self.maximumTextBytes { break }
            spent += cost
            lines.append(line)
        }
        var output = lines.isEmpty && entries.isEmpty ? "(empty)" : lines.joined(separator: "\n")
        if lines.count < entries.count || enumerationCapped {
            let total = enumerationCapped ? "at least \(entries.count)" : "\(entries.count)"
            output += "\n[truncated: showing \(lines.count) of \(total) entries]"
        }
        return BackendWorkspaceResult(value: .string(output))
    }

    nonisolated private static func readFile(
        _ relative: String, offset: Int, limit: Int, in root: Root
    ) -> BackendWorkspaceResult {
        guard !relative.hasSuffix("/") else {
            return .failure("The path is not a regular file.")
        }
        let resolved: String
        switch resolve(relative, in: root) {
        case let .failure(failure): return .failure(failure.message)
        case let .success(path): resolved = path
        }
        guard let descriptor = openContained(resolved, directory: false, in: root) else {
            return .failure("The file could not be opened in the Workspace.")
        }
        defer { close(descriptor) }
        // Taken before the read, so a change during the read shows up as a
        // different modification time in the next one.
        var info = stat()
        guard fstat(descriptor, &info) == 0, Self.isKind(info, S_IFREG) else {
            return .failure("The path is not a regular file.")
        }
        guard offset <= Int(info.st_size) else {
            return .failure("The offset is past the end of the file, which has \(info.st_size) bytes.")
        }

        // Up to three more bytes, for an offset inside a character.
        let readLimit = limit + 3
        var buffer = [UInt8](repeating: 0, count: readLimit)
        var count = 0
        while count < readLimit {
            let received = buffer.withUnsafeMutableBytes { bytes in
                pread(descriptor, bytes.baseAddress!.advanced(by: count), readLimit - count, off_t(offset + count))
            }
            if received == 0 { break }
            if received < 0 {
                if errno == EINTR { continue }
                return .failure("The file could not be read.")
            }
            count += received
        }
        // A concurrent append can outgrow the size read before the bytes were.
        let size = max(Int(info.st_size), offset + count)
        let skipped = offset == 0 ? 0 : buffer[..<min(count, 3)].prefix { $0 & 0xC0 == 0x80 }.count
        let start = offset + skipped
        var bytes = buffer[skipped..<min(count, skipped + limit)]
        if bytes.contains(0) { return .failure("The file is not UTF-8 text.") }

        // A cut may land inside a character; shed up to three bytes before
        // deciding that the content is not text.
        var text = String(validating: bytes, as: UTF8.self)
        if start + bytes.count < size {
            for _ in 0..<3 where text == nil && !bytes.isEmpty {
                bytes.removeLast()
                text = String(validating: bytes, as: UTF8.self)
            }
        }
        guard let text else { return .failure("The file is not UTF-8 text.") }

        let next = start + bytes.count
        if offset == 0, next == size { return BackendWorkspaceResult(value: .string(text)) }
        let range = "\(bytes.count) bytes from offset \(start), file size \(size), modified \(Self.modificationTime(info))"
        let marker = next < size ? "[truncated: \(range); continue with offset \(next)]" : "[end of file: \(range)]"
        return BackendWorkspaceResult(value: .string("\(text)\n\(marker)"))
    }

    nonisolated private static func modificationTime(_ info: stat) -> String {
        #if canImport(Darwin)
        let time = info.st_mtimespec
        #else
        let time = info.st_mtim
        #endif
        let date = Date(timeIntervalSince1970: TimeInterval(time.tv_sec) + TimeInterval(time.tv_nsec) / 1_000_000_000)
        return date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }

    // MARK: - Containment

    private struct ToolFailure: Error, Equatable {
        let message: String
        init(_ message: String) { self.message = message }
    }

    /// Resolves a Workspace-relative path to a real path inside the root.
    nonisolated private static func resolve(_ relative: String, in root: Root) -> Result<String, ToolFailure> {
        guard relative.utf8.count <= maximumPathBytes, !relative.utf8.contains(0) else {
            return .failure(ToolFailure("The path is not valid."))
        }
        let notWithin = ToolFailure("The path is not within the Workspace.")
        if relative.hasPrefix("/") { return .failure(notWithin) }
        let components = relative.split(separator: "/", omittingEmptySubsequences: true)
        if components.contains("..") { return .failure(notWithin) }
        let kept = components.filter { $0 != "." }
        let candidate = kept.isEmpty ? root.path : root.prefix + kept.joined(separator: "/")
        guard let resolved = realPath(candidate) else {
            return .failure(ToolFailure("The path was not found or cannot be accessed."))
        }
        guard contains(resolved, in: root) else { return .failure(notWithin) }
        return .success(resolved)
    }

    nonisolated private static func contains(_ resolved: String, in root: Root) -> Bool {
        // Bytes, not `String` comparison: canonically equal names are different
        // directories on a filesystem that does not normalize them.
        resolved.utf8.elementsEqual(root.path.utf8) || resolved.utf8.starts(with: root.prefix.utf8)
    }

    /// Opens an already-resolved path without following a final symlink, then
    /// checks where the descriptor really points.
    nonisolated private static func openContained(_ resolved: String, directory: Bool, in root: Root) -> Int32? {
        var flags = O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | O_NOCTTY
        if directory { flags |= O_DIRECTORY }
        let descriptor = open(resolved, flags)
        guard descriptor >= 0 else { return nil }
        guard let actual = descriptorPath(descriptor), contains(actual, in: root) else {
            close(descriptor)
            return nil
        }
        return descriptor
    }

    nonisolated private static func descriptorPath(_ descriptor: Int32) -> String? {
        #if canImport(Darwin)
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(descriptor, F_GETPATH, &buffer) != -1 else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        #else
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let length = readlink("/proc/self/fd/\(descriptor)", &buffer, buffer.count - 1)
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix(length).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        #endif
    }

    nonisolated private static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    nonisolated private static func isKind(_ info: stat, _ kind: mode_t) -> Bool {
        info.st_mode & S_IFMT == kind
    }

    // MARK: - Output bounds

    nonisolated private static func name(of entry: UnsafeMutablePointer<dirent>) -> String {
        withUnsafePointer(to: &entry.pointee.d_name) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX) + 1) { String(cString: $0) }
        }
    }

    /// Replaces control characters so a file name cannot forge a listing line.
    nonisolated private static func display(_ name: String) -> String {
        String(String.UnicodeScalarView(name.unicodeScalars.map { scalar in
            scalar.value < 0x20 || scalar.value == 0x7F ? "?" : scalar
        }))
    }
}
