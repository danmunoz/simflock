import ArgumentParser
import SimflockCore

struct DoctorCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "doctor",
        abstract: "Check the Mac, the pool and each setup item, and name the setup command for any missing.",
        discussion: "Reports the tools and their versions, Xcode, runtimes, this folder's manifest and project, the "
            + "default device, the budget, free disk and the pool's size, pool simulators on missing runtimes, dedicated "
            + "simulators on older runtimes, and each setup item per agent found. It writes no setup item and never edits "
            + "an agent's settings."
    )

    @Flag(help: "Repair what broke: delete pool simulators on missing runtimes, relink a broken skill link.")
    var fix = false

    func run() throws {
        throw SimflockError.notBuiltYet(command: "doctor")
    }
}
