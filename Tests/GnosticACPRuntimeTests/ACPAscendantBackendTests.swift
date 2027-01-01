// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
@testable import GnosticACPRuntime
import GnosticACPWire
@testable import GnosticCore
import GnosticProtocol
import Testing
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

@Suite("ACP Ascendant backend", .serialized)
struct ACPAscendantBackendTests {
    actor RecordingPermissionService: AscendantBackendPermissionService {
        let decision: AscendantPermissionDecision
        private(set) var requests: [BackendPermissionRequest] = []

        init(decision: AscendantPermissionDecision) {
            self.decision = decision
        }

        func requestApproval(for request: BackendPermissionRequest) async -> AscendantPermissionDecision {
            requests.append(request)
            return decision
        }
    }

    @MainActor
    final class GatewayWorkspaceService: AscendantBackendWorkspaceService {
        var workspaceReference: BackendWorkspaceReference
        private(set) var invocations: [BackendWorkspaceInvocation] = []
        var beforeReference: (() async -> Void)?

        init(workspaceReference: BackendWorkspaceReference) {
            self.workspaceReference = workspaceReference
        }

        func reference(id: UUID) async -> BackendWorkspaceReference? {
            await beforeReference?()
            return id == workspaceReference.id ? workspaceReference : nil
        }

        func invoke(_ invocation: BackendWorkspaceInvocation) async throws -> BackendWorkspaceResult {
            invocations.append(invocation)
            return .success("workspace result")
        }
    }

    @MainActor
    func backend(
        settings: [String: ManifestJSONValue] = ["command": .string("opencode")],
        secrets: [String: ManifestJSONValue] = [:],
        timelines: [NodeManifest.Timeline] = [],
        ascendantID: UUID = UUID(),
        permission: any AscendantBackendPermissionService = AscendantBackendServices.empty.permission,
        workspace: (any AscendantBackendWorkspaceService)? = nil,
        optionalCapabilities: [any AscendantBackendOptionalCapability] = [],
        protocolTimeoutSeconds: TimeInterval = 30,
        promptTimeoutSeconds: TimeInterval = 60 * 60,
        cancellationSettleSeconds: TimeInterval = ACPAscendantBackend.defaultCancellationSettleSeconds
    ) throws -> ACPAscendantBackend {
        let ascendant = NodeManifest.Ascendant(
            id: ascendantID,
            name: "External agent",
            defaultTimelineID: timelines.first?.id ?? UUID(),
            backend: .init(kind: ACPAscendantBackend.kind, settings: settings, secrets: secrets)
        )
        return try ACPAscendantBackend(
            ascendant: ascendant,
            configuration: ascendant.backend,
            services: AscendantBackendServices(
                workspace: workspace,
                permission: permission,
                optionalCapabilities: optionalCapabilities
            ),
            timelines: timelines,
            protocolTimeoutSeconds: protocolTimeoutSeconds,
            promptTimeoutSeconds: promptTimeoutSeconds,
            cancellationSettleSeconds: cancellationSettleSeconds
        )
    }

    @Test("configuration maps command, JSON args/env, cwd, and display name to a launch spec")
    @MainActor
    func configurationBuildsLaunchSpec() throws {
        let backend = try backend(settings: [
            "command": .string("opencode"),
            "args": .string("[\"acp\",\"--verbose\"]"),
            "cwd": .string("/workspace/project"),
            "env": .string("{\"MODE\":\"safe\",\"TOKEN_HINT\":\"not-secret\"}"),
            "displayName": .string("OpenCode"),
        ])

        #expect(backend.launchSpec.command == "opencode")
        #expect(backend.launchSpec.arguments == ["acp", "--verbose"])
        #expect(backend.launchSpec.workingDirectory == "/workspace/project")
        #expect(backend.launchSpec.environment == ["MODE": "safe", "TOKEN_HINT": "not-secret"])
        #expect(backend.launchSpec.displayName == "OpenCode")
    }

    @Test("ACP initialize retains unknown capability fields verbatim")
    func initializeCapabilitiesPreserveUnknownFields() throws {
        let source = #"{"protocolVersion":2,"info":{"name":"future-agent","version":"1"},"capabilities":{"session":{"mcp":{"http":{},"futureTransport":{"mode":"safe"}},"futureSession":{"enabled":true}},"futureCapability":{"values":[1,"two",true]}}}"#
        let response = try JSONDecoder().decode(ACPInitializeResponse.self, from: Data(source.utf8))
        let originalValue = try JSONDecoder().decode(ACPValue.self, from: Data(source.utf8))

        #expect(response.rawCapabilities == originalValue["capabilities"]?.objectValue)
    }

    @Test("Runtime refuses an ACP initialize response that negotiates another version")
    @MainActor
    func initializeRejectsNonV2ProtocolVersion() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let backend = try backend(
            settings: fixtureSettings(
                stateHome: stateHome.url,
                initializeProtocolVersion: ACPv2Protocol.protocolVersion - 1
            ),
            timelines: [.init(id: timelineID, title: "Wrong protocol version")]
        )

        do {
            _ = try await backend.operatedTimelines()
            Issue.record("The ACP Runtime with a mismatched protocol version was accepted.")
        } catch let AscendantBackendError.lifecycleUnusable(failure) {
            #expect(failure.code == "acpProtocolVersionMismatch")
            #expect(failure.message.contains(String(ACPv2Protocol.protocolVersion)))
        }
        await backend.shutdown()
    }

    @Test("Runtime identity excludes environment values but includes configured names")
    @MainActor
    func launchFingerprintUsesEnvironmentNamesOnly() throws {
        let first = try backend(settings: [
            "command": .string("/usr/bin/node"),
            "args": .string("[\"agent.mjs\"]"),
            "env.API_TOKEN": .string("first-secret"),
        ])
        let sameConfiguration = try backend(settings: [
            "command": .string("/usr/bin/node"),
            "args": .string("[\"agent.mjs\"]"),
            "env.API_TOKEN": .string("second-secret"),
        ])
        let differentEnvironmentNames = try backend(settings: [
            "command": .string("/usr/bin/node"),
            "args": .string("[\"agent.mjs\"]"),
            "env.OTHER_TOKEN": .string("first-secret"),
        ])
        let differentCommand = try backend(settings: [
            "command": .string("/usr/bin/python3"),
            "args": .string("[\"agent.mjs\"]"),
            "env.API_TOKEN": .string("first-secret"),
        ])
        let differentArguments = try backend(settings: [
            "command": .string("/usr/bin/node"),
            "args": .string("[\"agent.mjs\",\"--alternate\"]"),
            "env.API_TOKEN": .string("first-secret"),
        ])

        #expect(first.launchSpec.launchFingerprint == sameConfiguration.launchSpec.launchFingerprint)
        #expect(first.launchSpec.launchFingerprint != differentEnvironmentNames.launchSpec.launchFingerprint)
        #expect(first.launchSpec.launchFingerprint != differentCommand.launchSpec.launchFingerprint)
        #expect(first.launchSpec.launchFingerprint != differentArguments.launchSpec.launchFingerprint)
        #expect(!first.launchSpec.launchFingerprint.contains("first-secret"))
        #expect(!first.launchSpec.launchFingerprint.contains("API_TOKEN"))
    }

    @Test("Runtime instance snapshot reports initialized metadata and raw capabilities")
    @MainActor
    func runtimeInstanceSnapshotReportsInitializeMetadata() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let timelineID = UUID()
        let backend = try backend(
            settings: fixtureSettings(
                stateHome: stateHome.url,
                initializeExtraCapabilities: #"{"futureCapability":{"values":[1,"two"]},"session":{"futureSession":{"enabled":true}}}"#
            ),
            timelines: [.init(id: timelineID, title: "Runtime discovery")]
        )

        _ = try await backend.operatedTimelines()

        let instance = try #require(backend.runtimeInstanceObject)
        #expect(instance.runtimeInstanceID == backend.identity.id)
        #expect(instance.runtimeKind == "local-command")
        #expect(instance.runtimeVersion == "1")
        #expect(instance.launchFingerprint == backend.launchSpec.launchFingerprint)
        #expect(instance.rawCapabilities["futureCapability"] == .dictionary(["values": .array([.integer(1), .string("two")])]))
        guard case let .dictionary(session)? = instance.rawCapabilities["session"] else {
            Issue.record("The Runtime's session capabilities must reach the advertisement.")
            return
        }
        #expect(session["futureSession"] == .dictionary(["enabled": .boolean(true)]))
        let serialized = try JSONEncoder().encode(instance)
        let decoded = try JSONDecoder().decode(GnosticRuntimeInstanceObject.self, from: serialized)
        #expect(decoded.launchFingerprint == instance.launchFingerprint)
        #expect(decoded.rawCapabilities == instance.rawCapabilities)
        await backend.shutdown()
    }

    @Test("plain and secret per-variable values map to the launch environment")
    @MainActor
    func perVariableEnvironmentValuesAreCombined() throws {
        let backend = try backend(
            settings: [
                "command": .string("opencode"),
                "args": .string("[\"line 1\",\"private-token\"]"),
                "env": .string("{\"MODE\":\"1\"}"),
                "env.REGION": .string("test-west"),
            ],
            secrets: ["env-secret.API_TOKEN": .string("private-token")]
        )

        #expect(backend.launchSpec.environment == [
            "MODE": "1",
            "REGION": "test-west",
            "API_TOKEN": "private-token",
        ])
        #expect(backend.launchSpec.description.contains("API_TOKEN"))
        #expect(backend.launchSpec.description.contains("line 1"))
        #expect(!backend.launchSpec.description.contains("private-token"))
        #expect(!backend.launchSpec.debugDescription.contains("private-token"))
    }

    @Test("launch summaries redact original values before escaping arguments")
    @MainActor
    func launchSummaryRedactsEscapedSecrets() throws {
        let secret = #"fixture"token\suffix"#
        let args = try JSONEncoder().encode(["line 1", secret])
        let backend = try backend(
            settings: [
                "command": .string("opencode"),
                "args": .string(String(decoding: args, as: UTF8.self)),
                "displayName": .string(secret),
            ],
            secrets: ["env-secret.API_TOKEN": .string(secret)]
        )
        let summary = backend.launchSpec.description
        #expect(!summary.contains(String(reflecting: secret)))
        #expect(summary.contains("line 1"))
        #expect(summary.contains("[REDACTED]"))
    }

    @Test("agent receives configured environment only, not unrelated parent credentials")
    @MainActor
    func processEnvironmentIsAllowlisted() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let key = "GNOSTIC_ACP_PARENT_ONLY_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        let secret = "parent-secret-\(UUID().uuidString)"
        guard setenv(key, secret, 1) == 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { _ = unsetenv(key) }

        let backend = try backend(
            settings: fixtureSettings(stateHome: stateHome.url, requiredAbsentEnvironmentKey: key),
            timelines: [.init(id: UUID(), title: "Allowlist")]
        )
        _ = try await backend.operatedTimelines()
        await backend.shutdown()
    }

    @Test("process spawn failure is lifecycle unusable and does not expose configured secrets")
    @MainActor
    func spawnFailureIsLifecycleUnusableAndRedacted() async throws {
        let stateHome = try makeTemporaryStateHome()
        defer { stateHome.cleanup() }
        let secret = "spawn-secret-\(UUID().uuidString)"
        let timelineID = UUID()
        let backend = try backend(
            settings: ["command": .string("/missing/acp-agent-\(UUID().uuidString)")],
            secrets: ["env-secret.API_TOKEN": .string(secret)],
            timelines: [.init(id: timelineID, title: "Missing agent")]
        )

        do {
            _ = try await backend.runTurn(.init(timelineID: timelineID, message: "hello"), updates: RecordingUpdateSink())
            Issue.record("Expected the missing ACP agent process to fail.")
        } catch let AscendantBackendError.lifecycleUnusable(failure) {
            #expect(!failure.message.contains(secret))
            #expect(!String(describing: failure).contains(secret))
        }
        await backend.shutdown()
    }

    @Test("invalid per-variable names and conflicting values are rejected without exposing secrets")
    @MainActor
    func invalidDynamicEnvironmentConfigurationIsRejected() {
        #expect(throws: (any Error).self) {
            try backend(settings: [
                "command": .string("opencode"),
                "env.bad-name": .string("invalid"),
            ])
        }
        #expect(throws: (any Error).self) {
            try backend(
                settings: ["command": .string("opencode"), "env.API_TOKEN": .string("plain")],
                secrets: ["env-secret.API_TOKEN": .string("private-token")]
            )
        }
        do {
            _ = try backend(secrets: ["unrelated.API_TOKEN": .string("diagnostic-secret")])
            Issue.record("An unrelated secret key unexpectedly passed ACP configuration validation.")
        } catch {
            #expect(!String(describing: error).contains("diagnostic-secret"))
        }
    }

    @Test("malformed argument and environment JSON is rejected")
    @MainActor
    func malformedJSONIsRejected() {
        #expect(throws: (any Error).self) {
            try backend(settings: ["command": .string("opencode"), "args": .string("{not-an-array}")])
        }
        #expect(throws: (any Error).self) {
            try backend(settings: ["command": .string("opencode"), "env": .string("[\"not\",\"an object\"]")])
        }
        #expect(throws: (any Error).self) {
            try backend(settings: ["command": .string("opencode"), "env": .string("{\"COUNT\":3}")])
        }
        #expect(throws: (any Error).self) {
            try backend(settings: ["command": .string("opencode"), "env": .string("{\"bad-name\":\"value\"}")])
        }
        #expect(throws: (any Error).self) {
            try backend(settings: ["command": .string("opencode"), "env": .string("{\"BAD=NAME\":\"value\"}")])
        }
    }

    @Test("configuration requires a command and rejects undeclared or secret values")
    @MainActor
    func requiredAndUnknownConfigurationIsRejected() {
        #expect(throws: (any Error).self) { try backend(settings: [:]) }
        #expect(throws: (any Error).self) {
            try backend(settings: ["command": .string("opencode"), "apiKey": .string("secret")])
        }
        #expect(throws: (any Error).self) {
            try backend(secrets: ["env.API_KEY": .string("secret")])
        }
    }

    @Test("configuration validation names an unusable setting without printing secret values")
    @MainActor
    func validateConfigurationFailsFastAndRedactsSecrets() throws {
        let secret = "validation-secret-\(UUID().uuidString)"
        let cwdBackend = try backend(
            settings: ["command": .string("/missing/acp-command"), "cwd": .string("/missing/acp-working-directory")],
            secrets: ["env-secret.API_TOKEN": .string(secret)]
        )

        do {
            try cwdBackend.validateConfiguration()
            Issue.record("Expected configuration validation to reject the missing cwd.")
        } catch let AscendantBackendError.invalidConfiguration(message) {
            #expect(message.contains("cwd"))
            #expect(!message.contains(secret))
        }

        let invalidCommand = try backend(settings: ["command": .string("/missing/acp-command")])
        do {
            try invalidCommand.validateConfiguration()
            Issue.record("Expected configuration validation to reject the missing executable.")
        } catch let AscendantBackendError.invalidConfiguration(message) {
            #expect(message.contains("command"))
        }
    }

    @Test("stderr secret redaction spans separate pipe reads")
    func stderrRedactionHandlesReadBoundaries() {
        let redactor = ACPStderrRedactor(secrets: ["private-token"])
        let first = redactor.consume(Data("agent says private-".utf8))
        let second = redactor.consume(Data("token and private-token again\n".utf8), finishing: true)
        let result = String(decoding: first + second, as: UTF8.self)
        #expect(result == "agent says [REDACTED] and [REDACTED] again\n")
        #expect(!result.contains("private-token"))

        let straddlingRedactor = ACPStderrRedactor(secrets: ["SECRET"])
        let prefix = straddlingRedactor.consume(Data("SECRET".utf8))
        let remainder = straddlingRedactor.consume(Data(), finishing: true)
        let straddlingResult = String(decoding: prefix + remainder, as: UTF8.self)
        #expect(straddlingResult == "[REDACTED]")
        #expect(!straddlingResult.contains("S"))
    }

    @Test("stderr redaction handles a secret ending in its own prefix and split UTF-8")
    func stderrRedactionHandlesRepeatedPrefixesAndUTF8() {
        let redactor = ACPStderrRedactor(secrets: ["aba", "é", "~", ""])
        let first = redactor.consume(Data("aba: ".utf8))
        let second = redactor.consume(Data("~".utf8) + Data([0xc3]))
        let third = redactor.consume(Data([0xa9]) + Data(" line 1\n".utf8), finishing: true)
        #expect(String(decoding: first + second + third, as: UTF8.self) == "[REDACTED]: [REDACTED][REDACTED] line 1\n")
    }

    @MainActor
    func fixtureBackend(
        timelines: [NodeManifest.Timeline],
        ascendantID: UUID = UUID(),
        stateHome: URL
    ) throws -> ACPAscendantBackend {
        try backend(settings: fixtureSettings(stateHome: stateHome), timelines: timelines, ascendantID: ascendantID)
    }

    func fixtureSettings(
        stateHome: URL,
        supportsList: Bool = true,
        reuseID: Bool = false,
        mcpGateway: Bool = false,
        paginatedListMode: String? = nil,
        listExitAfter: Int? = nil,
        listRequestFile: URL? = nil,
        failClose: Bool = false,
        permissionPrompt: Bool = false,
        permissionOutcome: String = "selected:allow-once",
        permissionResultFile: URL? = nil,
        unsupportedPermissionOptions: Bool = false,
        claudePermissionOptions: Bool = false,
        requiredAbsentEnvironmentKey: String? = nil,
        crashOnPrompt: Bool = false,
        descendantPIDFile: URL? = nil,
        processExitFile: URL? = nil,
        exitAfterPromptMilliseconds: Int? = nil,
        crashOnceMarker: URL? = nil,
        processPIDFile: URL? = nil,
        startCountFile: URL? = nil,
        initializeDelayMilliseconds: Int? = nil,
        promptDelayMilliseconds: Int? = nil,
        promptProgressDurationMilliseconds: Int? = nil,
        promptProgressIntervalMilliseconds: Int? = nil,
        promptStartedFile: URL? = nil,
        cancellationFile: URL? = nil,
        wireLogFile: URL? = nil,
        promptRequestFile: URL? = nil,
        initializeProtocolVersion: Int? = nil,
        initializeExtraCapabilities: String? = nil,
        rawFramesFile: URL? = nil,
        adjacentRawFrame: String? = nil,
        adjacentRawFrameCount: Int = 1
    ) throws -> [String: ManifestJSONValue] {
        let fixturePath = ProcessInfo.processInfo.environment["GNOSTIC_ACP_AGENT_FIXTURE"]
            ?? URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("Fixtures/ACPAgent/agent.mjs")
                .path
        let statePath = stateHome.appendingPathComponent("agent-sessions.json").path
        var fixtureEnvironment = ["GNOSTIC_ACP_FIXTURE_STATE": statePath]
        if reuseID { fixtureEnvironment["GNOSTIC_ACP_FIXTURE_REUSE_ID"] = "1" }
        if mcpGateway { fixtureEnvironment["GNOSTIC_ACP_FIXTURE_MCP"] = "1" }
        if !supportsList { fixtureEnvironment["GNOSTIC_ACP_FIXTURE_NO_LIST"] = "1" }
        if let paginatedListMode { fixtureEnvironment["GNOSTIC_ACP_FIXTURE_PAGINATED_LIST"] = paginatedListMode }
        if let listExitAfter { fixtureEnvironment["GNOSTIC_ACP_FIXTURE_LIST_EXIT_AFTER"] = String(listExitAfter) }
        if let listRequestFile { fixtureEnvironment["GNOSTIC_ACP_FIXTURE_LIST_REQUEST_FILE"] = listRequestFile.path }
        if failClose { fixtureEnvironment["GNOSTIC_ACP_FIXTURE_CLOSE_ERROR"] = "1" }
        if permissionPrompt {
            fixtureEnvironment["GNOSTIC_ACP_FIXTURE_PERMISSION"] = "1"
            fixtureEnvironment["GNOSTIC_ACP_FIXTURE_PERMISSION_OUTCOME"] = permissionOutcome
        }
        if let permissionResultFile { fixtureEnvironment["GNOSTIC_ACP_FIXTURE_PERMISSION_RESULT_FILE"] = permissionResultFile.path }
        if unsupportedPermissionOptions { fixtureEnvironment["GNOSTIC_ACP_FIXTURE_PERMISSION_UNSUPPORTED"] = "1" }
        if claudePermissionOptions { fixtureEnvironment["GNOSTIC_ACP_FIXTURE_PERMISSION_CLAUDE"] = "1" }
        if let requiredAbsentEnvironmentKey {
            fixtureEnvironment["GNOSTIC_ACP_FIXTURE_PARENT_ONLY_KEY"] = requiredAbsentEnvironmentKey
        }
        if crashOnPrompt { fixtureEnvironment["GNOSTIC_ACP_FIXTURE_CRASH_ON_PROMPT"] = "1" }
        if let descendantPIDFile { fixtureEnvironment["GNOSTIC_ACP_FIXTURE_CHILD_PID_FILE"] = descendantPIDFile.path }
        if let processExitFile { fixtureEnvironment["GNOSTIC_ACP_FIXTURE_PROCESS_EXIT_FILE"] = processExitFile.path }
        if let exitAfterPromptMilliseconds {
            fixtureEnvironment["GNOSTIC_ACP_FIXTURE_EXIT_AFTER_PROMPT_MS"] = String(exitAfterPromptMilliseconds)
        }
        if let crashOnceMarker { fixtureEnvironment["GNOSTIC_ACP_FIXTURE_CRASH_ONCE_FILE"] = crashOnceMarker.path }
        if let processPIDFile { fixtureEnvironment["GNOSTIC_ACP_FIXTURE_PROCESS_PID_FILE"] = processPIDFile.path }
        if let startCountFile { fixtureEnvironment["GNOSTIC_ACP_FIXTURE_START_COUNT_FILE"] = startCountFile.path }
        if let initializeDelayMilliseconds {
            fixtureEnvironment["GNOSTIC_ACP_FIXTURE_INITIALIZE_DELAY_MS"] = String(initializeDelayMilliseconds)
        }
        if let initializeProtocolVersion {
            fixtureEnvironment["GNOSTIC_ACP_FIXTURE_PROTOCOL_VERSION"] = String(initializeProtocolVersion)
        }
        if let initializeExtraCapabilities {
            fixtureEnvironment["GNOSTIC_ACP_FIXTURE_EXTRA_CAPABILITIES"] = initializeExtraCapabilities
        }
        if let promptDelayMilliseconds {
            fixtureEnvironment["GNOSTIC_ACP_FIXTURE_PROMPT_DELAY_MS"] = String(promptDelayMilliseconds)
        }
        if let promptProgressDurationMilliseconds {
            fixtureEnvironment["GNOSTIC_ACP_FIXTURE_PROMPT_PROGRESS_DURATION_MS"] = String(promptProgressDurationMilliseconds)
        }
        if let promptProgressIntervalMilliseconds {
            fixtureEnvironment["GNOSTIC_ACP_FIXTURE_PROMPT_PROGRESS_INTERVAL_MS"] = String(promptProgressIntervalMilliseconds)
        }
        if let promptStartedFile {
            fixtureEnvironment["GNOSTIC_ACP_FIXTURE_PROMPT_STARTED_FILE"] = promptStartedFile.path
        }
        if let cancellationFile {
            fixtureEnvironment["GNOSTIC_ACP_FIXTURE_CANCEL_FILE"] = cancellationFile.path
        }
        if let wireLogFile {
            fixtureEnvironment["GNOSTIC_ACP_FIXTURE_WIRE_LOG_FILE"] = wireLogFile.path
        }
        if let promptRequestFile {
            fixtureEnvironment["GNOSTIC_ACP_FIXTURE_PROMPT_REQUEST_FILE"] = promptRequestFile.path
        }
        if let rawFramesFile {
            fixtureEnvironment["GNOSTIC_ACP_FIXTURE_RAW_FRAMES_FILE"] = rawFramesFile.path
        }
        if let adjacentRawFrame {
            fixtureEnvironment["GNOSTIC_ACP_FIXTURE_ADJACENT_RAW_FRAME"] = adjacentRawFrame
            fixtureEnvironment["GNOSTIC_ACP_FIXTURE_ADJACENT_RAW_FRAME_COUNT"] = String(adjacentRawFrameCount)
        }
        let encodedEnvironment = try JSONEncoder().encode(fixtureEnvironment)
        return [
            "command": .string("node"),
            "args": .string(try #require(String(data: JSONEncoder().encode([fixturePath]), encoding: .utf8))),
            "env": .string(try #require(String(data: encodedEnvironment, encoding: .utf8))),
        ]
    }

    func makeTemporaryStateHome() throws -> TemporaryStateHome {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("gnostic-acp-test-state-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let originalValue = getenv("GNOSTIC_STATE_HOME").map { String(cString: $0) }
        guard setenv("GNOSTIC_STATE_HOME", url.path, 1) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
        return TemporaryStateHome(url: url, previousValue: originalValue)
    }

    struct TemporaryStateHome {
        let url: URL
        let previousValue: String?

        func cleanup() {
            if let previousValue {
                _ = setenv("GNOSTIC_STATE_HOME", previousValue, 1)
            } else {
                _ = unsetenv("GNOSTIC_STATE_HOME")
            }
            try? FileManager.default.removeItem(at: url)
        }
    }

    actor RecordingUpdateSink: AscendantBackendUpdateSink {
        private(set) var updates: [AscendantBackendUpdate] = []
        private(set) var boundMessageIDs: [String] = []

        func append(_ update: AscendantBackendUpdate) async throws {
            updates.append(update)
        }

        func bindMessage(_ messageID: String) async {
            boundMessageIDs.append(messageID)
        }

        /// Waits until the backend forwarded an update.
        func waitForUpdate() async throws {
            for _ in 0..<500 where updates.isEmpty {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(!updates.isEmpty, "The Runtime sent no update.")
        }

        /// Waits until the Runtime's success response for the prompt reached
        /// the backend, which records insertion before it binds the message.
        func waitForInsertion() async throws {
            for _ in 0..<500 where boundMessageIDs.isEmpty {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(!boundMessageIDs.isEmpty, "The prompt was not inserted.")
        }
    }
}
