// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticProtocol

/// Why a client's Project choice was refused. No case carries a host path.
public enum ProjectSelectionError: Error, Equatable, Sendable, LocalizedError {
    /// The Project is malformed, too long, or contains a `..` component.
    case invalid
    /// The folder is outside the folders the operator allows. This is the answer
    /// whether or not the folder exists.
    case notAllowed
    /// The folder is allowed, but it is missing or is not a usable directory.
    case unavailable

    /// A stable, low-cardinality code identifying the refusal.
    public var reasonCode: String {
        switch self {
        case .invalid: "projectInvalid"
        case .notAllowed: "projectNotAllowed"
        case .unavailable: "projectUnavailable"
        }
    }

    /// The Gnostic protocol status code for this refusal.
    public var statusCode: Int {
        switch self {
        case .invalid: 400
        case .notAllowed: 403
        case .unavailable: 409
        }
    }

    public var errorDescription: String? {
        switch self {
        case .invalid: "The Project folder must be an absolute path without '..' and within the length limit."
        case .notAllowed: "The operator does not allow this Project folder for the Runtime."
        case .unavailable: "The Project folder is allowed, but it is missing or cannot be used."
        }
    }
}

/// The folders in which a client may choose a local Project.
///
/// The operator lists them for each Runtime. Without a list the only folder is
/// ``defaultFolderName`` inside the scratch root. Gnostic owns that folder, so
/// it creates it, and the folders a client chooses in it, on demand. It creates
/// nothing in a folder the operator listed.
///
/// This decides where a Runtime starts. It is not a sandbox (ADR 0021).
public struct ProjectFolderPolicy: Sendable {
    /// The Gnostic-owned folder a client may use when the operator lists none.
    public static let defaultFolderName = "gnostic-projects"
    /// The bound of one path as a JSON string. A larger one could not cross the
    /// wire together with a Timeline title.
    static let maximumPathBytes = 1_000
    /// The bound of the whole list as JSON, so that one answer can carry it.
    static let maximumListBytes = 1_600

    private let listed: [String]?
    private let defaultRoot: String?

    /// Creates a policy.
    ///
    /// - Parameters:
    ///   - listed: The operator's folders, `[]` to allow none, or `nil` to allow
    ///     the default folder.
    ///   - scratchRoot: The scratch root, or `nil` when it is not usable.
    /// - Throws: ``ProjectSelectionError/invalid`` when a listed folder is not an
    ///   absolute path without `..`, or the list is too long.
    public init(listed: [String]?, scratchRoot: URL?) throws {
        self.listed = try listed.map { try $0.map(Self.normalized) }
        if let listed, Self.jsonBytes(listed) > Self.maximumListBytes { throw ProjectSelectionError.invalid }
        defaultRoot = scratchRoot.map { root in
            // Standardizing drops `/private` on macOS, so keep the operator's
            // spelling unless it has a `..` to collapse.
            let hasParent = Self.components(root.path).contains("..")
            return Self.appending([Self.defaultFolderName], to: hasParent ? root.standardizedFileURL.path : root.path)
        }
    }

    /// Decodes the `projectRoots` setting, a JSON array of absolute folders.
    ///
    /// - Throws: ``ProjectSelectionError/invalid`` when the value is not one.
    public static func decodeList(_ json: String) throws -> [String] {
        guard let list = try? JSONDecoder().decode([String].self, from: Data(json.utf8)) else {
            throw ProjectSelectionError.invalid
        }
        return try Self(listed: list, scratchRoot: nil).listed ?? []
    }

    /// The folders a client may choose from, as the operator wrote them.
    public var roots: [String] {
        if let listed { return listed }
        guard let defaultRoot else { return [] }
        if case .unsafe = Self.ownership(of: defaultRoot) { return [] }
        return [defaultRoot]
    }

    /// Why no client can choose a Project folder although the operator did not
    /// forbid it, or `nil` when the default folder is usable or not needed.
    package var defaultFolderProblem: String? {
        guard listed == nil else { return nil }
        guard let defaultRoot else { return "The scratch root is not an absolute path." }
        guard case .unsafe = Self.ownership(of: defaultRoot) else { return nil }
        return "\(defaultRoot) is not a folder that only the Node's user can change."
    }

    /// Checks a client's Project and returns it with its canonical path.
    ///
    /// - Parameters:
    ///   - project: The Project the client chose. Scratch is always allowed.
    ///   - creatingMissing: Whether to create a missing folder inside the
    ///     default folder.
    /// - Throws: ``ProjectSelectionError``.
    public func admit(_ project: Project, creatingMissing: Bool) throws -> Project {
        guard (try? project.validate()) != nil else { throw ProjectSelectionError.invalid }
        guard let requested = project.localPath else { return project }
        let path = spelledFromDefaultRoot(try Self.normalized(requested))

        if listed == nil, creatingMissing, let defaultRoot, Self.contains(defaultRoot, path) {
            try Self.create(path, under: defaultRoot)
        }
        let canonicalRoots = roots.compactMap(Self.canonical)
        let isAllowed = { (candidate: String) in canonicalRoots.contains { Self.contains($0, candidate) } }

        guard let canonical = Self.canonical(path) else {
            // A missing folder is reported as such only inside an allowed one.
            let rootIsMissing = roots.contains { Self.canonical($0) == nil && Self.contains($0, path) }
            let parent = Self.nearestExisting(path)?.canonical
            throw rootIsMissing || parent.map(isAllowed) == true
                ? ProjectSelectionError.unavailable : ProjectSelectionError.notAllowed
        }
        guard isAllowed(canonical) else { throw ProjectSelectionError.notAllowed }
        guard Self.isDirectory(canonical), access(canonical, R_OK | X_OK) == 0 else {
            throw ProjectSelectionError.unavailable
        }
        return .local(try Self.normalized(canonical))
    }

    /// Rewrites a path in the default folder to start with ``defaultRoot``.
    ///
    /// The scratch root can be reached through a link, such as `/var` on macOS,
    /// so a client can name the same folder in another way. Any other path is
    /// returned unchanged.
    private func spelledFromDefaultRoot(_ path: String) -> String {
        guard listed == nil, let defaultRoot, !Self.contains(defaultRoot, path),
              let scratch = Self.nearestExisting((defaultRoot as NSString).deletingLastPathComponent),
              let existing = Self.nearestExisting(path) else { return path }
        let canonicalRoot = Self.appending(scratch.missing + [Self.defaultFolderName], to: scratch.canonical)
        let location = Self.appending(existing.missing, to: existing.canonical)
        guard Self.contains(canonicalRoot, location) else { return path }
        let inside = Self.components(location).dropFirst(Self.components(canonicalRoot).count)
        return Self.appending(Array(inside), to: defaultRoot)
    }

    // MARK: - Paths

    /// Collapses repeated separators and `.`, without touching the filesystem.
    package static func normalized(_ path: String) throws -> String {
        let components = Self.components(path)
        guard path.utf8.first == UInt8(ascii: "/"), !path.utf8.contains(0),
              !components.contains(".."), jsonBytes(path) <= maximumPathBytes else {
            throw ProjectSelectionError.invalid
        }
        return "/" + components.joined(separator: "/")
    }

    static func components(_ path: String) -> [String] {
        path.utf8.split(separator: UInt8(ascii: "/")).map { String(decoding: $0, as: UTF8.self) }.filter { $0 != "." }
    }

    private static func appending(_ names: [String], to path: String) -> String {
        "/" + (components(path) + names).joined(separator: "/")
    }

    private static func jsonBytes(_ value: some Encodable) -> Int {
        (try? JSONEncoder().encode(value).count) ?? .max
    }

    /// Whether `path` is `root` or lies inside it. Bytes are compared, because
    /// Swift treats differently encoded names as equal and Linux does not.
    private static func contains(_ root: String, _ path: String) -> Bool {
        let prefix = root == "/" ? "/" : root + "/"
        return Array(root.utf8) == Array(path.utf8) || path.utf8.starts(with: prefix.utf8)
    }

    /// The absolute path with every link resolved, or `nil` when it does not exist.
    static func canonical(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// The canonical form of the closest existing folder on the path and the
    /// components below it that are missing, or `nil` when the path goes
    /// through a link that cannot be resolved.
    private static func nearestExisting(_ path: String) -> (canonical: String, missing: [String])? {
        let all = components(path)
        for count in stride(from: all.count, through: 0, by: -1) {
            let candidate = appending(Array(all.prefix(count)), to: "/")
            if let resolved = canonical(candidate) { return (resolved, Array(all.dropFirst(count))) }
            var info = stat()
            if lstat(candidate, &info) == 0, (info.st_mode & S_IFMT) == S_IFLNK { return nil }
        }
        return nil
    }

    private static func isDirectory(_ path: String) -> Bool {
        var info = stat()
        return stat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
    }

    // MARK: - The default folder

    private enum Ownership { case missing, owned, unsafe }

    /// The scratch root can be the shared temporary directory, where another
    /// user can create a folder or a link with this name first.
    private static func ownership(of root: String) -> Ownership {
        var info = stat()
        guard lstat(root, &info) == 0 else { return errno == ENOENT ? .missing : .unsafe }
        let isPrivate = (info.st_mode & S_IFMT) == S_IFDIR && info.st_uid == geteuid() && info.st_mode & 0o022 == 0
        return isPrivate ? .owned : .unsafe
    }

    private static func create(_ path: String, under root: String) throws {
        if case .missing = ownership(of: root) {
            try? FileManager.default.createDirectory(
                atPath: (root as NSString).deletingLastPathComponent,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            _ = mkdir(root, 0o700)
        }
        guard case .owned = ownership(of: root), let canonicalRoot = canonical(root) else {
            throw ProjectSelectionError.unavailable
        }
        var current = canonicalRoot
        for component in components(path).dropFirst(components(root).count) {
            let next = current + "/" + component
            if mkdir(next, 0o700) != 0, errno != EEXIST { throw ProjectSelectionError.unavailable }
            // An existing component can be a link, so check where it leads
            // before creating anything below it.
            guard let resolved = canonical(next), contains(canonicalRoot, resolved) else {
                throw ProjectSelectionError.notAllowed
            }
            current = resolved
        }
    }
}
