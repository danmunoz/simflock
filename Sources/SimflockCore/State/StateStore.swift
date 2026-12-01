import Foundation

/// `state.json` under `state.lock`: every change is lock, read, change, atomic write, unlock.
public struct StateStore: Sendable {
    public static let stateFileName = "state.json"
    public static let lockFileName = "state.lock"
    /// One fixed name: only the lock holder writes it, and it overwrites one a killed writer left.
    static let temporaryFileName = "state.json.tmp"

    public let folder: URL
    public let stateFile: URL
    public let lock: StateLock
    public let events: EventLog
    /// Where slow lock waits and holds go (`lock` lines); nil writes none.
    public let trace: TraceLog?
    private let processTable: any ProcessTable
    /// Tests only: runs after the temporary file is written and synced, before `rename`.
    var beforeRename: (@Sendable () throws -> Void)?

    public init(
        paths: Paths,
        processTable: any ProcessTable,
        clock: any Clock,
        lockDeadline: Double = StateLock.defaultDeadline,
        eventLogRotateAtBytes: Int = EventLog.defaultRotateAtBytes,
        trace: TraceLog? = nil
    ) {
        folder = paths.stateFolder
        stateFile = folder.appending(path: Self.stateFileName, directoryHint: .notDirectory)
        lock = StateLock(file: folder.appending(path: Self.lockFileName, directoryHint: .notDirectory), deadline: lockDeadline)
        events = EventLog(folder: folder, clock: clock, pid: processTable.currentPID, rotateAtBytes: eventLogRotateAtBytes)
        self.processTable = processTable
        self.trace = trace
    }

    /// Runs `body` on the state with the lock held. When `body` returns and the state changed,
    /// writes it atomically, then appends the events `body` added. When `body` throws, nothing
    /// is written. A missing state file reads as empty state; the state folder is created on
    /// first use. The closure gets the raw state: reconcile is the caller's.
    public func withLock<T>(_ body: (inout State, inout [Event]) throws -> T) throws -> T {
        try createFolder()
        let waitStart = trace?.clock.now()
        let held: StateLock.Held
        do {
            held = try lock.acquire(holder: processTable.currentProcess())
        } catch {
            if let trace, let waitStart {
                trace.write("lock", [("waitSeconds", .double(trace.seconds(since: waitStart))), ("error", .string(Self.traceError(error)))])
            }
            throw error
        }
        let heldStart = trace?.clock.now()
        defer {
            if let trace, let waitStart, let heldStart {
                let wait = TraceLog.seconds(from: waitStart, to: heldStart)
                let hold = trace.seconds(since: heldStart)
                if wait >= TraceLog.lockSeconds || hold >= TraceLog.lockSeconds {
                    trace.write("lock", [("waitSeconds", .double(wait)), ("heldSeconds", .double(hold))])
                }
            }
        }
        let outcome = Result { () throws -> T in
            let before = try read()
            var state = before
            var newEvents: [Event] = []
            let result = try body(&state, &newEvents)
            if state != before { try write(state) }
            // Committed: a log that cannot be written does not undo it.
            try? events.append(newEvents)
            return result
        }
        held.release()
        return try outcome.get()
    }

    static func traceError(_ error: any Error) -> String {
        (error as? SimflockError)?.id.rawValue ?? String(describing: error)
    }

    public func withLock<T>(_ body: (inout State) throws -> T) throws -> T {
        try withLock { state, _ in try body(&state) }
    }

    /// The state file as it is now, read without the lock, or nil when it is missing or cannot be
    /// read. Safe because every write replaces the file by an atomic `rename`: a reader sees the
    /// old file or the new one. For a look that decides whether to lock at all (the SessionEnd
    /// hook); never write from it.
    public func peekWithoutLock() -> State? {
        guard let data = try? Data(contentsOf: stateFile) else { return nil }
        return try? StateCoding.decode(data, file: stateFile)
    }

    /// The state file's contents. Call with the lock held.
    func read() throws -> State {
        let data: Data
        do {
            data = try Data(contentsOf: stateFile)
        } catch CocoaError.fileReadNoSuchFile {
            return State()
        } catch {
            throw SimflockError(.internal, message: "Cannot read \(stateFile.path(percentEncoded: false)): \(error.localizedDescription)")
        }
        return try StateCoding.decode(data, file: stateFile)
    }

    /// Temporary file in the same folder, `fsync`, `rename`: a reader sees the old file or
    /// the new one, never a part. Call with the lock held.
    func write(_ state: State) throws {
        let bytes = Array(try StateCoding.encode(state))
        let temporary = folder.appending(path: Self.temporaryFileName, directoryHint: .notDirectory).path(percentEncoded: false)
        let fd = open(temporary, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw SandboxErrors.stateFolder("open", path: temporary, errno: errno) }
        do {
            defer { close(fd) }
            try StateFiles.writeAll(bytes, to: fd, path: temporary)
            guard fsync(fd) == 0 else { throw SandboxErrors.stateFolder("fsync", path: temporary, errno: errno) }
            try beforeRename?()
            guard rename(temporary, stateFile.path(percentEncoded: false)) == 0 else {
                throw SandboxErrors.stateFolder("rename", path: temporary, errno: errno)
            }
        } catch {
            unlink(temporary)
            throw error
        }
    }

    private func createFolder() throws(SimflockError) {
        let path = folder.path(percentEncoded: false)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            let code = ((error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError)
                .flatMap { $0.domain == NSPOSIXErrorDomain ? Int32($0.code) : nil } ?? EIO
            throw SandboxErrors.stateFolder("mkdir", path: path, errno: code)
        }
    }
}

enum StateFiles {
    /// Writes every byte, across short writes and `EINTR`.
    static func writeAll(_ bytes: [UInt8], to fd: Int32, path: String) throws(SimflockError) {
        var offset = 0
        while offset < bytes.count {
            let written = bytes.withUnsafeBytes { write(fd, $0.baseAddress! + offset, $0.count - offset) }
            if written < 0 {
                if errno == EINTR { continue }
                throw SandboxErrors.stateFolder("write", path: path, errno: errno)
            }
            offset += written
        }
    }
}
