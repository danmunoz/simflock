import ArgumentParser
import Foundation
import SimflockCore

@main
enum Main {
    static func main() {
        exit(CommandLineRunner.run(Array(CommandLine.arguments.dropFirst())))
    }
}

/// A command that takes the state lock and reconciles. It gets the real
/// dependencies, built once here, and the command line for the `next` of a `retry` error.
protocol LockingCommand: ParsableCommand {
    func run(_ dependencies: Dependencies, commandLine: String) throws
}

extension LockingCommand {
    func run() throws {
        try run(try Live.dependencies(), commandLine: CommandSkeleton.commandLine(Array(CommandLine.arguments.dropFirst())))
    }
}

/// The real implementations of everything Core reaches outside itself.
enum Live {
    /// This process's development trace, or nil when it is off (`TraceLog.from`).
    static let trace: TraceLog? = TraceLog.from(environment: SystemEnvironment(), clock: SystemClock(), pid: getpid())

    static func dependencies() throws -> Dependencies {
        let environment = SystemEnvironment()
        let runner: any ProcessRunner = trace.map { TracingProcessRunner(base: FoundationProcessRunner(), trace: $0) }
            ?? FoundationProcessRunner()
        return Dependencies(
            environment: environment,
            processTable: SystemProcessTable(),
            runner: runner,
            clock: SystemClock(),
            physicalMemoryBytes: SystemMemory.physicalBytes(environment: environment),
            freeDiskBytes: { SystemDisk.freeBytes(at: environment.homeDirectory) },
            memoryPressure: { SystemMemoryPressure.current(environment: environment) },
            executableURL: Bundle.main.executableURL,
            timing: try Timing.from(environment: environment),
            trace: trace
        )
    }
}

/// Parses, runs the command, and turns every failure into the stderr JSON contract.
enum CommandLineRunner {
    static func run(_ arguments: [String]) -> Int32 {
        let started = Date()
        let isHook = arguments.first == "hook"
        // The PreToolUse hook runs on every Bash call of every agent: it gets no `start` line,
        // and a `command` line only when it was slow.
        if !isHook { Live.trace?.write("start", CommandTrace.startFields(arguments)) }
        var failure: String?
        let code = run(arguments, failure: &failure)
        let seconds = TraceLog.seconds(from: started, to: Date())
        if !isHook || seconds >= CommandTrace.slowHookSeconds {
            var fields: [(String, JSONValue)] = [
                ("command", .string(arguments.first ?? "")), ("exitCode", .int(Int(code))), ("seconds", .double(seconds)),
            ]
            if let failure { fields.append(("error", .string(failure))) }
            Live.trace?.write("command", fields)
        }
        return code
    }

    private static func run(_ arguments: [String], failure: inout String?) -> Int32 {
        do {
            var command = try Simflock.parseAsRoot(arguments)
            if let locking = command as? any LockingCommand {
                try locking.run(try Live.dependencies(), commandLine: CommandSkeleton.commandLine(arguments))
            } else {
                try command.run()
            }
            return 0
        } catch {
            failure = CommandTrace.failure(error)
            return report(error, arguments: arguments)
        }
    }

    private static func report(_ error: any Error, arguments: [String]) -> Int32 {
        if let error = error as? SimflockError {
            return fail(error)
        }
        switch Simflock.exitCode(for: error) {
        case .success:
            // --help, --version and `help`: plain text on stdout.
            let text = Simflock.fullMessage(for: error)
            Output.writeStdout(text.hasSuffix("\n") ? text : text + "\n")
            return 0
        case .validationFailure:
            return fail(SimflockError(.usage, message: Simflock.message(for: error), next: helpCommand(for: arguments)))
        default:
            return fail(Output.simflockError(for: error))
        }
    }

    private static func fail(_ error: SimflockError) -> Int32 {
        Output.writeStderr(Output.errorLine(error))
        return error.exitCode
    }

    /// `simflock <command> --help` when the first argument names a command, else `simflock --help`.
    private static func helpCommand(for arguments: [String]) -> String {
        let names = Simflock.configuration.subcommands.compactMap { $0.configuration.commandName }
        if let first = arguments.first, names.contains(first) {
            return "simflock \(first) --help"
        }
        return "simflock --help"
    }
}

/// The `start` and `command` lines of the development trace.
enum CommandTrace {
    /// A `hook` this slow gets a `command` line.
    static let slowHookSeconds = 0.5
    /// How many ancestors a `start` line names.
    static let ancestorCount = 4

    static func startFields(_ arguments: [String]) -> [(String, JSONValue)] {
        let environment = SystemEnvironment()
        var fields: [(String, JSONValue)] = [
            ("args", .array(arguments.map { .string($0) })),
            ("cwd", .string(environment.currentDirectory.path(percentEncoded: false))),
            ("version", .string(SimflockVersion.display(stamp: BuildStamp.embedded))),
            ("parents", .array(ancestors().map { .string($0) })),
        ]
        if let pressure = SystemMemoryPressure.current(environment: environment) { fields.append(("pressure", .string(pressure.name))) }
        return fields
    }

    /// `name(pid)` of the parent, its parent and so on: who ran this simflock.
    static func ancestors() -> [String] {
        let table = SystemProcessTable()
        var names: [String] = []
        var pid = getppid()
        while names.count < ancestorCount, pid > 1, case let .alive(entry) = table.lookup(pid: pid) {
            names.append("\(entry.name)(\(pid))")
            pid = entry.parentPID
        }
        return names
    }

    /// What a failed command reports, for its `command` line; nil for `--help` and `--version`.
    static func failure(_ error: any Error) -> String? {
        if let error = error as? SimflockError { return "\(error.id.rawValue): \(error.message)" }
        if Simflock.exitCode(for: error) == .success { return nil }
        return Simflock.message(for: error)
    }
}
