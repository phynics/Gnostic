// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import ArgumentParser
import Foundation
import Testing

@testable import GnosticExperimentCLI

@Suite("Experiment executable boundary")
struct ExperimentBoundaryTests {
    @Test("the executable has only commands that can do their work")
    func commandsAreRunnable() {
        #expect(ExperimentCommand.configuration.subcommands.map { $0._commandName } == ["replay", "rlm-scenario-rating"])
    }

    @Test("no experiment help text names Ascendant")
    func helpTextHasNoOldName() {
        for command in [ExperimentCommand.self] + ExperimentCommand.configuration.subcommands as [any ParsableCommand.Type] {
            let help = GnosticExperimentCLI.helpMessage(for: command, columns: 400)
            #expect(!help.lowercased().contains("ascendant"), "\(command): \(help)")
        }
    }
}
