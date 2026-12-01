import ArgumentParser
import SimflockCore

struct ReleaseCommand: LockingCommand {
    static let configuration = CommandConfiguration(
        commandName: "release",
        abstract: "Give back a claim of this caller: reset, kept warm.",
        discussion: "Run the claim's release field: --claim <id> releases that claim from any folder, if it is this "
            + "caller's (or, for a session's main agent, one of its subagents'); with no session, any claim (simflock "
            + "status lists them). Selectors instead (the same set, --name, --device and --runtime as the claim) match a "
            + "claim of this caller, else of this session, else (with no session) of this checkout. No such claim: exit 0, "
            + "with the claims this checkout holds and this caller's claims from other folders, and the release command "
            + "for each."
    )

    @OptionGroup var selectors: Selectors

    @Option(help: "The UDID of the claimed simulator, to tell two matching claims apart.")
    var udid: String?

    @Flag(help: "Shut the simulator down instead of keeping it warm.")
    var shutdown = false

    @Option(name: .customLong("claim"), help: ArgumentHelp("Release this claim, from any folder.", valueName: "id"))
    var claimID: String?

    @OptionGroup var agent: AgentOption

    func run(_ dependencies: Dependencies, commandLine: String) throws {
        let arguments = ReleaseArguments(
            set: selectors.set, name: selectors.name, device: selectors.device, runtime: selectors.runtime, udid: udid,
            shutdown: shutdown, claimID: claimID, agent: agent.agent
        )
        let result = try SimflockCore.ReleaseCommand.run(dependencies, arguments: arguments, commandLine: commandLine)
        Output.writeStdout(Output.successLine(result.json))
    }
}
