import Foundation
import SimflockCore
import Testing

/// The real runner against small system tools; no simulator, no network.
@Suite struct FoundationProcessRunnerTests {
    let runner = FoundationProcessRunner()

    func shell(_ script: String, input: Data? = nil, timeout: Double? = nil, environment: [String: String]? = nil)
        throws -> ProcessResult
    {
        try runner.run(ProcessRequest(
            executable: URL(filePath: "/bin/sh"),
            arguments: ["-c", script],
            environment: environment,
            input: input,
            timeout: timeout
        ))
    }

    @Test func capturesStdoutStderrAndStatus() throws {
        let result = try shell("echo out; echo err >&2; exit 3")
        #expect(result.stdoutText == "out\n")
        #expect(result.stderrText == "err\n")
        #expect(result.status == 3)
        #expect(!result.signaled && !result.timedOut && !result.succeeded)
    }

    @Test func feedsInputOnStdin() throws {
        let result = try shell("cat", input: Data("hello".utf8))
        #expect(result.stdoutText == "hello")
        #expect(result.succeeded)
    }

    /// A child that exits without reading closes the pipe under the writer; that must not
    /// reach simflock as SIGPIPE.
    @Test func childThatIgnoresLargeInputDoesNotKillTheCaller() throws {
        let result = try shell("exit 0", input: Data(count: 2_000_000))
        #expect(result.succeeded)
    }

    @Test func stdinIsEmptyWithoutInput() throws {
        let result = try shell("wc -c | tr -d ' '")
        #expect(result.stdoutText == "0\n")
    }

    @Test func largeOutputDoesNotDeadlock() throws {
        let result = try shell("head -c 1000000 /dev/zero; head -c 500000 /dev/zero >&2")
        #expect(result.stdout.count == 1_000_000)
        #expect(result.stderr.count == 500_000)
    }

    @Test func passesTheGivenEnvironment() throws {
        let result = try shell("echo \"$SIMFLOCK_PROBE\"", environment: ["SIMFLOCK_PROBE": "yes"])
        #expect(result.stdoutText == "yes\n")
    }

    @Test func terminatesAtTheTimeout() throws {
        let started = Date()
        let result = try shell("exec sleep 30", timeout: 0.2)
        #expect(result.timedOut)
        #expect(result.signaled)
        #expect(Date().timeIntervalSince(started) < 10)
    }

    /// Starts a background `sleep 600` and waits; returns the result and the sleeper's PID. The
    /// caller kills the sleeper in a `defer`, whatever the checks find.
    func runWithGrandchild(scope: KillScope) throws -> (ProcessResult, Int32?) {
        let result = try runner.run(ProcessRequest(
            executable: URL(filePath: "/bin/sh"),
            arguments: ["-c", "sleep 600 </dev/null >/dev/null 2>&1 & echo $! >&2; wait"],
            timeout: 3,
            killScope: scope
        ))
        return (result, Int32(result.stderrText.trimmingCharacters(in: .whitespacesAndNewlines)))
    }

    static func waitUntilGone(_ pid: Int32, seconds: Double = 5) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while kill(pid, 0) == 0, Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        return kill(pid, 0) != 0
    }

    /// `.processGroup`: what the child started (as SimSlim starts `simctl`) does not outlive it.
    @Test func groupTimeoutEndsWhatTheChildStarted() throws {
        let (result, grandchild) = try runWithGrandchild(scope: .processGroup)
        defer { if let grandchild { kill(grandchild, SIGKILL) } }
        #expect(result.timedOut)
        let pid = try #require(grandchild)
        #expect(Self.waitUntilGone(pid))
    }

    /// `.child`: only the child ends (as for `simctl`, whose script may be running
    /// `xcodebuild -runFirstLaunch`, which must finish).
    @Test func childTimeoutLeavesWhatTheChildStarted() throws {
        let (result, grandchild) = try runWithGrandchild(scope: .child)
        defer { if let grandchild { kill(grandchild, SIGKILL) } }
        #expect(result.timedOut)
        let pid = try #require(grandchild)
        Thread.sleep(forTimeInterval: 0.3)
        #expect(kill(pid, 0) == 0)
    }

    @Test func throwsWhenTheExecutableIsMissing() {
        #expect(throws: (any Error).self) {
            try runner.run(ProcessRequest(executable: URL(filePath: "/nonexistent/simflock-probe")))
        }
    }
}
