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
        let atlas = try #require(try store.loadManifest().ascendants.first { $0.name == "Atlas" })
        try await run(["config", names.command, "update", atlas.id.uuidString, "--name", "Atlas II"], store)
        #expect(try store.loadManifest().ascendants.first { $0.id == atlas.id }?.name == "Atlas II")

        func notes() throws -> NodeManifest.Timeline {
            try #require(try store.loadManifest().timelines.first { $0.title == "Notes" })
        }
        try await run(["config", "timeline", "add", "Notes", names.option, atlas.id.uuidString], store)
        #expect(try notes().operatingAscendantID == atlas.id)
        try await run(["config", "timeline", "update", notes().id.uuidString, names.clearOption], store)
        #expect(try notes().operatingAscendantID == nil)
        try await run(["config", "timeline", "update", notes().id.uuidString, names.option, atlas.id.uuidString], store)
        #expect(try notes().operatingAscendantID == atlas.id)

        try await run(["config", names.command, "remove", atlas.id.uuidString], store)
        #expect(try !store.loadManifest().ascendants.contains { $0.id == atlas.id })
        #expect(try notes().operatingAscendantID == nil)
    }

    @Test("the new and the old name inspect a Runtime instance with the same options", arguments: names)
    func inspectCommand(_ names: Names) throws {
        let id = UUID().uuidString
        let parsed = try GnosticCLI.parseAsRoot(["inspect", names.command, id, "--provider", "node", "--host", "broker", "--format", "json"])
        let command = try #require(parsed as? InspectCommand.RuntimeInstance ?? (parsed as? InspectCommand.AscendantAlias)?.command)
        #expect(command.uuid == id)
        #expect(command.provider == "node")
        #expect(command.connection.host == "broker")
        #expect(try command.formatOptions.resolved() == .json)
        #expect(InspectCommand.List.canonicalType(for: names.command) == GnosticObjectType.runtimeInstance)
    }

    @Test("two options that disagree about the operator are refused", arguments: [
        ["--runtime-instance", "A", "--operating-ascendant", "B"],
        ["--runtime-instance", "A", "--clear-operating-ascendant"],
        ["--operating-ascendant", "A", "--clear-runtime-instance"],
    ])
    func conflictingOptions(_ options: [String]) async throws {
        let folder = try TemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder.url) }
        let store = CLIConfigurationStore(baseDirectory: folder.url, environment: [:])
        await #expect(throws: ValidationError.self) {
            try await run(["config", "timeline", "update", UUID().uuidString] + options, store)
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
