import Foundation
import Synchronization

/// What a timeout ends.
public enum KillScope: Sendable, Equatable {
    /// The child only. Whatever it started keeps running.
    case child
    case processGroup
}

/// A process to run to completion.
public struct ProcessRequest: Sendable, Equatable {
    public var executable: URL
    public var arguments: [String]
    /// The child's whole environment; nil inherits simflock's.
    public var environment: [String: String]?
    /// Written to the child's stdin, which is then closed. Nil gives it `/dev/null`.
    public var input: Data?
    /// Seconds before the child is terminated (SIGTERM, then SIGKILL 1 s later); nil waits as
    /// long as it runs.
    public var timeout: Double?
    public var killScope: KillScope
    /// The child's working folder; nil inherits simflock's.
    public var currentDirectory: URL?

    public init(
        executable: URL,
        arguments: [String] = [],
        environment: [String: String]? = nil,
        input: Data? = nil,
        timeout: Double? = nil,
        killScope: KillScope = .child,
        currentDirectory: URL? = nil
    ) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.input = input
        self.timeout = timeout
        self.killScope = killScope
        self.currentDirectory = currentDirectory
    }
}

/// How a process ended and what it printed.
public struct ProcessResult: Sendable, Equatable {
    /// The exit status, or the signal number when `signaled` is true.
    public var status: Int32
    public var signaled: Bool
    /// True when simflock terminated the child at `ProcessRequest.timeout`.
    public var timedOut: Bool
    public var stdout: Data
    public var stderr: Data

    public init(status: Int32 = 0, signaled: Bool = false, timedOut: Bool = false, stdout: Data = Data(), stderr: Data = Data()) {
        self.status = status
        self.signaled = signaled
        self.timedOut = timedOut
        self.stdout = stdout
        self.stderr = stderr
    }

    public var succeeded: Bool { status == 0 && !signaled && !timedOut }
    public var stdoutText: String { String(decoding: stdout, as: UTF8.self) }
    public var stderrText: String { String(decoding: stderr, as: UTF8.self) }
}

/// Runs child processes. Core spawns processes only through this.
public protocol ProcessRunner: Sendable {
    /// Throws only when the process cannot be started.
    func run(_ request: ProcessRequest) throws -> ProcessResult
}

/// The real runner. It uses Foundation `Process` only, never `posix_spawn` directly: a plain
/// `posix_spawn` leaks the state lock's descriptor into the child.
public struct FoundationProcessRunner: ProcessRunner {
    /// How long to keep reading output after the child exits, in case a grandchild holds the pipe.
    static let drainGrace = 2.0
    static let killGrace = 1.0

    public init() {}

    public func run(_ request: ProcessRequest) throws -> ProcessResult {
        let process = Process()
        process.executableURL = request.executable
        process.arguments = request.arguments
        if let environment = request.environment { process.environment = environment }
        if let directory = request.currentDirectory { process.currentDirectoryURL = directory }

        let stdout = PipeCollector()
        let stderr = PipeCollector()
        process.standardOutput = stdout.pipe
        process.standardError = stderr.pipe
        let inputPipe = request.input.map { _ in Pipe() }
        process.standardInput = inputPipe ?? FileHandle.nullDevice

        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        stdout.start()
        stderr.start()
        do {
            try process.run()
        } catch {
            stdout.stop()
            stderr.stop()
            throw error
        }
        // Decided now, while the child surely runs: once reaped its PID says nothing.
        let pid = process.processIdentifier
        let signalGroup = request.killScope == .processGroup && pid > 1 && getpgid(pid) == pid

        if let inputPipe, let input = request.input {
            let writer = inputPipe.fileHandleForWriting
            // A child that exits without reading closes the pipe: fail with EPIPE, not SIGPIPE.
            _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
            // A thread of its own: with many callers blocked, a queued write may not run
            // before the timeout, and the child never gets end of file.
            Thread.detachNewThread {
                try? writer.write(contentsOf: input)
                try? writer.close()
            }
        }

        var timedOut = false
        if let timeout = request.timeout {
            if exited.wait(timeout: .now() + max(timeout, 0)) == .timedOut {
                timedOut = true
                Self.signal(pid, group: signalGroup, SIGTERM)
                if exited.wait(timeout: .now() + Self.killGrace) == .timedOut {
                    Self.signal(pid, group: signalGroup, SIGKILL)
                    exited.wait()
                }
                if signalGroup { kill(-pid, SIGKILL) }
            }
        } else {
            exited.wait()
        }

        let deadline = DispatchTime.now() + Self.drainGrace
        let out = stdout.finish(by: deadline)
        let err = stderr.finish(by: deadline)
        return ProcessResult(
            status: process.terminationStatus,
            signaled: process.terminationReason == .uncaughtSignal,
            timedOut: timedOut,
            stdout: out,
            stderr: err
        )
    }

    /// Signals the child, and with `group` its process group. Foundation `Process` starts the
    /// child as leader of a new group, so simflock's own group is never signalled.
    static func signal(_ pid: Int32, group: Bool, _ signal: Int32) {
        guard pid > 1 else { return }
        if group { kill(-pid, signal) }
        kill(pid, signal)
    }
}

/// Collects one pipe's output without blocking a thread on it.
private final class PipeCollector: Sendable {
    let pipe = Pipe()
    private let buffer = Mutex(Data())
    private let reachedEnd = DispatchSemaphore(value: 0)

    func start() {
        // The handler holds self until end of file or `stop()`.
        pipe.fileHandleForReading.readabilityHandler = { [self] handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                self.reachedEnd.signal()
            } else {
                self.buffer.withLock { $0.append(chunk) }
            }
        }
    }

    func stop() {
        pipe.fileHandleForReading.readabilityHandler = nil
    }

    /// Waits for end of file until `deadline`, then returns what arrived.
    func finish(by deadline: DispatchTime) -> Data {
        if reachedEnd.wait(timeout: deadline) == .timedOut { stop() }
        return buffer.withLock { $0 }
    }
}
