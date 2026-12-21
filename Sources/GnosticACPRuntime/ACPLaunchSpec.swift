// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import GnosticProtocol

/// Validated configuration values needed to describe an ACP agent process.
///
/// The launch specification is configuration data only; the backend owns the
/// process lifecycle described by this value.
public struct ACPLaunchSpec: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    /// The executable command used to start the agent.
    public let command: String
    /// Arguments passed to the command in order.
    public let arguments: [String]
    /// Optional current working directory for the process.
    public let workingDirectory: String?
    /// Explicitly allowlisted environment values, including configured secrets.
    /// Do not log or include this dictionary in diagnostics.
    public let environment: [String: String]
    /// Registered secret values from `env-secret.*`.
    let secretEnvironmentValues: [String]
    /// Optional display name for the external agent.
    public let displayName: String?
    /// Stable identity of the launch configuration, excluding environment
    /// values so configured secrets never enter identity or diagnostics.
    public let launchFingerprint: String

    /// A launch summary that lists environment keys and redacts registered secrets.
    public var description: String {
        // String descriptions escape characters in arrays and optionals.
        // Match the original values before formatting can change their bytes.
        let safeArguments = arguments.map(redactingSecrets(in:))
        let safeDirectory = workingDirectory.map(redactingSecrets(in:))
        let safeDisplayName = displayName.map(redactingSecrets(in:))
        let safeKeys = environment.keys.sorted().map(redactingSecrets(in:))
        return "ACPLaunchSpec(command: \(redactingSecrets(in: command)), arguments: \(safeArguments), workingDirectory: \(String(describing: safeDirectory)), environmentKeys: \(safeKeys), displayName: \(String(describing: safeDisplayName)))"
    }

    /// A debugging summary with the same redaction as `description`.
    public var debugDescription: String { description }

    init(
        command: String,
        arguments: [String],
        workingDirectory: String?,
        environment: [String: String],
        secretEnvironmentValues: [String],
        displayName: String?
    ) {
        self.command = command
        self.arguments = arguments
        self.workingDirectory = workingDirectory
        self.environment = environment
        self.secretEnvironmentValues = secretEnvironmentValues
        self.displayName = displayName
        launchFingerprint = Self.fingerprint(
            command: command,
            arguments: arguments,
            environmentNames: environment.keys.sorted()
        )
    }

    func redactingSecrets(in message: String) -> String {
        let redactor = ACPStderrRedactor(secrets: secretEnvironmentValues)
        return String(decoding: redactor.consume(Data(message.utf8), finishing: true), as: UTF8.self)
    }

    private static func fingerprint(
        command: String,
        arguments: [String],
        environmentNames: [String]
    ) -> String {
        let components = ["gnostic-runtime-launch-v1", "command", command, "arguments", String(arguments.count)]
            + arguments
            + ["environment", String(environmentNames.count)]
            + environmentNames
        var bytes: [UInt8] = []
        for component in components {
            let value = Array(component.utf8)
            let length = UInt64(value.count)
            bytes.append(contentsOf: (0..<8).reversed().map { UInt8(truncatingIfNeeded: length >> ($0 * 8)) })
            bytes.append(contentsOf: value)
        }
        return SHA256.hexDigest(bytes)
    }
}
