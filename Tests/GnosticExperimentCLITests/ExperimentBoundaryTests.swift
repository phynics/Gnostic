// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import ArgumentParser
import Foundation
import Testing

@testable import GnosticExperimentCLI

@Suite("Experiment executable boundary")
struct ExperimentBoundaryTests {
    @Test("RLM scenario keeps its existing argument shape in the isolated executable", arguments: ["--runtime-instance", "--ascendant"])
    func rlmScenarioArguments(option: String) throws {
        let scenario = try ExperimentCommand.RLMScenario.parse([
            "--stage", "pilot",
            option, UUID().uuidString,
            "--config", "/tmp/node.json",
        ])
        #expect(scenario.stage == "pilot")
        #expect(scenario.configPath == "/tmp/node.json")
    }

    @Test("RLM scenario needs exactly one Runtime instance", arguments: [
        [], ["--runtime-instance", "A", "--ascendant", "B"],
    ])
    func rlmScenarioNeedsOneRuntimeInstance(options: [String]) {
        #expect(throws: (any Error).self) {
            try ExperimentCommand.RLMScenario.parse(["--stage", "pilot"] + options)
        }
    }

    @Test("no experiment help text names Ascendant")
    func helpTextHasNoOldName() {
        for command in [ExperimentCommand.self] + ExperimentCommand.configuration.subcommands as [any ParsableCommand.Type] {
            let help = GnosticExperimentCLI.helpMessage(for: command, columns: 400)
            #expect(!help.lowercased().contains("ascendant"), "\(command): \(help)")
        }
    }
}
