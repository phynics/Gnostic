// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
@testable import GnosticACPRuntime
import GnosticCore
import Synchronization
import Testing

@Suite("The default Project folder")
struct ACPDefaultProjectFolderTests {
    enum Folder: CaseIterable, Sendable { case missing, owned, writableByOthers, link, notNeeded }

    @Test("the Node warns once when it cannot use the default folder", arguments: Folder.allCases)
    @MainActor
    func unusableDefaultFolder(folder: Folder) async throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("gnostic-default-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let root = scratch.appendingPathComponent(ProjectFolderPolicy.defaultFolderName)
        switch folder {
        case .missing: break
        case .owned: #expect(mkdir(root.path, 0o700) == 0)
        case .writableByOthers, .notNeeded:
            #expect(mkdir(root.path, 0o700) == 0)
            #expect(chmod(root.path, 0o777) == 0)
        case .link: try FileManager.default.createSymbolicLink(at: root, withDestinationURL: scratch)
        }
        let warnings = Mutex<[String]>([])
        let (drained, drain) = AsyncStream<Void>.makeStream()
        let output = ACPDiagnosticOutput { record in
            guard case let .warning(message, _) = record else { return }
            if message == "drained" { drain.finish() } else { warnings.withLock { $0.append(message) } }
        }
        var settings: [String: ManifestJSONValue] = [
            "command": .string("/usr/bin/true"), "scratchRoot": .string(scratch.path),
        ]
        if folder == .notNeeded { settings["projectRoots"] = .string("[]") }
        let configuration = RuntimeBackendConfiguration(kind: ACPRuntimeBackend.kind, settings: settings)
        let backend = try ACPRuntimeBackend(
            runtimeInstance: .init(id: UUID(), name: "Runtime", defaultTimelineID: UUID(), backend: configuration),
            configuration: configuration,
            services: .empty,
            timelines: [],
            diagnosticOutput: output
        )
        output.warn("drained", component: "test")
        for await _ in drained {}
        let expected = folder == .writableByOthers || folder == .link ? 1 : 0
        let messages = warnings.withLock { $0 }
        #expect(messages.count == expected, "\(messages)")
        #expect(messages.allSatisfy { $0.contains(root.path) && $0.contains("projectRoots") })
        #expect(backend.projectRoots.isEmpty == (expected == 1 || folder == .notNeeded))
    }
}
