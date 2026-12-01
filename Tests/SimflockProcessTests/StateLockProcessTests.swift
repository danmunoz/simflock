import Foundation
import SimflockCore
import SimflockTestSupport
import Testing

/// Tier 2: the state lock and store across real processes (`simflock-testhelper`).
@Suite struct StateLockProcessTests {
    /// Runs the helper to completion.
    func helper(_ arguments: [String], home: TemporaryHome, timeout: Double = 60) throws -> ProcessResult {
        try FoundationProcessRunner().run(ProcessRequest(
            executable: BackgroundHelper.binary,
            arguments: arguments,
            environment: home.environment,
            timeout: timeout
        ))
    }

    func storedState(_ home: TemporaryHome) throws -> State {
        let store = StateStore(
            paths: Paths(environment: FakeEnvironment(variables: ["SIMFLOCK_HOME": home.url.path(percentEncoded: false)])),
            processTable: FakeProcessTable(),
            clock: FakeClock()
        )
        return try store.withLock { $0 }
    }

    @Test func eightProcessesTimesTwentyCyclesLoseNoUpdate() throws {
        let home = try TemporaryHome()
        let workers = try (0..<8).map { _ in try BackgroundHelper(["cycles", "20"], home: home) }
        for worker in workers {
            #expect(worker.waitForExit(timeout: 120))
            #expect(worker.process.terminationStatus == 0)
        }
        let names = try storedState(home).simulators.map(\.name)
        #expect(names.count == 160)
        #expect(names == (1...160).map { "simflock counter \($0)" })
    }

    @Test func childSpawnedUnderTheLockDoesNotHoldItAfterTheParentDies() throws {
        let home = try TemporaryHome()
        let holder = try BackgroundHelper(["hold", "600", "--spawn-child"], home: home)
        let held = try #require(HeldLine(holder.firstLine()))
        defer { if held.child > 0 { kill(held.child, SIGKILL) } }
        #expect(held.child > 0)

        holder.signal(SIGKILL)
        #expect(holder.waitForExit(timeout: 10))
        #expect(processIsAlive(held.child), "the child must outlive its parent for the check to mean anything")

        let waiter = try helper(["acquire", "5"], home: home)
        #expect(waiter.status == 0, "stderr: \(waiter.stderrText)")
    }

    /// Control for the test above: a descriptor without O_CLOEXEC, handed on by plain
    /// `posix_spawn`, does keep the lock held. Shows the check detects a leak.
    @Test func leakedDescriptorKeepsTheLockHeldControl() throws {
        let home = try TemporaryHome()
        let holder = try BackgroundHelper(["hold-leaky", "600"], home: home)
        let held = try #require(HeldLine(holder.firstLine()))
        defer { if held.child > 0 { kill(held.child, SIGKILL) } }
        holder.signal(SIGKILL)
        #expect(holder.waitForExit(timeout: 10))

        let blocked = try helper(["acquire", "0.5"], home: home)
        #expect(blocked.status == 10)

        kill(held.child, SIGKILL)
        let freed = try helper(["acquire", "5"], home: home)
        #expect(freed.status == 0, "stderr: \(freed.stderrText)")
    }

    @Test func stoppedHolderGivesLockTimeoutNamingItsPID() throws {
        let home = try TemporaryHome()
        let holder = try BackgroundHelper(["hold", "600"], home: home)
        defer { holder.stop() }  // SIGCONT then SIGKILL, also when an expectation fails
        let held = try #require(HeldLine(holder.firstLine()))
        holder.signal(SIGSTOP)

        let started = Date()
        let waiter = try helper(["acquire", "0.5"], home: home)
        #expect(Date().timeIntervalSince(started) < 10)
        #expect(waiter.status == 10)
        #expect(waiter.stdout.isEmpty)
        let object = try #require(try JSONSerialization.jsonObject(with: waiter.stderr) as? [String: Any])
        #expect(object["error"] as? String == "lock_timeout")
        #expect(object["action"] as? String == "retry")
        let message = try #require(object["message"] as? String)
        #expect(message.contains("process \(held.pid) "))
        #expect(message.contains("stopped"))
    }

    @Test func killedHolderFreesTheLockForTheNextWaiter() throws {
        let home = try TemporaryHome()
        let holder = try BackgroundHelper(["hold", "600"], home: home)
        defer { holder.stop() }
        _ = try #require(HeldLine(holder.firstLine()))

        let waiter = try BackgroundHelper(["acquire", "30"], home: home)
        Thread.sleep(forTimeInterval: 0.5)
        #expect(waiter.process.isRunning, "the waiter must be blocked behind the holder")

        holder.signal(SIGKILL)
        #expect(waiter.waitForExit(timeout: 10))
        #expect(waiter.process.terminationStatus == 0)
        let waited = try #require(
            try JSONSerialization.jsonObject(with: Data(waiter.stdoutText.utf8)) as? [String: Any]
        )["waitedMs"] as? Int
        #expect((waited ?? 0) >= 400)
    }
}
