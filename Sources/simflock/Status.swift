import ArgumentParser
import SimflockCore

struct StatusCommand: LockingCommand {
    static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Show simulators, claims, leases and memory against the budget.",
        discussion: "Prints one JSON object: the simulators, the claims with their IDs, checkouts, identities, owners and "
            + "leases, memory against the budget, free disk and the pool's size, and dedicated simulators on an older "
            + "runtime. Run it before reporting that everything is released."
    )

    @Flag(help: "Print a table instead of JSON.")
    var human = false

    @OptionGroup var agent: AgentOption

    func run(_ dependencies: Dependencies, commandLine: String) throws {
        if let agent = agent.agent { _ = try AgentArgument(parsing: agent) }
        let report = try SimflockCore.StatusCommand.run(dependencies, commandLine: commandLine)
        let home = dependencies.environment.homeDirectory.path(percentEncoded: false)
        Output.writeStdout(human ? report.table(home: home, width: Terminal.reportWidth, style: Terminal.style) : Output.successLine(report.json))
    }
}
