// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import Foundation
import GnosticProtocol
import Synchronization
import Testing

@testable import GnosticCore
@testable import GnosticHost

/// Evidence for #677: a read-oriented local filesystem Workspace whose tools
/// cannot leave the configured root.
@Suite("Filesystem Workspace", .serialized)
@MainActor
struct FilesystemWorkspaceTests {
    nonisolated private static let secret = "TOP-SECRET-OUTSIDE-CONTENT"

    // MARK: - Fixture

    /// A temporary tree. `root` is the Workspace root; `outside` and
    /// `root-other` are siblings of it that no tool may reach.
    private struct Fixture {
        let base: URL
        let root: URL
        let outside: URL
        let sibling: URL

        init() throws {
            let fileManager = FileManager.default
            // Resolve the temp directory so that expectations hold when the
            // platform temp path is itself a symlink.
            let temp = URL(fileURLWithPath: NSTemporaryDirectory()).resolvingSymlinksInPath()
            base = temp.appendingPathComponent("gnostic-fs-workspace-\(UUID().uuidString)", isDirectory: true)
            root = base.appendingPathComponent("root", isDirectory: true)
            outside = base.appendingPathComponent("outside", isDirectory: true)
            sibling = base.appendingPathComponent("root-other", isDirectory: true)
            for directory in [root, outside, sibling] {
                try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            }
            try FilesystemWorkspaceTests.secret.write(to: outside.appendingPathComponent("secret.txt"), atomically: true, encoding: .utf8)
            try FilesystemWorkspaceTests.secret.write(to: sibling.appendingPathComponent("secret.txt"), atomically: true, encoding: .utf8)

            try "hello workspace".write(to: root.appendingPathComponent("hello.txt"), atomically: true, encoding: .utf8)
            try fileManager.createDirectory(at: root.appendingPathComponent("nested/deeper", isDirectory: true), withIntermediateDirectories: true)
            try "nested text".write(to: root.appendingPathComponent("nested/note.txt"), atomically: true, encoding: .utf8)

            // Symlinks: one that stays inside the root, and several that leave it.
            try fileManager.createSymbolicLink(atPath: root.appendingPathComponent("alias.txt").path, withDestinationPath: "hello.txt")
            try fileManager.createSymbolicLink(atPath: root.appendingPathComponent("link-to-outside-file").path, withDestinationPath: outside.appendingPathComponent("secret.txt").path)
            try fileManager.createSymbolicLink(atPath: root.appendingPathComponent("link-to-outside-dir").path, withDestinationPath: outside.path)
            try fileManager.createSymbolicLink(atPath: root.appendingPathComponent("relative-escape").path, withDestinationPath: "../outside")
            try fileManager.createSymbolicLink(atPath: root.appendingPathComponent("sibling-link").path, withDestinationPath: "../root-other")
            try fileManager.createSymbolicLink(atPath: root.appendingPathComponent("nested/deeper/up").path, withDestinationPath: "../../../outside")
        }

        func tearDown() {
            try? FileManager.default.removeItem(at: base)
        }

        func write(_ data: Data, to name: String) throws {
            try data.write(to: root.appendingPathComponent(name))
        }
    }

    private func workspace(
        at uri: String,
        id: UUID = UUID()
    ) throws -> any LocalWorkspace {
        let configuration = NodeManifest.Workspace(id: id, name: "Files", uri: uri, kind: "filesystem")
        return try BackendComposition.default.makeAdapters().workspaces.makeWorkspace(for: configuration)
    }

    private func call(
        _ workspace: any LocalWorkspace,
        _ tool: String,
        _ arguments: [String: GnosticJSONValue]
    ) async throws -> BackendWorkspaceResult {
        try await workspace.executeTool(id: tool, parameters: arguments)
    }

    /// A failed result that discloses neither outside content nor any
    /// filesystem path of the test tree.
    private func expectContainedFailure(
        _ result: BackendWorkspaceResult,
        fixture: Fixture,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        #expect(!result.isSuccess, sourceLocation: sourceLocation)
        let text = (result.message ?? "") + result.output
        #expect(!text.isEmpty, sourceLocation: sourceLocation)
        #expect(!text.contains(Self.secret), sourceLocation: sourceLocation)
        #expect(!text.contains(fixture.base.path), sourceLocation: sourceLocation)
        #expect(!text.contains("root-other"), sourceLocation: sourceLocation)
        #expect(!text.contains("/outside"), sourceLocation: sourceLocation)
    }

    // MARK: - Registration and metadata

    @Test("makeAdapters registers the filesystem kind without DEBUG-only code")
    func registeredInEveryBuild() throws {
        let kinds = BackendComposition.default.makeAdapters().workspaces.registeredKinds
        #expect(kinds == ["filesystem"])

        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let composition = try String(
            contentsOf: packageRoot.appendingPathComponent("Sources/GnosticHost/BackendComposition.swift"),
            encoding: .utf8
        )
        let adapter = try String(
            contentsOf: packageRoot.appendingPathComponent("Sources/GnosticHost/FilesystemWorkspace.swift"),
            encoding: .utf8
        )
        #expect(!adapter.contains("#if DEBUG"))
        #expect(composition.contains("FilesystemWorkspace"))
        // The registration must sit outside every `#if DEBUG` block.
        var depth = 0
        for line in composition.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#if DEBUG") { depth += 1 }
            else if trimmed.hasPrefix("#endif"), depth > 0 { depth -= 1 }
            else if depth > 0 { #expect(!trimmed.contains("FilesystemWorkspace")) }
        }
    }

    @Test("the Workspace advertises exactly two read tools with declared object schemas")
    func advertisesReadOnlyTools() async throws {
        let fixture = try Fixture(); defer { fixture.tearDown() }
        let id = UUID()
        let files = try workspace(at: fixture.root.path, id: id)
        let tools = try await files.listTools()
        #expect(Set(tools.map(\.id)) == ["list_directory", "read_file"])
        #expect(files.reference.tools == tools)
        #expect(files.reference.id == id)
        #expect(files.reference.uri == fixture.root.path)
        #expect(files.reference.status == .available)
        for tool in tools {
            guard case let .dictionary(schema)? = tool.parametersSchema else {
                Issue.record("\(tool.id) declares no object schema")
                continue
            }
            #expect(schema["type"] == .string("object"))
            guard case let .dictionary(properties)? = schema["properties"] else {
                Issue.record("\(tool.id) schema has no properties")
                continue
            }
            #expect(properties["path"] != nil)
            // Both tools only read, so the gateway tells the Runtime that.
            #expect(!tool.requiresPermission)
        }
        guard case let .dictionary(readSchema)? = tools.first(where: { $0.id == "read_file" })?.parametersSchema else {
            Issue.record("read_file schema missing"); return
        }
        #expect(readSchema["required"] == .array([.string("path")]))
        guard case let .dictionary(readArguments)? = readSchema["properties"] else {
            Issue.record("read_file schema has no properties"); return
        }
        #expect(Set(readArguments.keys) == ["path", "offset", "limit"])
    }

    // MARK: - Successful use

    @Test("lists a directory in sorted order with entry kinds")
    func listsDirectory() async throws {
        let fixture = try Fixture(); defer { fixture.tearDown() }
        let files = try workspace(at: fixture.root.path)
        let result = try await call(files, "list_directory", ["path": .string("nested")])
        #expect(result.isSuccess)
        #expect(result.output == "directory deeper\nfile note.txt")
        // A symlink is listed as a symlink, without its target.
        let deeper = try await call(files, "list_directory", ["path": .string("nested/deeper")])
        #expect(deeper.output == "symlink up")
    }

    @Test("lists the root when the path is omitted or is a dot")
    func listsRoot() async throws {
        let fixture = try Fixture(); defer { fixture.tearDown() }
        let files = try workspace(at: fixture.root.path)
        for arguments: [String: GnosticJSONValue] in [[:], ["path": .string(".")], ["path": .string("")], ["path": .string("./nested/..")]] {
            let result = try await call(files, "list_directory", arguments)
            if arguments["path"] == .string("./nested/..") {
                // `..` is rejected rather than normalized.
                #expect(!result.isSuccess)
                continue
            }
            #expect(result.isSuccess)
            #expect(result.output.contains("file hello.txt"))
            #expect(result.output.contains("directory nested"))
            #expect(result.output.contains("symlink alias.txt"))
        }
    }

    @Test("reads a text file inside the root, including through an in-root symlink")
    func readsTextFile() async throws {
        let fixture = try Fixture(); defer { fixture.tearDown() }
        let files = try workspace(at: fixture.root.path)
        for path in ["hello.txt", "./hello.txt", "alias.txt", "nested//note.txt"] {
            let result = try await call(files, "read_file", ["path": .string(path)])
            #expect(result.isSuccess, "\(path)")
            if path.hasSuffix("note.txt") {
                #expect(result.output == "nested text")
            } else {
                #expect(result.output == "hello workspace")
            }
        }
    }

    @Test("a file path with a trailing slash is not a file")
    func readRejectsTrailingSlash() async throws {
        let fixture = try Fixture(); defer { fixture.tearDown() }
        let files = try workspace(at: fixture.root.path)

        let result = try await call(files, "read_file", ["path": .string("hello.txt/")])

        #expect(!result.isSuccess)
    }

    @Test("accepts a file URL as the root")
    func fileURLRoot() async throws {
        let fixture = try Fixture(); defer { fixture.tearDown() }
        let files = try workspace(at: fixture.root.absoluteString)
        let result = try await call(files, "read_file", ["path": .string("hello.txt")])
        #expect(result.output == "hello workspace")
    }

    @Test("reports a healthy Workspace until the root disappears")
    func health() async throws {
        let fixture = try Fixture(); defer { fixture.tearDown() }
        let files = try workspace(at: fixture.root.path)
        let health = try #require(files as? any LocalWorkspaceHealth)
        #expect(await health.isHealthy)
        try FileManager.default.removeItem(at: fixture.root)
        #expect(await !health.isHealthy)
    }

    // MARK: - Blocking file work

    /// Holds each file access of one Workspace until the test releases it, as a
    /// volume that does not answer would. An access gives up after 10 seconds.
    private final class FileAccessGate: Sendable {
        private struct State {
            var entered = 0
            var open = false
            var timedOut = false
        }

        private let semaphore = DispatchSemaphore(value: 0)
        private let state = Mutex(State())

        var entered: Int { state.withLock { $0.entered } }
        var timedOut: Bool { state.withLock { $0.timedOut } }

        func pass() {
            let open = state.withLock { state in
                state.entered += 1
                return state.open
            }
            guard !open, semaphore.wait(timeout: .now() + 10) == .timedOut else { return }
            state.withLock { $0.timedOut = true }
        }

        func release() {
            let waiting = state.withLock { state in
                state.open = true
                return state.entered
            }
            for _ in 0..<waiting { semaphore.signal() }
        }
    }

    private func gatedWorkspace(at root: URL, gate: FileAccessGate, id: UUID = UUID()) throws -> FilesystemWorkspace {
        try FilesystemWorkspace(
            configuration: .init(id: id, name: "Files", uri: root.path, kind: "filesystem"),
            beforeFileAccess: { gate.pass() }
        )
    }

    /// Suspends until `condition` holds, for at most 10 seconds.
    private func wait(
        until condition: () async -> Bool,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while await !condition() {
            try #require(ContinuousClock.now < deadline, "the condition did not hold in time", sourceLocation: sourceLocation)
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test("a blocked read does not stop the main actor")
    func blockedReadDoesNotStopTheMainActor() async throws {
        let fixture = try Fixture(); defer { fixture.tearDown() }
        let gate = FileAccessGate()
        let files = try gatedWorkspace(at: fixture.root, gate: gate)
        let read = Task { try await call(files, "read_file", ["path": .string("hello.txt")]) }

        // This main actor task can only finish while the read is blocked if
        // the read does not occupy the main actor.
        let finishedWhileBlocked = try await Task { @MainActor in
            try await wait(until: { gate.entered == 1 })
            return !gate.timedOut
        }.value

        #expect(finishedWhileBlocked)
        gate.release()
        #expect(try await read.value.output == "hello workspace")
    }

    /// Four reads that are inside their file access.
    private func blockedReads(
        _ files: FilesystemWorkspace,
        gate: FileAccessGate
    ) async throws -> [Task<BackendWorkspaceResult, any Error>] {
        let reads = (0..<4).map { _ in Task { try await call(files, "read_file", ["path": .string("hello.txt")]) } }
        try await wait(until: { gate.entered == 4 })
        return reads
    }

    @Test("a fifth outstanding file call is refused at once")
    func fifthOutstandingReadIsRefused() async throws {
        let fixture = try Fixture(); defer { fixture.tearDown() }
        let gate = FileAccessGate()
        defer { gate.release() }
        let files = try gatedWorkspace(at: fixture.root, gate: gate)
        let reads = try await blockedReads(files, gate: gate)

        await #expect(throws: WorkspaceServiceError.busy) {
            _ = try await call(files, "list_directory", [:])
        }
        #expect(gate.entered == 4)

        // A caller on another Node gets the retryable reason code.
        let response = try await provider(for: files, registry: try registry(for: files))
            .handle(parameters: try payload(for: files, toolID: "read_file"))
        let failure = try failure(response)
        #expect(failure.statusCode == 503)
        #expect(failure.reasonCode == "workspaceBusy")
        #expect(failure.retryable)
        #expect(!gate.timedOut)

        gate.release()
        for read in reads { #expect(try await read.value.output == "hello workspace") }
        #expect(try await call(files, "read_file", ["path": .string("hello.txt")]).isSuccess)
    }

    @Test("a cancelled read keeps its slot until its file call returns")
    func cancelledReadKeepsItsSlot() async throws {
        let fixture = try Fixture(); defer { fixture.tearDown() }
        let gate = FileAccessGate()
        defer { gate.release() }
        let files = try gatedWorkspace(at: fixture.root, gate: gate)
        let reads = try await blockedReads(files, gate: gate)

        for read in reads { read.cancel() }
        for read in reads {
            await #expect(throws: CancellationError.self) { _ = try await read.value }
        }
        // The callers gave up while their file calls were still blocked.
        #expect(!gate.timedOut)
        await #expect(throws: WorkspaceServiceError.busy) {
            _ = try await call(files, "read_file", ["path": .string("hello.txt")])
        }

        gate.release()
        try await wait(until: {
            (try? await call(files, "read_file", ["path": .string("hello.txt")]))?.isSuccess == true
        })
    }

    @Test("a slow health probe gives the last known health, not an unhealthy one")
    func slowHealthProbeIsNotUnhealthy() async throws {
        let fixture = try Fixture(); defer { fixture.tearDown() }
        let gate = FileAccessGate()
        defer { gate.release() }
        let files = try gatedWorkspace(at: fixture.root, gate: gate)
        let registry = try registry(for: files)
        let provider = provider(for: files, registry: registry)

        // The first question waits for the deadline of 500 ms, and not much
        // longer. The margin above it allows for a busy machine.
        let clock = ContinuousClock()
        let asked = clock.now
        #expect(await files.isHealthy)
        let waited = clock.now - asked
        #expect(waited >= .milliseconds(450))
        #expect(waited < .seconds(2))
        // The tool is not advertised, so the call checks health and reads no file.
        let response = try await provider.handle(parameters: try payload(for: files, toolID: "none"))

        #expect(try failure(response).reasonCode == "workspaceToolNotAdvertised")
        #expect(await registry.effectiveWorkspaceStatus(id: files.reference.id) == .available)
        // One probe is outstanding, however often health is asked.
        #expect(gate.entered == 1)
        #expect(!gate.timedOut)

        // The probe still reports what it finds when the volume answers.
        try FileManager.default.removeItem(at: fixture.root)
        gate.release()
        try await wait(until: { await !files.isHealthy })
    }

    @Test("a stalled health probe keeps one waiter, however often health is asked")
    func stalledHealthProbeKeepsOneWaiter() async throws {
        let fixture = try Fixture(); defer { fixture.tearDown() }
        let gate = FileAccessGate()
        defer { gate.release() }
        let files = try gatedWorkspace(at: fixture.root, gate: gate)

        // Each question after the first one comes past the deadline.
        for _ in 0..<8 { #expect(await files.isHealthy) }

        #expect(files.healthWaiterCount == 1)
        #expect(!gate.timedOut)
        gate.release()
        try await wait(until: { files.healthWaiterCount == 0 })
    }

    private func registry(for files: FilesystemWorkspace) throws -> NodeRegistry {
        let manifest = NodeManifest(
            broker: .init(host: "127.0.0.1", port: 1883, namespace: "fixture"), node: .init(id: UUID()),
            workspaces: [.init(id: files.reference.id, name: "Files", uri: files.reference.uri)]
        )
        return try NodeRegistry(plan: manifest.compileLaunchPlan(), operatedTimelines: [])
    }

    private func provider(for files: FilesystemWorkspace, registry: NodeRegistry) -> MultiplexedWorkspaceProvider {
        MultiplexedWorkspaceProvider(
            workspaces: [files.reference.id: files],
            workspaceStatus: { id in await registry.effectiveWorkspaceStatus(id: id) },
            setWorkspaceStatus: { id, status in await registry.setWorkspaceStatus(id: id, status: status) },
            callerBoundAuthorization: { _, _, _ in true },
            admitInvocation: { _, _, _ in .admitted },
            isAvailable: { true }
        )
    }

    private func payload(for files: FilesystemWorkspace, toolID: String) throws -> String {
        String(decoding: try JSONEncoder().encode(WorkspaceInvocation(
            permissionApproved: true,
            workspaceID: files.reference.id,
            toolID: toolID,
            arguments: toolID == "read_file" ? ["path": .string("hello.txt")] : [:]
        )), as: UTF8.self)
    }

    private func failure(_ response: CallHandlerResult) throws -> GnosticProtocolFailure {
        guard case let .failure(_, encoded, _) = response else {
            Issue.record("expected a structured invocation failure, got \(response)")
            return GnosticProtocolFailure(reasonCode: "missing", message: "missing")
        }
        return try JSONDecoder().decode(GnosticProtocolFailure.self, from: Data(encoded.utf8))
    }

    // MARK: - Containment

    nonisolated static let escapingPaths = [
        "../outside/secret.txt",
        "../root-other/secret.txt",
        "nested/../../outside/secret.txt",
        "nested/deeper/../../../outside/secret.txt",
        "..",
        "/etc/passwd",
        "/",
        "link-to-outside-file",
        "link-to-outside-dir/secret.txt",
        "relative-escape/secret.txt",
        "sibling-link/secret.txt",
        "nested/deeper/up/secret.txt",
    ]

    @Test("read_file rejects every escape without leaking the target", arguments: escapingPaths)
    func readRejectsEscapes(path: String) async throws {
        let fixture = try Fixture(); defer { fixture.tearDown() }
        let files = try workspace(at: fixture.root.path)
        let result = try await call(files, "read_file", ["path": .string(path)])
        expectContainedFailure(result, fixture: fixture)
    }

    @Test("list_directory rejects every escape without leaking the target", arguments: [
        "..", "../outside", "../root-other", "/", "/etc",
        "link-to-outside-dir", "relative-escape", "sibling-link", "nested/deeper/up", "nested/../..",
    ])
    func listRejectsEscapes(path: String) async throws {
        let fixture = try Fixture(); defer { fixture.tearDown() }
        let files = try workspace(at: fixture.root.path)
        let result = try await call(files, "list_directory", ["path": .string(path)])
        expectContainedFailure(result, fixture: fixture)
    }

    @Test("a sibling directory that shares the root's name prefix is not inside the root")
    func rootPrefixMatchIsNotContainment() async throws {
        let fixture = try Fixture(); defer { fixture.tearDown() }
        // `root-other` string-prefix-matches `root`; the symlink resolves there.
        let files = try workspace(at: fixture.root.path)
        let result = try await call(files, "read_file", ["path": .string("sibling-link/secret.txt")])
        expectContainedFailure(result, fixture: fixture)
        // Absolute spelling of the sibling is rejected as well.
        let absolute = try await call(files, "read_file", ["path": .string(fixture.sibling.appendingPathComponent("secret.txt").path)])
        expectContainedFailure(absolute, fixture: fixture)
    }

    // APFS treats the two names as one directory, so this needs a filesystem that
    // keeps them apart.
    #if !canImport(Darwin)
    @Test("a sibling whose name is only canonically equal to the root's is not inside the root")
    func canonicallyEqualSiblingIsOutsideTheRoot() async throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        let root = fixture.base.path + "/caf\u{E9}"
        let sibling = fixture.base.path + "/cafe\u{301}"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(atPath: sibling, withIntermediateDirectories: false)
        try Self.secret.write(toFile: sibling + "/secret.txt", atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: root + "/escape.txt", withDestinationPath: sibling + "/secret.txt")

        let result = try await call(try workspace(at: root), "read_file", ["path": .string("escape.txt")])
        #expect(!result.isSuccess)
        #expect(!(result.message ?? "").contains(Self.secret))
        #expect(!result.output.contains(Self.secret))
    }
    #endif

    @Test("a root reached through a symlink still contains its tools")
    func rootGivenAsSymlink() async throws {
        let fixture = try Fixture(); defer { fixture.tearDown() }
        let rootLink = fixture.base.appendingPathComponent("root-link")
        try FileManager.default.createSymbolicLink(atPath: rootLink.path, withDestinationPath: "root")
        let files = try workspace(at: rootLink.path)
        let inside = try await call(files, "read_file", ["path": .string("hello.txt")])
        #expect(inside.output == "hello workspace")
        let escape = try await call(files, "read_file", ["path": .string("link-to-outside-file")])
        expectContainedFailure(escape, fixture: fixture)
    }

    // MARK: - Argument validation

    @Test("malformed arguments fail as tool results", arguments: [
        [String: GnosticJSONValue](),
        ["path": GnosticJSONValue.number(3)],
        ["path": .integer(3)],
        ["path": .boolean(true)],
        ["path": .null],
        ["path": .array([.string("hello.txt")])],
        ["path": .dictionary(["a": .string("b")])],
        ["path": .string("hello.txt"), "extra": .string("x")],
        ["path": .string("hello\u{0}.txt")],
        ["path": .string("")],
        ["path": .string("hello.txt"), "offset": .integer(-1)],
        ["path": .string("hello.txt"), "offset": .number(1.5)],
        ["path": .string("hello.txt"), "offset": .string("3")],
        ["path": .string("hello.txt"), "offset": .unsignedInteger(.max)],
        ["path": .string("hello.txt"), "offset": .integer(16)],
        ["path": .string("hello.txt"), "limit": .integer(3)],
        ["path": .string("hello.txt"), "limit": .null],
    ])
    func readRejectsMalformedArguments(arguments: [String: GnosticJSONValue]) async throws {
        let fixture = try Fixture(); defer { fixture.tearDown() }
        let files = try workspace(at: fixture.root.path)
        let result = try await call(files, "read_file", arguments)
        expectContainedFailure(result, fixture: fixture)
    }

    @Test("list_directory rejects wrongly typed or unknown arguments", arguments: [
        ["path": GnosticJSONValue.number(3)],
        ["path": .null],
        ["path": .array([])],
        ["path": .string("."), "extra": .boolean(true)],
        ["path": .string("."), "offset": .integer(0)],
        ["other": .string("x")],
        ["path": .string("nested\u{0}")],
    ])
    func listRejectsMalformedArguments(arguments: [String: GnosticJSONValue]) async throws {
        let fixture = try Fixture(); defer { fixture.tearDown() }
        let files = try workspace(at: fixture.root.path)
        let result = try await call(files, "list_directory", arguments)
        expectContainedFailure(result, fixture: fixture)
    }

    @Test("an unknown tool is rejected with a thrown error")
    func unknownTool() async throws {
        let fixture = try Fixture(); defer { fixture.tearDown() }
        let files = try workspace(at: fixture.root.path)
        do {
            _ = try await files.executeTool(id: "write_file", parameters: ["path": .string("x"), "content": .string("y")])
            Issue.record("expected the unknown tool to be rejected")
        } catch {
            #expect(error as? FilesystemWorkspaceError == .unknownTool("write_file"))
        }
    }

    // MARK: - Content handling

    @Test("a missing file, a directory, and a non-text file fail as tool results")
    func unreadableAndNonText() async throws {
        let fixture = try Fixture(); defer { fixture.tearDown() }
        try fixture.write(Data([0x89, 0x50, 0x4E, 0x47, 0x00, 0x01, 0x02]), to: "image.bin")
        try fixture.write(Data([0x68, 0x69, 0xFF, 0xFE, 0x21]), to: "invalid-utf8.txt")
        let files = try workspace(at: fixture.root.path)
        for path in ["does-not-exist.txt", "nested", "image.bin", "invalid-utf8.txt"] {
            let result = try await call(files, "read_file", ["path": .string(path)])
            expectContainedFailure(result, fixture: fixture)
        }
        let notDirectory = try await call(files, "list_directory", ["path": .string("hello.txt")])
        expectContainedFailure(notDirectory, fixture: fixture)
        let missing = try await call(files, "list_directory", ["path": .string("nope")])
        expectContainedFailure(missing, fixture: fixture)
    }

    @Test("a file without read permission fails as a tool result", .enabled(if: geteuid() != 0))
    func permissionDenied() async throws {
        let fixture = try Fixture(); defer { fixture.tearDown() }
        let locked = fixture.root.appendingPathComponent("locked.txt")
        try "private".write(to: locked, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        let files = try workspace(at: fixture.root.path)
        let result = try await call(files, "read_file", ["path": .string("locked.txt")])
        expectContainedFailure(result, fixture: fixture)
        #expect(!result.output.contains("private"))
    }

    /// The text and the marker line of one partial read.
    private func page(_ result: BackendWorkspaceResult) throws -> (text: String, marker: String) {
        try #require(result.isSuccess, Comment(rawValue: result.message ?? ""))
        let cut = try #require(result.output.range(of: "\n[", options: .backwards))
        return (String(result.output[..<cut.lowerBound]), String(result.output[cut.upperBound...].dropLast()))
    }

    @Test("a file larger than one result can be read completely", arguments: [nil, 1_000])
    func pagesThroughLargeFile(limit: Int?) async throws {
        let fixture = try Fixture(); defer { fixture.tearDown() }
        // One, two, three and four byte characters, and ones that JSON escapes.
        let content = String(repeating: "aé€𝄞\"/\\\n\u{1}", count: limit == nil ? 12_000 : 400)
        try fixture.write(Data(content.utf8), to: "big.txt")
        let files = try workspace(at: fixture.root.path)

        var received = ""
        var reads = 0
        var modified: Set<Substring> = []
        var offset: Int? = 0
        while let start = offset {
            var arguments: [String: GnosticJSONValue] = ["path": .string("big.txt"), "offset": .integer(Int64(start))]
            if let limit { arguments["limit"] = .integer(Int64(limit)) }
            let result = try await call(files, "read_file", arguments)
            try expectFitsWire(result)
            let (text, marker) = try page(result)
            #expect(text.utf8.count <= limit ?? 65_536)
            #expect(marker.contains("\(text.utf8.count) bytes from offset \(start), file size \(content.utf8.count)"))
            modified.insert(try #require(marker.firstMatch(of: /modified ([0-9T:.Z-]+)/)).1)
            received += text
            reads += 1
            offset = marker.firstMatch(of: /continue with offset ([0-9]+)$/).flatMap { Int($0.1) }
            #expect(marker.hasPrefix(offset == nil ? "end of file: " : "truncated: "))
            try #require(reads < 100)
        }
        #expect(received == content)
        #expect(reads > 1)
        #expect(modified.count == 1)
    }

    @Test("a read without the new arguments returns up to 65,536 bytes and says how to go on")
    func oversizeFile() async throws {
        let fixture = try Fixture(); defer { fixture.tearDown() }
        try fixture.write(Data(repeating: UInt8(ascii: "a"), count: 200_000), to: "big.txt")
        let files = try workspace(at: fixture.root.path)
        let (text, marker) = try page(try await call(files, "read_file", ["path": .string("big.txt")]))
        #expect(text == String(repeating: "a", count: 65_536))
        #expect(marker.hasPrefix("truncated: 65536 bytes from offset 0, file size 200000, modified "))
        #expect(marker.hasSuffix("; continue with offset 65536"))
        // A larger limit counts as the largest one.
        let larger = try page(try await call(files, "read_file", ["path": .string("big.txt"), "limit": .integer(1_000_000)]))
        #expect(larger.text == text)
    }

    @Test("an offset at the end, past it, or inside a character has a defined result")
    func unusualOffsets() async throws {
        let fixture = try Fixture(); defer { fixture.tearDown() }
        try fixture.write(Data("ab€cd".utf8), to: "text.txt")
        let files = try workspace(at: fixture.root.path)
        func read(_ offset: Int, limit: Int = 100) async throws -> BackendWorkspaceResult {
            try await call(files, "read_file", [
                "path": .string("text.txt"), "offset": .number(Double(offset)), "limit": .integer(Int64(limit)),
            ])
        }
        let end = try page(try await read(7))
        #expect(end.text.isEmpty)
        #expect(end.marker.hasPrefix("end of file: 0 bytes from offset 7, file size 7, modified "))
        #expect(try await !read(8).isSuccess)
        // Bytes 2 to 4 are one character. The marker names the real start.
        for offset in [3, 4, 5] {
            let tail = try page(try await read(offset))
            #expect(tail.text == "cd")
            #expect(tail.marker.contains("2 bytes from offset 5"))
        }
        // The cut moves back to the start of the character.
        let cut = try page(try await read(0, limit: 4))
        #expect(cut.text == "ab")
        #expect(cut.marker.hasSuffix("continue with offset 2"))
        // The limit covers the whole file.
        #expect(try await read(0, limit: 7).output == "ab€cd")
    }

    @Test("a caller can see that the file changed between two reads")
    func changedFileIsVisible() async throws {
        let fixture = try Fixture(); defer { fixture.tearDown() }
        let files = try workspace(at: fixture.root.path)
        var markers: Set<String> = []
        for second in [1_000, 2_000] {
            try fixture.write(Data(String(repeating: "x", count: 50).utf8), to: "log.txt")
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: TimeInterval(second))],
                ofItemAtPath: fixture.root.appendingPathComponent("log.txt").path
            )
            markers.insert(try page(try await call(files, "read_file", ["path": .string("log.txt"), "limit": .integer(10)])).marker)
        }
        #expect(markers == [
            "truncated: 10 bytes from offset 0, file size 50, modified 1970-01-01T00:16:40.000Z; continue with offset 10",
            "truncated: 10 bytes from offset 0, file size 50, modified 1970-01-01T00:33:20.000Z; continue with offset 10",
        ])
    }

    @Test("a page of a file that is not text fails, wherever the page starts")
    func nonTextPage() async throws {
        let fixture = try Fixture(); defer { fixture.tearDown() }
        try fixture.write(Data("abcdefgh".utf8) + Data([0xFF, 0xFE]) + Data("ijkl".utf8), to: "mixed.bin")
        let files = try workspace(at: fixture.root.path)
        let result = try await call(files, "read_file", ["path": .string("mixed.bin"), "offset": .integer(6)])
        expectContainedFailure(result, fixture: fixture)
    }

    @Test("a small file is returned whole with no truncation marker")
    func smallFileUntruncated() async throws {
        let fixture = try Fixture(); defer { fixture.tearDown() }
        let files = try workspace(at: fixture.root.path)
        let result = try await call(files, "read_file", ["path": .string("hello.txt")])
        #expect(!result.output.contains("[truncated"))
    }

    @Test("a large directory listing is bounded and reports truncation")
    func largeDirectory() async throws {
        let fixture = try Fixture(); defer { fixture.tearDown() }
        let many = fixture.root.appendingPathComponent("many", isDirectory: true)
        try FileManager.default.createDirectory(at: many, withIntermediateDirectories: true)
        for index in 0..<4_000 {
            _ = FileManager.default.createFile(atPath: many.appendingPathComponent(String(format: "entry-%04d.txt", index)).path, contents: nil)
        }
        let files = try workspace(at: fixture.root.path)
        let result = try await call(files, "list_directory", ["path": .string("many")])
        #expect(result.isSuccess)
        #expect(result.output.hasPrefix("file entry-0000.txt"))
        #expect(result.output.contains("[truncated"))
        #expect(result.output.contains("4000"))
        try expectFitsWire(result)
    }

    @Test("entry names with control characters cannot forge listing lines")
    func controlCharactersInNames() async throws {
        let fixture = try Fixture(); defer { fixture.tearDown() }
        _ = FileManager.default.createFile(atPath: fixture.root.appendingPathComponent("a\nsymlink forged").path, contents: nil)
        let files = try workspace(at: fixture.root.path)
        let result = try await call(files, "list_directory", [:])
        #expect(result.isSuccess)
        #expect(!result.output.split(separator: "\n").contains { $0.hasPrefix("symlink forged") })
    }

    // MARK: - Configuration

    @Test("configuration fails clearly when the root is missing")
    func rootMustExist() throws {
        let fixture = try Fixture(); defer { fixture.tearDown() }
        let missing = fixture.base.appendingPathComponent("absent").path
        let id = UUID()
        #expect(throws: FilesystemWorkspaceError.rootNotFound(id)) { _ = try workspace(at: missing, id: id) }
    }

    @Test("configuration fails clearly when the root is a file")
    func rootMustBeDirectory() throws {
        let fixture = try Fixture(); defer { fixture.tearDown() }
        let id = UUID()
        #expect(throws: FilesystemWorkspaceError.rootNotDirectory(id)) {
            _ = try workspace(at: fixture.root.appendingPathComponent("hello.txt").path, id: id)
        }
    }

    @Test("configuration fails clearly when the URI is not an absolute path", arguments: [
        "relative/dir", "~/dir", "https://example.com/dir", "file://remote-host/dir", "file:relative", "",
        "file:///tmp/gnostic%00suffix",
    ])
    func rootMustBeAbsolute(uri: String) throws {
        let id = UUID()
        #expect(throws: FilesystemWorkspaceError.invalidRootURI(id)) { _ = try workspace(at: uri, id: id) }
    }

    @Test("configuration errors name the Workspace, not the path")
    func configurationErrorsDoNotEchoPaths() throws {
        let id = UUID()
        do {
            _ = try workspace(at: "/definitely/not/here-\(UUID().uuidString)", id: id)
            Issue.record("expected a configuration error")
        } catch {
            let text = error.localizedDescription
            #expect(text.contains(id.uuidString))
            #expect(!text.contains("/definitely"))
        }
    }

    // MARK: - Helpers

    /// The serving side wraps a result in a JSON object before it checks the
    /// event budget. The rest of the event needs far less than 4,096 bytes.
    private func expectFitsWire(
        _ result: BackendWorkspaceResult,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        let object: [String: Any] = ["isSuccess": true, "output": result.output, "protocolMajor": 1]
        let encoded = try JSONSerialization.data(withJSONObject: object)
        #expect(encoded.count <= GnosticWirePayload.maximumBytes - 4_096, sourceLocation: sourceLocation)
    }
}
