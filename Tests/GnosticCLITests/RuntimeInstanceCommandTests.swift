// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import ArgumentParser
import Foundation
import GnosticCore
import Testing

@testable import GnosticCLI

/// The Runtime instance commands of #844. The names from before 0.5.0 still work, but help does not show them.
@Suite("Runtime instance commands")
struct RuntimeInstanceCommandTests {
    struct Names: Sendable, CustomTestStringConvertible {
        let command: String, option: String, clearOption: String
        var testDescription: String { command }
    }

    static let names = [
        Names(command: "runtime-instance", option: "--runtime-instance", clearOption: "--clear-runtime-instance"),
        Names(command: "ascendant", option: "--operating-ascendant", clearOption: "--clear-operating-ascendant"),
    ]

    private func run(_ arguments: [String], _ store: CLIConfigurationStore) async throws {
        var command = try GnosticCLI.parseAsRoot(arguments + ["--config", store.path().path])
        if var asynchronous = command as? any AsyncParsableCommand {
            try await asynchronous.run()
        } else {
            try command.run()
        }
    }

    @Test("the new and the old names manage Runtime instances and Timelines", arguments: names)
    func configCommands(_ names: Names) async throws {
        let folder = try TemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder.url) }
        let store = CLIConfigurationStore(baseDirectory: folder.url, environment: [:])
        try ConfigCommandLogic.initialize(store: store, writeOutput: { _ in })

        try await run(["config", names.command, "add", "Atlas"], store)
        let atlas = try #require(try store.loadManifest().runtimeInstances.first { $0.name == "Atlas" })
        try await run(["config", names.command, "update", atlas.id.uuidString, "--name", "Atlas II"], store)
        #expect(try store.loadManifest().runtimeInstances.first { $0.id == atlas.id }?.name == "Atlas II")

        func notes() throws -> NodeManifest.Timeline {
            try #require(try store.loadManifest().timelines.first { $0.title == "Notes" })
        }
        try await run(["config", "timeline", "add", "Notes", names.option, atlas.id.uuidString], store)
        #expect(try notes().runtimeInstanceID == atlas.id)
        try await run(["config", "timeline", "update", notes().id.uuidString, names.clearOption], store)
        #expect(try notes().runtimeInstanceID == nil)
        try await run(["config", "timeline", "update", notes().id.uuidString, names.option, atlas.id.uuidString], store)
        #expect(try notes().runtimeInstanceID == atlas.id)

        try await run(["config", names.command, "remove", atlas.id.uuidString], store)
        #expect(try !store.loadManifest().runtimeInstances.contains { $0.id == atlas.id })
        #expect(try notes().runtimeInstanceID == nil)
    }

    @Test("the new and the old name inspect a Runtime instance with the same options", arguments: names)
    func inspectCommand(_ names: Names) throws {
        let id = UUID().uuidString
        let parsed = try GnosticCLI.parseAsRoot(["inspect", names.command, id, "--provider", "node", "--host", "broker", "--format", "json"])
        let inspection = try #require(
            (parsed as? InspectCommand.RuntimeInstance)?.inspection ?? (parsed as? InspectCommand.LegacyRuntimeInstanceAlias)?.inspection
        )
        #expect(inspection.uuid == id)
        #expect(inspection.provider == "node")
        #expect(inspection.connection.broker.host == "broker")
        #expect(try inspection.formatOptions.resolved() == .json)
        #expect(InspectCommand.List.canonicalType(for: names.command) == GnosticObjectType.runtimeInstance)
    }

    @Test("a dry run leaves the manifest unchanged", arguments: names)
    func dryRun(_ names: Names) async throws {
        let folder = try TemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder.url) }
        let store = CLIConfigurationStore(baseDirectory: folder.url, environment: [:])
        try ConfigCommandLogic.initialize(store: store, writeOutput: { _ in })
        let before = try Data(contentsOf: store.path())
        try await run(["config", names.command, "add", "Atlas", "--dry-run"], store)
        #expect(try Data(contentsOf: store.path()) == before)
    }

    @Test("help and errors show the usage of the command that was given", arguments: names)
    func usage(_ names: Names) throws {
        for path in [["inspect", names.command], ["config", names.command, "add"]] {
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

    @Test("two options that disagree about the operator are refused", arguments: [
        ["--runtime-instance", "A", "--operating-ascendant", "B"],
        ["--runtime-instance", "A", "--clear-operating-ascendant"],
        ["--operating-ascendant", "A", "--clear-runtime-instance"],
        ["--runtime-instance", "A", "--clear-runtime-instance"],
        ["--operating-ascendant", "A", "--clear-operating-ascendant"],
    ])
    func conflictingOptions(_ options: [String]) async throws {
        let folder = try TemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder.url) }
        let store = CLIConfigurationStore(baseDirectory: folder.url, environment: [:])
        await #expect(throws: ValidationError.self) {
            try await run(["config", "timeline", "update", UUID().uuidString] + options, store)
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
