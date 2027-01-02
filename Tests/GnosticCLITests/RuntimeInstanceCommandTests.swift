// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import ArgumentParser
import Foundation
import GnosticCore
import Testing

@testable import GnosticCLI

/// The Runtime instance commands of #844. 0.7.0 removed the old command names (#1048).
@Suite("Runtime instance commands")
struct RuntimeInstanceCommandTests {
    private func run(_ arguments: [String], _ store: CLIConfigurationStore) async throws {
        var command = try GnosticCLI.parseAsRoot(arguments + ["--config", store.path().path])
        if var asynchronous = command as? any AsyncParsableCommand {
            try await asynchronous.run()
        } else {
            try command.run()
        }
    }

    @Test("the commands manage Runtime instances and Timelines")
    func configCommands() async throws {
        let folder = try TemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder.url) }
        let store = CLIConfigurationStore(baseDirectory: folder.url, environment: [:])
        try ConfigCommandLogic.initialize(store: store, writeOutput: { _ in })

        try await run(["config", "runtime-instance", "add", "Atlas"], store)
        let atlas = try #require(try store.loadManifest().runtimeInstances.first { $0.name == "Atlas" })
        try await run(["config", "runtime-instance", "update", atlas.id.uuidString, "--name", "Atlas II"], store)
        #expect(try store.loadManifest().runtimeInstances.first { $0.id == atlas.id }?.name == "Atlas II")

        func notes() throws -> NodeManifest.Timeline {
            try #require(try store.loadManifest().timelines.first { $0.title == "Notes" })
        }
        try await run(["config", "timeline", "add", "Notes", "--runtime-instance", atlas.id.uuidString], store)
        #expect(try notes().runtimeInstanceID == atlas.id)
        try await run(["config", "timeline", "update", notes().id.uuidString, "--clear-runtime-instance"], store)
        #expect(try notes().runtimeInstanceID == nil)
        try await run(["config", "timeline", "update", notes().id.uuidString, "--runtime-instance", atlas.id.uuidString], store)
        #expect(try notes().runtimeInstanceID == atlas.id)

        try await run(["config", "runtime-instance", "remove", atlas.id.uuidString], store)
        #expect(try !store.loadManifest().runtimeInstances.contains { $0.id == atlas.id })
        #expect(try notes().runtimeInstanceID == nil)
    }

    @Test("inspect runtime-instance takes the connection, provider and format options")
    func inspectCommand() throws {
        let id = UUID().uuidString
        let parsed = try GnosticCLI.parseAsRoot(["inspect", "runtime-instance", id, "--provider", "node", "--host", "broker", "--format", "json"])
        let inspection = try #require((parsed as? InspectCommand.RuntimeInstance)?.inspection)
        #expect(inspection.uuid == id)
        #expect(inspection.provider == "node")
        #expect(inspection.connection.broker.host == "broker")
        #expect(try inspection.formatOptions.resolved() == .json)
        #expect(InspectCommand.List.canonicalType(for: "runtime-instance") == GnosticObjectType.runtimeInstance)
    }

    @Test("inspect list refuses the removed type before discovery", arguments: ["ascendant", "Ascendant", "ASCENDANT"])
    func removedTypeIsRefused(_ type: String) {
        do {
            _ = try GnosticCLI.parseAsRoot(["inspect", "list", "--type", type])
            Issue.record("--type \(type) is still accepted.")
        } catch {
            #expect(GnosticCLI.exitCode(for: error) == .validationFailure)
            let message = GnosticCLI.fullMessage(for: error, columns: 400)
            #expect(message.contains("--type runtime-instance"), "\(message)")
        }
    }

    @Test("inspect list takes every other type", arguments: [
        "runtime-instance", "runtimeinstance", "timeline", "workspace", "me.atkn.gnostic.Other",
    ])
    func otherTypesAreAccepted(_ type: String) throws {
        let parsed = try GnosticCLI.parseAsRoot(["inspect", "list", "--type", type])
        #expect((parsed as? InspectCommand.List)?.type == type)
    }

    @Test("removed commands and options are unknown", arguments: [
        ["config", "ascendant", "add", "Atlas"],
        ["inspect", "ascendant", "11111111-1111-4111-8111-111111111111"],
        ["config", "timeline", "add", "Notes", "--operating-ascendant", "A"],
        ["config", "timeline", "update", "A", "--operating-ascendant", "B"],
        ["config", "timeline", "update", "A", "--clear-operating-ascendant"],
        ["config", "migrate"],
        ["acp", "profiles"],
        ["acp", "--json"],
        ["acp", "--refresh"],
    ])
    func removedCommandsAreUnknown(_ arguments: [String]) {
        do {
            let command = try GnosticCLI.parseAsRoot(arguments)
            Issue.record("\(arguments) still parses as \(type(of: command)).")
        } catch {
            #expect(GnosticCLI.exitCode(for: error) == .validationFailure, "\(GnosticCLI.fullMessage(for: error))")
        }
    }

    @Test("a dry run leaves the manifest unchanged")
    func dryRun() async throws {
        let folder = try TemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder.url) }
        let store = CLIConfigurationStore(baseDirectory: folder.url, environment: [:])
        try ConfigCommandLogic.initialize(store: store, writeOutput: { _ in })
        let before = try Data(contentsOf: store.path())
        try await run(["config", "runtime-instance", "add", "Atlas", "--dry-run"], store)
        #expect(try Data(contentsOf: store.path()) == before)
    }

    @Test("help and errors show the usage of the command that was given")
    func usage() throws {
        for path in [["inspect", "runtime-instance"], ["config", "runtime-instance", "add"]] {
            for flag in ["--help", "--bogus"] {
                do {
                    // `--help` parses to a command that throws the help text when it runs.
                    var parsed = try GnosticCLI.parseAsRoot(path + [UUID().uuidString, flag])
                    try #require(flag == "--help" && !(parsed is any AsyncParsableCommand), "\(path) \(flag) was accepted.")
                    try parsed.run()
                    Issue.record("\(path) \(flag) printed no help.")
                } catch {
                    let message = GnosticCLI.fullMessage(for: error, columns: 400)
                    #expect(message.contains("gnostic \(path.joined(separator: " ")) "), "\(message)")
                }
            }
        }
    }

    @Test("two options that disagree about the operator are refused")
    func conflictingOptions() async throws {
        let folder = try TemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder.url) }
        let store = CLIConfigurationStore(baseDirectory: folder.url, environment: [:])
        await #expect(throws: ValidationError.self) {
            try await run(["config", "timeline", "update", UUID().uuidString, "--runtime-instance", "A", "--clear-runtime-instance"], store)
        }
    }

    @Test("command output, validation and doctor name Runtime instances")
    func outputNames() throws {
        let folder = try TemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder.url) }
        let store = CLIConfigurationStore(baseDirectory: folder.url, environment: [:])
        var output = ""
        try ConfigCommandLogic.initialize(store: store) { output += $0 + "\n" }
        try ConfigCommandLogic.addRuntimeInstance(name: "Atlas", description: "", store: store) { output += $0 + "\n" }
        try ConfigCommandLogic.show(store: store) { output += $0 + "\n" }
        var manifest = try store.loadManifest()
        let first = manifest.runtimeInstances[0]
        let id = first.id.uuidString.lowercased()
        #expect(output.contains("\nruntime-instance: \(id)\n"))
        #expect(output.contains("Added runtime-instance: "))
        #expect(output.contains("\nruntime-instance \(id) = "))
        #expect(!output.lowercased().contains("ascendant"))

        let findings = DoctorLogic.run(store: store).findings
        #expect(findings.contains { $0.path?.hasPrefix("runtimeInstances[\(id)].backend") == true })
        #expect(!findings.contains { "\($0)".lowercased().contains("ascendant") })

        let timeline = try #require(manifest.timelines.firstIndex { $0.id == first.defaultTimelineID })
        manifest.timelines[timeline].runtimeInstanceID = nil
        try JSONEncoder().encode(manifest).write(to: store.path())
        let issue = try #require(ConfigConsoleLogic.validationReport(store: store).issues.first)
        #expect(issue.path == "runtimeInstances[\(id)].defaultTimelineID")
        #expect(!"\(issue)".lowercased().contains("ascendant"))
    }

    @Test("Node failure codes and messages name Runtime instances")
    func nodeFailureCodes() {
        let id = UUID()
        let codes: [(NodeRuntimeError, String)] = [
            (.unsupportedRuntimeInstanceKind("other"), "unsupportedRuntimeInstanceKind"),
            (.noOperatingRuntimeInstance(id), "noOperatingRuntimeInstance"),
            (.unknownRuntimeInstance(id), "unknownRuntimeInstance"),
            (.noConfiguredRuntimeInstance, "noConfiguredRuntimeInstance"),
            (.ambiguousRuntimeInstance, "ambiguousRuntimeInstance"),
        ]
        for (error, code) in codes {
            #expect(error.reasonCode == code)
            #expect(!(error.publicMessage + (error.errorDescription ?? "")).contains("Ascendant"))
        }
    }

    @Test("no help text names Ascendant")
    func helpTextHasNoOldName() {
        var checked = 0
        func check(_ command: any ParsableCommand.Type) {
            checked += 1
            let help = GnosticCLI.helpMessage(for: command, columns: 400)
            #expect(!help.lowercased().contains("ascendant"), "\(command): \(help)")
            for subcommand in command.configuration.subcommands where subcommand.configuration.shouldDisplay {
                check(subcommand)
            }
        }
        check(GnosticCLI.self)
        #expect(checked > 30, "The walk must reach the nested commands; it reached \(checked).")
    }
}
