import ArgumentParser
import Foundation
import SimflockCore

struct InitCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "init",
        abstract: "Write or update this project's .simflock.json: the device, runtime and default set of a plain claim.",
        discussion: "In a terminal with no value flag it shows a form; otherwise it sets what the flags name and prints one "
            + "JSON object. In a linked worktree it writes the main worktree's file by default (every worktree reads "
            + "it), or this checkout's with --here. Every value is checked against the installed device types and "
            + "runtimes. It never runs git: show the owner the file, then commit it or ignore it. Locale, appearance and "
            + "permissions are not manifest keys; they stay in the project's own test setup."
    )

    @Option(help: "The device type, by name or identifier, such as \"iPhone 18 Pro Max\".")
    var device: String?

    @Option(help: "The runtime, as a version such as 27.2 or a runtime identifier.")
    var runtime: String?

    @Option(name: .customLong("default"), help: ArgumentHelp(
        "The set a claim uses when it names none: \(ServiceSet.names.joined(separator: ", ")).", valueName: "set"
    ))
    var defaultSet: String?

    @Option(help: "The project name, for the account simulator and status (default: derived from the folders).")
    var name: String?

    @Option(help: ArgumentHelp("Remove a key: name, device, runtime or default (repeatable).", valueName: "key"))
    var unset: [String] = []

    @Flag(help: "Write this checkout's own file, which replaces the main worktree's here.")
    var here = false

    @Flag(help: "Write the main worktree's file, which every worktree reads.")
    var main = false

    @Flag(help: "Report what it would write and change nothing.")
    var dryRun = false

    @Flag(help: "Do not ask for the last confirmation in a terminal.")
    var yes = false

    var request: SimflockCore.InitCommand.Request {
        .init(
            device: device, runtime: runtime, defaultSet: defaultSet, name: name, unset: unset, here: here, main: main,
            dryRun: dryRun
        )
    }

    func run() throws {
        let planner = try InitPlanner(try Live.dependencies())
        let request = request
        if request.hasValueFlag || !Terminal.isInteractive {
            let plan = try SimflockCore.InitCommand.headless(request, planner: planner)
            Output.writeStdout(SimflockCore.InitCommand.json(plan, request: request).compact + "\n")
            return
        }
        try InitFormSession(planner: planner, request: request, yes: yes).run()
    }
}

/// The form in a terminal: the header and a first question, the form, the name, the change, a
/// last question.
struct InitFormSession {
    let planner: InitPlanner
    let request: SimflockCore.InitCommand.Request
    let yes: Bool

    func run() throws {
        Output.writeStdout(SimflockCore.InitCommand.header(planner: planner).joined(separator: "\n") + "\n\n")
        guard Terminal.ask("Configure simflock for this project?", defaultYes: true) else {
            Output.writeStdout("simflock init cancelled; nothing changed.\n")
            return
        }
        Output.writeStdout("\n")
        let location = try planner.location(here: request.here, main: request.main)
        var form = InitForm(planner: planner, values: InitValues(planner.current), location: location)
        let outcome = try Terminal.form(lines: { form.lines() }) { key in form.handle(key) }
        guard outcome == .confirmed else {
            Output.writeStdout("simflock init cancelled; nothing changed.\n")
            return
        }
        var values = form.values
        let project = planner.current?.name ?? planner.checkout.project
        let name = Terminal.prompt("Project name", default: project)
        if let warning = SimflockCore.InitCommand.nameWarning(from: project, to: name) {
            Output.writeStdout(warning + "\n")
        }
        values.name = name
        let plan = try planner.plan(values, at: form.location)
        Output.writeStdout("\n" + SimflockCore.InitCommand.changes(plan).joined(separator: "\n") + "\n\n")
        var done = plan
        if plan.result == .unchanged {
            // Nothing to write; the summary still says what a claim here gets.
        } else if request.dryRun {
            Output.writeStdout("Dry run: nothing written.\n\n")
        } else if yes || Terminal.ask("Write \(plan.file.path(percentEncoded: false))?") {
            done = try planner.apply(plan)
            Output.writeStdout("Written.\n\n")
        } else {
            Output.writeStdout("Nothing written.\n")
            return
        }
        Output.writeStdout(SimflockCore.InitCommand.summary(done))
    }
}
