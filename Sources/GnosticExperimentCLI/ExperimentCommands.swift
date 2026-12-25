// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import ArgumentParser
import Foundation

/// Structured failures for the generic experiment commands.
enum ExperimentCommandError: Error, Equatable, CustomStringConvertible {
    case unknownScenario(module: String, scenario: String, known: [String])
    case regimeRequired(String)
    case invalidArguments(String)

    var description: String {
        switch self {
        case let .unknownScenario(module, scenario, known):
            "no runnable scenario '\(scenario)' for module '\(module)'. Known scenarios: \(known.isEmpty ? "none" : known.joined(separator: ", "))."
        case let .regimeRequired(scenario):
            "scenario '\(scenario)' needs --regime naming the Runtime instance whose provider and models it uses."
        case let .invalidArguments(reason):
            reason
        }
    }
}

/// `gnostic experiment` — opt-in evidence runs that are not part of a Node.
///
/// The host has no model loop, so no command here runs an experiment against a
/// provider. The commands check and rate recorded artifacts.
struct ExperimentCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "experiment",
        abstract: "Run opt-in evidence experiments.",
        subcommands: [Replay.self, RLMScenarioRating.self]
    )
}
