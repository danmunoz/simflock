import Foundation
import SimflockCore
import Synchronization

/// A clock that moves only when told to; `sleep` advances it instead of waiting.
public final class FakeClock: Clock {
    private let current: Mutex<Date>
    private let sleeps = Mutex<[Double]>([])

    public init(now: Date = Date(timeIntervalSince1970: 1_800_000_000)) {
        current = Mutex(now)
    }

    public func now() -> Date { current.withLock { $0 } }

    public func sleep(seconds: Double) {
        sleeps.withLock { $0.append(seconds) }
        advance(seconds: seconds)
    }

    public func advance(seconds: Double) {
        current.withLock { $0 = $0.addingTimeInterval(seconds) }
    }

    /// Every `sleep` asked for, in order.
    public var sleptSeconds: [Double] { sleeps.withLock { $0 } }
}

/// A fixed environment with no tie to the test runner's own.
public struct FakeEnvironment: Environment {
    public var variables: [String: String]
    public var homeDirectory: URL
    public var currentDirectory: URL

    public init(
        variables: [String: String] = [:],
        homeDirectory: URL = URL(filePath: "/Users/tester", directoryHint: .isDirectory),
        currentDirectory: URL = URL(filePath: "/Users/tester/Repos/app", directoryHint: .isDirectory)
    ) {
        self.variables = variables
        self.homeDirectory = homeDirectory
        self.currentDirectory = currentDirectory
    }

    public func value(_ name: String) -> String? { variables[name] }
}

/// A runner that records each request and answers from a handler; nothing is spawned.
public final class FakeProcessRunner: ProcessRunner {
    public typealias Handler = @Sendable (ProcessRequest) throws -> ProcessResult

    private let handler: Handler
    private let recorded = Mutex<[ProcessRequest]>([])

    /// The default handler exits 0 with no output.
    public init(handler: @escaping Handler = { _ in ProcessResult() }) {
        self.handler = handler
    }

    public func run(_ request: ProcessRequest) throws -> ProcessResult {
        recorded.withLock { $0.append(request) }
        return try handler(request)
    }

    /// Every request, in the order it was run.
    public var requests: [ProcessRequest] { recorded.withLock { $0 } }
}

/// A process table the test fills in. A PID it does not hold is gone; a PID marked unreadable
/// reads as unknown with `EPERM`, as root processes do (PID 0 and 1 by default).
public final class FakeProcessTable: ProcessTable {
    public let currentPID: Int32
    private let entries: Mutex<[Int32: ProcessEntry]>
    private let unreadable: Mutex<Set<Int32>>

    public init(currentPID: Int32 = 1000, entries: [ProcessEntry] = [], unreadablePIDs: Set<Int32> = [0, 1]) {
        self.currentPID = currentPID
        self.entries = Mutex(Dictionary(entries.map { ($0.pid, $0) }, uniquingKeysWith: { $1 }))
        unreadable = Mutex(unreadablePIDs)
    }

    public func lookup(pid: Int32) -> ProcessLookup {
        if unreadable.withLock({ $0.contains(pid) }) { return .unknown(errno: EPERM) }
        return entries.withLock { $0[pid] }.map(ProcessLookup.alive) ?? .gone
    }

    public func add(_ entry: ProcessEntry) { entries.withLock { $0[entry.pid] = entry } }

    /// The process exits: its PID no longer resolves.
    public func remove(pid: Int32) { entries.withLock { _ = $0.removeValue(forKey: pid) } }

    /// The PID reads as unknown (`EPERM`) from now on.
    public func markUnreadable(pid: Int32) { unreadable.withLock { _ = $0.insert(pid) } }
}
