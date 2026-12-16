import ArgumentParser
import SimflockCore

struct Simflock: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "simflock",
        abstract: "A shared pool of slim iOS simulators for coding agents.",
        discussion: "People: run `simflock setup` once, then `simflock doctor --human` and `simflock status --human` to look around.\n\n"
            + "Agents: follow the simflock skill (`simflock setup --skill` links it). Every command prints JSON on stdout; a failure is "
            + "one JSON object on stderr with error, action, message and, where there is one, next.",
        version: SimflockVersion.display(stamp: BuildStamp.embedded),
        subcommands: [
            ClaimCommand.self,
            ReleaseCommand.self,
            StatusCommand.self,
            SetupCommand.self,
            InitCommand.self,
            DoctorCommand.self,
            UninstallCommand.self,
            HookCommand.self,
        ]
    )
}

/// The selectors `claim` and `release` share.
struct Selectors: ParsableArguments {
    @Argument(help: ArgumentHelp(
        "A service set: \(ServiceSet.names.joined(separator: ", ")) (default: the manifest's, else \(ServiceSet.default.rawValue)).",
        valueName: "set"
    ))
    var set: String?

    @Option(help: "A name that tells this caller's claims apart; each worker in a checkout passes its own.")
    var name: String?

    @Option(help: "A device type such as \"iPhone 18 Pro\" (default: the manifest's, the config's, else the newest iPhone).")
    var device: String?

    @Option(help: "A runtime such as 27.2 (default: the manifest's, else the newest that runs the device).")
    var runtime: String?
}

/// `--agent <session>/<agent>`, set by the hook. Never in `--help`: it is
/// the hook's, not the agent's.
struct AgentOption: ParsableArguments {
    @Option(help: ArgumentHelp("The caller's identity, set by the hook.", valueName: "session/agent", visibility: .private))
    var agent: String?
}
