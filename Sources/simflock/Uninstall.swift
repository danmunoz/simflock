import ArgumentParser
import Foundation
import SimflockCore

struct UninstallCommand: LockingCommand {
    static let configuration = CommandConfiguration(
        commandName: "uninstall",
        abstract: "Undo setup and delete simflock's simulators, config file and state; Homebrew's files stay.",
        discussion: "It deletes, in this order: the simulators simflock recorded (dedicated ones first: they may hold a "
            + "sign-in), the simulators named like simflock's that it has no record of (listed apart), the skill links "
            + "that point at simflock's skill folder, the hooks and sandbox rules setup wrote in agent settings and "
            + "Codex's /hooks trust of its hook in ~/.codex/config.toml (a file is copied to <file>.bak first), the "
            + "config file, and last the state folder. Anything else at those paths "
            + "is listed and kept. Then it lists the .simflock.json manifests it leaves in the checkouts it recorded. In a "
            + "terminal it shows all of this and asks, and asks again for each agent's settings; without a terminal it "
            + "needs --yes and prints one JSON object. It refuses while claims are live, and inside a Claude Code or "
            + "Codex session (owner_only): there only --dry-run works. Run it before brew uninstall."
    )

    @Flag(help: "Release live claims first. This ends the work of the agents that hold them.")
    var force = false

    @Flag(help: "List what it would delete and change nothing.")
    var dryRun = false

    @Flag(help: "Do not ask. Without a terminal, uninstall deletes nothing unless this is given.")
    var yes = false

    func run(_ dependencies: Dependencies, commandLine: String) throws {
        let request = SimflockCore.UninstallCommand.Request(dryRun: dryRun, force: force)
        // Before the flags are judged: an agent told "only with --yes" would add it.
        try SimflockCore.UninstallCommand.refuseAgents(dependencies, request: request)
        guard Terminal.isInteractive else {
            guard yes || dryRun else {
                throw SimflockError(
                    .usage,
                    message: "simflock uninstall deletes simflock's simulators, its entries in agent settings, its config "
                        + "file and its state. Without a terminal it does that only with --yes. --dry-run lists what it would "
                        + "delete.",
                    next: "simflock uninstall --dry-run"
                )
            }
            let report = try SimflockCore.UninstallCommand.run(dependencies, request: request, commandLine: commandLine)
            Output.writeStdout(Output.successLine(report.json))
            return
        }
        let home = dependencies.environment.homeDirectory.path(percentEncoded: false)
        let width = Terminal.reportWidth
        let style = Terminal.style
        let report = try SimflockCore.UninstallCommand.run(dependencies, request: request, commandLine: commandLine) { plan in
            Output.writeStdout(plan.text(home: home, width: width, style: style) + "\n")
            guard plan.hasWork, !yes else { return .yes }
            guard Terminal.ask("Delete all of this?") else { return .no }
            var settings: Set<Harness> = []
            for harness in Harness.allCases where plan.files.contains(where: {
                $0.harness == harness && UninstallReport.settingsItems.contains($0.item) && $0.result == "would_remove"
            }) {
                if Terminal.ask("Remove simflock's entries from \(harness.displayName)'s settings (a .bak copy is kept)?") {
                    settings.insert(harness)
                }
            }
            return .init(proceed: true, settings: settings)
        }
        switch report.result {
        case .wouldDelete:
            Output.writeStdout(report.text(home: home, width: width, style: style) + "\n Dry run: nothing deleted.\n")
        case .cancelled:
            Output.writeStdout("simflock uninstall cancelled; nothing changed.\n")
        case .done, .incomplete:
            Output.writeStdout("\n" + report.text(home: home, width: width, style: style))
        }
    }
}
