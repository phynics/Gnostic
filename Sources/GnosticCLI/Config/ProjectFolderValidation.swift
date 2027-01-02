// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticCore

/// Checks the Project folder settings of an ACP Runtime without starting it.
enum ProjectFolderValidation {
    /// The Project folder settings that stop an ACP Runtime from starting, each
    /// with its correction. The same rules as in `ACPRuntimeBackend`.
    static func problems(in backend: RuntimeBackendConfiguration) -> [(key: String, hint: String)] {
        guard backend.kind == "acp-client" else { return [] }
        var problems: [(key: String, hint: String)] = []
        if let roots = backend.settings["projectRoots"],
           (try? roots.stringValue.map(ProjectFolderPolicy.decodeList)) == nil {
            problems.append(("projectRoots", "Store `projectRoots` as a JSON array of absolute directory paths without `..`"))
        }
        if let scratchRoot = backend.settings["scratchRoot"] {
            let path = scratchRoot.stringValue ?? ""
            let isAbsolute = path.hasPrefix("/") && !path.contains("\0")
            let folder = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.path
            var isDirectory: ObjCBool = false
            if !isAbsolute || FileManager.default.fileExists(atPath: folder, isDirectory: &isDirectory) && !isDirectory.boolValue {
                problems.append(("scratchRoot", "Set `scratchRoot` to an absolute directory path"))
            }
        }
        return problems
    }
}
