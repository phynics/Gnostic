// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation

/// The host paths that no Workspace may share (`node.cordonedPaths`, ADR 0023).
///
/// A Workspace is refused when its root is a cordoned path, lies inside one, or
/// contains one. Folders are compared by device and file number, so a link or
/// another spelling of a name does not get past the cordon. A path that cannot
/// be checked counts as refused.
///
/// Limit: the parents of a path are those of its own name. When a folder is
/// mounted in two places, a Workspace that contains it through the other place
/// is not recognized.
package struct WorkspaceCordon {
    private let paths: [String]

    package init(_ node: NodeManifest.Node) { paths = node.cordonedPaths ?? [] }

    /// Checks one Workspace. A URI that names no local path is not checked.
    ///
    /// - Throws: ``NodeManifestError/cordonedWorkspace(_:)``.
    package func check(_ workspace: NodeManifest.Workspace) throws {
        guard !paths.isEmpty, let root = workspace.localPath else { return }
        guard let root = Location(root), paths.allSatisfy({ path in
            Location(path).map { !root.overlaps($0) } ?? false
        }) else { throw NodeManifestError.cordonedWorkspace(workspace.id) }
    }

    /// Where a path leads: the folders that exist, and the names that are missing below them.
    private struct Location {
        private struct Identity: Equatable {
            let device: dev_t
            let file: ino_t
        }

        /// The closest existing folder first, then each of its parents.
        private let existing: [Identity]
        private let missing: [String]

        /// Returns `nil` when nobody can say where the path leads, such as for a
        /// broken link or below a folder that this process may not read.
        init?(_ path: String) {
            let names = ProjectFolderPolicy.components(path)
            for count in stride(from: names.count, through: 0, by: -1) {
                let candidate = "/" + names.prefix(count).joined(separator: "/")
                guard let resolved = ProjectFolderPolicy.canonical(candidate) else {
                    var info = stat()
                    guard lstat(candidate, &info) != 0, errno == ENOENT || errno == ENOTDIR else { return nil }
                    continue
                }
                missing = Array(names.dropFirst(count))
                // A parent of a missing folder has no meaning before the folder exists.
                guard !missing.contains("..") else { return nil }
                var parents: [Identity] = []
                let folders = ProjectFolderPolicy.components(resolved)
                for depth in stride(from: folders.count, through: 0, by: -1) {
                    var info = stat()
                    guard stat("/" + folders.prefix(depth).joined(separator: "/"), &info) == 0 else { return nil }
                    parents.append(Identity(device: info.st_dev, file: info.st_ino))
                }
                existing = parents
                return
            }
            return nil
        }

        func overlaps(_ other: Location) -> Bool { contains(other) || other.contains(self) }

        private func contains(_ other: Location) -> Bool {
            guard let folder = existing.first else { return true }
            guard !missing.isEmpty else { return other.existing.contains(folder) }
            return other.existing.first == folder && other.missing.starts(with: missing)
        }
    }
}

extension NodeManifest.Workspace {
    /// The absolute path in ``uri``: a plain path or a local `file:` URL. `nil` for any other URI.
    package var localPath: String? {
        guard !uri.utf8.contains(0) else { return nil }
        if uri.hasPrefix("file:") {
            guard let url = URL(string: uri), url.scheme == "file",
                  url.host == nil || url.host == "" || url.host == "localhost",
                  url.path.hasPrefix("/"), !uri.contains("%00") else { return nil }
            return url.path
        }
        guard !uri.contains("://"), uri.hasPrefix("/") else { return nil }
        return uri
    }
}
