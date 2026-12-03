import Foundation
@testable import SimflockCore
import SimflockTestSupport
import Testing

/// `State.waiters`: the entry a claim blocked on a room limit leaves, how it is refreshed,
/// removed and expired, the release that defers its reset for it, and the `roomComing` refusal.
@Suite struct WaitersTests {
    typealias B = ClaimBench
    typealias P = Pool

    static let key = ClaimKey(checkout: "/Users/tester/Repos/app", set: "base", identity: "s2/main")
    static let other = ClaimKey(checkout: "/Users/tester/Repos/other", set: "base", identity: "s3/main")

    static func note(_ blocker: Blocker, _ key: ClaimKey = key, at seconds: Double, in state: inout State) {
        Waiters.note(blocker, key: key, now: P.now.addingTimeInterval(seconds), in: &state)
    }

    // MARK: note, remove

    @Test func theFirstBlockedPassAddsAnEntryWithSinceAndLastSeenNow() {
        var state = State()
        Self.note(.count, at: 0, in: &state)
        #expect(state.waiters == [Waiter(key: Self.key, blocker: "count", since: P.now, lastSeen: P.now)])
    }

    @Test func aPassWithinTheRefreshKeepsLastSeenAndOneTenSecondsLaterMovesIt() {
        var state = State()
        Self.note(.budget(neededGB: 3.8), at: 0, in: &state)
        Self.note(.budget(neededGB: 3.8), at: 5, in: &state)
        #expect(state.waiters?.first?.lastSeen == P.now)
        Self.note(.budget(neededGB: 3.8), at: 10, in: &state)
        #expect(state.waiters?.count == 1)
        #expect(state.waiters?.first?.lastSeen == P.now.addingTimeInterval(10) && state.waiters?.first?.since == P.now)
        #expect(state.waiters?.first?.blocker == "budget")
    }

    @Test func aChangedBlockerIsUpdatedAtOnce() {
        var state = State()
        Self.note(.count, at: 0, in: &state)
        Self.note(.pressure(.warn), at: 1, in: &state)
        #expect(state.waiters?.first?.blocker == "pressure" && state.waiters?.first?.lastSeen == P.now)
    }

    @Test func blockersThatDoNotWaitForRoomAddNothing() {
        var state = State()
        Self.note(.prepares, at: 0, in: &state)
        Self.note(.resetting(name: "simflock base 1"), at: 0, in: &state)
        Self.note(.dedicated(name: "simflock base 2", why: "claimed"), at: 0, in: &state)
        #expect(state.waiters == nil)
    }

    @Test func twoKeysGiveTwoEntriesInArrivalOrder() {
        var state = State()
        Self.note(.count, Self.other, at: 0, in: &state)
        Self.note(.budget(neededGB: 1), Self.key, at: 1, in: &state)
        Self.note(.count, Self.other, at: 2, in: &state)
        #expect(state.waiters?.map(\.key) == [Self.other, Self.key])
    }

    @Test func removingTheLastWaiterLeavesNil() {
        var state = State()
        Self.note(.count, Self.other, at: 0, in: &state)
        Self.note(.count, Self.key, at: 0, in: &state)
        Waiters.remove(Self.other, from: &state)
        #expect(state.waiters?.map(\.key) == [Self.key])
        Waiters.remove(Self.key, from: &state)
        #expect(state.waiters == nil)
        Waiters.remove(Self.key, from: &state)
        #expect(state.waiters == nil)
    }

    // MARK: expire through reconcile

    @Test func reconcileKeepsAWaiterAt119SecondsAndDropsItAt120() {
        let state = State(waiters: [Waiter(key: Self.key, blocker: "count", since: P.now, lastSeen: P.now)])
        #expect(P.reconcile(state, P.listings([]), at: P.now.addingTimeInterval(119)).state.waiters?.count == 1)
        #expect(P.reconcile(state, P.listings([]), at: P.now.addingTimeInterval(120)).state.waiters == nil)
    }

    @Test func aLastSeenInTheFutureBecomesNowAndIsKept() {
        let future = P.now.addingTimeInterval(500)
        let state = State(waiters: [Waiter(key: Self.key, blocker: "count", since: future, lastSeen: future)])
        let waiters = P.reconcile(state, P.listings([])).state.waiters
        #expect(waiters?.count == 1 && waiters?.first?.lastSeen == P.now)
        // It then expires 120 s after the clamped time, not after the future one.
        #expect(P.reconcile(state, P.listings([]), at: P.now.addingTimeInterval(119)).state.waiters?.count == 1)
    }

    // MARK: release

    func claimed() throws -> (B, ClaimResult) {
        let device = B.device(1, .booted)
        let bench = B([device])
        try bench.write(State(simulators: [B.record(device)]))
        return (bench, try bench.claim(ClaimArguments(agent: "s1/main")))
    }

    func resetCalls(_ bench: B) -> Int {
        bench.sims.arguments.withLock { $0 }.filter { ["listapps", "status_bar", "location", "ui", "terminate"].contains($0.first) }.count
    }

    @Test func aReleaseWithALiveWaiterDefersItsReset() throws {
        let (bench, claim) = try claimed()
        try bench.write({
            var state = try bench.state()
            Self.note(.budget(neededGB: 3.8), at: 0, in: &state)
            return state
        }())
        let result = try bench.release(ReleaseArguments(agent: "s1/main"))
        #expect(result.released.first?.work == "deferred")
        #expect(result.json.compactLine.contains(#""work":"deferred""#))
        let record = try #require(try bench.state().simulators.first)
        #expect(record.dirty && record.busy == nil && record.warmSince == bench.clock.now())
        #expect(try bench.state().claims.isEmpty)
        #expect(resetCalls(bench) == 0)
        #expect(bench.sims.device(claim.udid)?.state == .booted)
        #expect(!bench.events().contains { $0["event"] as? String == "reset" })
    }

    @Test func aReleaseWithNoWaiterResets() throws {
        let (bench, _) = try claimed()
        let result = try bench.release(ReleaseArguments(agent: "s1/main"))
        #expect(result.released.first?.work == "reset")
        #expect(resetCalls(bench) > 0)
        #expect(try bench.state().simulators.first?.dirty == false)
    }

    // MARK: End to end

    @Test func aBlockedClaimWaitsThenGetsTheSimulatorTheHolderReleased() throws {
        let device = B.device(1, .booted)
        var bench = B([device])
        bench.physicalMemoryBytes = 4 << 30
        try ClaimLimitsTests.config(bench, #"{"memoryBudgetGB": 4}"#)
        try bench.write(State(simulators: [B.record(device)]))
        let held = try bench.claim(ClaimArguments(agent: "s1/main"))

        let error = ClaimLimitsTests.thrown { _ = try bench.claim(ClaimArguments(agent: "s2/main")) }
        #expect(error?.id == .budgetFull)
        #expect(bench.clock.slept.withLock { $0.count } == 30)
        let waiter = try #require(try bench.state().waiters?.first)
        #expect(try bench.state().waiters?.count == 1)
        #expect(waiter.blocker == "budget" && waiter.key.identity == "s2/main" && waiter.since == P.now)
        // Passes 10 s apart refreshed it.
        #expect(waiter.lastSeen > waiter.since)

        let released = try bench.release(ReleaseArguments(agent: "s1/main"))
        #expect(released.released.first?.work == "deferred")
        #expect(bench.sims.device(held.udid)?.state == .booted)

        let result = try bench.claim(ClaimArguments(agent: "s2/main"))
        #expect(result.udid == held.udid)
        #expect(try bench.state().waiters == nil)
        // It was dirty: the claim reset it first, as it does any dirty simulator.
        #expect(resetCalls(bench) > 0)
    }

    @Test func aClaimBlockedByTheCountFailsPoolBusyAndLeavesAWaiter() throws {
        let held = ClaimLimitsTests.device(1, .booted)
        let bench = B([held])
        try ClaimLimitsTests.config(bench, #"{"maxSimulators": 1}"#)
        try bench.write(State(simulators: [ClaimLimitsTests.record(held)], claims: [ClaimLimitsTests.claim(on: held)]))
        let error = ClaimLimitsTests.thrown { _ = try bench.claim() }
        #expect(error?.id == .poolBusy)
        #expect(ClaimLimitsTests.extra(error, "roomComing") == nil)
        let waiters = try #require(try bench.state().waiters)
        #expect(waiters.map(\.blocker) == ["count"] && waiters.first?.key.checkout == bench.checkout)
        // The claim that then succeeds drops it.
        try bench.write({
            var state = try bench.state()
            state.claims = []
            return state
        }())
        _ = try bench.claim()
        #expect(try bench.state().waiters == nil)
    }

    // MARK: roomComing

    func resetting(_ number: Int, owner: ProcessEntry = P.agent, releasedKey: ClaimKey? = Self.other) -> SimulatorRecord {
        var record = B.record(B.device(number, .booted))
        record.dirty = true
        record.busy = BusyMark(owner: ProcessRef(owner), step: .reset, prepare: false, started: P.now, releasedKey: releasedKey)
        return record
    }

    @Test func aRoomBlockedRefusalNamesTheSimulatorALiveReleaseIsResetting() throws {
        var bench = B([B.device(1, .booted)])
        bench.physicalMemoryBytes = 4 << 30
        try ClaimLimitsTests.config(bench, #"{"memoryBudgetGB": 4}"#)
        try bench.write(State(simulators: [resetting(1)]))
        let error = ClaimLimitsTests.thrown { _ = try bench.claim() }
        #expect(error?.id == .budgetFull)
        #expect(ClaimLimitsTests.extra(error, "roomComing") == .string("simflock base 1"))
        #expect(error?.message.contains("not one of the 3 tries") == true)
        #expect(error?.message.contains("simflock base 1") == true)
    }

    @Test func aRefusalWithNoResetRunningHasNoRoomComing() throws {
        let held = B.device(1, .booted)
        var bench = B([held])
        bench.physicalMemoryBytes = 4 << 30
        try ClaimLimitsTests.config(bench, #"{"memoryBudgetGB": 4}"#)
        try bench.write(State(simulators: [B.record(held)], claims: [ClaimLimitsTests.claim(on: held)]))
        let error = ClaimLimitsTests.thrown { _ = try bench.claim() }
        #expect(error?.id == .budgetFull && ClaimLimitsTests.extra(error, "roomComing") == nil)
        #expect(error?.message.contains("not one of the 3 tries") == false)
    }

    @Test func roomComingChecksOnlyThatTheMarksOwnerIsNotGone() {
        let table = P.table(P.agent)
        #expect(Waiters.roomComing(State(simulators: [resetting(1)]), processes: table) == "simflock base 1")
        let dead = State(simulators: [resetting(1, owner: ReconcileOrphanTests.dead)])
        #expect(Waiters.roomComing(dead, processes: table) == nil)
        // A reset that is not a release's (no released key) or another step does not count.
        #expect(Waiters.roomComing(State(simulators: [resetting(1, releasedKey: nil)]), processes: table) == nil)
        var shutdown = resetting(1)
        shutdown.busy?.step = .shutdown
        #expect(Waiters.roomComing(State(simulators: [shutdown]), processes: table) == nil)
    }

    @Test func aPreparesRefusalNeverGetsRoomComing() throws {
        let bench = B([B.device(3, .booted)])
        var reset = resetting(3)
        reset.busy?.started = P.now
        try bench.write(State(simulators: [ClaimLimitsTests.preparing(1), ClaimLimitsTests.preparing(2), reset]))
        let error = ClaimLimitsTests.thrown { _ = try bench.claim() }
        #expect(error?.id == .poolBusy)
        #expect(ClaimLimitsTests.extra(error, "roomComing") == nil)
        #expect(error?.message.contains("not one of the 3 tries") == false)
        #expect(try bench.state().waiters == nil)
    }

    // MARK: State coding

    static let file = URL(filePath: "/tmp/simflock-home/state.json")

    @Test func aStateWithWaitersRoundTrips() throws {
        let state = State(waiters: [
            Waiter(key: Self.key, blocker: "budget", since: StateModelTests.date, lastSeen: StateModelTests.date.addingTimeInterval(10)),
            Waiter(key: Self.other, blocker: "count", since: StateModelTests.date, lastSeen: StateModelTests.date),
        ])
        #expect(try StateCoding.decode(StateCoding.encode(state), file: Self.file) == state)
    }

    @Test func aStateWithNoWaitersHasNoWaitersKey() throws {
        let text = String(decoding: try StateCoding.encode(State()), as: UTF8.self)
        #expect(!text.contains("waiters"))
    }

    @Test func aVersionOneFileWithAnUnknownTopLevelKeyStillDecodes() throws {
        let text = #"{"version": 1, "simulators": [], "claims": [], "futureThing": {"a": [1, 2]}}"#
        #expect(try StateCoding.decode(Data(text.utf8), file: Self.file) == State())
    }
}
