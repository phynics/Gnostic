// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticCore
import GnosticProtocol
import Testing

/// The folders in which a client may choose a Project (#673).
@Suite("Project folder policy")
struct ProjectFolderPolicyTests {
    private struct Host {
        let base: String

        init() throws {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("gnostic-folder-policy-\(UUID().uuidString.lowercased())", isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            // The canonical form, because the temporary directory is a link on macOS.
            let resolved = try #require(realpath(url.path, nil))
            defer { free(resolved) }
            base = String(cString: resolved)
        }

        func path(_ relative: String) -> String { base + "/" + relative }
        func makeFolder(_ relative: String, mode: Int = 0o700) throws {
            try FileManager.default.createDirectory(atPath: path(relative), withIntermediateDirectories: true)
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: path(relative))
        }
        func link(_ relative: String, to target: String) throws {
            try FileManager.default.createSymbolicLink(atPath: path(relative), withDestinationPath: target)
        }
        func exists(_ relative: String) -> Bool { FileManager.default.fileExists(atPath: path(relative)) }
        func listing(_ roots: [String]) throws -> ProjectFolderPolicy {
            try ProjectFolderPolicy(listed: roots, scratchRoot: URL(fileURLWithPath: base))
        }
        func unlisted() throws -> ProjectFolderPolicy {
            try ProjectFolderPolicy(listed: nil, scratchRoot: URL(fileURLWithPath: base))
        }
        func remove() { try? FileManager.default.removeItem(atPath: base) }
    }

    private static func withHost(_ body: (Host) throws -> Void) throws {
        let host = try Host()
        defer { host.remove() }
        try body(host)
    }

    @Test("a listed folder admits itself and existing folders inside it, by canonical path")
    func admitsListedFolders() throws {
        try Self.withHost { host in
            try host.makeFolder("work/app")
            try host.link("work/alias", to: host.path("work/app"))
            try host.link("shortcut", to: host.path("work"))
            for policy in [try host.listing([host.path("work")]), try host.listing([host.path("shortcut")])] {
                #expect(try policy.admit(.local(host.path("work")), creatingMissing: true) == .local(host.path("work")))
                for name in ["work/app", "work//./app/", "work/alias", "shortcut/app"] {
                    #expect(try policy.admit(.local(host.path(name)), creatingMissing: true) == .local(host.path("work/app")))
                }
            }
        }
    }

    @Test("a folder outside the list is refused, whether or not it exists")
    func refusesOutsideFolders() throws {
        try Self.withHost { host in
            try host.makeFolder("work")
            try host.makeFolder("work-secret")
            try host.makeFolder("other")
            try host.link("work/escape", to: host.path("other"))
            try host.link("work/dangling", to: host.path("nowhere"))
            let policy = try host.listing([host.path("work")])
            for name in ["other", "missing", "work-secret", "work/escape", "work/escape/missing", "work/dangling", "work/dangling/x"] {
                #expect(throws: ProjectSelectionError.notAllowed, "\(name)") {
                    try policy.admit(.local(host.path(name)), creatingMissing: true)
                }
            }
            #expect(!host.exists("nowhere"))
        }
    }

    @Test("a missing or unusable folder inside the list is unavailable and is not created")
    func reportsUnavailableFolders() throws {
        try Self.withHost { host in
            try host.makeFolder("work")
            #expect(FileManager.default.createFile(atPath: host.path("work/file"), contents: nil))
            let policy = try host.listing([host.path("work"), host.path("unmounted")])
            for name in ["work/missing/deep", "work/file", "unmounted", "unmounted/app"] {
                #expect(throws: ProjectSelectionError.unavailable, "\(name)") {
                    try policy.admit(.local(host.path(name)), creatingMissing: true)
                }
            }
            #expect(!host.exists("work/missing"))
            #expect(!host.exists("unmounted"))
        }
    }

    @Test("malformed Projects are invalid, and scratch is always allowed")
    func refusesMalformedProjects() throws {
        try Self.withHost { host in
            try host.makeFolder("work")
            let policy = try host.listing([host.path("work")])
            for project in [
                Project.local("relative"), .local(""), .local(host.path("work/../work")), Project(kind: .local),
                Project(kind: .scratch, path: "/tmp"), .local(host.path("work/" + String(repeating: "a", count: 1_000))),
            ] {
                #expect(throws: ProjectSelectionError.invalid) { try policy.admit(project, creatingMissing: true) }
            }
            #expect(try policy.admit(.scratch, creatingMissing: true) == .scratch)
        }
    }

    @Test("names that differ only in Unicode encoding are different folders")
    func comparesBytes() throws {
        try Self.withHost { host in
            let composed = "caf\u{E9}", decomposed = "cafe\u{301}"
            try host.makeFolder(composed)
            // A filesystem that treats the names as one folder has no second one to protect.
            guard !host.exists(decomposed) else { return }
            try host.makeFolder(decomposed)
            let policy = try host.listing([host.path(composed)])
            #expect(throws: ProjectSelectionError.notAllowed) {
                try policy.admit(.local(host.path(decomposed)), creatingMissing: true)
            }
        }
    }

    @Test("without a list, Gnostic's own folder is allowed and is created on demand")
    func createsDefaultFolder() throws {
        try Self.withHost { host in
            let policy = try host.unlisted()
            let root = host.path(ProjectFolderPolicy.defaultFolderName)
            #expect(policy.roots == [root])
            #expect(throws: ProjectSelectionError.unavailable) {
                try policy.admit(.local(root + "/app"), creatingMissing: false)
            }
            #expect(!FileManager.default.fileExists(atPath: root), "A check created the folder.")

            #expect(try policy.admit(.local(root + "/team/app"), creatingMissing: true) == .local(root + "/team/app"))
            #expect(try policy.admit(.local(root + "/team/app"), creatingMissing: false) == .local(root + "/team/app"))
            for path in [root, root + "/team", root + "/team/app"] {
                let mode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber
                #expect(mode?.intValue == 0o700)
            }
            try host.makeFolder("other")
            #expect(throws: ProjectSelectionError.notAllowed) {
                try policy.admit(.local(host.path("other")), creatingMissing: true)
            }
        }
    }

    @Test("the default folder accepts every spelling of its path", arguments: [true, false])
    func defaultFolderAcceptsAliases(_ rootIsAlias: Bool) throws {
        try Self.withHost { host in
            // On macOS the temporary directory has two spellings, because `/var` is a link.
            try host.makeFolder("real")
            try host.link("alias", to: host.path("real"))
            let name = ProjectFolderPolicy.defaultFolderName
            let configured = rootIsAlias ? "alias" : "real", other = rootIsAlias ? "real" : "alias"
            let policy = try ProjectFolderPolicy(listed: nil, scratchRoot: URL(fileURLWithPath: host.path(configured)))
            #expect(policy.roots == [host.path("\(configured)/\(name)")])
            #expect(throws: ProjectSelectionError.unavailable) {
                try policy.admit(.local(host.path("\(other)/\(name)/app")), creatingMissing: false)
            }
            #expect(!host.exists("real/\(name)"))
            for spelling in [other, configured] {
                #expect(try policy.admit(.local(host.path("\(spelling)/\(name)/\(spelling)/app")), creatingMissing: true)
                    == .local(host.path("real/\(name)/\(spelling)/app")))
            }
            #expect(throws: ProjectSelectionError.notAllowed) {
                try policy.admit(.local(host.path("\(other)/elsewhere")), creatingMissing: true)
            }
            #expect(!host.exists("real/elsewhere"))
        }
    }

    @Test("the default folder accepts every spelling before the scratch root exists")
    func missingScratchRootAcceptsAliases() throws {
        try Self.withHost { host in
            try host.makeFolder("real")
            try host.link("alias", to: host.path("real"))
            let inside = "new/scratch/" + ProjectFolderPolicy.defaultFolderName
            let policy = try ProjectFolderPolicy(listed: nil, scratchRoot: URL(fileURLWithPath: host.path("alias/new/scratch")))
            #expect(throws: ProjectSelectionError.notAllowed) {
                try policy.admit(.local(host.path("real/new/elsewhere")), creatingMissing: true)
            }
            #expect(!host.exists("real/new"))
            #expect(try policy.admit(.local(host.path("real/\(inside)/app")), creatingMissing: true)
                == .local(host.path("real/\(inside)/app")))
        }
    }

    @Test("without a list, creation does not follow a link out of Gnostic's folder")
    func defaultFolderDoesNotFollowLinks() throws {
        try Self.withHost { host in
            let policy = try host.unlisted()
            let name = ProjectFolderPolicy.defaultFolderName
            try host.makeFolder(name)
            try host.makeFolder("other")
            try host.link("\(name)/escape", to: host.path("other"))
            #expect(throws: ProjectSelectionError.notAllowed) {
                try policy.admit(.local(host.path("\(name)/escape/new")), creatingMissing: true)
            }
            #expect(!host.exists("other/new"))
        }
    }

    @Test("a default folder that others can write, or that is a link, is not used", arguments: ["writable", "link"])
    func refusesUnsafeDefaultFolder(_ kind: String) throws {
        try Self.withHost { host in
            let name = ProjectFolderPolicy.defaultFolderName
            if kind == "link" {
                try host.makeFolder("target")
                try host.link(name, to: host.path("target"))
            } else {
                try host.makeFolder(name, mode: 0o777)
            }
            let policy = try host.unlisted()
            #expect(policy.roots.isEmpty)
            #expect(throws: ProjectSelectionError.unavailable) {
                try policy.admit(.local(host.path("\(name)/app")), creatingMissing: true)
            }
            #expect(!host.exists("\(name)/app"))
        }
    }

    @Test("an empty list allows no folder, and a malformed list is rejected")
    func validatesList() throws {
        try Self.withHost { host in
            let none = try ProjectFolderPolicy(listed: try ProjectFolderPolicy.decodeList("[]"), scratchRoot: URL(fileURLWithPath: host.base))
            #expect(none.roots.isEmpty)
            #expect(throws: ProjectSelectionError.notAllowed) {
                try none.admit(.local(host.path("\(ProjectFolderPolicy.defaultFolderName)/app")), creatingMissing: true)
            }
            let tooLong = (0..<40).map { "\"/\(String(repeating: "a", count: 50))\($0)\"" }.joined(separator: ",")
            for json in ["/work", "{}", "[1]", "[\"relative\"]", "[\"/work/..\"]", "[\"\"]", "[\(tooLong)]"] {
                #expect(throws: ProjectSelectionError.invalid, "\(json)") { try ProjectFolderPolicy.decodeList(json) }
            }
        }
    }
}
