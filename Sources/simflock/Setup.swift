import ArgumentParser
import Foundation
import SimflockCore

extension Harness: ExpressibleByArgument {}

struct SetupCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "setup",
        abstract: "Set up the config file, and per agent the skill link, hooks and sandbox rule.",
        discussion: "In a terminal with no item flag it shows a checklist; otherwise it does what the flags name and "
            + "prints one JSON object. With no item flag it sets up the config file only. None of it is needed for a "
            + "claim outside a sandbox. A file it changes is copied to <file>.bak first.\n\n"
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

    @Option(help: "The device type to store as defaultDevice (default: the automatic one).")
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
        try SetupChecklistSession(planner: planner, request: request, yes: yes).run()
    }

    /// Never a prompt unless a terminal and no item flag: removing is what the flag asked for.
    func runRemove() throws {
        let remover = SetupRemover(try Live.dependencies())
        let asks = Terminal.isInteractive && !request.hasItemFlag && !yes && !dryRun
        let removal = try SimflockCore.SetupCommand.remove(request, remover: remover) { plan in
            guard asks else { return true }
            Output.writeStdout("\n" + plan.changes.joined(separator: "\n") + "\n\n")
            return SetupChecklistSession.ask("Remove these?")
        }
        Output.writeStdout(removal.json().compact + "\n")
    }
}

/// The checklist in a terminal, through `Terminal.form`.
struct SetupChecklistSession {
    let planner: SetupPlanner
    let request: SimflockCore.SetupCommand.Request
    let yes: Bool

    func run() throws {
        let device = try planner.device(request.defaultDevice)
        var checklist = SetupChecklist(
            agents: planner.agents, devices: planner.deviceChoices, device: device,
            states: try SimflockCore.SetupCommand.states(planner: planner, device: device),
            paths: Dictionary(uniqueKeysWithValues: planner.allItems.map { ($0, planner.path($0).path(percentEncoded: false)) })
        )
        guard try Self.choose(&checklist, planner: planner) == .confirmed else {
            Output.writeStdout("simflock setup cancelled; nothing changed.\n")
            return
        }
        let chosen = planner.allItems.filter(checklist.selected.contains)
        var replace: Set<SetupItemID> = []
        for item in chosen {
            guard case let .different(what) = checklist.states[item] else { continue }
            let who = item.harness.map { "\($0.displayName) " } ?? ""
            if Self.ask("\(who)\(item.title.lowercased()) at \(planner.path(item).path(percentEncoded: false)) is \(what). Replace it?") {
                replace.insert(item)
            }
        }
        let plan = try planner.plan(chosen, device: checklist.device, replace: replace)
        Output.writeStdout("\n" + SimflockCore.SetupCommand.changes(plan).joined(separator: "\n") + "\n\n")
        var done = plan
        if plan.files.isEmpty, plan.links.isEmpty {
            Output.writeStdout("Nothing to write.\n\n")
        } else if request.dryRun {
            Output.writeStdout("Dry run: nothing written.\n\n")
        } else if yes || Self.ask("Write these changes?") {
            done = try planner.apply(plan)
        } else {
            Output.writeStdout("Nothing written.\n")
            return
        }
        Output.writeStdout(try SimflockCore.SetupCommand.summary(planner: planner, device: checklist.device, plan: done))
    }

    /// Draws and reads keys until Return or a cancel key; the terminal is restored on every path.
    static func choose(_ checklist: inout SetupChecklist, planner: SetupPlanner) throws -> SetupChecklist.Outcome {
        var current = checklist
        let outcome = try Terminal.form(lines: { current.lines() }) { key in
            let device = current.device
            let outcome = current.handle(key)
            if current.device != device {
                current.states[.config] = try planner.state(.config, device: current.device)
            }
            return outcome
        }
        checklist = current
        return outcome
    }

    static func ask(_ question: String) -> Bool {
        Terminal.ask(question)
    }
}
