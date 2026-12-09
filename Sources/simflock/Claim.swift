import ArgumentParser
import SimflockCore

struct ClaimCommand: LockingCommand {
    static let configuration = CommandConfiguration(
        commandName: "claim",
        abstract: "Get a simulator, or the claim this caller already has (and renew its lease).",
        discussion: "Prints one JSON object: udid, name, set, device, runtime, destination, leaseMinutes, resumed, "
            + "needsSignIn, agent, release, otherClaims, appInstalled (with --app; appElsewhere when false, projectApps when no simulator has it), overBudget (with "
            + "budgetGB, usedGB and others when true: tell the owner). Point "
            + "every tool at destination (id=<udid>), and run the command in release on every exit path. The same claim "
            + "again renews the lease. A failure is one JSON object on stderr: follow its action (retry, tell_owner, "
            + "fix_command); never boot a simulator outside the pool instead."
    )

    @OptionGroup var selectors: Selectors

    @Flag(help: "Erase the simulator before handing it out; install the app again afterwards. Refused on account.")
    var erase = false

    @Option(help: ArgumentHelp(
        "Prefer a free simulator that already has this app (bundle ID, matched ignoring case) installed, even a shut-down one over a warm "
            + "one. A preference only: appInstalled in the output says whether this simulator has it, and when it "
            + "does not, appElsewhere lists the ones that do; it may still be logged out. Not part of the claim: "
            + "release takes no --app. Ignored on account, with --erase and on a resumed claim.",
        valueName: "bundle-id"
    ))
    var app: String?

    @OptionGroup var agent: AgentOption

    func run(_ dependencies: Dependencies, commandLine: String) throws {
        let arguments = ClaimArguments(
            set: selectors.set, name: selectors.name, device: selectors.device, runtime: selectors.runtime, erase: erase,
            app: app, agent: agent.agent
        )
        let result = try SimflockCore.ClaimCommand.run(dependencies, arguments: arguments, commandLine: commandLine)
        Output.writeStdout(Output.successLine(result.json))
    }
}
