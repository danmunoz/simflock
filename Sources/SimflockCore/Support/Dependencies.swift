import Foundation

/// Everything a command reaches outside its own logic, built once by the command-line tool with
/// the real implementations and by tests from fakes.
public struct Dependencies: Sendable {
    public var environment: any Environment
    public var processTable: any ProcessTable
    public var runner: any ProcessRunner
    public var clock: any Clock
    public var paths: Paths
    public var physicalMemoryBytes: UInt64
    public var freeDiskBytes: @Sendable () -> Int64?
    /// macOS's memory-pressure level, read once per claim pass; nil when it cannot be read.
    public var memoryPressure: @Sendable () -> MemoryPressure?
    public var lockDeadline: Double
    public var listingTimeout: Double
    /// The environment of `simctl` and SimSlim; nil inherits simflock's.
    public var childEnvironment: [String: String]?
    /// The running simflock binary, beside which the bundled SimSlim lives.
    public var executableURL: URL?
    public var timing: Timing
    /// The development trace (`trace.jsonl`); nil writes none.
    public var trace: TraceLog?

    public init(
        environment: any Environment,
        processTable: any ProcessTable,
        runner: any ProcessRunner,
        clock: any Clock,
        paths: Paths? = nil,
        physicalMemoryBytes: UInt64,
        freeDiskBytes: @escaping @Sendable () -> Int64?,
        memoryPressure: @escaping @Sendable () -> MemoryPressure? = { nil },
        lockDeadline: Double = StateLock.defaultDeadline,
        listingTimeout: Double = Simctl.listingTimeout,
        childEnvironment: [String: String]? = nil,
        executableURL: URL? = nil,
        timing: Timing = .standard,
        trace: TraceLog? = nil
    ) {
        self.environment = environment
        self.processTable = processTable
        self.runner = runner
        self.clock = clock
        self.paths = paths ?? Paths(environment: environment)
        self.physicalMemoryBytes = physicalMemoryBytes
        self.freeDiskBytes = freeDiskBytes
        self.memoryPressure = memoryPressure
        self.lockDeadline = lockDeadline
        self.listingTimeout = listingTimeout
        self.childEnvironment = childEnvironment
        self.executableURL = executableURL
        self.timing = timing
        self.trace = trace
    }

    public var stateStore: StateStore {
        StateStore(paths: paths, processTable: processTable, clock: clock, lockDeadline: lockDeadline, trace: trace)
    }

    public var simctl: Simctl {
        Simctl(
            runner: runner, environment: environment, childEnvironment: childEnvironment, listingTimeout: listingTimeout,
            callTimeouts: Simctl.CallTimeouts(timing)
        )
    }

    public var simslim: SimSlim {
        SimSlim(
            runner: runner, environment: environment, executableURL: executableURL, simctl: simctl,
            childEnvironment: childEnvironment
        )
    }
}

/// Free space on a volume. Logic takes the number as an argument; this is the one place that
/// reads it.
public enum SystemDisk {
    /// Free bytes for important use on the volume holding `url` (as Finder reports it), or nil.
    public static func freeBytes(at url: URL) -> Int64? {
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }
}
