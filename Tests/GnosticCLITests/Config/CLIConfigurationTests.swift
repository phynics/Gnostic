// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticCore
import Testing
#if os(Linux)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

@testable import GnosticCLI

@Suite("CLI configuration")
struct CLIConfigurationTests {
    private func store(folder: TemporaryFolder, environment: [String: String] = [:]) -> CLIConfigurationStore {
        CLIConfigurationStore(
            baseDirectory: folder.url,
            environment: environment
        )
    }

    @Test("A dry run keeps a readable source private and leaves the original permissions alone")
    func privatePreview() throws {
        let folder = try TemporaryFolder()
        let source = store(folder: folder)
        let manifest = try source.initializeManifest()
        let manager = FileManager.default
        func mode(_ url: URL) throws -> Int {
            let attributes = try manager.attributesOfItem(atPath: url.path)
            return try #require(attributes[.posixPermissions] as? Int)
        }
        #expect(try mode(source.path()) == 0o600)
        try manager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: source.path().path)
        let preview = try source.previewManifest()
        defer { preview.discard() }
        #expect(try mode(preview.store.baseDirectory) == 0o700)
        #expect(try mode(preview.store.path()) == 0o600)
        #expect(try preview.store.loadManifest() == manifest)
        #expect(try mode(source.path()) == 0o644)
        preview.discard()
        #expect(!manager.fileExists(atPath: preview.store.baseDirectory.path))
    }

    @Test("A restrictive umask leaves a replaced manifest readable and private")
    func restrictiveUmaskReplacement() async throws {
        let folder = try TemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder.url) }
        let source = store(folder: folder)
        // Create the manifest and its writable lock before restricting the child process.
        try source.initializeManifest()

        _ = try await #require(processExitsWith: .success) { [directory = folder.url as URL] in
            _ = umask(0o400)
            let writer = CLIConfigurationStore(baseDirectory: directory, environment: [:])
            try writer.setValue("new.example", for: .mqttHost)
        }

        let attributes = try FileManager.default.attributesOfItem(atPath: source.path().path)
        #expect(attributes[.posixPermissions] as? Int == 0o600)
        #expect(try source.loadManifest().broker.host == "new.example")
    }

    @Test("A restrictive umask leaves a private preview directory traversable before copying")
    func restrictiveUmaskPreview() async throws {
        _ = try await #require(processExitsWith: .success) {
            let folder = try TemporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder.url) }
            let source = CLIConfigurationStore(baseDirectory: folder.url, environment: [:])
            let manifest = try source.initializeManifest()

            _ = umask(0o100)
            let preview = try source.previewManifest()
            defer { preview.discard() }
            let attributes = try FileManager.default.attributesOfItem(atPath: preview.store.baseDirectory.path)
            #expect(attributes[.posixPermissions] as? Int == 0o700)
            #expect(try preview.store.loadManifest() == manifest)
        }
    }

    private func writeEmptyCredential(to url: URL) throws -> Data {
        let manifest = NodeManifest.makeDefault(
            broker: .init(host: "old.example", port: 1883, namespace: "ns", password: "")
        )
        let data = try JSONEncoder().encode(manifest)
        try data.write(to: url)
        return data
    }

    @Test("A dry run normalizes only the preview and diffs it against its own before-image")
    func dryRunPreservesEmptyCredentialSource() throws {
        let folder = try TemporaryFolder()
        let manager = FileManager.default
        defer { try? manager.removeItem(at: folder.url) }
        let source = store(folder: folder)
        let original = try writeEmptyCredential(to: source.path())
        try manager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: source.path().path)

        var diff = ""
        try ConfigConsoleLogic.applyMutation(store: source, dryRun: true) { preview in
            try preview.setValue("new.example", for: .mqttHost)
        } writeOutput: { diff = $0 }

        #expect(diff.contains("old.example") && diff.contains("new.example"))
        #expect(try Data(contentsOf: source.path()) == original)
        let attributes = try manager.attributesOfItem(atPath: source.path().path)
        #expect(attributes[.posixPermissions] as? Int == 0o644)
        #expect(!manager.fileExists(atPath: folder.url.appendingPathComponent(".config.json.lock").path))
    }

    @Test("A writable lock does not guarantee the manifest can be replaced", .enabled(if: geteuid() != 0))
    func readOnlyNormalizationAfterLock() throws {
        let folder = try TemporaryFolder()
        let manager = FileManager.default
        defer { try? manager.removeItem(at: folder.url) }
        let source = store(folder: folder)
        let original = try writeEmptyCredential(to: source.path())
        // Keep the lock writable but deny creation of the replacement file.
        try Data().write(to: folder.url.appendingPathComponent(".config.json.lock"))
        try manager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.url.path)
        defer { try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.url.path) }

        #expect(try source.loadManifest().broker.password == nil)
        #expect(throws: CLIConfigurationError.writeFailed(source.path())) {
            try source.setValue("new.example", for: .mqttHost)
        }
        #expect(try Data(contentsOf: source.path()) == original)
    }

    @Test("Normalization reports unrelated replacement failures")
    func normalizationReportsWriteFailure() throws {
        let folder = try TemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder.url) }
        // The manifest and lock fit in 255 bytes, but the UUID-suffixed temporary name does not.
        let path = folder.url.appendingPathComponent(String(repeating: "m", count: 230))
        let source = CLIConfigurationStore(configPath: path, environment: [:])
        let original = try writeEmptyCredential(to: path)
        #expect(throws: CLIConfigurationError.writeFailed(path)) { try source.loadManifest() }
        #expect(try Data(contentsOf: path) == original)
    }

    @Test("A read-only configuration needs no adjacent lock file")
    func readOnlyManifest() throws {
        let folder = try TemporaryFolder()
        let source = store(folder: folder)
        let manifest = try source.initializeManifest()
        let manager = FileManager.default
        let lock = folder.url.appendingPathComponent(".config.json.lock")
        try manager.removeItem(at: lock)
        try manager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.url.path)
        defer { try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.url.path) }
        #expect(try source.loadManifest() == manifest)
        #expect(!manager.fileExists(atPath: lock.path))
    }

    @Test("Node labels are optional and bounded by escaped JSON content")
    func nodeLabelConfiguration() throws {
        let folder = try TemporaryFolder()
        let store = self.store(folder: folder)
        let initial = try store.initializeManifest()
        #expect(initial.node.label == nil)
        let label = String(repeating: "\"", count: 32)
        #expect(try JSONEncoder().encode(label).count == 66)
        try store.mutateManifest { $0.node.label = label }
        let plan = try store.loadManifest().compileLaunchPlan()
        #expect(plan.node.label == label)
        #expect(plan.nodeID == initial.node.id)
        var output = ""
        try ConfigCommandLogic.show(store: store) { output = $0 }
        #expect(output.contains("node.label = \(label)"))
        try store.mutateManifest { $0.node.label = nil }
        #expect(try store.loadManifest() == initial)
        let saved = try Data(contentsOf: store.path())
        let json = try #require(JSONSerialization.jsonObject(with: saved) as? [String: Any])
        let node = try #require(json["node"] as? [String: Any])
        #expect(node["label"] == nil)
    }

    @Test("Invalid Node labels fail validation at node.label", arguments: [
        "", "  \u{00a0}", "studio\nA", "desk\u{1b}A", "a\u{7f}b", "a\u{2028}b",
        String(repeating: "\"", count: 32) + "x", String(repeating: "é", count: 33),
    ])
    func rejectsInvalidNodeLabel(_ label: String) throws {
        let folder = try TemporaryFolder()
        let store = self.store(folder: folder)
        var manifest = try store.initializeManifest()
        manifest.node.label = label
        #expect(throws: NodeManifestError.invalidNodeLabel) { try manifest.compileLaunchPlan() }
        try JSONEncoder().encode(manifest).write(to: store.path())
        let report = ConfigConsoleLogic.validationReport(store: store)
        #expect(!report.valid)
        #expect(report.issues.first?.path == "node.label")
        #expect(report.issues.first?.reasonCode == "invalidNodeLabel")
    }

    @Test("The permission timeout is optional, and only 1 to 3600 seconds are valid")
    func permissionTimeoutConfiguration() throws {
        let folder = try TemporaryFolder()
        let store = self.store(folder: folder)
        var manifest = try store.initializeManifest()
        #expect(try !String(contentsOf: store.path(), encoding: .utf8).contains("permissionTimeoutSeconds"))
        #expect(try store.loadManifest().compileLaunchPlan().node.permissionTimeoutSeconds == nil)
        for seconds in [1, 3_600] {
            try store.mutateManifest { $0.node.permissionTimeoutSeconds = seconds }
            #expect(try store.loadManifest().compileLaunchPlan().node.permissionTimeoutSeconds == seconds)
        }
        var output = ""
        try ConfigCommandLogic.show(store: store) { output = $0 }
        #expect(output.contains("node.permissionTimeoutSeconds = 3600"))
        for seconds in [-1, 0, 3_601] {
            manifest.node.permissionTimeoutSeconds = seconds
            try JSONEncoder().encode(manifest).write(to: store.path())
            let issue = ConfigConsoleLogic.validationReport(store: store).issues.first
            #expect(issue?.path == "node.permissionTimeoutSeconds")
            #expect(issue?.reasonCode == "invalidPermissionTimeout")
        }
    }

    /// Writes a manifest with one filesystem Workspace, and sets keys of its `node` as raw JSON.
    private func write(
        workspace root: String, node keys: [String: Any], to store: CLIConfigurationStore
    ) throws -> NodeManifest {
        var manifest = NodeManifest.empty(broker: .init(host: "127.0.0.1", port: 1883, namespace: "ns"))
        manifest.workspaces = [.init(id: .makeVersion4(), name: "Files", uri: root, kind: "filesystem")]
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(manifest)) as? [String: Any])
        var node = try #require(json["node"] as? [String: Any])
        node.merge(keys) { _, new in new }
        json["node"] = node
        try JSONSerialization.data(withJSONObject: json).write(to: store.path())
        return manifest
    }

    @Test("Validation refuses a Workspace that is, lies in, or contains a cordoned path")
    func cordonedWorkspaces() throws {
        let folder = try TemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder.url) }
        let base = folder.url.path
        let manager = FileManager.default
        for name in ["home/private/keys", "home/private-notes", "home/project"] {
            try manager.createDirectory(atPath: base + "/" + name, withIntermediateDirectories: true)
        }
        try manager.createSymbolicLink(atPath: base + "/link", withDestinationPath: base + "/home/private")
        try manager.createSymbolicLink(atPath: base + "/broken", withDestinationPath: base + "/nowhere")
        let store = self.store(folder: folder)
        func refusal(_ root: String, scheme: String = "", cordon: [String]) throws -> ValidationIssue? {
            let manifest = try write(
                workspace: scheme + base + "/" + root, node: ["cordonedPaths": cordon.map { base + "/" + $0 }], to: store
            )
            let issue = ConfigConsoleLogic.validationReport(store: store).issues.first
            if let issue {
                #expect(issue.reasonCode == "cordonedWorkspace")
                #expect(issue.path == "workspaces[\(manifest.workspaces[0].id.uuidString.lowercased())].uri")
                #expect(!issue.message.contains(base))
            }
            return issue
        }

        for root in ["home/private", "home/private/keys", "home/private/", "home", "link", "link/keys"] {
            #expect(try refusal(root, cordon: ["home/private"]) != nil, "\(root)")
        }
        #expect(try refusal("home/project/../private", cordon: ["home/private"]) != nil)
        #expect(try refusal("home/private", scheme: "file://", cordon: ["home/private"]) != nil)
        #expect(try refusal("home/private/keys", cordon: ["link"]) != nil)
        // The cordoned path does not exist yet.
        #expect(try refusal("home", cordon: ["home/later/secret"]) != nil)
        #expect(try refusal("home/project", cordon: ["home/later/secret"]) == nil)
        // Nobody can say where a broken link will lead.
        #expect(try refusal("home/project", cordon: ["broken"]) != nil)
        #expect(try refusal("broken", cordon: ["home/private"]) != nil)

        #expect(try refusal("home/project", cordon: ["home/private"]) == nil)
        #expect(try refusal("home/private-notes", cordon: ["home/private"]) == nil)
        #expect(try refusal("home/private", cordon: []) == nil)
    }

    @Test("A cordoned path must be absolute and have no parent component", arguments: [
        "relative/path", "~/private", "/home/../etc", "",
    ])
    func rejectsInvalidCordon(path: String) throws {
        let folder = try TemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder.url) }
        let store = self.store(folder: folder)
        _ = try write(workspace: folder.url.path, node: ["cordonedPaths": ["/fine", path]], to: store)
        let issue = ConfigConsoleLogic.validationReport(store: store).issues.first
        #expect(issue?.reasonCode == "invalidCordonedPath")
        #expect(issue?.path == "node.cordonedPaths[1]")
    }

    @Test("An added Workspace has a kind that the default host serves")
    func addedWorkspaceKind() throws {
        let folder = try TemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder.url) }
        let store = self.store(folder: folder)
        _ = try store.initializeManifest()
        try ConfigCommandLogic.addWorkspace(name: "Files", uri: folder.url.path, store: store, writeOutput: { _ in })
        let error = #expect(throws: CLIConfigurationError.self) {
            try ConfigCommandLogic.addWorkspace(
                name: "Echo", uri: folder.url.path, kind: "echo", store: store, writeOutput: { _ in }
            )
        }
        #expect(String(describing: error).contains("Registered kinds: filesystem."))
        #expect(try store.loadManifest().workspaces.map(\.kind) == ["filesystem"])
    }

    @Test("A Workspace in a cordoned path cannot be added or moved there")
    func cordonAppliesToWorkspaceCommands() throws {
        let folder = try TemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder.url) }
        let store = self.store(folder: folder)
        let closed = folder.url.appendingPathComponent("closed").path
        let manifest = try write(workspace: "/usr", node: ["cordonedPaths": [closed]], to: store)
        #expect(throws: NodeManifestError.self) {
            try ConfigCommandLogic.addWorkspace(name: "Closed", uri: closed, store: store, writeOutput: { _ in })
        }
        #expect(throws: NodeManifestError.self) {
            try ConfigCommandLogic.updateWorkspace(
                id: manifest.workspaces[0].id.uuidString, name: nil, uri: closed + "/inner", store: store
            )
        }
        #expect(try store.loadManifest().workspaces == manifest.workspaces)
    }

    @Test("A manifest with the removed approvalMode loads, and doctor says that the key has no effect")
    func removedApprovalMode() throws {
        let folder = try TemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder.url) }
        let store = self.store(folder: folder)
        func findings() -> [DoctorFinding] {
            DoctorLogic.run(store: store).findings.filter { $0.path == "node.approvalMode" }
        }
        _ = try write(workspace: folder.url.path, node: ["approvalMode": "deny"], to: store)
        #expect(findings().map(\.severity) == [.warning])
        #expect(store.removedKeyNotice()?.path == "node.approvalMode")
        #expect(ConfigConsoleLogic.validationReport(store: store).valid)

        // The next change to the manifest drops the key.
        try store.mutateManifest { $0.node.label = "desk" }
        #expect(try !String(contentsOf: store.path(), encoding: .utf8).contains("approvalMode"))
        #expect(findings().isEmpty)
        #expect(store.removedKeyNotice() == nil)
    }

    @Test("an empty store reports defaults")
    func emptyStoreReportsDefaults() throws {
        let folder = try TemporaryFolder()
        let store = self.store(folder: folder)

        let config = try store.load()

        #expect(config.mqttHost == "127.0.0.1")
        #expect(config.transport == .preferred)
        #expect(config.mqttPort == GnosticTransport.preferred.defaultPort)
        #expect(config.mqttNamespace == "gnostic")
        #expect(config.mqttUsername == nil)
        #expect(config.mqttPassword == nil)
    }

    @Test("the store has keys only for the connection")
    func keysCoverTheConnection() {
        #expect(ConfigurationKey.allCases.map(\.rawValue) == [
            "transport", "mqtt.host", "mqtt.port", "mqtt.namespace", "mqtt.username", "mqtt.password",
        ])
    }

    @Test("broker compatibility round-trips")
    func setThenShowRoundTripsNonSecretKeys() throws {
        let folder = try TemporaryFolder()
        let store = self.store(folder: folder)

        try ConfigCommandLogic.initialize(store: store)
        try store.setValue("mqtt.example.com", for: .mqttHost)
        try store.setValue("1884", for: .mqttPort)
        try store.setValue("my-namespace", for: .mqttNamespace)
        try store.setValue("alice", for: .mqttUsername)
        let config = try store.load()

        #expect(config.mqttHost == "mqtt.example.com")
        #expect(config.mqttPort == 1884)
        #expect(config.mqttNamespace == "my-namespace")
        #expect(config.mqttUsername == "alice")
    }

    @Test("new manifest defaults require no unregistered Workspace adapter")
    func defaultManifestContainsOnlyRegisteredHostResources() throws {
        let folder = try TemporaryFolder()
        let store = self.store(folder: folder)

        try ConfigCommandLogic.initialize(store: store, writeOutput: { _ in })
        let manifest = try store.loadManifest()
        try manifest.validate()

        #expect(manifest.runtimeInstances.count == 1)
        #expect(manifest.timelines.count == 1)
        #expect(manifest.timelines[0].runtimeInstanceID == manifest.runtimeInstances[0].id)
        #expect(manifest.runtimeInstances[0].defaultTimelineID == manifest.timelines[0].id)
        #expect(manifest.workspaces.isEmpty)
    }

    @Test("public config init reports the generated Node, Runtime, and Timeline IDs")
    func publicInitializeReportsDefaultResourceIDs() async throws {
        let binary = try #require(ProcessInfo.processInfo.environment["GNOSTIC_CLI_BINARY"])
        let folder = try TemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder.url) }
        let path = folder.url.appendingPathComponent("config.json")

        let result = try await runCLI(binary: binary, arguments: ["config", "init", "--config", path.path])

        #expect(result.status == 0, Comment(rawValue: result.stderr))
        let manifest = try JSONDecoder().decode(NodeManifest.self, from: Data(contentsOf: path))
        #expect(manifest.workspaces.isEmpty)
        #expect(result.stdout.contains("node: \(manifest.node.id.uuidString.lowercased())"))
        #expect(result.stdout.contains("runtime-instance: \(manifest.runtimeInstances[0].id.uuidString.lowercased())"))
        #expect(result.stdout.contains("timeline: \(manifest.timelines[0].id.uuidString.lowercased())"))
        #expect(!result.stdout.contains("workspace:"))
    }

    @Test("public config init dry run reports a no-Workspace manifest without creating its source")
    func publicInitializeDryRunPreservesMissingSource() async throws {
        let binary = try #require(ProcessInfo.processInfo.environment["GNOSTIC_CLI_BINARY"])
        let folder = try TemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder.url) }
        let path = folder.url.appendingPathComponent("config.json")

        let result = try await runCLI(binary: binary, arguments: ["config", "init", "--dry-run", "--config", path.path])

        #expect(result.status == 0, Comment(rawValue: result.stderr))
        #expect(result.stdout.contains("--- manifest (redacted)"))
        #expect(result.stdout.contains("+++ manifest (preview, redacted)"))
        #expect(result.stdout.contains("runtimeInstances"))
        #expect(result.stdout.contains("timelines"))
        #expect(!result.stdout.contains("Echo Workspace"))
        #expect(!result.stdout.contains("echo://default"))
        #expect(!FileManager.default.fileExists(atPath: path.path))
    }

    @Test("secrets are stored with restrictive permissions and redacted on show")
    func secretsAreStoredPrivateAndRedacted() throws {
        let folder = try TemporaryFolder()
        let store = self.store(folder: folder)

        try ConfigCommandLogic.initialize(store: store)
        let runtimeInstanceID = try #require(try store.loadManifest().runtimeInstances.first?.id.uuidString)

        try store.setValue("s3cr3t", for: .mqttPassword)
        try ConfigCommandLogic.setBackendSecret(runtimeInstanceID: runtimeInstanceID, key: "env-secret.API_TOKEN", value: "sk-ant-123", store: store)

        let attributes = try FileManager.default.attributesOfItem(atPath: store.path().path)
        let permissions = (attributes[.posixPermissions] as? NSNumber)?.intValue
        #expect(permissions == 0o600, "secret config file must be 0600, was \(String(describing: permissions))")

        let shown = store.redactedDescription(for: try store.load())
        #expect(!shown.contains("s3cr3t"))
        #expect(!shown.contains("sk-ant-123"))
        #expect(shown.contains("mqtt.password"))
        #expect(shown.contains("<redacted>"))
    }

    @Test("a build with Zenoh prefers it, and a new manifest records the transport")
    func newManifestRecordsTheTransport() throws {
        #if Zenoh
        #expect(GnosticTransport.preferred == .zenoh)
        #else
        #expect(GnosticTransport.preferred == .mqtt)
        #endif
        let folder = try TemporaryFolder()
        let store = self.store(folder: folder)
        try ConfigCommandLogic.initialize(store: store, writeOutput: { _ in })
        let broker = try store.loadManifest().broker
        #expect(broker.transport == .preferred)
        #expect(broker.port == GnosticTransport.preferred.defaultPort)
    }

    @Test("a stored v2 manifest without a transport stays on MQTT and keeps its Runtime bindings")
    func storedManifestWithoutTransportStaysOnMQTT() throws {
        let folder = try TemporaryFolder()
        let store = self.store(folder: folder)
        let runtimeID = "11111111-1111-4111-8111-111111111111"
        let timelineID = "22222222-2222-4222-8222-222222222222"
        let json = """
        {
          "schemaVersion": 2,
          "broker": {"host":"broker.example", "port":1883, "namespace":"old"},
          "node": {"id":"33333333-3333-4333-8333-333333333333", "kind":"node", "approvalMode":"auto", "logLevel":"info"},
          "runtimeInstances": [{
            "id":"\(runtimeID)", "name":"Runtime",
            "backend":{"kind":"acp-client", "schemaVersion":1, "settings":{}, "secrets":{}},
            "defaultTimelineID":"\(timelineID)"
          }],
          "timelines": [{
            "id":"\(timelineID)", "title":"Default",
            "runtimeInstanceID":"\(runtimeID)"
          }]
        }
        """
        try Data(json.utf8).write(to: store.path())
        let manifest = try store.loadManifest()
        try manifest.validate()
        #expect(manifest.timelines.first?.runtimeInstanceID?.uuidString == runtimeID)

        let configuration = try store.load()
        #expect(configuration.effectiveTransport == .mqtt)
        #expect(configuration.mqttPort == 1883)
        let plan = try ServeLaunchPlan.compile(
            manifest: manifest, configuration: configuration,
            overrides: .init(host: nil, port: nil, namespace: nil, logLevel: nil)
        )
        #expect(plan.broker.transport == .mqtt)
        #expect(plan.broker.port == 1883)
        try ConfigCommandLogic.setBroker(host: "other.example", port: nil, namespace: nil, username: nil, store: store)
        #expect(try store.loadManifest().broker.transport == nil)
        let data = try Data(contentsOf: store.path())
        let saved = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(saved["schemaVersion"] as? Int == 2)
        let instance = try #require((saved["runtimeInstances"] as? [[String: Any]])?.first)
        #expect(instance["id"] as? String == runtimeID)
        #expect(instance["defaultTimelineID"] as? String == timelineID)
        let timeline = try #require((saved["timelines"] as? [[String: Any]])?.first)
        #expect(timeline["id"] as? String == timelineID)
        #expect(timeline["runtimeInstanceID"] as? String == runtimeID)
    }

    @Test("the store refuses a 0.4.2 manifest by name and leaves the file")
    func storeRefusesARemovedKeyAndLeavesTheFile() throws {
        let folder = try TemporaryFolder()
        let store = self.store(folder: folder)
        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/operator-schema-v2.json")
        let source = try Data(contentsOf: fixture)
        try source.write(to: store.path())

        let removed = NodeManifestError.removedKey(path: "ascendants", key: "ascendants", replacement: "runtimeInstances")
        #expect(throws: CLIConfigurationError.invalidManifest(removed, store.path())) { try store.loadManifest() }
        #expect(throws: CLIConfigurationError.invalidManifest(removed, store.path())) {
            try ConfigCommandLogic.setBroker(host: "other.example", port: nil, namespace: nil, username: nil, store: store)
        }
        let issues = ConfigConsoleLogic.validationReport(store: store).issues
        #expect(issues.map(\.reasonCode) == ["removedKey"])
        #expect(issues.first?.path == "ascendants")
        #expect(issues.first?.hint == "Rename the key to `runtimeInstances`.")
        #expect(try Data(contentsOf: store.path()) == source)
    }

    @Test("a changed transport moves the default port and keeps a chosen one", arguments: [
        (1883, nil, 7447), (2999, nil, 2999), (1883, 9000, 9000), (1883, 1883, 1883),
    ] as [(Int, Int?, Int)])
    func changedTransportMovesTheDefaultPort(stored: Int, option: Int?, expected: Int) throws {
        let folder = try TemporaryFolder()
        let manifest = NodeManifest.makeDefault(broker: .init(host: "127.0.0.1", port: stored, namespace: "ns"))
        let path = self.store(folder: folder).path()
        try JSONEncoder().encode(manifest).write(to: path)

        // As a command option.
        let store = CLIConfigurationStore(configPath: path, environment: [:])
        let connected = try store.load().connecting(transport: .zenoh, host: nil, port: option, namespace: nil)
        #expect(connected.effectiveTransport == .zenoh)
        #expect(connected.mqttPort == expected)

        // From the environment.
        var environment = ["GNOSTIC_TRANSPORT": "zenoh"]
        environment["GNOSTIC_MQTT_PORT"] = option.map(String.init)
        let fromEnvironment = try CLIConfigurationStore(configPath: path, environment: environment).load()
        #expect(fromEnvironment.effectiveTransport == .zenoh)
        #expect(fromEnvironment.mqttPort == expected)

        // Saved in the manifest.
        try ConfigCommandLogic.setBroker(
            transport: .zenoh, host: nil, port: option, namespace: nil, username: nil, store: store
        )
        #expect(try store.loadManifest().broker == .init(
            host: "127.0.0.1", port: expected, namespace: "ns", transport: .zenoh
        ))
    }

    @Test("an unknown transport is refused")
    func unknownTransportIsRefused() throws {
        let folder = try TemporaryFolder()
        #expect(throws: CLIConfigurationError.invalidValue(key: .transport, value: "carrier-pigeon")) {
            try CLIConfigurationStore(
                baseDirectory: folder.url, environment: ["GNOSTIC_TRANSPORT": "carrier-pigeon"]
            ).load()
        }
        #expect(throws: (any Error).self) { try ServeCommand.parse(["--transport", "carrier-pigeon"]) }
    }

    @Test("Zenoh with MQTT credentials names the conflict")
    func zenohWithCredentialsNamesTheConflict() throws {
        var manifest = NodeManifest.makeDefault(
            broker: .init(host: "127.0.0.1", port: 7447, namespace: "ns", username: "alice", transport: .zenoh)
        )
        #expect(throws: NodeManifestError.credentialsOverZenoh) { try manifest.compileLaunchPlan() }
        manifest.broker.username = nil
        #expect(try manifest.compileLaunchPlan().broker.transport == .zenoh)
    }

    @Test("environment overrides file values")
    func environmentOverridesFile() throws {
        let folder = try TemporaryFolder()
        let store = self.store(folder: folder)
        try store.setValue("file.example.com", for: .mqttHost)

        let effective = try CLIConfigurationStore(
            baseDirectory: folder.url,
            environment: ["GNOSTIC_MQTT_HOST": "env.example.com"]
        ).load()

        #expect(effective.mqttHost == "env.example.com")
    }

    @Test("empty credential environment overrides clear stored values")
    func emptyCredentialEnvironmentOverridesClear() throws {
        let folder = try TemporaryFolder()
        let store = self.store(folder: folder)
        try ConfigCommandLogic.initialize(store: store)
        try store.setValue("alice", for: .mqttUsername)
        try store.setValue("s3cr3t", for: .mqttPassword)

        let cleared = try CLIConfigurationStore(
            baseDirectory: folder.url,
            environment: ["GNOSTIC_MQTT_USERNAME": "", "GNOSTIC_MQTT_PASSWORD": ""]
        ).load()

        #expect(cleared.mqttUsername == nil)
        #expect(cleared.mqttPassword == nil)
    }

    @Test("malformed json and invalid ports produce structured errors naming the key")
    func malformedInputProducesStructuredErrors() throws {
        let folder = try TemporaryFolder()
        #expect(FileManager.default.createFile(
            atPath: folder.url.appendingPathComponent("config.json").path,
            contents: Data("{not json".utf8)
        ))
        let store = self.store(folder: folder)

        #expect(throws: CLIConfigurationError.self) {
            try store.load()
        }

        let invalidPort = self.store(folder: folder)
        #expect(throws: CLIConfigurationError.self) {
            try invalidPort.setValue("99999", for: .mqttPort)
        }
    }

    @Test("config path resolves under the base directory")
    func configPathResolves() throws {
        let folder = try TemporaryFolder()
        let store = self.store(folder: folder)
        #expect(store.path().path.hasSuffix("config.json"))
        #expect(store.path().deletingLastPathComponent().path == folder.url.path)
    }

    @Test("GNOSTIC_CONFIG always names the selected manifest file")
    func gnosticConfigEnvironmentOverridesLocation() throws {
        let folder = try TemporaryFolder()
        let fileURL = folder.url.appendingPathComponent("custom.json")
        let fileStore = CLIConfigurationStore(
            environment: ["GNOSTIC_CONFIG": fileURL.path]
        )
        #expect(fileStore.path().path == fileURL.path)

        let extensionlessURL = folder.url.appendingPathComponent("node-manifest")
        let extensionlessStore = CLIConfigurationStore(
            environment: ["GNOSTIC_CONFIG": extensionlessURL.path]
        )
        #expect(extensionlessStore.path().path == extensionlessURL.path)
    }

    @Test("resource subcommand help is available")
    func subcommandHelp() {
        let showHelp = ConfigCommand.Show.helpMessage()
        #expect(showHelp.contains("Print the effective configuration with secrets redacted"))
        #expect(showHelp.contains("show"))

        #expect(ConfigCommand.Broker.helpMessage().contains("set-password"))
        #expect(ConfigCommand.Timeline.helpMessage().contains("attach-workspace"))

        let pathHelp = ConfigCommand.Path.helpMessage()
        #expect(pathHelp.contains("Print the config file path"))
        #expect(pathHelp.contains("path"))
    }

    @Test("CLI config against a custom config file via environment")
    func customConfigFileViaEnvironment() throws {
        let folder = try TemporaryFolder()
        let fileURL = folder.url.appendingPathComponent("custom.json")
        let store = CLIConfigurationStore(environment: ["GNOSTIC_CONFIG": fileURL.path])
        try store.setValue("custom.example.com", for: .mqttHost)

        let reloaded = CLIConfigurationStore(environment: ["GNOSTIC_CONFIG": fileURL.path])
        #expect(try reloaded.load().mqttHost == "custom.example.com")
        #expect(FileManager.default.fileExists(atPath: fileURL.path))
    }

    private func runCLI(binary: String, arguments: [String]) async throws -> (status: Int32, stdout: String, stderr: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = arguments
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()
        while process.isRunning { try await Task.sleep(for: .milliseconds(20)) }
        return (
            process.terminationStatus,
            String(decoding: stdout.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
            String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        )
    }
}

/// A throwaway directory for isolated config tests.
struct TemporaryFolder {
    let url: URL
    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("gnostic-cli-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
}
