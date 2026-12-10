import Foundation

/// What `simslim verify` found, told apart with the simulator's state: `verify` exits 1 for
/// drift and for a simulator that is not booted alike, and prints plain text on stderr for the
/// second even with `--json`.
public enum VerifyOutcome: Sendable, Equatable {
    case matches
    /// Booted, but its services differ from the profile. `missing`: should be disabled and are
    /// not (a stock simulator lists every one); `extra`: disabled beyond the profile.
    case drifted(missing: [String], extra: [String])
    /// Not booted (shut down, booting, shutting down): `verify` cannot read it. Not drift.
    case notBooted(SimulatorState)
    /// `verify` failed for another reason: unknown simulator, bad profile, a SimSlim error.
    case failed(String)
}

/// The SimSlim calls simflock makes: `on` and `verify`, always with a profile file, never `watch`.
public struct SimSlim: Sendable {
    /// Replaces the bundled SimSlim, for local builds and tests.
    public static let overrideVariable = "SIMFLOCK_SIMSLIM"
    /// The SimSlim minor version simflock is tested with: profiles and output change between
    /// minor versions, so `on` refuses any other.
    public static let testedVersion = "0.15"
    /// Where the formula installs SimSlim, relative to simflock's own binary.
    public static let bundledRelativePath = "../libexec/simslim"

    let simctl: Simctl
    let located: Result<SimulatorTool, SimflockError>

    /// `executableURL` is the running simflock binary (`Bundle.main.executableURL`); nil when
    /// unknown, which leaves only `SIMFLOCK_SIMSLIM`. A missing SimSlim fails at the first call.
    public init(
        runner: any ProcessRunner, environment: some Environment, executableURL: URL?, simctl: Simctl,
        childEnvironment: [String: String]? = nil
    ) {
        self.simctl = simctl
        located = Result { () throws(SimflockError) in
            let url = try Self.locate(environment: environment, executableURL: executableURL)
            // SimSlim runs `simctl` children of its own: a timeout ends its whole process group.
            return SimulatorTool(
                name: "simslim", executable: url, prefix: [], runner: runner, childEnvironment: childEnvironment,
                killScope: .processGroup
            )
        }
    }

    /// `SIMFLOCK_SIMSLIM` when set, else `../libexec/simslim` beside the real path of simflock's
    /// binary (Homebrew links `bin/simflock` to the Cellar, where `libexec` lives). Never a
    /// `simslim` on the PATH. Missing is `setup`.
    public static func locate(environment: some Environment, executableURL: URL?) throws(SimflockError) -> URL {
        if let override = SimulatorTool.overridePath(overrideVariable, environment: environment) {
            guard isExecutable(override) else {
                throw SimflockError(
                    .setup,
                    message: "\(overrideVariable) is \(override.path(percentEncoded: false)), which is not an executable file."
                )
            }
            return override
        }
        guard let executableURL else {
            throw SimflockError(.setup, message: "SimSlim is missing: simflock cannot tell where its own binary is.")
        }
        let bundled = executableURL.resolvingSymlinksInPath().deletingLastPathComponent()
            .appending(path: bundledRelativePath, directoryHint: .notDirectory).standardizedFileURL
        guard isExecutable(bundled) else {
            throw SimflockError(
                .setup,
                message: "SimSlim is missing: simflock expects it at \(bundled.path(percentEncoded: false)). "
                    + "Install simflock again (Scripts/install-local.sh), which links SimSlim there."
            )
        }
        return bundled
    }

    private static func isExecutable(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        let path = url.path(percentEncoded: false)
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && !isDirectory.boolValue
            && FileManager.default.isExecutableFile(atPath: path)
    }

    /// The SimSlim binary simflock runs.
    public func executable() throws(SimflockError) -> URL {
        try located.get().executable
    }

    /// SimSlim's own limits go explicitly, so they hold whatever its default or the
    /// environment's `SIMSLIM_BOOT_TIMEOUT` and `SIMSLIM_SPAWN_TIMEOUT` say: its spawn limit
    /// catches a stalled slim, and simflock's `callTimeouts.slim` is only a backstop over them.
    static func onArguments(udid: String, profile: URL) -> [String] {
        [
            "on", udid, "--profile", profile.path(percentEncoded: false),
            "--boot-timeout", duration(Timing.simslimBootLimit), "--spawn-timeout", duration(Timing.simslimSpawnLimit),
        ]
    }

    /// Whole seconds, as SimSlim's Go durations read them: `600s`.
    static func duration(_ seconds: Double) -> String { "\(Int(seconds.rounded()))s" }

    static func verifyArguments(udid: String, profile: URL) -> [String] {
        ["verify", udid, "--json", "--profile", profile.path(percentEncoded: false)]
    }

    /// `simslim on <udid> --profile <file>`, without `--preserve-boot-state`: writes the overrides
    /// while the simulator is off, then boots it slim, leaving it booted. A failure (SimSlim's own
    /// boot or spawn limit included), or a run past `callTimeouts.slim`, is `prepare_failed`. A run ended by someone else's signal is
    /// `preparing` instead: the simulator is left untouched or slim, and the same `claim` again
    /// continues the prepare.
    public func on(udid: String, profile: URL) throws(SimflockError) {
        let tool = try located.get()
        try checkVersion(tool)
        let arguments = Self.onArguments(udid: udid, profile: profile)
        let result = try tool.timed(arguments, simctl.callTimeouts.slim, .prepareFailed)
        if result.signaled {
            throw SimflockError(
                .preparing,
                message: "simslim on \(udid) was stopped by signal \(result.status) before it finished. "
                    + "Run the same command again: it continues the prepare."
            )
        }
        guard result.succeeded else { throw tool.failure(.prepareFailed, arguments, result, what: "Slimming \(udid)") }
    }

    /// `simslim --version` is `testedVersion` or one of its patch versions, else `setup`: a
    /// SimSlim upgraded after the install must not slim with profiles it reads differently.
    @discardableResult
    func checkVersion(_ tool: SimulatorTool) throws(SimflockError) -> String {
        let result = try tool.timed(["--version"], simctl.callTimeouts.verify, .setup)
        let found = Self.version(in: result.stdoutText)
        guard let found, found == Self.testedVersion || found.hasPrefix(Self.testedVersion + ".") else {
            throw SimflockError(
                .setup,
                message: "simflock is tested with SimSlim \(Self.testedVersion).x, and \(tool.executable.path(percentEncoded: false)) "
                    + "is \(found ?? "of an unknown version"). Install SimSlim \(Self.testedVersion).x, then run "
                    + "Scripts/install-local.sh again."
            )
        }
        return found
    }

    /// The version of the SimSlim simflock runs, for `doctor`; `setup` when it is missing or not
    /// a tested version, as `on` would fail.
    public func version() throws(SimflockError) -> String {
        try checkVersion(try located.get())
    }

    /// The first word of `--version`'s output that starts with a digit.
    static func version(in text: String) -> String? {
        text.split(whereSeparator: \.isWhitespace).first { $0.first?.isNumber == true }.map(String.init)
    }

    /// Runs `simslim verify --json`. Only a booted, slim simulator matches. Any other result is
    /// read with the simulator's state from `simctl list`, since `verify` exits 1 for drift and
    /// for a simulator that is not booted alike. The listing runs only then: under load it takes
    /// up to 12 s. A run past `callTimeouts.verify` is `prepare_failed`.
    public func verify(udid: String, profile: URL) throws(SimflockError) -> VerifyOutcome {
        let tool = try located.get()
        let result = try tool.timed(Self.verifyArguments(udid: udid, profile: profile), simctl.callTimeouts.verify, .prepareFailed)
        let outcome = Self.readVerify(result)
        if outcome == .matches { return .matches }
        guard let listed = try simctl.listDevices().simulator(udid: udid) else {
            return .failed("No simulator with UDID \(udid).")
        }
        guard listed.state == .booted else { return .notBooted(listed.state) }
        return outcome
    }

    /// Reads `verify --json`'s exit, stdout and stderr.
    static func readVerify(_ result: ProcessResult) -> VerifyOutcome {
        if let report = try? JSONDecoder().decode(VerifyReport.self, from: result.stdout) {
            if report.ok, result.succeeded { return .matches }
            if !report.ok { return .drifted(missing: report.missing ?? [], extra: report.extra ?? []) }
        }
        let stderr = result.stderrText
        // Shut down between the listing and `verify`: "simulator must be booted to read its
        // state (it is Shutdown)".
        if stderr.contains("must be booted") {
            let state = stderr.range(of: "(it is ").map { range in
                String(stderr[range.upperBound...].prefix { $0 != ")" })
            }
            return .notBooted(SimulatorState(simctl: state ?? "Shutdown"))
        }
        let line = SimulatorTool.firstLine(stderr.isEmpty ? result.stdoutText : stderr)
        return .failed(line.isEmpty ? "simslim verify exited \(result.status)." : line)
    }

    private struct VerifyReport: Decodable {
        var ok: Bool
        var missing: [String]?
        var extra: [String]?
    }
}
