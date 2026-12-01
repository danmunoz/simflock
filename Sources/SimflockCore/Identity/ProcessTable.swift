import Darwin

/// One running process, as the process table reports it.
public struct ProcessEntry: Sendable, Hashable {
    public let pid: Int32
    public let parentPID: Int32
    /// Start time in microseconds since 1970. With `pid` it names a process across PID reuse.
    public let startMicroseconds: UInt64
    /// The executable's name, up to 31 bytes (`pbi_name`).
    public let name: String

    public init(pid: Int32, parentPID: Int32, startMicroseconds: UInt64, name: String) {
        self.pid = pid
        self.parentPID = parentPID
        self.startMicroseconds = startMicroseconds
        self.name = name
    }

    public static func startMicroseconds(seconds: UInt64, microseconds: UInt64) -> UInt64 {
        seconds * 1_000_000 + microseconds
    }
}

/// What a PID lookup found. Only `gone` says the process does not exist: `unknown` (`EPERM`, a
/// root process, or any other failure) must never be read as gone.
public enum ProcessLookup: Sendable, Hashable {
    case alive(ProcessEntry)
    /// `ESRCH`: no such process. An exited process that is not reaped yet (a zombie) reads so too.
    case gone
    /// The process could not be read; `errno` says why (`EPERM` for a root process).
    case unknown(errno: Int32)
}

/// Whether a stored process still runs.
public enum Liveness: Sendable, Hashable {
    case alive
    /// The PID does not exist, or it now names a process with another start time (PID reuse).
    case gone
    /// It cannot be told. Never drops a claim.
    case unknown
}

/// Looks up processes by PID. Core inspects PIDs only through this.
public protocol ProcessTable: Sendable {
    /// The PID of simflock itself.
    var currentPID: Int32 { get }
    func lookup(pid: Int32) -> ProcessLookup
}

extension ProcessTable {
    /// Alive only when the PID exists with the same start time. A live PID with another start
    /// time is gone (PID reuse). A reference with no start time (0) proves nothing about reuse,
    /// so a live PID reads as unknown.
    public func liveness(of process: ProcessRef) -> Liveness {
        switch lookup(pid: process.pid) {
        case .alive(let entry):
            if process.startMicroseconds == 0 { return .unknown }
            return entry.startMicroseconds == process.startMicroseconds ? .alive : .gone
        case .gone:
            return .gone
        case .unknown:
            return .unknown
        }
    }

    /// simflock's own process, or a reference with no start time when it cannot be read.
    public func currentProcess() -> ProcessRef {
        let pid = currentPID
        if case .alive(let entry) = lookup(pid: pid) { return ProcessRef(entry) }
        return ProcessRef(pid: pid, startMicroseconds: 0)
    }
}

/// The real table, on `proc_pidinfo(PROC_PIDTBSDINFO)`. It works inside agent sandboxes, where
/// `ps` is denied.
public struct SystemProcessTable: ProcessTable {
    public init() {}

    public var currentPID: Int32 { getpid() }

    public func lookup(pid: Int32) -> ProcessLookup {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        errno = 0
        let read = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        guard read == size else {
            let code = errno
            // A short read leaves errno at 0: unknown, like every failure but ESRCH.
            return code == ESRCH ? .gone : .unknown(errno: code)
        }
        return .alive(ProcessEntry(
            pid: pid,
            parentPID: Int32(bitPattern: info.pbi_ppid),
            startMicroseconds: ProcessEntry.startMicroseconds(seconds: info.pbi_start_tvsec, microseconds: info.pbi_start_tvusec),
            name: Self.name(info)
        ))
    }

    /// `pbi_name` (31 bytes), else `pbi_comm` (15 bytes), which the kernel truncates sooner.
    static func name(_ info: proc_bsdinfo) -> String {
        let name = cString(info.pbi_name)
        return name.isEmpty ? cString(info.pbi_comm) : name
    }

    private static func cString<T>(_ tuple: T) -> String {
        withUnsafeBytes(of: tuple) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }
}
