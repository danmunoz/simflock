import ArgumentParser
import SimflockCore

struct UninstallCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "uninstall",
        abstract: "Undo setup, and delete the simulators simflock created and its state.",
        discussion: "Deletes the simulators simflock created (dedicated ones listed first: they may hold a sign-in), "
            + "stray simulators named like simflock's, the skill links and the hook and sandbox entries setup wrote, the "
            + "config file, and the state folder. Run it before brew uninstall. In a terminal it lists everything and asks; "
            + "otherwise it needs --yes. It refuses while claims are live, unless --force."
    )

    @Flag(help: "Release live claims first.")
    var force = false

    @Flag(help: "List what it would delete and change nothing.")
    var dryRun = false

    @Flag(help: "Do not ask; needed when not run in a terminal.")
    var yes = false

    func run() throws {
        throw SimflockError.notBuiltYet(command: "uninstall")
    }
}
