import Foundation

/// Any executable running in the background, killed with its process group when dropped.
public final class BackgroundProcess: @unchecked Sendable {
    public let process = Process()
    private let stdout = Pipe()
    private let stderr = Pipe()
    private let output = Collected()

    private final class Collected: @unchecked Sendable {
        let lock = NSLock()
        var out = Data()
        var err = Data()
    }

    public init(executable: URL, _ arguments: [String], environment: [String: String], currentDirectory: URL? = nil) throws {
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        if let currentDirectory { process.currentDirectoryURL = currentDirectory }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdout
        process.standardError = stderr
        for (pipe, isOut) in [(stdout, true), (stderr, false)] {
            pipe.fileHandleForReading.readabilityHandler = { [output] handle in
                let chunk = handle.availableData
                if chunk.isEmpty { handle.readabilityHandler = nil; return }
                output.lock.lock()
                if isOut { output.out.append(chunk) } else { output.err.append(chunk) }
                output.lock.unlock()
            }
        }
        try process.run()
    }

    deinit { kill() }

    public var stdoutText: String { output.lock.withLock { String(decoding: output.out, as: UTF8.self) } }
    public var stderrText: String { output.lock.withLock { String(decoding: output.err, as: UTF8.self) } }

    public func waitForExit(timeout: Double) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        if !process.isRunning { Thread.sleep(forTimeInterval: 0.05) }
        return !process.isRunning
    }

    /// SIGKILL to its process group, as an agent stopping a call does.
    public func kill() {
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        Darwin.kill(-pid, SIGKILL)
        Darwin.kill(pid, SIGKILL)
        process.waitUntilExit()
    }

    /// The exit status once it has exited.
    public var status: Int32 { process.terminationStatus }
    public var pid: Int32 { process.processIdentifier }
}
