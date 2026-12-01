import Darwin
import Foundation
import SimflockCore
import Testing

/// Tier 2: `SystemProcessTable`, liveness, ancestry and identity against real processes.
@Suite struct ProcessIdentityProcessTests {
    let table = SystemProcessTable()

    /// Starts `/bin/sleep` as a direct child, so the test decides when it is reaped. It gets only
    /// stdin, stdout and stderr (`POSIX_SPAWN_CLOEXEC_DEFAULT`): another test's pipe, open in this
    /// process at that moment, must not stay open in the sleep (a `hook` test's stdin pipe would
    /// never reach end of file).
    static func spawnSleep(_ seconds: Int = 60) throws -> pid_t {
        let argv = ["/bin/sleep", String(seconds)]
        var cArgv: [UnsafeMutablePointer<CChar>?] = argv.map { strdup($0) } + [nil]
        defer { cArgv.forEach { free($0) } }
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        for fd in Int32(0)...2 { posix_spawn_file_actions_addinherit_np(&actions, fd) }
        var pid: pid_t = 0
        let result = posix_spawn(&pid, argv[0], &actions, &attributes, &cArgv, environ)
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: result) ?? .EIO) }
        return pid
    }

    static func killAndReap(_ pid: pid_t) {
        kill(pid, SIGKILL)
        var exitStatus: Int32 = 0
        waitpid(pid, &exitStatus, 0)
    }

    func entry(_ pid: pid_t) throws -> ProcessEntry {
        guard case .alive(let entry) = table.lookup(pid: pid) else {
            Issue.record("pid \(pid) is not alive: \(table.lookup(pid: pid))")
            throw CancellationError()
        }
        return entry
    }

    @Test func liveChildReadsAliveWithItsParentAndName() throws {
        let child = try Self.spawnSleep()
        defer { Self.killAndReap(child) }
        let entry = try entry(child)
        #expect(entry.parentPID == getpid())
        #expect(entry.name == "sleep")
        #expect(entry.startMicroseconds > 1_700_000_000_000_000)
        #expect(table.liveness(of: ProcessRef(entry)) == .alive)
    }

    @Test func killedChildReadsAsGoneBeforeAndAfterReaping() throws {
        let child = try Self.spawnSleep()
        let ref = ProcessRef(try entry(child))
        kill(child, SIGKILL)
        // Not reaped yet: a zombie. kill(0) still finds it, proc_pidinfo does not.
        let deadline = Date().addingTimeInterval(5)
        while table.lookup(pid: child) != .gone, Date() < deadline { usleep(5_000) }
        #expect(kill(child, 0) == 0, "the child must still be an unreaped zombie here")
        #expect(table.lookup(pid: child) == .gone)
        #expect(table.liveness(of: ref) == .gone)

        var exitStatus: Int32 = 0
        waitpid(child, &exitStatus, 0)
        #expect(table.lookup(pid: child) == .gone)
        #expect(table.liveness(of: ref) == .gone)
    }

    @Test func livePIDWithAnotherStartTimeReadsAsGone() throws {
        let child = try Self.spawnSleep()
        defer { Self.killAndReap(child) }
        let start = try entry(child).startMicroseconds
        #expect(table.liveness(of: ProcessRef(pid: child, startMicroseconds: start)) == .alive)
        #expect(table.liveness(of: ProcessRef(pid: child, startMicroseconds: start + 1)) == .gone)
        #expect(table.liveness(of: ProcessRef(pid: child, startMicroseconds: start - 1)) == .gone)
        #expect(table.liveness(of: ProcessRef(pid: child, startMicroseconds: start - 1_000_000)) == .gone)
    }

    /// macOS 27.2.1: `proc_pidinfo` gives `EPERM` for launchd and other root processes.
    @Test func launchdReadsAsUnknownNotGone() {
        #expect(table.lookup(pid: 1) == .unknown(errno: EPERM))
        #expect(table.liveness(of: ProcessRef(pid: 1, startMicroseconds: 1_795_467_856_225_794)) == .unknown)
    }

    @Test func pidThatNeverExistedReadsAsGone() {
        // PID_MAX is 99999 and the kernel hands out PIDs below it.
        #expect(table.lookup(pid: 99_999) == .gone)
    }

    @Test func startTimeIsTheSameOnEveryRead() throws {
        let child = try Self.spawnSleep()
        defer { Self.killAndReap(child) }
        let first = try entry(child)
        for _ in 0..<20 { #expect(try entry(child) == first) }
    }

    @Test func childrenSpawnedBackToBackHaveDistinctStartTimes() throws {
        let children = try (0..<10).map { _ in try Self.spawnSleep() }
        defer { children.forEach(Self.killAndReap) }
        let starts = try children.map { try entry($0).startMicroseconds }
        #expect(Set(starts).count == children.count)
    }

    /// The helper runs under `sh`, so it is a grandchild of this test. Its own walk reaches this
    /// process, reads the same start time this process reads for itself, and with `CLAUDE_PID`
    /// set to this process finds it as the agent.
    @Test func grandchildAncestryReachesTheTestProcess() throws {
        let me = try entry(getpid())
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("CLAUDE") && !$0.key.hasPrefix("CODEX") }
        environment["CLAUDE_PID"] = String(getpid())
        environment["CLAUDE_CODE_SESSION_ID"] = "test-session"
        let helper = BackgroundHelper.binary.path(percentEncoded: false)
        let result = try FoundationProcessRunner().run(ProcessRequest(
            executable: URL(filePath: "/bin/sh"),
            arguments: ["-c", "'\(helper)' identity; true"],
            environment: environment,
            timeout: 30
        ))
        #expect(result.status == 0, "stderr: \(result.stderrText)")
        let object = try #require(try JSONSerialization.jsonObject(with: result.stdout) as? [String: Any])
        let chain = try #require(object["chain"] as? [[String: Any]])
        let pids = chain.compactMap { ($0["pid"] as? NSNumber)?.int32Value }
        #expect(pids.count >= 3)
        #expect(pids.dropFirst().first != getpid(), "sh must sit between the test and the helper")
        let mine = try #require(chain.first { ($0["pid"] as? NSNumber)?.int32Value == getpid() })
        #expect((mine["start"] as? NSNumber)?.uint64Value == me.startMicroseconds)

        #expect(object["kind"] as? String == "claude-code")
        #expect(object["session"] as? String == "test-session")
        let owner = try #require(object["owner"] as? [String: Any])
        #expect((owner["pid"] as? NSNumber)?.int32Value == getpid())
        #expect((owner["start"] as? NSNumber)?.uint64Value == me.startMicroseconds)
    }
}
