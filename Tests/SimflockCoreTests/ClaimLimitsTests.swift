import Foundation
@testable import SimflockCore
import SimflockTestSupport
import Synchronization
import Testing

/// Tier 1: `claim` under the limits, end to end in Core on the in-memory backend: eviction at
/// `maxSimulators`, the prepare limit at each seam, the budget's errors, the claim wait, and
/// the rules that meet them. Racers run inside a `simctl` call of the first claim
/// (`SimWorld.before`), when its lock is free, as a second process would.
@Suite struct ClaimLimitsTests {
    typealias B = ClaimBench

    static func config(_ bench: B, _ text: String) throws {
        try Data(text.utf8).write(to: URL(filePath: bench.scratch.path("config.json")))
    }

    static func device(_ number: Int, _ state: SimulatorState, set: String = "base", services: SimWorld.Services = .slim) -> SimWorld.Device {
        SimWorld.Device(udid: Pool.udid(number), name: "simflock \(set) \(number)", state: state, services: services)
    }

    static func record(_ device: SimWorld.Device, set: String = "base", lastUsed: Double = -60) -> SimulatorRecord {
        SimulatorRecord(
            udid: device.udid, name: device.name, set: set, deviceType: device.deviceType, runtime: device.runtime,
            lastUsed: Pool.now.addingTimeInterval(lastUsed), slimmed: true
        )
    }

    /// A claim of the agent on `device`, with another checkout's key.
    static func claim(on device: SimWorld.Device, id: String = "c-000000aa") -> ClaimRecord {
        ClaimRecord(
            id: id, key: ClaimKey(checkout: "/Users/tester/Repos/other", set: "base", name: id), udid: device.udid,
            owner: ProcessRef(Pool.agent), leaseEnd: Pool.now.addingTimeInterval(3600)
        )
    }

    /// A live prepare in another process (the agent's PID stands in for a simflock): a create
    /// whose name is recorded and whose `simctl create` has not returned.
    static func preparing(_ number: Int) -> SimulatorRecord {
        var record = Pool.record(number, udid: .some(nil))
        record.busy = BusyMark(owner: ProcessRef(Pool.agent), claimKey: ClaimKey(checkout: "/x", set: "base", name: "\(number)"),
                               step: .create, prepare: true, started: Pool.now)
        return record
    }

    static func thrown(_ body: () throws -> Void) -> SimflockError? {
        do { try body() } catch let error as SimflockError { return error } catch { return nil }
        return nil
    }

    static func extra(_ error: SimflockError?, _ key: String) -> JSONValue? {
        error?.extras.first { $0.0 == key }?.1
    }

    // MARK: Count cap and eviction

    @Test func atTheCapACreateEvictsTheLeastRecentlyUsedFreeSimulatorFirst() throws {
        let old = Self.device(1, .shutdown, set: "intelligence")
        let warm = Self.device(2, .booted, set: "intelligence")
        let bench = B([old, warm])
        try Self.config(bench, #"{"maxSimulators": 2}"#)
        try bench.write(State(simulators: [Self.record(old, set: "intelligence", lastUsed: -600), Self.record(warm, set: "intelligence")]))
        let result = try bench.claim()
        #expect(result.name == "simflock base 1")
        #expect(bench.sims.steps == ["simctl delete", "simctl create", "simslim on", "simctl bootstatus", "simslim verify"])
        #expect(bench.sims.calls("simctl delete") == ["simctl delete \(old.udid)"])
        let state = try bench.state()
        #expect(state.simulators.map(\.name).sorted() == ["simflock base 1", "simflock intelligence 2"])
        let delete = try #require(bench.events().first { $0["event"] as? String == "delete" })
        #expect(delete["udid"] as? String == old.udid && delete["reason"] as? String == "evict" && delete["result"] as? String == "deleted")
        #expect(bench.events().compactMap { $0["event"] as? String } == ["delete", "create", "slim", "claim"])
        #expect(bench.timeouts("simctl delete") == Timing.standard.deleteTimeout)
    }

    @Test func aWarmVictimIsShutDownBeforeItIsDeleted() throws {
        let warm = Self.device(1, .booted, set: "intelligence")
        let bench = B([warm])
        try Self.config(bench, #"{"maxSimulators": 1}"#)
        try bench.write(State(simulators: [Self.record(warm, set: "intelligence")]))
        _ = try bench.claim()
        #expect(bench.sims.steps.prefix(3) == ["simctl shutdown", "simctl delete", "simctl create"])
        #expect(try bench.state().simulators.count == 1)
    }

    @Test func nothingFreeToEvictWaitsThenFailsPoolBusyWithHolders() throws {
        let held = Self.device(1, .booted)
        let bench = B([held])
        try Self.config(bench, #"{"maxSimulators": 1}"#)
        try bench.write(State(simulators: [Self.record(held)], claims: [Self.claim(on: held)]))
        let error = Self.thrown { _ = try bench.claim() }
        #expect(error?.id == .poolBusy && error?.next == "simflock claim")
        #expect(error?.message.contains("maxSimulators 1") == true)
        #expect(Self.extra(error, "holders")?.compact == #"[{"claimId":"c-000000aa","checkout":"/Users/tester/Repos/other","set":"base","leaseMinutes":59}]"#)
        #expect(bench.clock.slept.withLock { $0 } == Array(repeating: 1, count: 30))
        #expect(bench.sims.steps.isEmpty)
        #expect(bench.events().last?["event"] as? String == "refusal" && bench.events().last?["reason"] as? String == "pool_busy")
        #expect(try bench.state().simulators.count == 1)
    }

    @Test func twoClaimsAtTheCapEvictTwoDifferentVictims() throws {
        let first = Self.device(1, .shutdown, set: "intelligence")
        let second = Self.device(2, .shutdown, set: "intelligence")
        let bench = B([first, second])
        try Self.config(bench, #"{"maxSimulators": 2}"#)
        try bench.write(State(simulators: [Self.record(first, set: "intelligence", lastUsed: -600), Self.record(second, set: "intelligence")]))
        let racer = Mutex<Result<ClaimResult, any Error>?>(nil)
        let racing = bench
        bench.sims.before.withLock {
            $0 = { call, _ in
                guard call == "simctl delete", racer.withLock({ $0 == nil }) else { return }
                racer.withLock { $0 = .failure(CancellationError()) }
                let result = Result { try racing.claim(ClaimArguments(name: "b")) }
                racer.withLock { $0 = result }
            }
        }
        let result = try bench.claim(ClaimArguments(name: "a"))
        let other = try #require(try racer.withLock { $0 }?.get())
        #expect(Set(bench.sims.calls("simctl delete")) == ["simctl delete \(first.udid)", "simctl delete \(second.udid)"])
        #expect(result.udid != other.udid && result.name != other.name)
        let state = try bench.state()
        #expect(state.simulators.count == 2 && state.claims.count == 2 && state.simulators.allSatisfy { $0.busy == nil })
    }

    @Test func oneEvictionServesOneCreateNeverTwo() throws {
        let free = Self.device(1, .shutdown, set: "intelligence")
        let bench = B([free])
        try Self.config(bench, #"{"maxSimulators": 1}"#)
        try bench.write(State(simulators: [Self.record(free, set: "intelligence")]))
        let racer = Mutex<SimflockError?>(nil)
        let racing = bench
        let raced = Mutex(false)
        bench.sims.before.withLock {
            $0 = { call, _ in
                guard call == "simctl delete", !raced.withLock({ $0 }) else { return }
                raced.withLock { $0 = true }
                // The victim is marked for the first claim: the second finds nothing to evict.
                racer.withLock { $0 = Self.thrown { _ = try racing.claim(ClaimArguments(name: "b")) } }
            }
        }
        _ = try bench.claim(ClaimArguments(name: "a"))
        #expect(racer.withLock { $0 }?.id == .poolBusy)
        #expect(bench.sims.calls("simctl delete").count == 1)
        #expect(try bench.state().simulators.count == 1)
    }

    @Test func aSecondCreateEvictsOnlyWhenTheFirstFilledTheCap() throws {
        let free = Self.device(1, .shutdown, set: "intelligence")
        let bench = B([free])
        try Self.config(bench, #"{"maxSimulators": 2}"#)
        try bench.write(State(simulators: [Self.record(free, set: "intelligence")]))
        let racer = Mutex<Result<ClaimResult, any Error>?>(nil)
        let racing = bench
        bench.sims.before.withLock {
            $0 = { call, _ in
                guard call == "simctl create", racer.withLock({ $0 == nil }) else { return }
                racer.withLock { $0 = .failure(CancellationError()) }
                let result = Result { try racing.claim(ClaimArguments(name: "b")) }
                racer.withLock { $0 = result }
            }
        }
        _ = try bench.claim(ClaimArguments(name: "a"))
        _ = try #require(try racer.withLock { $0 }?.get())
        #expect(bench.sims.calls("simctl delete") == ["simctl delete \(free.udid)"])
        #expect(try bench.state().simulators.count == 2)
    }

    @Test func aClaimWhoseResetFailedAtTheCapEvictsThatSimulatorAndCreates() throws {
        var dirty = Self.device(1, .booted)
        dirty.userApps = ["com.example.app"]
        let held = Self.device(2, .booted)
        let bench = B([dirty, held])
        try Self.config(bench, #"{"maxSimulators": 2}"#)
        var record = Self.record(dirty, lastUsed: -10)
        record.dirty = true
        try bench.write(State(simulators: [record, Self.record(held, lastUsed: -900)], claims: [Self.claim(on: held)]))
        bench.sims.failing.withLock { $0 = ["simctl listapps"] }
        let result = try bench.claim()
        #expect(result.udid != dirty.udid && result.udid != held.udid)
        #expect(bench.sims.calls("simctl delete") == ["simctl delete \(dirty.udid)"])
        #expect(try bench.state().simulators.count == 2)
    }

    // MARK: The prepare limit

    @Test func aCreateWaitsForAPrepareSlotAndTakesItWhenOneFrees() throws {
        let bench = B()
        try bench.write(State(simulators: [Self.preparing(7), Self.preparing(8)]))
        let store = bench.store
        bench.clock.onSleep.withLock {
            $0 = {
                // The third pass finds one prepare done.
                guard bench.clock.slept.withLock({ $0.count }) == 3 else { return }
                try? store.withLock { state in state.simulators[0].busy = nil }
            }
        }
        let result = try bench.claim()
        #expect(result.name == "simflock base 1")
        #expect(bench.clock.slept.withLock { $0.count } == 3)
        #expect(bench.events().last { $0["event"] as? String == "claim" }?["preparesAtOnce"] as? Int == 2)
    }

    @Test func aCreateWithTwoPreparesRunningFailsPoolBusyAfterItsWait() throws {
        let bench = B()
        try bench.write(State(simulators: [Self.preparing(7), Self.preparing(8)]))
        let error = Self.thrown { _ = try bench.claim() }
        #expect(error?.id == .poolBusy && error?.message.contains("2 run (the limit is 2)") == true)
        #expect(bench.sims.steps.isEmpty)
        #expect(try bench.state().simulators.count == 2)
    }

    @Test func aBootOfASlimSimulatorTakesNoSlot() throws {
        let slim = Self.device(1, .shutdown)
        let bench = B([slim])
        try bench.write(State(simulators: [Self.record(slim), Self.preparing(7), Self.preparing(8)]))
        let result = try bench.claim()
        #expect(result.udid == slim.udid)
        #expect(bench.sims.steps == ["simctl boot", "simctl bootstatus", "simslim verify"])
        #expect(bench.clock.slept.withLock { $0 }.isEmpty)
    }

    @Test func aNeverSlimmedCandidateNeedsASlotAndTheClaimWaits() throws {
        let stock = Self.device(1, .shutdown, services: .stock)
        let bench = B([stock])
        var record = Self.record(stock)
        record.slimmed = false
        try bench.write(State(simulators: [record, Self.preparing(7), Self.preparing(8)]))
        let error = Self.thrown { _ = try bench.claim() }
        #expect(error?.id == .poolBusy)
        #expect(bench.sims.steps.isEmpty)
    }

    @Test func aReSlimOnDriftTakesASlotOrWaitsForOne() throws {
        let drifted = Self.device(1, .shutdown, services: .drifted)
        let bench = B([drifted])
        try bench.write(State(simulators: [Self.record(drifted), Self.preparing(7), Self.preparing(8)]))
        let store = bench.store
        let seen = Mutex<BusyMark?>(nil)
        bench.sims.before.withLock {
            $0 = { call, _ in
                guard call == "simslim on" else { return }
                seen.withLock { $0 = (try? store.withLock { $0 })?.simulators.first { $0.udid == drifted.udid }?.busy }
            }
        }
        bench.clock.onSleep.withLock {
            $0 = {
                guard bench.clock.slept.withLock({ $0.count }) == 2 else { return }
                try? store.withLock { state in state.simulators[1].busy = nil }
            }
        }
        _ = try bench.claim()
        #expect(bench.sims.steps == ["simctl boot", "simctl bootstatus", "simslim verify", "simslim on", "simctl bootstatus", "simslim verify"])
        #expect(bench.clock.slept.withLock { $0.count } == 2)
        #expect(seen.withLock { $0 }?.prepare == true && seen.withLock { $0 }?.step == .slim)
    }

    @Test func aReSlimThatNeverGetsASlotFailsPoolBusyAndClearsItsMark() throws {
        let drifted = Self.device(1, .shutdown, services: .drifted)
        let bench = B([drifted])
        try bench.write(State(simulators: [Self.record(drifted), Self.preparing(7), Self.preparing(8)]))
        let error = Self.thrown { _ = try bench.claim() }
        #expect(error?.id == .poolBusy)
        #expect(bench.sims.calls("simslim on").isEmpty)
        let record = try #require(try bench.state().simulators.first { $0.udid == drifted.udid })
        // Drifted and left booted: never handed out warm before a `verify`.
        #expect(record.busy == nil && !record.slimmed)
        #expect(try bench.state().claims.isEmpty)
        bench.sims.devices.withLock { $0[0].services = .slim }
        let next = try bench.claim(ClaimArguments(name: "next"))
        #expect(next.udid == drifted.udid)
        #expect(bench.sims.steps.suffix(1) == ["simslim verify"])
    }

    // MARK: The budget

    /// The ceiling (here the 4 GB budget: 75 % of a 4 GB Mac is less) is the hard limit.
    @Test func aFullCeilingOfSimflocksOwnWaitsThenFailsBudgetFull() throws {
        let held = Self.device(1, .booted)
        var bench = B([held])
        bench.physicalMemoryBytes = 4 << 30
        try Self.config(bench, #"{"memoryBudgetGB": 4}"#)
        try bench.write(State(simulators: [Self.record(held)], claims: [Self.claim(on: held)]))
        let error = Self.thrown { _ = try bench.claim() }
        #expect(error?.id == .budgetFull && error?.id.action == .retry && error?.next == "simflock claim")
        #expect(error?.message.contains("Do not boot a simulator outside the pool") == true)
        #expect(Self.extra(error, "holders")?.compact.contains(#""claimId":"c-000000aa""#) == true)
        #expect(Self.extra(error, "usedGB") == .double(3.8) && Self.extra(error, "neededGB") == .double(3.8))
        #expect(Self.extra(error, "budgetGB") == .double(4) && Self.extra(error, "ceilingGB") == .double(4))
        #expect(bench.clock.slept.withLock { $0.count } == 30)
        #expect(bench.sims.steps.isEmpty)
    }

    /// Over the budget but under the ceiling, the claim goes on and says so.
    @Test func overTheBudgetUnderTheCeilingTheClaimGoesOnWithOverBudget() throws {
        let held = Self.device(1, .booted)
        let bench = B([held])
        try Self.config(bench, #"{"memoryBudgetGB": 4}"#)
        try bench.write(State(simulators: [Self.record(held)], claims: [Self.claim(on: held)]))
        let result = try bench.claim()
        #expect(result.overBudget == OverBudget(budgetGB: 4, usedGB: 7.6, others: []))
        #expect(result.json.compact.contains(#""overBudget":true,"budgetGB":4.0,"usedGB":7.6"#))
        let claim = try #require(bench.events().last { $0["event"] as? String == "claim" })
        #expect(claim["overBudget"] as? Bool == true && claim["usedGB"] as? Double == 7.6)
        #expect(bench.clock.slept.withLock { $0 }.isEmpty)
    }

    /// Simulators simflock does not own no longer refuse a claim: it goes
    /// on over the budget and names them.
    @Test func simulatorsSimflockDoesNotOwnMakeTheClaimOverBudget() throws {
        let own = SimWorld.Device(udid: "00000000-0000-4000-8000-0000000000ff", name: "iPhone 17", state: .booted)
        let bench = B([own])
        try Self.config(bench, #"{"memoryBudgetGB": 12}"#)
        let result = try bench.claim()
        #expect(result.overBudget?.usedGB == 13.8 && result.overBudget?.others.map(\.name) == ["iPhone 17"])
        #expect(result.json.compact.contains(
            #""others":[{"udid":"00000000-0000-4000-8000-0000000000ff","name":"iPhone 17","set":"default","state":"Booted","costGB":10.0}]"#
        ))
        #expect(bench.clock.slept.withLock { $0 }.isEmpty)
    }

    @Test func withinTheBudgetTheClaimSaysItIsNotOver() throws {
        let result = try B().claim()
        #expect(result.overBudget == nil && result.json.compact.contains(#""overBudget":false"#))
    }

    @Test func criticalPressureWaitsThenFailsMemoryPressure() throws {
        var bench = B()
        bench.pressure = .critical
        let error = Self.thrown { _ = try bench.claim() }
        #expect(error?.id == .memoryPressure && error?.id.action == .retry && error?.next == "simflock claim")
        #expect(Self.extra(error, "pressure") == .string("critical"))
        #expect(error?.message.contains("after 3 tries stop and tell the owner") == true)
        #expect(bench.clock.slept.withLock { $0.count } == 30)
        #expect(bench.sims.steps.isEmpty)
        #expect(bench.events().last?["reason"] as? String == "memory_pressure")
    }

    @Test func warnPressureLetsAClaimWithinTheBudgetThrough() throws {
        var bench = B()
        bench.pressure = .warn
        #expect(try bench.claim().overBudget == nil)
        // Over the budget, warn refuses it.
        let held = Self.device(1, .booted)
        var over = B([held])
        over.pressure = .warn
        try Self.config(over, #"{"memoryBudgetGB": 4}"#)
        try over.write(State(simulators: [Self.record(held)], claims: [Self.claim(on: held)]))
        let error = Self.thrown { _ = try over.claim() }
        #expect(error?.id == .memoryPressure && Self.extra(error, "pressure") == .string("warn"))
    }

    @Test func warmSimulatorsAreShutDownForRoomBeforeTheBoot() throws {
        let warm = Self.device(1, .booted, set: "intelligence")
        let bench = B([warm])
        try Self.config(bench, #"{"memoryBudgetGB": 8}"#)
        try bench.write(State(simulators: [Self.record(warm, set: "intelligence")]))
        _ = try bench.claim()
        #expect(bench.sims.steps.prefix(2) == ["simctl shutdown", "simctl create"])
        #expect(bench.sims.device(warm.udid)?.state == .shutdown)
        #expect(bench.events().contains { $0["event"] as? String == "shutdown" && $0["reason"] as? String == "budget" })
    }

    @Test func theFirstSimulatorFitsABudgetSmallerThanItself() throws {
        let bench = B()
        try Self.config(bench, #"{"memoryBudgetGB": 2}"#)
        #expect(try bench.claim().name == "simflock base 1")
    }

    @Test func aResumedClaimsBootNeedsRoomToo() throws {
        let mine = Self.device(1, .shutdown)
        let held = Self.device(2, .booted)
        var bench = B([mine, held])
        bench.physicalMemoryBytes = 4 << 30
        try Self.config(bench, #"{"memoryBudgetGB": 4}"#)
        let own = ClaimRecord(id: "c-00000001", key: bench.key(), udid: mine.udid, owner: nil, leaseEnd: Pool.now.addingTimeInterval(60))
        try bench.write(State(simulators: [Self.record(mine), Self.record(held)], claims: [own, Self.claim(on: held)]))
        let error = Self.thrown { _ = try bench.claim() }
        #expect(error?.id == .budgetFull)
        // The lease was not renewed by a claim that could not boot.
        #expect(try bench.state().claims.first { $0.id == "c-00000001" }?.leaseEnd == own.leaseEnd)
        try Self.config(bench, #"{"memoryBudgetGB": 8}"#)
        let result = try bench.claim()
        #expect(result.resumed && result.udid == mine.udid)
    }

    // MARK: Rules under the limits

    @Test func theSameKeyWaitsForItsReleasesResetAndTakesTheSimulatorBack() throws {
        let released = Self.device(1, .booted)
        let bench = B([released])
        try Self.config(bench, #"{"maxSimulators": 1}"#)
        var record = Self.record(released)
        record.dirty = true
        record.busy = BusyMark(owner: ProcessRef(Pool.agent), step: .reset, prepare: false, started: Pool.now, releasedKey: bench.key())
        try bench.write(State(simulators: [record]))
        let store = bench.store
        bench.clock.onSleep.withLock {
            $0 = {
                guard bench.clock.slept.withLock({ $0.count }) == 2 else { return }
                try? store.withLock { state in
                    state.simulators[0].busy = nil
                    state.simulators[0].dirty = false
                }
            }
        }
        let result = try bench.claim()
        #expect(result.udid == released.udid)
        #expect(bench.sims.steps.isEmpty)
    }

    @Test func anotherKeyDoesNotWaitForThatResetAndCreates() throws {
        let released = Self.device(1, .booted)
        let bench = B([released])
        var record = Self.record(released)
        record.dirty = true
        record.busy = BusyMark(
            owner: ProcessRef(Pool.agent), step: .reset, prepare: false, started: Pool.now,
            releasedKey: bench.key(name: "someone-else")
        )
        try bench.write(State(simulators: [record]))
        let result = try bench.claim()
        #expect(result.udid != released.udid && bench.clock.slept.withLock { $0 }.isEmpty)
    }

    @Test func aClockSetBackDuringTheWaitDoesNotStretchIt() throws {
        let bench = B()
        try bench.write(State(simulators: [Self.preparing(7), Self.preparing(8)]))
        bench.clock.onSleep.withLock {
            $0 = {
                if bench.clock.slept.withLock({ $0.count }) == 5 { bench.clock.advance(-3600) }
            }
        }
        let error = Self.thrown { _ = try bench.claim() }
        #expect(error?.id == .poolBusy)
        #expect(bench.clock.slept.withLock { $0.count } == 30)
    }
}

extension ClaimBench {
    /// The time limit the last call of `tool step` was given.
    func timeouts(_ call: String) -> Double? { sims.timeouts.withLock { $0[call] } }
}
