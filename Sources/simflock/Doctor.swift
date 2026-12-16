import ArgumentParser
import Foundation
import SimflockCore

struct DoctorCommand: LockingCommand {
    static let configuration = CommandConfiguration(
        commandName: "doctor",
        abstract: "Diagnose this Mac, this project and the pool; --fix repairs only what broke.",
        discussion: "Prints one JSON object: ok, problems (each with the error a claim would print, or a fix), warnings, "
            + "the tools and their versions, Xcode, the runtimes, this project and its manifest, the config file, memory "
            + "and disk, the pool (simulators on runtimes that are no longer installed, dedicated ones on older runtimes, "
            + "strays named like a dedicated simulator), each setup item's state per agent with the command that sets it "
            + "up, and the claims whose flags differ from the manifest. It exits 0 whatever it finds. It writes no setup "
            + "item and never edits an agent's settings; simflock setup does that."
    )

    @Flag(help: ArgumentHelp(
        "Repair what broke: delete the pool simulators whose runtime is no longer installed (never a dedicated one, "
            + "never one a claim holds), and point a skill link whose destination is gone at the skill folder again."
    ))
    var fix = false

    @Option(help: ArgumentHelp(
        "Record the listed simulator with exactly this name (simflock <project> <set>) as that project's dedicated "
            + "simulator. For a signed-in simulator whose record was lost; doctor lists the ones it found.",
        valueName: "name"
    ))
    var adopt: String?

    @Flag(help: "Print text instead of JSON.")
    var human = false

    func run(_ dependencies: Dependencies, commandLine: String) throws {
        let report = try SimflockCore.DoctorCommand.run(
            dependencies, host: Self.host, request: .init(fix: fix, adopt: adopt), commandLine: commandLine
        )
        let home = dependencies.environment.homeDirectory.path(percentEncoded: false)
        Output.writeStdout(human ? report.text(home: home, width: Terminal.reportWidth, style: Terminal.style) : Output.successLine(report.json))
    }

    /// What only the running binary knows: its version, its architecture and the macOS it runs on.
    static var host: SimflockCore.DoctorCommand.Host {
        #if arch(arm64)
        let architecture = "arm64"
        #else
        let architecture = "x86_64"
        #endif
        let system = ProcessInfo.processInfo.operatingSystemVersion
        let macOS = "\(system.majorVersion).\(system.minorVersion)" + (system.patchVersion == 0 ? "" : ".\(system.patchVersion)")
        return .init(version: SimflockVersion.display(stamp: BuildStamp.embedded), architecture: architecture, macOS: macOS)
    }
}
