import Foundation
@testable import SimflockCore
import SimflockTestSupport
import Synchronization
import Testing

/// Tier 1: `claim` end to end in Core on the in-memory backend: an eviction
/// whose delete began never returns its simulator to the pool, a failed eviction or budget
/// shutdown makes the claim decide again, one wait per claim, the same-kind reset at the cap,
/// and truthful `pool_busy` holders.
@Suite struct ClaimReviewTests {
    typealias B = ClaimBench
    typealias L = ClaimLimitsTests

    static func intelligence(_ bench: B, _ devices: [SimWorld.Device], cap: Int) throws {
        try L.config(bench, #"{"maxSimulators": \#(cap)}"#)
        try bench.write(State(simulators: devices.enumerated().map { index, device in
            L.record(device, set: "intelligence", lastUsed: Double(-600 + index))
        }))
    }

    @Test(arguments: ["failing", "hanging"])
    func aDeleteThatFailedOrTimedOutLeavesTheRecordEvictingNeverHandedOut(_ how: String) throws {
        let victim = L.device(1, .shutdown, set: "intelligence")
        let bench = B([victim])
        try Self.intelligence(bench, [victim], cap: 1)
        if how == "failing" {
            bench.sims.failing.withLock { $0 = ["simctl delete"] }
        } else {
            bench.sims.hanging.withLock { $0 = ["simctl delete"] }
        }
        let error = L.thrown { _ = try bench.claim() }
        // Nothing else to evict at the cap: the claim waits out its wait.
        #expect(error?.id == .poolBusy)
        let record = try #require(try bench.state().simulators.first)
        #expect(record.isEvicting && record.busy == nil)
        #expect(bench.events().contains { $0["event"] as? String == "delete" && $0["result"] as? String == "failed" })
        // A claim of its own kind never gets it; a claim at the cap evicts it first, again.
        bench.sims.failing.withLock { $0 = [] }
        bench.sims.hanging.withLock { $0 = [] }
        let next = try bench.claim(ClaimArguments(set: "intelligence"))
        #expect(next.udid != victim.udid && bench.sims.device(victim.udid) == nil)
        #expect(bench.sims.calls("simctl delete").count == 2)
        #expect(bench.sims.calls("simctl boot \(victim.udid)").isEmpty && bench.sims.calls("simslim on \(victim.udid)").isEmpty)
    }

    @Test func aDeleteThatAlreadyLandedIsNotFoundAndThatIsSuccess() throws {
        let victim = L.device(1, .shutdown, set: "intelligence")
        let bench = B([victim])
        try Self.intelligence(bench, [victim], cap: 1)
        var record = L.record(victim, set: "intelligence")
        record.evicting = true
        try bench.write(State(simulators: [record]))
        // The orphaned delete lands just as the next one runs.
        bench.sims.before.withLock {
            $0 = { call, _ in
                if call == "simctl delete" { bench.sims.devices.withLock { $0.removeAll { $0.udid == victim.udid } } }
            }
        }
        _ = try bench.claim()
        #expect(bench.events().contains { $0["event"] as? String == "delete" && $0["result"] as? String == "not_found" })
        #expect(try bench.state().simulators.map(\.name) == ["simflock base 1"])
    }

    @Test func aVictimThatWillNotShutDownIsSkippedAndAnotherIsEvicted() throws {
        let stuck = L.device(1, .booted, set: "intelligence")
        let other = L.device(2, .shutdown, set: "intelligence")
        let bench = B([stuck, other])
        try Self.intelligence(bench, [stuck, other], cap: 2)
        bench.sims.failing.withLock { $0 = ["simctl shutdown \(stuck.udid)"] }
        _ = try bench.claim()
        #expect(bench.sims.calls("simctl delete") == ["simctl delete \(other.udid)"])
        let back = try #require(try bench.state().simulators.first { $0.udid == stuck.udid })
        #expect(back.busy == nil && !back.isEvicting)
    }

    /// Over the ceiling (here the 8 GB budget, on an 8 GB Mac), a warm simulator that will not
    /// shut down means no room.
    @Test func aWarmSimulatorThatWillNotShutDownMeansNoRoomUnderTheCeiling() throws {
        let warm = L.device(1, .booted, set: "intelligence")
        var bench = B([warm])
        bench.physicalMemoryBytes = 8 << 30
        try L.config(bench, #"{"memoryBudgetGB": 8}"#)
        try bench.write(State(simulators: [L.record(warm, set: "intelligence")]))
        bench.sims.failing.withLock { $0 = ["simctl shutdown"] }
        let error = L.thrown { _ = try bench.claim() }
        #expect(error?.id == .budgetFull)
        // No create, no boot: the ceiling held.
        #expect(bench.sims.steps == ["simctl shutdown"])
        let state = try bench.state()
        #expect(state.simulators.count == 1 && state.simulators.allSatisfy { $0.busy == nil })
    }

    /// Under the ceiling, the same failed shutdown only makes the claim over the budget: it goes on.
    @Test func aWarmSimulatorThatWillNotShutDownUnderTheCeilingMakesTheClaimOverBudget() throws {
        let warm = L.device(1, .booted, set: "intelligence")
        let bench = B([warm])
        try L.config(bench, #"{"memoryBudgetGB": 8}"#)
        try bench.write(State(simulators: [L.record(warm, set: "intelligence")]))
        bench.sims.failing.withLock { $0 = ["simctl shutdown"] }
        let result = try bench.claim()
        #expect(result.overBudget == OverBudget(budgetGB: 8, usedGB: 9.1, others: []))
        #expect(bench.sims.steps.prefix(2) == ["simctl shutdown", "simctl create"])
        #expect(bench.sims.device(warm.udid)?.state == .booted)
    }

    @Test func aReSlimsWaitForASlotSpendsWhatIsLeftOfTheClaimsWait() throws {
        let drifted = L.device(1, .shutdown, services: .drifted)
        let bench = B([drifted])
        var record = L.record(drifted)
        record.busy = BusyMark(owner: ProcessRef(Pool.agent), step: .reset, prepare: false, started: Pool.now, releasedKey: bench.key())
        try bench.write(State(simulators: [record, L.preparing(7), L.preparing(8)]))
        let store = bench.store
        bench.clock.onSleep.withLock {
            $0 = {
                // The release's reset ends after 20 s of the claim's wait.
                guard bench.clock.slept.withLock({ $0.count }) == 20 else { return }
                try? store.withLock { state in state.simulators[0].busy = nil }
            }
        }
        let error = L.thrown { _ = try bench.claim() }
        #expect(error?.id == .poolBusy)
        #expect(bench.sims.calls("simslim verify").count == 1 && bench.sims.calls("simslim on").isEmpty)
        // 20 polls waiting for the reset, then only the 10 left for a slot (not 30 more).
        #expect(bench.clock.slept.withLock { $0.count } == 30)
    }

    @Test func atTheCapAnyKeyWaitsForASameKindResetInsteadOfEvicting() throws {
        let released = L.device(1, .booted)
        let free = L.device(2, .shutdown, set: "intelligence")
        let bench = B([released, free])
        try L.config(bench, #"{"maxSimulators": 2}"#)
        var record = L.record(released)
        record.busy = BusyMark(owner: ProcessRef(Pool.agent), step: .reset, prepare: false, started: Pool.now,
                               releasedKey: bench.key(name: "someone-else"))
        try bench.write(State(simulators: [record, L.record(free, set: "intelligence")]))
        let store = bench.store
        bench.clock.onSleep.withLock {
            $0 = {
                guard bench.clock.slept.withLock({ $0.count }) == 2 else { return }
                try? store.withLock { state in state.simulators[0].busy = nil }
            }
        }
        let result = try bench.claim()
        #expect(result.udid == released.udid)
        #expect(bench.sims.calls("simctl delete").isEmpty)
    }

    @Test func belowTheCapAnotherKeysResetIsNotWaitedFor() throws {
        let released = L.device(1, .booted)
        let bench = B([released])
        try L.config(bench, #"{"maxSimulators": 2}"#)
        var record = L.record(released)
        record.busy = BusyMark(owner: ProcessRef(Pool.agent), step: .reset, prepare: false, started: Pool.now,
                               releasedKey: bench.key(name: "someone-else"))
        try bench.write(State(simulators: [record]))
        let result = try bench.claim()
        #expect(result.udid != released.udid && bench.clock.slept.withLock { $0 }.isEmpty)
    }

    @Test func poolBusyFromPreparesNamesTheMarksAndAKilledSimflocksOrphan() throws {
        let slimming = L.device(8, .shutdown, services: .stock)
        let bench = B([slimming])
        // A killed simflock's `simslim on`: its slot is held while the simulator is not booted,
        // for up to 120 s, past this claim's wait.
        var orphan = L.record(slimming)
        orphan.slimmed = false
        orphan.busy = BusyMark(owner: ProcessRef(pid: 31_337, startMicroseconds: 1), claimKey: ClaimKey(checkout: "/y", set: "base"),
                               step: .slim, prepare: true, started: Pool.now)
        try bench.write(State(simulators: [L.preparing(7), orphan]))
        let error = L.thrown { _ = try bench.claim() }
        #expect(error?.id == .poolBusy)
        #expect(error?.message.contains("a killed simflock's `simslim on` may still be running on it") == true)
        let preparing = L.extra(error, "preparing")?.compact ?? ""
        #expect(preparing.contains(#""name":"simflock base 7","udid":null,"step":"create","pid":4242,"orphan":false"#))
        #expect(preparing.contains(#""name":"simflock base 8","udid":"\#(slimming.udid)","step":"slim","pid":31337,"orphan":true"#))
        #expect(L.extra(error, "holders") == .array([]))
    }
}
