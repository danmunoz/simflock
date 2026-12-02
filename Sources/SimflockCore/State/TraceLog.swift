import Foundation

/// `trace.jsonl` in the state folder: a development log of what each simflock process did and
/// how long it took, so a slow or failed run can be read without the agent's transcript. Unlike `events.jsonl` it is not a record of changes: it holds every
/// command (`start`, `command`), every `simctl` and SimSlim call (`run`), every state lock
/// (`lock`) and what each hook did (`hook`, see `HookTrace`). Lines carry `pid`, so a process's
/// lines here and in `events.jsonl` go together.
///
/// It is written without the state lock, one `O_APPEND` write per line, and never fails a
/// command: a line that cannot be written is dropped. It never creates the state folder. It
/// rotates at `rotateAtBytes` to `trace.1.jsonl`; two processes rotating at once can lose the
/// older file, which a development log can afford. Off by default: its lines hold arguments,
/// folders and process names. `"trace": true` in the config file turns it on, for every simflock
/// process on the Mac: an agent's command, a hook, a terminal. That file is the only switch.
public struct TraceLog: Sendable {
    public static let fileName = "trace.jsonl"
    public static let rotatedFileName = "trace.1.jsonl"
    public static let defaultRotateAtBytes = 5 * 1024 * 1024
    /// A state lock gets a `lock` line only when its wait or its hold took at least this long:
    /// a claim takes many brief ones for its busy marks.
    public static let lockSeconds = 0.05
    /// The most of a child's stdout or stderr a `run` line keeps: its end.
    public static let outputTailCharacters = 1000

    public let file: URL
    public let rotatedFile: URL
    public let rotateAtBytes: Int
    public let clock: any Clock
    private let folder: URL
    private let pid: Int32

    public init(folder: URL, clock: any Clock, pid: Int32, rotateAtBytes: Int = Self.defaultRotateAtBytes) {
        self.folder = folder
        file = folder.appending(path: Self.fileName, directoryHint: .notDirectory)
        rotatedFile = folder.appending(path: Self.rotatedFileName, directoryHint: .notDirectory)
        self.rotateAtBytes = rotateAtBytes
        self.clock = clock
        self.pid = pid
    }

    /// The trace for this environment's state folder, or nil unless the config file has
    /// `"trace": true`. A config file that does not read is off here; the command itself
    /// reports it.
    public static func from(environment: some Environment, clock: any Clock, pid: Int32) -> TraceLog? {
        let paths = Paths(environment: environment)
        guard (try? Config.load(paths: paths))?.trace == true else { return nil }
        return TraceLog(folder: paths.stateFolder, clock: clock, pid: pid)
    }

    public func line(_ kind: String, _ fields: [(String, JSONValue)]) -> String {
        let pairs: [(String, JSONValue)] = [
            ("time", .string(Milliseconds.format(clock.now()))),
            ("event", .string(kind)),
            ("pid", .int(Int(pid))),
        ] + fields
        return JSONValue.object(pairs).compact + "\n"
    }

    /// Appends one line. Never throws; does nothing when the state folder does not exist.
    public func write(_ kind: String, _ fields: [(String, JSONValue)]) {
        let folderPath = folder.path(percentEncoded: false)
        var folderInfo = stat()
        guard stat(folderPath, &folderInfo) == 0, folderInfo.st_mode & S_IFMT == S_IFDIR else { return }

        let bytes = Array(line(kind, fields).utf8)
        let path = file.path(percentEncoded: false)
        var info = stat()
        if stat(path, &info) == 0, info.st_size > 0, Int(info.st_size) + bytes.count > rotateAtBytes {
            _ = rename(path, rotatedFile.path(percentEncoded: false))
        }
        let fd = open(path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        defer { close(fd) }
        try? StateFiles.writeAll(bytes, to: fd, path: path)
    }

    /// Seconds from `start` to now, to the millisecond, never negative.
    public func seconds(since start: Date) -> Double {
        Self.seconds(from: start, to: clock.now())
    }

    public static func seconds(from start: Date, to end: Date) -> Double {
        max(0, (end.timeIntervalSince(start) * 1000).rounded() / 1000)
    }

    /// A line `simctl --set testing` prints on stderr on every call.
    static let noiseLinePrefixes = ["Using Parallel Testing Device Clones Device Set:"]

    /// The last `outputTailCharacters` of `text`, without known noise lines, trimmed, or nil when
    /// nothing is left.
    public static func tail(_ text: String) -> String? {
        let kept = text.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { line in !noiseLinePrefixes.contains { line.hasPrefix($0) } }
            .joined(separator: "\n")
        let trimmed = kept.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard trimmed.count > outputTailCharacters else { return trimmed }
        return "…" + trimmed.suffix(outputTailCharacters)
    }
}

/// Runs processes through `base` and writes a `run` line to the trace for each: the tool, its
/// arguments, how long it took and how it ended, with the end of its stderr, and of its stdout
/// when it failed or was slow.
public struct TracingProcessRunner: ProcessRunner {
    /// A call at least this long keeps its stdout tail too.
    public static let slowSeconds = 10.0

    public let base: any ProcessRunner
    public let trace: TraceLog

    public init(base: any ProcessRunner, trace: TraceLog) {
        self.base = base
        self.trace = trace
    }

    public func run(_ request: ProcessRequest) throws -> ProcessResult {
        let start = trace.clock.now()
        var fields: [(String, JSONValue)] = [
            ("tool", .string(request.executable.lastPathComponent)),
            ("args", .array(request.arguments.map { .string($0) })),
        ]
        if let timeout = request.timeout { fields.append(("timeout", .double(timeout))) }
        let result: ProcessResult
        do {
            result = try base.run(request)
        } catch {
            fields += [("seconds", .double(trace.seconds(since: start))), ("error", .string(String(describing: error)))]
            trace.write("run", fields)
            throw error
        }
        let seconds = trace.seconds(since: start)
        fields += [("seconds", .double(seconds)), ("status", .int(Int(result.status)))]
        if result.signaled { fields.append(("signaled", .bool(true))) }
        if result.timedOut { fields.append(("timedOut", .bool(true))) }
        if let stderr = TraceLog.tail(result.stderrText) { fields.append(("stderr", .string(stderr))) }
        if !result.succeeded || seconds >= Self.slowSeconds, let stdout = TraceLog.tail(result.stdoutText) {
            fields.append(("stdout", .string(stdout)))
        }
        trace.write("run", fields)
        return result
    }
}
