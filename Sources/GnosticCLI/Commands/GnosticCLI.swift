// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import ArgumentParser
import Foundation
import GnosticProtocol

/// The `gnostic` command-line tool.
///
/// The host connects to Runtime processes through ACP v2 over stdio.
@main
struct GnosticCLI: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "gnostic",
        abstract: "Inspect Axoloty objects, configure the broker and Runtime instances, and expose ACP.",
        version: GnosticRelease.version,
        subcommands: [ConfigCommand.self, InspectCommand.self, ServeCommand.self, ACPCommand.self, DoctorCommand.self, TurnLogCommand.self, AbandonSessionCommand.self]
    )
}
