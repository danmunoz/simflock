import Foundation
@testable import SimflockCore
import SimflockTestSupport
import Synchronization
import Testing

/// The `SessionEnd` hook in Core on the in-memory `simctl`: which claims it drops, the
/// order of drop and reset, and that it never throws.
@Suite struct SessionEndHookTests {
    typealias B = ClaimBench

    /// Four warm simulators claimed by `s1/main` and `s1/a1` in this checkout, `s1/a2` in another
    /// checkout, and `s2/main` here.
    func fourClaims() throws -> (B, [String: String]) {
        var bench = B((1...4).map { B.device($0, .booted) })
        try bench.write(State(simulators: (1...4).map { B.record(B.device($0, .booted)) }))
        var udids: [String: String] = [:]
        for identity in ["s1/main", "s1/a1", "s2/main"] {
            udids[identity] = try bench.claim(ClaimArguments(agent: identity)).udid
        }
        bench.directory = bench.scratch.folder("other-checkout")
        udids["s1/a2"] = try bench.claim(ClaimArguments(agent: "s1/a2")).udid
        bench.directory = nil
        return (bench, udids)
    }

    @Test func itReleasesEveryClaimOfTheSessionInAnyCheckoutAndNoOther() throws {
        let (bench, udids) = try fourClaims()
        bench.sims.arguments.withLock { $0 = [] }
        #expect(SessionEndHook.run(bench.dependencies, session: "s1", agent: .claudeCode) == .released(3))
        let state = try bench.state()
        #expect(state.claims.map(\.key.identity) == ["s2/main"])
        let released = Set(["s1/main", "s1/a1", "s1/a2"].compactMap { udids[$0] })
        for record in state.simulators {
            let wasReleased = released.contains(record.udid ?? "")
            // Reset and warm: dirty cleared by the finished reset, no mark left.
            #expect(record.busy == nil && !record.dirty)
            #expect((record.lastReleased != nil) == wasReleased)
        }
        let resetTargets = Set(bench.sims.arguments.withLock { $0 }.filter { $0.first == "listapps" }.map { $0[1] })
        #expect(resetTargets == released)
        let releases = bench.events().filter { $0["event"] as? String == "release" }
        #expect(releases.count == 3)
        #expect(releases.allSatisfy { $0["match"] as? String == "session_end" && $0["by"] as? String == "s1" && $0["work"] as? String == "reset" })
        #expect(Set(releases.compactMap { $0["identity"] as? String }) == ["s1/main", "s1/a1", "s1/a2"])
        #expect(!bench.events().contains { $0["event"] as? String == "hook" })
    }

    /// A session ID that is a prefix of another's, or another's agent part, is another session.
    @Test func onlyAnExactSessionMatches() throws {
        let (bench, _) = try fourClaims()
        for session in ["s", "s1/main", "main", "S1", "s1 "] {
            SessionEndHook.run(bench.dependencies, session: session, agent: .codex)
        }
        #expect(try bench.state().claims.count == 4)
    }

    /// Under the lock the claim is dropped and the simulator marked `dirty` and `busy` (reset)
    /// for this process; the reset calls run after the unlock.
    @Test func theClaimIsDroppedAndMarkedDirtyBeforeTheReset() throws {
        let (bench, udids) = try fourClaims()
        let target = try #require(udids["s2/main"])
        let store = bench.store
        let seen = Mutex<[(claimed: Bool, dirty: Bool, step: BusyStep?)]>([])
        bench.sims.before.withLock {
            $0 = { call, arguments in
                guard call == "simctl listapps", arguments.last == target else { return }
                let state = try? store.withLock { $0 }
                let record = state?.simulators.first { $0.udid == target }
                seen.withLock {
                    $0.append((state?.claims.contains { $0.udid == target } ?? true, record?.dirty ?? false, record?.busy?.step))
                }
            }
        }
        SessionEndHook.run(bench.dependencies, session: "s2", agent: .claudeCode)
        let observed = seen.withLock { $0 }
        #expect(observed.count == 1)
        #expect(observed.first.map { !$0.claimed && $0.dirty && $0.step == .reset } == true)
    }

    /// No claim of the session in `state.json`, read without the lock: no lock, no listing, no
    /// write, no event.
    @Test func aSessionWithNoClaimsTakesNoLockAndListsNothing() throws {
        let (bench, _) = try fourClaims()
        let before = try bench.state()
        let eventCount = bench.events().count
        bench.sims.arguments.withLock { $0 = [] }
        let held = try bench.store.lock.acquire(holder: ProcessRef(Pool.agent))
        let began = Date()
        #expect(SessionEndHook.run(bench.dependencies, session: "s3", agent: .claudeCode) == .noClaims)
        #expect(Date().timeIntervalSince(began) < 0.5)
        held.release()
        #expect(try bench.state() == before)
        #expect(bench.events().count == eventCount)
        #expect(bench.sims.arguments.withLock { $0 }.isEmpty)
    }

    /// The session has no claim, another's lease has lapsed: the ordinary reconcile drops it, with
    /// no planner change and no `hook` event.
    @Test func aSessionWithNoClaimsEndsAnotherSessionsLapsedLease() throws {
        let (bench, udids) = try fourClaims()
        bench.clock.advance(3 * 3600)
        #expect(SessionEndHook.run(bench.dependencies, session: "s3", agent: .claudeCode) == .reconciled)
        let state = try bench.state()
        #expect(state.claims.isEmpty)
        let drops = bench.events().filter { $0["event"] as? String == "drop" }
        #expect(drops.count == 4 && drops.allSatisfy { $0["reason"] as? String == "lease" })
        #expect(Set(drops.compactMap { $0["udid"] as? String }) == Set(udids.values))
        #expect(!bench.events().contains { $0["event"] as? String == "hook" || $0["event"] as? String == "release" })
    }

    /// An idle warm simulator past its window is shut down by a session that holds nothing.
    @Test func aSessionWithNoClaimsShutsDownAnExpiredWarmSimulator() throws {
        let device = B.device(1, .booted)
        let bench = B([device])
        var record = B.record(device)
        record.warmSince = Pool.now.addingTimeInterval(-601)
        try bench.write(State(simulators: [record]))
        #expect(SessionEndHook.run(bench.dependencies, session: "s3", agent: .codex) == .reconciled)
        #expect(bench.sims.device(device.udid)?.state == .shutdown)
        let shutdowns = bench.events().filter { $0["event"] as? String == "shutdown" }
        #expect(shutdowns.first?["reason"] as? String == "warm_window")
        #expect(try bench.state().simulators.first?.warmSince == nil)
    }

    /// The try-lock is for the reconcile only: the shutdown's result record, after the unlock,
    /// waits with the hook's own deadline, so a command holding the lock for a moment then does
    /// not leave the `busy` mark and a `started` event with no result.
    @Test func theShutdownResultWaitsForTheLockAfterATryLockedReconcile() throws {
        let device = B.device(1, .booted)
        let bench = B([device])
        var record = B.record(device)
        record.warmSince = Pool.now.addingTimeInterval(-601)
        try bench.write(State(simulators: [record]))
        let store = bench.store
        bench.sims.before.withLock {
            $0 = { call, _ in
                guard call == "simctl shutdown" else { return }
                // Another holder takes the lock during the shutdown and keeps it for 0.3 s.
                let taken = DispatchSemaphore(value: 0)
                Thread.detachNewThread {
                    guard let held = try? store.lock.acquire(holder: ProcessRef(Pool.agent)) else {
                        taken.signal()
                        return
                    }
                    taken.signal()
                    Thread.sleep(forTimeInterval: 0.3)
                    held.release()
                }
                taken.wait()
            }
        }
        #expect(SessionEndHook.run(bench.dependencies, session: "s3", agent: .claudeCode) == .reconciled)
        let results = bench.events().filter { $0["event"] as? String == "shutdown" }.compactMap { $0["result"] as? String }
        #expect(results == ["started", "shut_down"])
        #expect(try bench.state().simulators.first?.busy == nil)
    }

    /// Nothing overdue, one millisecond early: the same quiet return as without a peek result.
    @Test func nothingOverdueTakesNoLockAndWritesNothing() throws {
        let device = B.device(1, .booted)
        let bench = B([device])
        var record = B.record(device)
        record.warmSince = Pool.now.addingTimeInterval(-599.999)
        var state = State(simulators: [record])
        state.claims = [Pool.claim(2, leaseEnd: Pool.now.addingTimeInterval(0.001))]
        try bench.write(state)
        let file = URL(filePath: bench.scratch.path("home/state.json"))
        let before = try Data(contentsOf: file)
        let held = try bench.store.lock.acquire(holder: ProcessRef(Pool.agent))
        #expect(SessionEndHook.run(bench.dependencies, session: "s3", agent: .claudeCode) == .noClaims)
        held.release()
        #expect(try Data(contentsOf: file) == before)
        #expect(bench.events().isEmpty && bench.sims.arguments.withLock { $0 }.isEmpty)
    }

    /// Something overdue but the lock held: a try-lock, so a quiet skip at once, with no `hook`
    /// event and nothing changed, however long the hook's own deadline is.
    @Test func aHeldLockSkipsAnOpportunisticReconcileWithoutAnEvent() throws {
        var (bench, _) = try fourClaims()
        #expect(bench.timing.hookReconcileLockDeadline == 0)
        bench.timing.hookLockDeadline = 3
        bench.clock.advance(3 * 3600)
        let held = try bench.store.lock.acquire(holder: ProcessRef(Pool.agent))
        let began = Date()
        #expect(SessionEndHook.run(bench.dependencies, session: "s3", agent: .claudeCode) == .skipped("lock_timeout"))
        let waited = Date().timeIntervalSince(began)
        held.release()
        #expect(waited < 1.5, "waited \(waited) s")
        #expect(try bench.state().claims.count == 4)
        #expect(!bench.events().contains { $0["event"] as? String == "hook" })
    }

    /// A failed listing is a quiet skip too.
    @Test func aFailedListingSkipsAnOpportunisticReconcileWithoutAnEvent() throws {
        let (bench, _) = try fourClaims()
        bench.clock.advance(3 * 3600)
        let count = bench.events().count
        bench.sims.failing.withLock { $0 = ["simctl list devices"] }
        let outcome = SessionEndHook.run(bench.dependencies, session: "s3", agent: .claudeCode)
        #expect(outcome == .skipped("internal"), "\(outcome)")
        bench.sims.failing.withLock { $0 = [] }
        #expect(try bench.state().claims.count == 4 && bench.events().count == count)
    }

    /// The owner is gone but the lease has not lapsed: the peek cannot see that, so nothing is
    /// locked or written.
    @Test func aGoneOwnerWithALiveLeaseIsNotOverdueToThePeek() throws {
        let (bench, _) = try fourClaims()
        bench.table.remove(pid: Pool.agent.pid)
        let file = URL(filePath: bench.scratch.path("home/state.json"))
        let before = try Data(contentsOf: file)
        let held = try bench.store.lock.acquire(holder: ProcessRef(Pool.agent))
        #expect(SessionEndHook.run(bench.dependencies, session: "s3", agent: .claudeCode) == .noClaims)
        held.release()
        #expect(try Data(contentsOf: file) == before)
    }

    /// A simulator already marked `busy(shutdown)` by a live process is not overdue and gets no
    /// second shutdown.
    @Test func aLiveShutdownMarkGetsNoSecondShutdown() throws {
        let device = B.device(1, .booted)
        let bench = B([device])
        var record = B.record(device)
        record.warmSince = Pool.now.addingTimeInterval(-3600)
        record.busy = Pool.busy(.shutdown, owner: Pool.agent)
        try bench.write(State(simulators: [record]))
        #expect(SessionEndHook.run(bench.dependencies, session: "s3", agent: .claudeCode) == .noClaims)
        #expect(bench.sims.steps.isEmpty && bench.events().isEmpty)
    }

    /// A dedicated simulator past its window is shut down like any other.
    @Test func aDedicatedSimulatorPastItsWindowIsShutDownByTheReconcile() throws {
        let device = DedicatedTests.device(9, .booted)
        let bench = B([device])
        var record = DedicatedTests.record(device)
        record.warmSince = Pool.now.addingTimeInterval(-601)
        try bench.write(State(simulators: [record]))
        #expect(SessionEndHook.run(bench.dependencies, session: "s3", agent: .claudeCode) == .reconciled)
        #expect(bench.sims.device(device.udid)?.state == .shutdown)
        #expect(try bench.state().simulators.first?.dedicatedProject == "checkout")
    }

    /// A missing state folder, or a state file that does not read: nothing to release, and the
    /// hook creates nothing.
    @Test func noStateOrAnUnreadableOneIsNothingToDo() throws {
        let bench = B()
        SessionEndHook.run(bench.dependencies, session: "s1", agent: .claudeCode)
        #expect(!FileManager.default.fileExists(atPath: bench.scratch.path("home")))
        bench.scratch.folder("home")
        try Data("not json".utf8).write(to: URL(filePath: bench.scratch.path("home/state.json")))
        SessionEndHook.run(bench.dependencies, session: "s1", agent: .claudeCode)
        #expect(!FileManager.default.fileExists(atPath: bench.scratch.path("home/state.lock")))
        #expect(bench.sims.arguments.withLock { $0 }.isEmpty && bench.events().isEmpty)
    }

    /// A dedicated simulator's claim is reset like any other: never erased, shut down or deleted,
    /// and its record stays.
    @Test func aDedicatedClaimIsResetNeverErasedOrDeleted() throws {
        let device = DedicatedTests.device(9, .booted)
        let bench = B([device])
        try bench.write(State(simulators: [DedicatedTests.record(device)]))
        let claim = try bench.claim(ClaimArguments(set: "account", agent: "s1/a1"))
        #expect(claim.udid == device.udid)
        bench.sims.arguments.withLock { $0 = [] }
        SessionEndHook.run(bench.dependencies, session: "s1", agent: .claudeCode)
        let state = try bench.state()
        #expect(state.claims.isEmpty)
        let record = try #require(state.simulators.first)
        #expect(record.udid == device.udid && record.dedicatedProject == "checkout" && !record.dirty)
        let steps = bench.sims.arguments.withLock { $0 }.compactMap(\.first)
        #expect(steps.contains("listapps"))
        #expect(!steps.contains("erase") && !steps.contains("delete") && !steps.contains("shutdown"))
        #expect(bench.sims.device(device.udid)?.state == .booted)
    }

    /// The lock not had within the hook's own short deadline (`Timing.hookLockDeadline`, not the
    /// commands' 30 s): nothing changes, nothing is thrown, and a `hook` event says why.
    @Test func aLockTimeoutAfterTheHooksShortDeadlineIsLoggedAndNeverThrown() throws {
        var (bench, _) = try fourClaims()
        bench.timing.hookLockDeadline = 0.3
        #expect(bench.dependencies.lockDeadline == StateLock.defaultDeadline)
        let held = try bench.store.lock.acquire(holder: ProcessRef(Pool.agent))
        let began = Date()
        #expect(SessionEndHook.run(bench.dependencies, session: "s1", agent: .claudeCode) == .failed("lock_timeout"))
        let waited = Date().timeIntervalSince(began)
        held.release()
        #expect(waited >= 0.25 && waited < 5, "waited \(waited) s")
        #expect(try bench.state().claims.count == 4)
        let hook = try #require(bench.events().last)
        #expect(hook["event"] as? String == "hook" && hook["hookEvent"] as? String == "SessionEnd")
        #expect(hook["session"] as? String == "s1" && hook["agent"] as? String == "claude-code")
        #expect(hook["result"] as? String == "failed" && hook["error"] as? String == "lock_timeout")
        #expect(hook["message"] is String)
    }

    @Test func theHooksLockDeadlineIsFiveSecondsAndOverridable() throws {
        #expect(Timing.standard.hookLockDeadline == 5)
        let environment = FakeEnvironment(variables: [Timing.overrideVariable: #"{"hookLockDeadline": 0.5}"#])
        #expect(try Timing.from(environment: environment).hookLockDeadline == 0.5)
    }

    @Test func aFailedListingIsLoggedAndNeverThrown() throws {
        let (bench, _) = try fourClaims()
        bench.sims.failing.withLock { $0 = ["simctl list devices"] }
        SessionEndHook.run(bench.dependencies, session: "s1", agent: .codex)
        bench.sims.failing.withLock { $0 = [] }
        #expect(try bench.state().claims.count == 4)
        let hook = try #require(bench.events().last)
        #expect(hook["event"] as? String == "hook" && hook["result"] as? String == "failed" && hook["agent"] as? String == "codex")
    }

    /// A failed reset call leaves the simulator `dirty` for the next claimant; the claim is gone.
    @Test func aFailedResetLeavesItDirty() throws {
        let (bench, udids) = try fourClaims()
        bench.sims.failing.withLock { $0 = ["simctl location"] }
        SessionEndHook.run(bench.dependencies, session: "s2", agent: .claudeCode)
        let state = try bench.state()
        let record = try #require(state.simulators.first { $0.udid == udids["s2/main"] })
        #expect(record.dirty && record.busy == nil)
        #expect(!state.claims.contains { $0.key.identity == "s2/main" })
        #expect(bench.events().last?["result"] as? String == "failed" && bench.events().last?["event"] as? String == "reset")
    }
}
