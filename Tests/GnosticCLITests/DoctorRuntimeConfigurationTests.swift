// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticCore
import Testing

@testable import GnosticCLI

@Suite("Doctor Runtime configuration")
struct DoctorRuntimeConfigurationTests {
    @Test("missing ACP command and malformed args have actionable schema findings")
    func invalidACPCommandSettingsAreReported() throws {
        let folder = try TemporaryFolder()
        let store = CLIConfigurationStore(baseDirectory: folder.url, environment: [:])
        try ConfigCommandLogic.initialize(store: store, writeOutput: { _ in })

        let missingCommand = DoctorLogic.run(store: store, composition: .default)
        let commandFinding = try #require(missingCommand.findings.first { $0.path?.hasSuffix(".settings.command") == true })
        #expect(commandFinding.severity == .error)
        #expect(commandFinding.hint?.contains("config backend set") == true)

        try store.mutateManifest { manifest in
            manifest.runtimeInstances[0].backend.settings["command"] = .string("/path/to/runtime")
            manifest.runtimeInstances[0].backend.settings["args"] = .string("not-json")
        }
        let malformedArgs = DoctorLogic.run(store: store, composition: .default)
        let argsFinding = try #require(malformedArgs.findings.first { $0.path?.hasSuffix(".settings.args") == true })
        #expect(argsFinding.severity == .error)
        #expect(argsFinding.message.contains("JSON string array"))
        #expect(argsFinding.hint?.contains("config backend set") == true)
        #expect(argsFinding.hint?.contains("[]") == true)
    }

    @Test(
        "validate and doctor name a Project folder setting with which the Node does not start",
        arguments: [
            ("projectRoots", "/work"), ("projectRoots", #"["work"]"#), ("projectRoots", #"["/work/../etc"]"#),
            ("scratchRoot", "scratch"), ("scratchRoot", "/dev/null"), ("scratchRoot", "/dev/null/"),
        ]
    )
    func unusableProjectFolderSetting(key: String, value: String) throws {
        let folder = try TemporaryFolder()
        let store = CLIConfigurationStore(baseDirectory: folder.url, environment: [:])
        try ConfigCommandLogic.initialize(store: store, writeOutput: { _ in })
        try store.mutateManifest { manifest in
            manifest.runtimeInstances[0].backend.settings["command"] = .string("/path/to/acp-agent")
            manifest.runtimeInstances[0].backend.settings["projectRoots"] = .string(#"["/work"]"#)
            manifest.runtimeInstances[0].backend.settings["scratchRoot"] = .string(folder.url.path)
        }
        #expect(ConfigConsoleLogic.validationReport(store: store).valid)

        try store.mutateManifest { $0.runtimeInstances[0].backend.settings[key] = .string(value) }
        let validation = ConfigConsoleLogic.validationReport(store: store)
        #expect(!validation.valid)
        #expect(validation.issues.map(\.reasonCode) == ["invalidProjectFolderSetting"])
        #expect(validation.issues.first?.path.hasSuffix(".backend.settings.\(key)") == true)
        let doctor = DoctorLogic.run(store: store, composition: .default)
        #expect(!doctor.healthy)
        #expect(doctor.findings.contains { $0.severity == .error && $0.path?.hasSuffix(".settings.\(key)") == true })
    }

    @Test("the online probe reports a refused connection as unreachable")
    func refusedConnectionIsUnreachable() throws {
        // A bound socket that does not listen refuses connections, and no other
        // process can take its port meanwhile.
        #if canImport(Glibc)
        let descriptor = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        #endif
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, length) == 0 && getsockname(descriptor, $0, &length) == 0
            }
        }
        try #require(bound)
        let port = Int(UInt16(bigEndian: address.sin_port))
        #expect(!POSIXTCPProbe.connect(host: "127.0.0.1", port: port, timeout: 2))
        try #require(listen(descriptor, 1) == 0)
        #expect(POSIXTCPProbe.connect(host: "127.0.0.1", port: port, timeout: 2))
    }

    @Test("ACP command configuration does not require host provider or model settings")
    func acpRuntimeDoesNotRequireHostModelSettings() throws {
        let folder = try TemporaryFolder()
        let store = CLIConfigurationStore(baseDirectory: folder.url, environment: [:])
        try ConfigCommandLogic.initialize(store: store, writeOutput: { _ in })
        let runtimeInstanceID = try store.loadManifest().runtimeInstances[0].id
        try store.mutateManifest { manifest in
            manifest.runtimeInstances[0].backend.settings["command"] = .string("/path/to/acp-agent")
            manifest.runtimeInstances[0].backend.settings["args"] = .string("[]")
            manifest.runtimeInstances[0].backend.settings["extensions"] = .array([.string("rlm")])
        }

        let report = DoctorLogic.run(store: store, composition: .default)

        #expect(report.healthy)
        #expect(!report.findings.contains { $0.check == "provider" })
        #expect(!report.findings.contains { $0.check == "modelTier" })
        #expect(report.findings.contains {
            $0.check == "backendConfig" && $0.severity == .ok && $0.path?.hasSuffix(".settings.command") == true
        })
        #expect(try store.loadManifest().runtimeInstances[0].id == runtimeInstanceID)
    }
}
