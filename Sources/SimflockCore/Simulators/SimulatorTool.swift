import Foundation

/// How simflock starts one of the two simulator tools, and the failures every call shares.
struct SimulatorTool: Sendable {
    /// `simctl` or `simslim`, for messages.
    let name: String
    let executable: URL
    /// Arguments put before each call's own (`["simctl"]` behind `xcrun`).
    let prefix: [String]
    let runner: any ProcessRunner
    /// The child's environment; nil inherits simflock's, `DEVELOPER_DIR` included.
    let childEnvironment: [String: String]?
    /// What a timeout ends (see `Simctl` and `SimSlim`).
    let killScope: KillScope

    func request(_ arguments: [String], timeout: Double? = nil) -> ProcessRequest {
        ProcessRequest(
            executable: executable, arguments: prefix + arguments, environment: childEnvironment, timeout: timeout,
            killScope: killScope
        )
    }

    /// Runs one call. Throws for what no caller can act on: the tool cannot start (`setup`),
    /// Xcode is not usable (`setup`), CoreSimulator is out of reach (`sandboxed`), or the call
    /// ran past `timeout` (`timeoutError`). Any other exit is returned for the caller to read.
    func run(
        _ arguments: [String], timeout: Double? = nil, timeoutError: (() -> SimflockError)? = nil
    ) throws(SimflockError) -> ProcessResult {
        let result: ProcessResult
        do {
            result = try runner.run(request(arguments, timeout: timeout))
        } catch {
            throw SimflockError(.setup, message: "Cannot run \(name) (\(executable.path(percentEncoded: false))): \(error).")
        }
        if result.timedOut {
            throw timeoutError?() ?? SimflockError(.internal, message: "\(display(arguments)) ran past its time limit.")
        }
        if result.succeeded { return result }
        let stderr = result.stderrText
        if SandboxErrors.isSandboxText(stderr) { throw SandboxErrors.simulatorAccess(tool: name) }
        if stderr.contains("xcrun: error:") {
            throw SimflockError(
                .setup,
                message: "Xcode is not usable for simctl: \(Self.firstLine(stderr)). Install Xcode 27 and select it "
                    + "with xcode-select, or set DEVELOPER_DIR."
            )
        }
        return result
    }

    /// One call within `seconds`; past it, `id`, naming the call.
    func timed(_ arguments: [String], _ seconds: Double, _ id: ErrorID) throws(SimflockError) -> ProcessResult {
        try run(arguments, timeout: seconds) {
            SimflockError(
                id, message: "\(display(arguments)) took more than \(String(format: "%g", seconds)) s; the simulator may be wedged."
            )
        }
    }

    /// A failed call as an error with the given identifier, naming the command and its stderr.
    func failure(_ id: ErrorID, _ arguments: [String], _ result: ProcessResult, what: String? = nil) -> SimflockError {
        var detail = result.signaled ? "killed by signal \(result.status)" : "exit \(result.status)"
        let line = Self.firstLine(result.stderrText.isEmpty ? result.stdoutText : result.stderrText)
        if !line.isEmpty { detail += ": \(line)" }
        let lead = what.map { "\($0) failed" } ?? "\(display(arguments)) failed"
        return SimflockError(id, message: "\(lead) (\(display(arguments)), \(detail)).")
    }

    func display(_ arguments: [String]) -> String {
        ([name] + arguments).joined(separator: " ")
    }

    /// The most telling stderr line: the first that is not simctl's generic preamble.
    static func firstLine(_ text: String) -> String {
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return lines.first { !$0.hasPrefix("An error was encountered processing the command") } ?? lines.first ?? ""
    }

    /// An override path from the environment, relative to the working folder; nil when unset.
    static func overridePath(_ variable: String, environment: some Environment) -> URL? {
        guard let value = environment.value(variable), !value.isEmpty else { return nil }
        let expanded = (value as NSString).expandingTildeInPath
        return URL(filePath: expanded, directoryHint: .notDirectory, relativeTo: environment.currentDirectory)
            .standardizedFileURL
    }
}
