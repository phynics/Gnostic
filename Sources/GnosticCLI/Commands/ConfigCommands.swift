// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import ArgumentParser
import Foundation
import GnosticCore
import GnosticHost

/// gnostic config — create and manage the versioned Node resource graph.
struct ConfigCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "config",
        abstract: "Create and manage the Gnostic Node configuration.",
        discussion: """
        Resources are addressed by UUID. Run `config show` to list them.

        Pass --config PATH after the subcommand, for example `gnostic config show --config PATH`.

        Example:
          gnostic config init
          gnostic config runtime-instance add "Agent" --kind acp-client
          gnostic config backend keys <runtime-instance-id>
          gnostic config backend set <runtime-instance-id> command /path/to/acp-agent
          gnostic config backend set-secret <runtime-instance-id> env-secret.API_TOKEN   # reads stdin
        """,
        subcommands: [
            Init.self, Show.self, Validate.self, Migrate.self, Path.self, Broker.self, Backend.self,
            RuntimeInstance.self, LegacyRuntimeInstanceAlias.self, Timeline.self, Workspace.self,
        ]
    )

    func run() async throws {
        print(Self.helpMessage())
    }

    struct Init: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "init", abstract: "Create a default schema-v2 Node manifest.")
        @OptionGroup var configOptions: ConfigPathOptions
        @Flag(name: .customLong("dry-run"), help: "Print the resulting manifest diff without writing it.")
        var dryRun = false

        func run() async throws {
            let store = configOptions.store()
            if dryRun {
                try ConfigConsoleLogic.applyMutation(store: store, dryRun: true) { preview in
                    try ConfigCommandLogic.initialize(store: preview, writeOutput: { _ in })
                }
                return
            }
            try ConfigCommandLogic.initialize(store: store)
        }
    }

    struct Show: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "show", abstract: "Print the effective configuration with secrets redacted (resource manifest).")
        @OptionGroup var configOptions: ConfigPathOptions
        @Flag(name: .customLong("json"), help: "Print redacted JSON instead of the human-readable view.")
        var json = false
        @Option(name: .customLong("format"), help: "Output format: human or json.")
        var format: String?

        func run() async throws {
            if let format, !["human", "json"].contains(format.lowercased()) {
                throw ValidationError("Output format must be human or json.")
            }
            try ConfigCommandLogic.show(
                store: configOptions.store(),
                json: json || format?.lowercased() == "json"
            )
        }
    }

    struct Validate: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "validate", abstract: "Validate the complete manifest without changing it.")
        @OptionGroup var configOptions: ConfigPathOptions
        @OptionGroup var formatOptions: OutputFormatOptions

        func run() async throws {
            let format = try formatOptions.resolved()
            let store = configOptions.store()
            // Standard error, so the JSON report on standard output stays as it is.
            store.warnAboutRemovedKeys()
            let report = ConfigConsoleLogic.validationReport(store: store)
            switch format {
            case .human:
                if report.valid {
                    print("Configuration is valid.")
                } else {
                    for issue in report.issues {
                        print("\(issue.message)")
                        print("  path: \(issue.path)")
                        print("  reason: \(issue.reasonCode)")
                        print("  hint: \(issue.hint)")
                    }
                }
            case .json:
                print(try JSONOutput.encode(report))
            }
            if !report.valid { throw ExitCode.failure }
        }
    }

    struct Migrate: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "migrate",
            abstract: "Migrate an immediate pre-v0.5 schema-v2 manifest to Runtime instance configuration."
        )
        @OptionGroup var configOptions: ConfigPathOptions
        @Flag(name: .customLong("dry-run"), help: "Show the structured migration diff without writing or backing up the source.")
        var dryRun = false
        @OptionGroup var formatOptions: OutputFormatOptions

        func run() async throws {
            let format = try formatOptions.resolved()
            let report = try ConfigurationMigration.migrate(at: configOptions.store().path(), dryRun: dryRun)
            switch format {
            case .json:
                print(try JSONOutput.encode(report))
            case .human:
                print(dryRun ? "Configuration migration preview (no files changed):" : "Configuration migrated:")
                print("  source: \(report.source)")
                if let backup = report.backup { print("  backup: \(backup)") }
                for change in report.changedFields { print("  change: \(change)") }
                print("  preserved Node: \(report.preservedNodeID.uuidString)")
                print("  preserved Runtime instances: \(report.preservedRuntimeInstanceIDs.count)")
                print("  preserved Timelines: \(report.preservedTimelineIDs.count)")
                print("  preserved Workspaces: \(report.preservedWorkspaceIDs.count)")
            }
        }
    }

    struct Path: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "path", abstract: "Print the config file path (selected resource manifest).")
        @OptionGroup var configOptions: ConfigPathOptions

        func run() async throws {
            try ConfigCommandLogic.path(store: configOptions.store())
        }
    }

    struct Broker: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "broker",
            abstract: "Configure the transport and its Zenoh router or MQTT broker.",
            subcommands: [BrokerSet.self, BrokerSetPassword.self]
        )

        struct BrokerSet: AsyncParsableCommand {
            static let configuration = CommandConfiguration(commandName: "set", abstract: "Set the transport, host, port, namespace, or username.")
            @OptionGroup var configOptions: ConfigPathOptions
            @Option(name: .long, help: "Network transport: zenoh or mqtt.")
            var transport: GnosticTransport?
            @Option(name: .long, help: "Zenoh router or MQTT broker host.")
            var host: String?
            @Option(name: .long, help: "Zenoh router or MQTT broker port.")
            var port: Int?
            @Option(name: .long, help: "Network namespace.")
            var namespace: String?
            @Option(name: .long, help: "MQTT username. Zenoh uses none; pass an empty value to clear it.")
            var username: String?
            @Flag(name: .customLong("dry-run"), help: "Print the resulting manifest diff without writing it.")
            var dryRun = false

            func run() async throws {
                let store = configOptions.store()
                try ConfigConsoleLogic.applyMutation(store: store, dryRun: dryRun) { target in
                    try ConfigCommandLogic.setBroker(
                        transport: transport, host: host, port: port, namespace: namespace, username: username,
                        store: target
                    )
                }
            }
        }

        struct BrokerSetPassword: AsyncParsableCommand {
            static let configuration = CommandConfiguration(commandName: "set-password", abstract: "Read the broker password from standard input.")
            @OptionGroup var configOptions: ConfigPathOptions
            @Flag(name: .customLong("dry-run"), help: "Print the resulting manifest diff without writing it.")
            var dryRun = false

            func run() async throws {
                let store = configOptions.store()
                let password = ConfigCommandLogic.readSecret()
                try ConfigConsoleLogic.applyMutation(store: store, dryRun: dryRun) { target in
                    try ConfigCommandLogic.setBrokerPassword(password, store: target)
                }
            }
        }
    }

    /// gnostic config backend — configure any registered backend kind.
    struct Backend: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "backend",
            abstract: "Configure a Runtime instance's backend, whatever its kind.",
            discussion: """
            Keys are those the Runtime instance's backend kind advertises. Run \
            `config backend keys <runtime-instance-id>` to list them.

            Secrets are written with `set-secret`, which reads the value from \
            standard input so it never appears in shell history, and are \
            redacted by `config show`.
            """,
            subcommands: [Set.self, SetSecret.self, Keys.self, Clear.self]
        )

        struct Set: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                commandName: "set",
                abstract: "Set one non-secret backend setting."
            )
            @OptionGroup var configOptions: ConfigPathOptions
            @Argument(help: "Existing Runtime instance UUID.")
            var runtimeInstanceID: String
            @Argument(help: "Setting key advertised by the Runtime instance's backend kind.")
            var key: String
            @Argument(help: "Value to store.")
            var value: String
            @Flag(name: .customLong("dry-run"), help: "Print the resulting manifest diff without writing it.")
            var dryRun = false

            func run() async throws {
                let store = configOptions.store()
                try ConfigConsoleLogic.applyMutation(store: store, dryRun: dryRun) { target in
                    try ConfigCommandLogic.setBackendValue(
                        runtimeInstanceID: runtimeInstanceID, key: key, value: value,
                        store: target
                    )
                }
            }
        }

        struct SetSecret: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                commandName: "set-secret",
                abstract: "Read one backend secret from standard input."
            )
            @OptionGroup var configOptions: ConfigPathOptions
            @Argument(help: "Existing Runtime instance UUID.")
            var runtimeInstanceID: String
            @Argument(help: "Secret key advertised by the Runtime instance's backend kind.")
            var key: String
            @Flag(name: .customLong("dry-run"), help: "Print the resulting manifest diff without writing it.")
            var dryRun = false

            func run() async throws {
                let store = configOptions.store()
                let value = ConfigCommandLogic.readSecret()
                try ConfigConsoleLogic.applyMutation(store: store, dryRun: dryRun) { target in
                    try ConfigCommandLogic.setBackendSecret(
                        runtimeInstanceID: runtimeInstanceID, key: key, value: value,
                        store: target
                    )
                }
            }
        }

        struct Keys: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                commandName: "keys",
                abstract: "List the keys this Runtime instance's backend kind accepts."
            )
            @OptionGroup var configOptions: ConfigPathOptions
            @Argument(help: "Existing Runtime instance UUID.")
            var runtimeInstanceID: String

            func run() async throws {
                try ConfigCommandLogic.listBackendKeys(
                    runtimeInstanceID: runtimeInstanceID, store: configOptions.store()
                )
            }
        }

        struct Clear: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                commandName: "clear",
                abstract: "Clear the backend envelope, preserving its kind."
            )
            @OptionGroup var configOptions: ConfigPathOptions
            @Argument(help: "Existing Runtime instance UUID.")
            var runtimeInstanceID: String
            @Flag(name: .customLong("dry-run"), help: "Print the resulting manifest diff without writing it.")
            var dryRun = false

            func run() async throws {
                let store = configOptions.store()
                try ConfigConsoleLogic.applyMutation(store: store, dryRun: dryRun) { target in
                    try ConfigCommandLogic.clearBackend(runtimeInstanceID: runtimeInstanceID, store: target)
                }
            }
        }
    }

    struct RuntimeInstance: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "runtime-instance",
            abstract: "Manage Runtime instances and their backend kind.",
            discussion: """
            Adding a Runtime instance also creates the Timeline it operates, atomically.

              gnostic config runtime-instance add "Atlas"
              gnostic config runtime-instance add "Agent" --kind acp-client
              gnostic config runtime-instance update <id> --name "Atlas II"
            """,
            subcommands: [Add.self, Update.self, Remove.self]
        )

        struct Add: AsyncParsableCommand {
            static let configuration = CommandConfiguration(commandName: "add", abstract: "Add a Runtime instance and its operated default Timeline atomically.")
            @OptionGroup var configOptions: ConfigPathOptions
            @Argument(help: "Runtime instance name. Takes precedence over --name if both are given.")
            var nameArgument: String?
            @Option(name: .long, help: "Runtime instance name. Equivalent to the positional argument.")
            var name: String?
            @Option(name: .long, help: "Runtime instance description.")
            var description: String = ""
            @Option(name: .long, help: "Backend kind. Must be registered; see 'config backend keys'.")
            var kind: String = "acp-client"
            @Flag(name: .customLong("dry-run"), help: "Print the resulting manifest diff without writing it.")
            var dryRun = false
            func run() async throws {
                // The positional wins so that `add "Atlas" --name Other` is not
                // silently resolved in favour of the less visible spelling.
                let store = configOptions.store()
                try ConfigConsoleLogic.applyMutation(store: store, dryRun: dryRun) { target in
                    try ConfigCommandLogic.addRuntimeInstance(
                        name: nameArgument ?? name, description: description, kind: kind,
                        store: target, writeOutput: dryRun ? { _ in } : { print($0) }
                    )
                }
            }
        }

        struct Update: AsyncParsableCommand {
            static let configuration = CommandConfiguration(commandName: "update", abstract: "Update a Runtime instance without changing its ID or kind.")
            @OptionGroup var configOptions: ConfigPathOptions
            @Argument(help: "Existing Runtime instance UUID.")
            var id: String
            @Option(name: .long, help: "New Runtime instance name.")
            var name: String?
            @Option(name: .long, help: "New Runtime instance description.")
            var description: String?
            @Option(name: .customLong("default-timeline"), help: "Existing Timeline operated by this Runtime instance.")
            var defaultTimeline: String?
            @Flag(name: .customLong("dry-run"), help: "Print the resulting manifest diff without writing it.")
            var dryRun = false

            func run() async throws {
                let store = configOptions.store()
                try ConfigConsoleLogic.applyMutation(store: store, dryRun: dryRun) { target in
                    try ConfigCommandLogic.updateRuntimeInstance(
                        id: id, name: name, description: description, defaultTimelineID: defaultTimeline,
                        store: target
                    )
                }
            }
        }

        struct Remove: AsyncParsableCommand {
            static let configuration = CommandConfiguration(commandName: "remove", abstract: "Remove a Runtime instance and clear its operator from every Timeline.")
            @OptionGroup var configOptions: ConfigPathOptions
            @Argument(help: "Existing resource UUID.")
            var id: String
            @Flag(name: .customLong("dry-run"), help: "Print the resulting manifest diff without writing it.")
            var dryRun = false

            func run() async throws {
                let store = configOptions.store()
                try ConfigConsoleLogic.applyMutation(store: store, dryRun: dryRun) { target in
                    try ConfigCommandLogic.removeRuntimeInstance(id: id, store: target)
                }
            }
        }
    }

    /// The name of `runtime-instance` before 0.5.0. It works, but help does not show it.
    struct LegacyRuntimeInstanceAlias: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "ascendant",
            abstract: "Old name of 'config runtime-instance'.",
            shouldDisplay: false,
            subcommands: RuntimeInstance.configuration.subcommands
        )
    }

    /// The name of `--runtime-instance` before 0.5.0.
    struct OperatorAliasOption: ParsableArguments {
        @Option(name: .customLong("operating-ascendant"), help: .hidden)
        var legacyRuntimeInstance: String?

        /// Returns the operator that the new or the old option names.
        func resolve(_ runtimeInstance: String?) throws -> String? {
            guard runtimeInstance == nil || legacyRuntimeInstance == nil else {
                throw ValidationError("Use --runtime-instance only. --operating-ascendant is its old name.")
            }
            return runtimeInstance ?? legacyRuntimeInstance
        }
    }

    struct Timeline: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "timeline",
            abstract: "Manage independent Timelines and Workspace attachments.",
            discussion: """
            A Timeline may be operated by a Runtime instance and may have Workspaces \
            attached. Network attachments carry a URI and resolve lazily.

              gnostic config timeline add "Notes"
              gnostic config timeline add "Repository" --project-local /work/repository
              gnostic config timeline update <timeline-id> --project-scratch
              gnostic config timeline attach-workspace <timeline-id> <workspace-id>
              gnostic config timeline detach-workspace <timeline-id> <workspace-id>
            """,
            subcommands: [TimelineAdd.self, TimelineUpdate.self, TimelineRemove.self, AttachWorkspace.self, DetachWorkspace.self]
        )

        struct TimelineAdd: AsyncParsableCommand {
            static let configuration = CommandConfiguration(commandName: "add", abstract: "Add a Timeline, optionally operated by a Runtime instance.")
            @OptionGroup var configOptions: ConfigPathOptions
            @Argument(help: "Timeline title (also accepted as --title).")
            var titleArgument: String?
            @Option(name: .long, help: "Timeline title. Equivalent to the positional argument.")
            var title: String?
            @Option(name: .customLong("runtime-instance"), help: "UUID of the Runtime instance that operates this Timeline.")
            var runtimeInstance: String?
            @OptionGroup var aliases: OperatorAliasOption
            @Option(name: .customLong("project-local"), help: "Use this absolute local directory as the Runtime Session cwd.")
            var projectLocal: String?
            @Flag(name: .customLong("project-scratch"), help: "Use a clean Gnostic-managed scratch directory for the Runtime Session.")
            var projectScratch = false
            @Flag(name: .customLong("dry-run"), help: "Print the resulting manifest diff without writing it.")
            var dryRun = false

            func run() async throws {
                if projectLocal != nil && projectScratch {
                    throw ValidationError("Use either --project-local or --project-scratch, not both.")
                }
                let runtimeInstanceID = try aliases.resolve(runtimeInstance)
                let store = configOptions.store()
                try ConfigConsoleLogic.applyMutation(store: store, dryRun: dryRun) { target in
                    try ConfigCommandLogic.addTimeline(
                        title: title ?? titleArgument, runtimeInstanceID: runtimeInstanceID,
                        project: projectLocal.map(Project.local) ?? (projectScratch ? .scratch : nil),
                        store: target, writeOutput: dryRun ? { _ in } : { print($0) }
                    )
                }
            }
        }

        struct TimelineUpdate: AsyncParsableCommand {
            static let configuration = CommandConfiguration(commandName: "update", abstract: "Update a Timeline without changing its ID or kind.")
            @OptionGroup var configOptions: ConfigPathOptions
            @Argument(help: "Existing Timeline UUID.")
            var id: String
            @Option(name: .long, help: "New Timeline title.")
            var title: String?
            @Option(name: .customLong("runtime-instance"), help: "UUID of the Runtime instance that operates this Timeline.")
            var runtimeInstance: String?
            @Flag(name: .customLong("clear-runtime-instance"), help: "Leave this Timeline without a Runtime instance.")
            var clearRuntimeInstance = false
            @OptionGroup var aliases: OperatorAliasOption
            @Flag(name: .customLong("clear-operating-ascendant"), help: .hidden)
            var clearLegacyRuntimeInstance = false
            @Option(name: .customLong("project-local"), help: "Set the local Project directory used as the Runtime Session cwd.")
            var projectLocal: String?
            @Flag(name: .customLong("project-scratch"), help: "Set the Project to a clean Gnostic-managed scratch directory.")
            var projectScratch = false
            @Flag(name: .customLong("clear-project"), help: "Remove the configured Project; the Runtime will use scratch placement.")
            var clearProject = false
            @Flag(name: .customLong("dry-run"), help: "Print the resulting manifest diff without writing it.")
            var dryRun = false

            func run() async throws {
                let runtimeInstanceID = try aliases.resolve(runtimeInstance)
                let clearsRuntimeInstance = clearRuntimeInstance || clearLegacyRuntimeInstance
                if runtimeInstanceID != nil && clearsRuntimeInstance {
                    throw ValidationError("Use either --runtime-instance or --clear-runtime-instance, not both.")
                }
                if [projectLocal != nil, projectScratch, clearProject].filter({ $0 }).count > 1 {
                    throw ValidationError("Use only one of --project-local, --project-scratch, or --clear-project.")
                }
                let store = configOptions.store()
                try ConfigConsoleLogic.applyMutation(store: store, dryRun: dryRun) { target in
                    try ConfigCommandLogic.updateTimeline(
                        id: id, title: title, runtimeInstanceID: runtimeInstanceID,
                        clearRuntimeInstance: clearsRuntimeInstance,
                        project: projectLocal.map(Project.local) ?? (projectScratch ? .scratch : nil),
                        clearProject: clearProject,
                        store: target
                    )
                }
            }
        }

        struct TimelineRemove: AsyncParsableCommand {
            static let configuration = CommandConfiguration(commandName: "remove", abstract: "Remove a Timeline that is not a Runtime instance's default.")
            @OptionGroup var configOptions: ConfigPathOptions
            @Argument(help: "Existing resource UUID.")
            var id: String
            @Flag(name: .customLong("dry-run"), help: "Print the resulting manifest diff without writing it.")
            var dryRun = false

            func run() async throws {
                let store = configOptions.store()
                try ConfigConsoleLogic.applyMutation(store: store, dryRun: dryRun) { target in
                    try ConfigCommandLogic.removeTimeline(id: id, store: target)
                }
            }
        }

        struct AttachWorkspace: AsyncParsableCommand {
            static let configuration = CommandConfiguration(commandName: "attach-workspace", abstract: "Attach a local Workspace or a lazy network Workspace reference.")
            @OptionGroup var configOptions: ConfigPathOptions
            @Argument(help: "Timeline UUID, followed by Workspace UUID; with --timeline, this is the Workspace UUID.")
            var firstID: String
            @Argument(help: "Workspace UUID when the Timeline UUID is positional.")
            var secondID: String?
            @Option(name: .customLong("timeline"), help: "Timeline UUID.")
            var timelineOption: String?
            @Option(name: .customLong("network"), help: "Network Workspace URI; omit for a local Workspace.")
            var networkURI: String?
            @Flag(name: .customLong("dry-run"), help: "Print the resulting manifest diff without writing it.")
            var dryRun = false

            func run() async throws {
                let timelineID = timelineOption ?? secondID.map { _ in firstID }
                let workspaceID = timelineID == nil ? secondID : firstID
                guard let timelineID, let workspaceID else {
                    throw ValidationError("Provide a Timeline UUID and Workspace UUID.")
                }
                let store = configOptions.store()
                try ConfigConsoleLogic.applyMutation(store: store, dryRun: dryRun) { target in
                    try ConfigCommandLogic.attachWorkspace(
                        timelineID: timelineID, workspaceID: workspaceID, networkURI: networkURI,
                        store: target
                    )
                }
            }
        }

        struct DetachWorkspace: AsyncParsableCommand {
            static let configuration = CommandConfiguration(commandName: "detach-workspace", abstract: "Detach a Workspace from a Timeline.")
            @OptionGroup var configOptions: ConfigPathOptions
            @Argument(help: "Timeline UUID, followed by Workspace UUID; with --timeline, this is the Workspace UUID.")
            var firstID: String
            @Argument(help: "Workspace UUID when the Timeline UUID is positional.")
            var secondID: String?
            @Option(name: .customLong("timeline"), help: "Timeline UUID.")
            var timelineOption: String?
            @Flag(name: .customLong("dry-run"), help: "Print the resulting manifest diff without writing it.")
            var dryRun = false

            func run() async throws {
                let timelineID = timelineOption ?? secondID.map { _ in firstID }
                let workspaceID = timelineID == nil ? secondID : firstID
                guard let timelineID, let workspaceID else {
                    throw ValidationError("Provide a Timeline UUID and Workspace UUID.")
                }
                let store = configOptions.store()
                try ConfigConsoleLogic.applyMutation(store: store, dryRun: dryRun) { target in
                    try ConfigCommandLogic.detachWorkspace(
                        timelineID: timelineID, workspaceID: workspaceID,
                        store: target
                    )
                }
            }
        }
    }

    struct Workspace: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "workspace",
            abstract: "Manage local Workspaces.",
            discussion: """
            A host must register a local Workspace adapter for the configured \
            kind before it can serve that Workspace. The default `gnostic` host \
            registers one kind, the read-only `filesystem`. Its `--uri` is the \
            directory to share.
            """,
            subcommands: [WorkspaceAdd.self, WorkspaceUpdate.self, WorkspaceRemove.self]
        )

        struct WorkspaceAdd: AsyncParsableCommand {
            static let configuration = CommandConfiguration(commandName: "add", abstract: "Add a local Workspace.")
            @OptionGroup var configOptions: ConfigPathOptions
            @Argument(help: "Workspace name (also accepted as --name).")
            var nameArgument: String?
            @Option(name: .long, help: "Workspace name. Equivalent to the positional argument.")
            var name: String?
            @Option(name: .long, help: "Workspace URI. For the filesystem kind, an absolute directory path or file: URL.")
            var uri: String
            @Option(name: .long, help: "Workspace kind. The host must register it.")
            var kind: String = ConfigCommandLogic.defaultWorkspaceKind
            @Flag(name: .customLong("dry-run"), help: "Print the resulting manifest diff without writing it.")
            var dryRun = false

            func run() async throws {
                let store = configOptions.store()
                try ConfigConsoleLogic.applyMutation(store: store, dryRun: dryRun) { target in
                    try ConfigCommandLogic.addWorkspace(
                        name: name ?? nameArgument, uri: uri, kind: kind,
                        store: target, writeOutput: dryRun ? { _ in } : { print($0) }
                    )
                }
            }
        }

        struct WorkspaceUpdate: AsyncParsableCommand {
            static let configuration = CommandConfiguration(commandName: "update", abstract: "Update a Workspace without changing its ID or kind.")
            @OptionGroup var configOptions: ConfigPathOptions
            @Argument(help: "Existing Workspace UUID.")
            var id: String
            @Option(name: .long, help: "New Workspace name.")
            var name: String?
            @Option(name: .long, help: "New Workspace URI.")
            var uri: String?
            @Flag(name: .customLong("dry-run"), help: "Print the resulting manifest diff without writing it.")
            var dryRun = false

            func run() async throws {
                let store = configOptions.store()
                try ConfigConsoleLogic.applyMutation(store: store, dryRun: dryRun) { target in
                    try ConfigCommandLogic.updateWorkspace(
                        id: id, name: name, uri: uri,
                        store: target
                    )
                }
            }
        }

        struct WorkspaceRemove: AsyncParsableCommand {
            static let configuration = CommandConfiguration(commandName: "remove", abstract: "Remove a Workspace that has no local attachments.")
            @OptionGroup var configOptions: ConfigPathOptions
            @Argument(help: "Existing resource UUID.")
            var id: String
            @Flag(name: .customLong("dry-run"), help: "Print the resulting manifest diff without writing it.")
            var dryRun = false

            func run() async throws {
                let store = configOptions.store()
                try ConfigConsoleLogic.applyMutation(store: store, dryRun: dryRun) { target in
                    try ConfigCommandLogic.removeWorkspace(id: id, store: target)
                }
            }
        }
    }

}

/// Testable logic behind the resource commands.
public enum ConfigCommandLogic {
    /// The manifest store for a parsed `--config` value. A pure function of its
    /// input: `nil` selects `GNOSTIC_CONFIG` and then the default location.
    public static func store(for configPath: String?) -> CLIConfigurationStore {
        CLIConfigurationStore(configPath: configPath.map(URL.init(fileURLWithPath:)))
    }

    public static func readSecret() -> String {
        var value = String(data: FileHandle.standardInput.readDataToEndOfFile(), encoding: .utf8) ?? ""
        while value.last == "\n" || value.last == "\r" { value.removeLast() }
        return value
    }

    public static func initialize(store: CLIConfigurationStore = CLIConfigurationStore(), writeOutput: (String) -> Void = { print($0) }) throws {
        writeOutput(initializationSummary(try store.initializeManifest()))
    }

    public static func show(store: CLIConfigurationStore = CLIConfigurationStore(), json: Bool = false, writeOutput: (String) -> Void = { print($0) }) throws {
        let manifest = try store.loadManifest()
        writeOutput(json ? manifest.redactedDescription() : humanDescription(manifest))
    }

    public static func validate(store: CLIConfigurationStore = CLIConfigurationStore(), writeOutput: (String) -> Void = { print($0) }) throws {
        let manifest = try store.loadManifest()
        try manifest.validate()
        try manifest.validateBrokerCredentials()
        writeOutput("Configuration is valid.")
    }

    public static func path(store: CLIConfigurationStore = CLIConfigurationStore(), writeOutput: (String) -> Void = { print($0) }) throws {
        writeOutput(store.path().path)
    }

    public static func setBroker(transport: GnosticTransport? = nil, host: String?, port: Int?, namespace: String?, username: String?, store: CLIConfigurationStore) throws {
        guard transport != nil || host != nil || port != nil || namespace != nil || username != nil else { throw CLIConfigurationError.invalidArgument("Provide at least one broker field to set.") }
        _ = try store.mutateManifest { manifest in
            if let transport {
                manifest.broker.port = transport.port(
                    replacing: manifest.broker.transport ?? .mqtt, port: manifest.broker.port
                )
                manifest.broker.transport = transport
            }
            if let host { manifest.broker.host = host }
            if let port { manifest.broker.port = port }
            if let namespace { manifest.broker.namespace = namespace }
            if let username { manifest.broker.username = username }
        }
    }

    public static func setBrokerPassword(_ password: String, store: CLIConfigurationStore) throws {
        _ = try store.mutateManifest { $0.broker.password = password.isEmpty ? nil : password }
    }

    /// Resolves the Runtime instance at `runtimeInstanceID` and the schema of its kind.
    ///
    /// The registry comes from the supplied composition source, so a kind known
    /// to `serve` is known here too. Resolving a schema never constructs a
    /// backend or a language model.
    private static func backendTarget(
        _ runtimeInstanceID: String,
        in manifest: NodeManifest,
        composition: BackendComposition
    ) throws -> (index: Int, kind: String, schema: RuntimeBackendSettingsSchema) {
        let id = try parseID(runtimeInstanceID, kind: "Runtime instance")
        guard let index = manifest.runtimeInstances.firstIndex(where: { $0.id == id }) else {
            throw CLIConfigurationError.resourceNotFound(kind: "Runtime instance", id: id)
        }
        let kind = manifest.runtimeInstances[index].backend.kind
        guard let schema = composition.settingsSchema(for: kind) else {
            throw CLIConfigurationError.invalidArgument(
                unavailableBackendKindMessage(kind, composition: composition)
            )
        }
        return (index, kind, schema)
    }

    private static func knownKindList(_ composition: BackendComposition) -> String {
        composition.registeredKinds.sorted().joined(separator: ", ")
    }

    private static func unavailableBackendKindMessage(
        _ kind: String,
        composition: BackendComposition
    ) -> String {
        if kind == "positronic" || kind == "letta" {
            return "Backend kind '\(kind)' was removed. Configure an ACP v2 Runtime with `gnostic config runtime-instance add --kind acp-client`. Historical execution state is not converted."
        }
        return "Backend kind '\(kind)' is not registered. Known kinds: \(knownKindList(composition))."
    }

    /// Validates one key against the kind's advertised schema.
    ///
    /// A kind that advertises no keys accepts any key: it can be built but
    /// cannot describe itself, so the CLI must not pretend to know better.
    private static func validatedKey(
        _ key: String,
        wantsSecret: Bool,
        kind: String,
        schema: RuntimeBackendSettingsSchema
    ) throws {
        guard !key.isEmpty else {
            throw CLIConfigurationError.invalidArgument("A backend key cannot be empty.")
        }
        guard !schema.isUnspecified else { return }
        let declaredSecret: Bool
        if let declared = schema.key(named: key) {
            declaredSecret = declared.isSecret
        } else if let dynamic = schema.dynamicFamily(matching: key) {
            guard RuntimeBackendSettingsSchema.isValidEnvironmentVariableName(dynamic.member) else {
                throw CLIConfigurationError.invalidArgument(
                    "Backend key '\(key)' must end with a valid environment-variable name."
                )
            }
            declaredSecret = dynamic.family.isSecret
        } else {
            let knownKeys = schema.keys.map(\.name)
            let knownFamilies = schema.keyFamilies.map { "\($0.prefix)<VARIABLE>" }
            let known = (knownKeys + knownFamilies).joined(separator: ", ")
            throw CLIConfigurationError.invalidArgument(
                "Backend kind '\(kind)' does not accept key '\(key)'. Accepted keys: \(known)."
            )
        }
        if declaredSecret != wantsSecret {
            throw CLIConfigurationError.invalidArgument(
                declaredSecret
                    ? "Key '\(key)' is a secret. Use 'config backend set-secret', which reads the value from standard input."
                    : "Key '\(key)' is not a secret. Use 'config backend set'."
            )
        }
    }

    /// Sets one non-secret backend setting.
    public static func setBackendValue(
        runtimeInstanceID: String,
        key: String,
        value: String,
        store: CLIConfigurationStore,
        composition: BackendComposition = .default
    ) throws {
        _ = try store.mutateManifest { manifest in
            let target = try backendTarget(runtimeInstanceID, in: manifest, composition: composition)
            try validatedKey(key, wantsSecret: false, kind: target.kind, schema: target.schema)
            manifest.runtimeInstances[target.index].backend.settings[key] = .string(value)
        }
    }

    /// Sets one backend secret, read from standard input by the command layer.
    public static func setBackendSecret(
        runtimeInstanceID: String,
        key: String,
        value: String,
        store: CLIConfigurationStore,
        composition: BackendComposition = .default
    ) throws {
        _ = try store.mutateManifest { manifest in
            let target = try backendTarget(runtimeInstanceID, in: manifest, composition: composition)
            try validatedKey(key, wantsSecret: true, kind: target.kind, schema: target.schema)
            manifest.runtimeInstances[target.index].backend.secrets[key] = .string(value)
        }
    }

    /// Clears one Runtime instance's backend envelope, preserving its kind.
    public static func clearBackend(
        runtimeInstanceID: String,
        store: CLIConfigurationStore,
        composition: BackendComposition = .default
    ) throws {
        _ = try store.mutateManifest { manifest in
            let target = try backendTarget(runtimeInstanceID, in: manifest, composition: composition)
            manifest.runtimeInstances[target.index].backend = .init(kind: target.kind)
        }
    }

    /// Prints the keys one Runtime instance's backend kind accepts.
    public static func listBackendKeys(
        runtimeInstanceID: String,
        store: CLIConfigurationStore,
        composition: BackendComposition = .default,
        writeOutput: (String) -> Void = { print($0) }
    ) throws {
        let manifest = try store.loadManifest()
        let target = try backendTarget(runtimeInstanceID, in: manifest, composition: composition)
        guard !target.schema.isUnspecified else {
            writeOutput("Backend kind '\(target.kind)' does not advertise its configuration keys.")
            return
        }
        writeOutput("kind: \(target.kind)")
        for key in target.schema.keys {
            let marker = key.isSecret ? " [secret]" : ""
            writeOutput("  \(key.name)\(marker) — \(key.summary)")
        }
        for family in target.schema.keyFamilies {
            let marker = family.isSecret ? " [secret]" : ""
            writeOutput("  \(family.prefix)<VARIABLE>\(marker) — \(family.summary)")
        }
    }

    public static func addRuntimeInstance(
        name: String?,
        description: String,
        kind: String = "acp-client",
        store: CLIConfigurationStore,
        composition: BackendComposition = .default,
        writeOutput: (String) -> Void = { print($0) }
    ) throws {
        guard let name, !name.isEmpty else { throw CLIConfigurationError.invalidArgument("A Runtime instance name is required.") }
        guard composition.registeredKinds.contains(kind) else {
            throw CLIConfigurationError.invalidArgument(
                unavailableBackendKindMessage(kind, composition: composition)
            )
        }
        let runtimeInstanceID = UUID.makeVersion4()
        let timelineID = UUID.makeVersion4()
        _ = try store.mutateManifest { manifest in
            manifest.runtimeInstances.append(.init(id: runtimeInstanceID, name: name, defaultTimelineID: timelineID, description: description, backend: .init(kind: kind)))
            manifest.timelines.append(.init(id: timelineID, title: "\(name) Timeline", runtimeInstanceID: runtimeInstanceID))
        }
        printID("Added runtime-instance", runtimeInstanceID, writeOutput: writeOutput)
        printID("Added default timeline", timelineID, writeOutput: writeOutput)
    }

    public static func updateRuntimeInstance(
        id: String,
        name: String?,
        description: String?,
        defaultTimelineID: String?,
        store: CLIConfigurationStore
    ) throws {
        let runtimeInstanceID = try parseID(id, kind: "Runtime instance")
        let timelineID = try defaultTimelineID.map { try parseID($0, kind: "timeline") }
        _ = try store.mutateManifest { manifest in
            guard let index = manifest.runtimeInstances.firstIndex(where: { $0.id == runtimeInstanceID }) else { throw CLIConfigurationError.resourceNotFound(kind: "Runtime instance", id: runtimeInstanceID) }
            if let name { manifest.runtimeInstances[index].name = name }
            if let description { manifest.runtimeInstances[index].description = description }
            if let timelineID {
                guard manifest.timelines.contains(where: { $0.id == timelineID && $0.runtimeInstanceID == runtimeInstanceID }) else { throw CLIConfigurationError.invalidArgument("Default Timeline \(timelineID.uuidString.lowercased()) must exist and be operated by Runtime instance \(runtimeInstanceID.uuidString.lowercased()).") }
                manifest.runtimeInstances[index].defaultTimelineID = timelineID
            }
        }
    }

    public static func removeRuntimeInstance(id: String, store: CLIConfigurationStore) throws {
        let runtimeInstanceID = try parseID(id, kind: "Runtime instance")
        _ = try store.mutateManifest { manifest in
            guard manifest.runtimeInstances.contains(where: { $0.id == runtimeInstanceID }) else { throw CLIConfigurationError.resourceNotFound(kind: "Runtime instance", id: runtimeInstanceID) }
            manifest.runtimeInstances.removeAll { $0.id == runtimeInstanceID }
            for index in manifest.timelines.indices where manifest.timelines[index].runtimeInstanceID == runtimeInstanceID { manifest.timelines[index].runtimeInstanceID = nil }
        }
    }

    public static func addTimeline(title: String?, runtimeInstanceID: String?, project: Project? = nil, store: CLIConfigurationStore, writeOutput: (String) -> Void = { print($0) }) throws {
        guard let title, !title.isEmpty else { throw CLIConfigurationError.invalidArgument("A Timeline title is required.") }
        let timelineID = UUID.makeVersion4()
        let parsedID = try runtimeInstanceID.map { try parseID($0, kind: "Runtime instance") }
        _ = try store.mutateManifest { manifest in
            if let parsedID, !manifest.runtimeInstances.contains(where: { $0.id == parsedID }) { throw CLIConfigurationError.resourceNotFound(kind: "Runtime instance", id: parsedID) }
            manifest.timelines.append(.init(id: timelineID, title: title, runtimeInstanceID: parsedID, project: project))
        }
        printID("Added timeline", timelineID, writeOutput: writeOutput)
    }

    public static func updateTimeline(
        id: String,
        title: String?,
        runtimeInstanceID: String?,
        clearRuntimeInstance: Bool = false,
        project: Project? = nil,
        clearProject: Bool = false,
        store: CLIConfigurationStore
    ) throws {
        let timelineID = try parseID(id, kind: "timeline")
        let parsedID = try runtimeInstanceID.map { try parseID($0, kind: "Runtime instance") }
        _ = try store.mutateManifest { manifest in
            guard let index = manifest.timelines.firstIndex(where: { $0.id == timelineID }) else { throw CLIConfigurationError.resourceNotFound(kind: "timeline", id: timelineID) }
            if let title { manifest.timelines[index].title = title }
            if clearRuntimeInstance {
                manifest.timelines[index].runtimeInstanceID = nil
            } else if runtimeInstanceID != nil {
                guard let parsedID, manifest.runtimeInstances.contains(where: { $0.id == parsedID }) else { throw CLIConfigurationError.resourceNotFound(kind: "Runtime instance", id: parsedID ?? UUID()) }
                manifest.timelines[index].runtimeInstanceID = parsedID
            }
            if clearProject {
                manifest.timelines[index].project = nil
            } else if let project {
                manifest.timelines[index].project = project
            }
        }
    }

    public static func removeTimeline(id: String, store: CLIConfigurationStore) throws {
        let timelineID = try parseID(id, kind: "timeline")
        _ = try store.mutateManifest { manifest in
            guard manifest.timelines.contains(where: { $0.id == timelineID }) else { throw CLIConfigurationError.resourceNotFound(kind: "timeline", id: timelineID) }
            let references = manifest.runtimeInstances.filter { $0.defaultTimelineID == timelineID }.map { "Runtime instance \($0.id.uuidString.lowercased())" }
            guard references.isEmpty else { throw CLIConfigurationError.resourceReferenced(kind: "timeline", id: timelineID, references: references) }
            manifest.timelines.removeAll { $0.id == timelineID }
        }
    }

    public static func attachWorkspace(timelineID: String, workspaceID: String, networkURI: String?, store: CLIConfigurationStore) throws {
        let timelineUUID = try parseID(timelineID, kind: "timeline")
        let workspaceUUID = try parseID(workspaceID, kind: "workspace")
        _ = try store.mutateManifest { manifest in
            guard let index = manifest.timelines.firstIndex(where: { $0.id == timelineUUID }) else { throw CLIConfigurationError.resourceNotFound(kind: "timeline", id: timelineUUID) }
            if let networkURI {
                guard !networkURI.isEmpty else { throw CLIConfigurationError.invalidArgument("A network Workspace URI is required.") }
                manifest.timelines[index].attachments.removeAll { $0.workspaceID == workspaceUUID }
                manifest.timelines[index].attachments.append(.network(workspaceUUID, uri: networkURI))
            } else {
                guard manifest.workspaces.contains(where: { $0.id == workspaceUUID }) else { throw CLIConfigurationError.resourceNotFound(kind: "workspace", id: workspaceUUID) }
                manifest.timelines[index].attachments.removeAll { $0.workspaceID == workspaceUUID }
                manifest.timelines[index].attachments.append(.local(workspaceUUID))
            }
        }
    }

    public static func detachWorkspace(timelineID: String, workspaceID: String, store: CLIConfigurationStore) throws {
        let timelineUUID = try parseID(timelineID, kind: "timeline")
        let workspaceUUID = try parseID(workspaceID, kind: "workspace")
        _ = try store.mutateManifest { manifest in
            guard let index = manifest.timelines.firstIndex(where: { $0.id == timelineUUID }) else { throw CLIConfigurationError.resourceNotFound(kind: "timeline", id: timelineUUID) }
            manifest.timelines[index].attachments.removeAll { $0.workspaceID == workspaceUUID }
        }
    }

    /// The only Workspace kind that the default host registers.
    public static let defaultWorkspaceKind = "filesystem"

    public static func addWorkspace(
        name: String?,
        uri: String,
        kind: String = defaultWorkspaceKind,
        store: CLIConfigurationStore,
        composition: BackendComposition = .default,
        writeOutput: (String) -> Void = { print($0) }
    ) throws {
        guard let name, !name.isEmpty else { throw CLIConfigurationError.invalidArgument("A Workspace name is required.") }
        let kinds = composition.makeAdapters().workspaces.registeredKinds
        guard kinds.contains(kind) else {
            throw CLIConfigurationError.invalidArgument(
                "Workspace kind '\(kind)' is not registered. Registered kinds: \(kinds.sorted().joined(separator: ", "))."
            )
        }
        let workspaceID = UUID.makeVersion4()
        let workspace = NodeManifest.Workspace(id: workspaceID, name: name, uri: uri, kind: kind)
        _ = try store.mutateManifest { manifest in
            try WorkspaceCordon(manifest.node).check(workspace)
            manifest.workspaces.append(workspace)
        }
        printID("Added workspace", workspaceID, writeOutput: writeOutput)
    }

    public static func updateWorkspace(id: String, name: String?, uri: String?, store: CLIConfigurationStore) throws {
        let workspaceID = try parseID(id, kind: "workspace")
        _ = try store.mutateManifest { manifest in
            guard let index = manifest.workspaces.firstIndex(where: { $0.id == workspaceID }) else { throw CLIConfigurationError.resourceNotFound(kind: "workspace", id: workspaceID) }
            if let name { manifest.workspaces[index].name = name }
            if let uri {
                manifest.workspaces[index].uri = uri
                try WorkspaceCordon(manifest.node).check(manifest.workspaces[index])
            }
        }
    }

    public static func removeWorkspace(id: String, store: CLIConfigurationStore) throws {
        let workspaceID = try parseID(id, kind: "workspace")
        _ = try store.mutateManifest { manifest in
            guard manifest.workspaces.contains(where: { $0.id == workspaceID }) else { throw CLIConfigurationError.resourceNotFound(kind: "workspace", id: workspaceID) }
            let references = manifest.timelines.flatMap { timeline in
                timeline.attachments.contains { $0.workspaceID == workspaceID && $0.scope == .local } ? ["timeline \(timeline.id.uuidString.lowercased())"] : []
            }
            guard references.isEmpty else { throw CLIConfigurationError.resourceReferenced(kind: "workspace", id: workspaceID, references: references) }
            manifest.workspaces.removeAll { $0.id == workspaceID }
        }
    }

    private static func parseID(_ raw: String, kind: String) throws -> UUID {
        guard let id = UUID(uuidString: raw) else { throw CLIConfigurationError.invalidArgument("Invalid \(kind) UUID '\(raw)'.") }
        return id
    }


    private static func printID(_ label: String, _ id: UUID, writeOutput: (String) -> Void = { print($0) }) {
        writeOutput("\(label): \(id.uuidString.lowercased())")
    }

    private static func initializationSummary(_ manifest: NodeManifest) -> String {
        var lines = [
            "Initialized configuration.",
            "node: \(manifest.node.id.uuidString.lowercased())",
            "runtime-instance: \(manifest.runtimeInstances[0].id.uuidString.lowercased())",
            "timeline: \(manifest.timelines[0].id.uuidString.lowercased())",
        ]
        if let workspace = manifest.workspaces.first {
            lines.append("workspace: \(workspace.id.uuidString.lowercased())")
        }
        return lines.joined(separator: "\n")
    }

    private static func humanDescription(_ manifest: NodeManifest) -> String {
        var lines = [
            "schemaVersion = \(manifest.schemaVersion)",
            "node.id = \(manifest.node.id.uuidString.lowercased())",
            "node.logLevel = \(manifest.node.logLevel)",
            "broker.transport = \((manifest.broker.transport ?? .mqtt).rawValue)",
            "broker.host = \(manifest.broker.host)",
            "broker.port = \(manifest.broker.port)",
            "broker.namespace = \(manifest.broker.namespace)",
            "mqtt.host = \(manifest.broker.host)",
            "mqtt.port = \(manifest.broker.port)",
            "mqtt.namespace = \(manifest.broker.namespace)",
        ]
        if let label = manifest.node.label { lines.append("node.label = \(label)") }
        if let seconds = manifest.node.permissionTimeoutSeconds { lines.append("node.permissionTimeoutSeconds = \(seconds)") }
        for path in manifest.node.cordonedPaths ?? [] { lines.append("node.cordonedPaths = \(path)") }
        if let username = manifest.broker.username { lines.append("broker.username = \(username)") }
        if manifest.broker.password != nil { lines.append("broker.password = <redacted>") }
        for runtimeInstance in manifest.runtimeInstances {
            lines.append("runtime-instance \(runtimeInstance.id.uuidString.lowercased()) = \(runtimeInstance.name) default=\(runtimeInstance.defaultTimelineID.uuidString.lowercased())")
            if !runtimeInstance.description.isEmpty { lines.append("  description = \(runtimeInstance.description)") }
            lines.append("  backend.kind = \(runtimeInstance.backend.kind)")
            // Redaction is structural: anything in `secrets` is hidden, whatever
            // its name and whatever kind declared it. A new backend's secret is
            // therefore redacted without a CLI change.
            for key in runtimeInstance.backend.settings.keys.sorted() {
                let value = runtimeInstance.backend.settings[key]?.stringValue ?? ""
                lines.append("  backend.\(key) = \(value)")
            }
            for key in runtimeInstance.backend.secrets.keys.sorted() {
                lines.append("  backend.\(key) = <redacted>")
            }
        }
        for timeline in manifest.timelines {
            lines.append("timeline \(timeline.id.uuidString.lowercased()) = \(timeline.title)")
            if let operatorID = timeline.runtimeInstanceID { lines.append("  operator = \(operatorID.uuidString.lowercased())") }
            for attachment in timeline.attachments {
                let scope = attachment.scope.rawValue
                let uri = attachment.uri.map { " \($0)" } ?? ""
                lines.append("  workspace = \(attachment.workspaceID.uuidString.lowercased()) [\(scope)]\(uri)")
            }
        }
        for workspace in manifest.workspaces { lines.append("workspace \(workspace.id.uuidString.lowercased()) = \(workspace.name) \(workspace.uri)") }
        return lines.joined(separator: "\n")
    }
}
