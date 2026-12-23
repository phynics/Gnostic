// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticCore
import Testing

@testable import GnosticCLI

@Suite("CLI configuration")
struct CLIConfigurationTests {
    private func store(folder: TemporaryFolder, environment: [String: String] = [:]) -> CLIConfigurationStore {
        CLIConfigurationStore(
            baseDirectory: folder.url,
            environment: environment
        )
    }

    @Test("an empty store reports defaults")
    func emptyStoreReportsDefaults() throws {
        let folder = try TemporaryFolder()
        let store = self.store(folder: folder)

        let config = try store.load()

        #expect(config.mqttHost == "127.0.0.1")
        #expect(config.mqttPort == 1883)
        #expect(config.mqttNamespace == "gnostic")
        #expect(config.mqttUsername == nil)
        #expect(config.mqttPassword == nil)
        #expect(config.llmProvider == nil)
        #expect(config.llmAPIKey == nil)
    }

    @Test("generic compatibility keys cannot create an implicit Positronic target")
    func genericLLMSettingRequiresExplicitAscendantSelection() throws {
        let folder = try TemporaryFolder()
        let store = self.store(folder: folder)

        #expect(throws: CLIConfigurationError.self) {
            try store.setValue("anthropic", for: .llmProvider)
        }
        #expect(!FileManager.default.fileExists(atPath: store.path().path))
    }

    @Test("broker compatibility round-trips without creating provider settings")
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
        #expect(config.llmProvider == nil)
        #expect(config.llmEndpoint == nil)
        #expect(config.llmModel == nil)
    }

    @Test("new manifest defaults require no unregistered Workspace adapter")
    func defaultManifestContainsOnlyRegisteredHostResources() throws {
        let folder = try TemporaryFolder()
        let store = self.store(folder: folder)

        try ConfigCommandLogic.initialize(store: store, writeOutput: { _ in })
        let manifest = try store.loadManifest()
        try manifest.validate()

        #expect(manifest.ascendants.count == 1)
        #expect(manifest.timelines.count == 1)
        #expect(manifest.timelines[0].operatingAscendantID == manifest.ascendants[0].id)
        #expect(manifest.ascendants[0].defaultTimelineID == manifest.timelines[0].id)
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
        #expect(result.stdout.contains("runtime-instance: \(manifest.ascendants[0].id.uuidString.lowercased())"))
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
        let ascendantID = try #require(try store.loadManifest().ascendants.first?.id.uuidString)

        try store.setValue("s3cr3t", for: .mqttPassword)
        try ConfigCommandLogic.setBackendSecret(ascendantID: ascendantID, key: "env-secret.API_TOKEN", value: "sk-ant-123", store: store)

        let attributes = try FileManager.default.attributesOfItem(atPath: store.path().path)
        let permissions = (attributes[.posixPermissions] as? NSNumber)?.intValue
        #expect(permissions == 0o600, "secret config file must be 0600, was \(String(describing: permissions))")

        let shown = store.redactedDescription(for: try store.load())
        #expect(!shown.contains("s3cr3t"))
        #expect(!shown.contains("sk-ant-123"))
        #expect(shown.contains("mqtt.password"))
        #expect(shown.contains("<redacted>"))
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
