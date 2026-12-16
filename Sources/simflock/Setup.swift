import ArgumentParser
import Foundation
import SimflockCore

extension Harness: ExpressibleByArgument {}

struct SetupCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "setup",
        abstract: "Set up the config file, and per agent the skill link, hooks and sandbox rule.",
        discussion: "In a terminal with no item flag it takes three steps: Agents (tick what simflock adds to each agent), "
            + "Default device, and a Review of every change before anything is written. With an item flag, or with no "
            + "terminal, it does what the flags name and prints one JSON object (with no item flag and no terminal, "
            + "that sets up the config file only). None of it is needed for a claim outside a sandbox. A file it changes is copied to "
            + "<file>.bak first.\n\n"
            + SetupTexts.all(wrappers: AgentRewrite.wrappers)
    )

    @Flag(help: "The config file, and the skill, hooks and sandbox rule for every agent found.")
    var recommended = false

    @Flag(help: "Link the skill into each agent's skill folder.")
    var skill = false

    @Flag(help: "Add the simflock hook to each agent's settings.")
    var hooks = false

    @Flag(help: "Add the sandbox rule that lets simflock run outside each agent's sandbox.")
    var sandbox = false

    @Option(help: "An agent to set up (repeatable; default: every agent found).")
    var harness: [Harness] = []

    @Option(help: ArgumentHelp("The device type to store as defaultDevice (default: the automatic one).", valueName: "device"))
    var defaultDevice: String?

    @Flag(help: "Replace an item that is set up differently.")
    var overwrite = false

    @Flag(help: "Report what it would write and change nothing.")
    var dryRun = false

    @Flag(help: "Do not ask for the last confirmation in a terminal.")
    var yes = false

    @Flag(help: "Undo what setup wrote: the skill links, hooks, sandbox rules (all, or the ones named); the config file stays.")
    var remove = false

    var request: SimflockCore.SetupCommand.Request {
        .init(
            recommended: recommended, skill: skill, hooks: hooks, sandbox: sandbox, harnesses: harness,
            defaultDevice: defaultDevice, overwrite: overwrite, dryRun: dryRun, remove: remove
        )
    }

    func run() throws {
        if remove {
            try runRemove()
            return
        }
        let planner = try SetupPlanner(try Live.dependencies())
        if request.hasItemFlag || !Terminal.isInteractive {
            let plan = try SimflockCore.SetupCommand.headless(request, planner: planner)
            Output.writeStdout(plan.json().compact + "\n")
            return
        }
        try SetupSession(planner: planner, request: request, yes: yes).run()
    }

    /// In a terminal with no item flag: the review, the question and the result as text. Otherwise
    /// the JSON, with no prompt: removing is what the flag asked for.
    func runRemove() throws {
        let remover = SetupRemover(try Live.dependencies())
        if Terminal.isInteractive, !request.hasItemFlag {
            try SetupRemoveSession(remover: remover, request: request, yes: yes).run()
            return
        }
        let removal = try SimflockCore.SetupCommand.remove(request, remover: remover)
        Output.writeStdout(removal.json().compact + "\n")
    }
}
