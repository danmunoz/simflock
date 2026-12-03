import Foundation
@testable import SimflockCore
import SimflockTestSupport
import Testing

/// The limit decisions as pure functions of state, listings and config: what counts, the budget's
/// arithmetic, the first-simulator rule, the soft budget against the ceiling, the pressure gate,
/// the warm simulators shut down for room, the eviction victim, and the claim wait's clock.
@Suite struct LimitsTests {
    static let alive = Pool.agent
    static let dead = ProcessEntry(pid: 31_337, parentPID: 1, startMicroseconds: 1, name: "simflock")

    static func mark(_ step: BusyStep, prepare: Bool, owner: ProcessEntry = alive, key: ClaimKey? = Self.key) -> BusyMark {
        BusyMark(owner: ProcessRef(owner), claimKey: key, step: step, prepare: prepare, started: Pool.now)
    }

    static let key = ClaimKey(checkout: "/Users/tester/Repos/app", set: "base")

    static func check(_ state: State, _ listed: [ListedSimulator], testing: [ListedSimulator] = [], budget: Double = 16, max: Int = 8) -> LimitCheck {
        LimitCheck(state: state, listings: Pool.listings(listed, testing: testing), limits: PoolLimits(maxSimulators: max, budgetGB: budget))
    }

    // MARK: What counts

    @Test func preparesCountEveryMarkReconcileKeptWithPrepareTrue() throws {
        let state = State(simulators: [
            Pool.record(1, busy: Self.mark(.create, prepare: true)),
            Pool.record(2, busy: Self.mark(.verify, prepare: true)),
            Pool.record(3, busy: Self.mark(.boot, prepare: false)),
            Pool.record(4, busy: Self.mark(.reset, prepare: false, key: nil)),
            Pool.record(5, busy: Self.mark(.delete, prepare: true)),
        ])
        #expect(PoolLimits.prepares(in: state) == 3)
        // A dead `slim` mark inside its orphan grace still holds its slot; past it, reconcile
        // clears it and the slot is free.
        var slim = Self.mark(.slim, prepare: true, owner: Self.dead)
        slim.started = Pool.now.addingTimeInterval(-10)
        let orphan = State(simulators: [Pool.record(1, busy: slim)])
        let listings = Pool.listings([Pool.listed(1, .shutdown)])
        let within = Reconcile.run(orphan, listings: listings, processes: Pool.table(), now: Pool.now, me: ProcessRef(Pool.me))
        #expect(PoolLimits.prepares(in: within.state) == 1)
        let past = Reconcile.run(orphan, listings: listings, processes: Pool.table(), now: Pool.now.addingTimeInterval(Timing.standard.slimGrace - 9), me: ProcessRef(Pool.me))
        #expect(PoolLimits.prepares(in: past.state) == 0)
    }

    @Test func theCapCountsNameOnlyRecordsReservationsAndVictimsButNotDedicated() {
        var reservation = Pool.record(3, udid: .some(nil))
        reservation.reservedUntil = Pool.now.addingTimeInterval(3000)
        let state = State(simulators: [
            Pool.record(1),
            Pool.record(2, udid: .some(nil), busy: Self.mark(.create, prepare: true)),
            reservation,
            Pool.record(4, busy: Self.mark(.delete, prepare: true)),
            Pool.record(5, set: "account", dedicated: "app"),
        ])
        #expect(PoolLimits.counted(in: state) == 4)
    }

    @Test func configAutoIsHalfTheRAMAndANumberIsTaken() {
        let auto = PoolLimits(config: Config(), physicalMemoryBytes: 32 << 30)
        #expect(auto.budgetGB == 16 && auto.maxSimulators == 8)
        let set = PoolLimits(config: Config(memoryBudget: .gigabytes(7.5), maxSimulators: 3), physicalMemoryBytes: 32 << 30)
        #expect(set.budgetGB == 7.5 && set.maxSimulators == 3)
        #expect(PoolLimits(config: Config(), physicalMemoryBytes: 16 << 30).budgetGB == 8)
    }

    // MARK: Budget arithmetic

    @Test func runningSimulatorsCostTheirSetAndEverythingElseTheStockCost() {
        let state = State(simulators: [Pool.record(1), Pool.record(2, set: "widgets"), Pool.record(3, set: "intelligence")])
        let listed = [
            Pool.listed(1, .booted), Pool.listed(2, .booting, set: "widgets"), Pool.listed(3, .shutdown, set: "intelligence"),
            ListedSimulator(udid: "OWN-1", name: "iPhone 17", state: .booted, deviceType: Pool.deviceType, runtime: Pool.runtime),
            ListedSimulator(udid: "OWN-2", name: "iPhone 16", state: .creating, deviceType: Pool.deviceType, runtime: Pool.runtime),
        ]
        // Test clones count from the moment they appear, in every state but shut down.
        let clones = [SimulatorState.booting, .booted, .shuttingDown, .shutdown].enumerated().map { index, state in
            ListedSimulator(udid: "CLONE-\(index)", name: "Clone \(index + 1) of simflock base 1", state: state,
                            deviceType: Pool.deviceType, runtime: Pool.runtime)
        }
        let commitment = Budget.commitment(state: state, listings: Pool.listings(listed, testing: clones), budgetGB: 16)
        #expect(Budget.centi(commitment.use.poolGB) == 1230)
        #expect(commitment.use.otherGB == 10 && commitment.use.testingClonesGB == 30)
        #expect(commitment.unmanagedGB == 40 && commitment.pendingGB == 0)
        #expect(Budget.centi(commitment.totalGB) == 5230)
    }

    @Test func claimsInProgressCountBeforeTheListingShowsThemUp() {
        let victim = Pool.record(4, set: "intelligence", busy: Self.mark(.delete, prepare: true, key: ClaimKey(checkout: "/c", set: "widgets")))
        var reservation = Pool.record(5, udid: .some(nil))
        reservation.reservedUntil = Pool.now.addingTimeInterval(60)
        let state = State(simulators: [
            Pool.record(1, udid: .some(nil), busy: Self.mark(.create, prepare: true)),
            Pool.record(2, busy: Self.mark(.boot, prepare: false)),
            Pool.record(3, busy: Self.mark(.verify, prepare: false)),
            victim, reservation,
            // A release's reset (no claim key) on a booted simulator counts as listed.
            Pool.record(6, busy: Self.mark(.reset, prepare: false, key: nil)),
        ])
        let listed = [
            Pool.listed(2, .shutdown), Pool.listed(3, .booted), Pool.listed(4, .booted, set: "intelligence"),
            Pool.listed(6, .booted),
        ]
        let commitment = Budget.commitment(state: state, listings: Pool.listings(listed), budgetGB: 16)
        // 1 (create, 3.8) + 2 (boot, shut down, 3.8) + 4 (the widgets simulator it makes room for, 8.5).
        #expect(Budget.centi(commitment.pendingGB) == 1610)
        // 3 (booted, 3.8) + 4 (the victim, still up, 5.3) + 6 (3.8).
        #expect(Budget.centi(commitment.use.poolGB) == 1290)
    }

    @Test func theFirstSimulatorAlwaysFitsEvenWhenItIsLargerThanTheBudget() {
        let check = Self.check(State(), [], budget: 2)
        #expect(check.admit(prepare: true, addGB: 8.5) == .go(shutdowns: [], overBudget: OverBudget(budgetGB: 2, usedGB: 8.5, others: [])))
        // With one running, nothing more fits a budget smaller than one simulator.
        let running = Self.check(State(simulators: [Pool.record(1)], claims: [Pool.claim(1)]), [Pool.listed(1, .booted)], budget: 2)
        #expect(running.admit(prepare: true, addGB: 3.8) == .blocked(.budget(neededGB: 3.8)))
    }

    @Test func sumsCompareInHundredthsOfAGB() {
        let state = State(simulators: [Pool.record(1)], claims: [Pool.claim(1)])
        let exactly = Self.check(state, [Pool.listed(1, .booted)], budget: 7.6)
        #expect(exactly.admit(prepare: false, addGB: 3.8) == .go(shutdowns: [], overBudget: nil))
        let under = Self.check(state, [Pool.listed(1, .booted)], budget: 7.59)
        #expect(under.admit(prepare: false, addGB: 3.8) == .blocked(.budget(neededGB: 3.8)))
    }

    @Test func nothingToBootNeedsNoRoom() {
        let check = Self.check(State(simulators: [Pool.record(1)]), [Pool.listed(1, .booted)], budget: 1)
        #expect(check.admit(prepare: false, addGB: 0) == .go(shutdowns: [], overBudget: nil))
    }

    static let own = ListedSimulator(udid: "OWN-1", name: "iPhone 17", state: .booted, deviceType: Pool.deviceType, runtime: Pool.runtime)
    static let ownOther = MemoryUse.Other(udid: "OWN-1", name: "iPhone 17", set: .default, state: .booted)

    static func check(
        _ state: State, _ listed: [ListedSimulator], budget: Double, ceiling: Double, pressure: MemoryPressure? = nil
    ) -> LimitCheck {
        LimitCheck(
            state: state, listings: Pool.listings(listed),
            limits: PoolLimits(maxSimulators: 8, budgetGB: budget, ceilingGB: ceiling), pressure: pressure
        )
    }

    /// Simulators simflock does not own no longer block a claim (a refusal sent agents to a stock
    /// simulator outside the pool, which costs more): it goes on over the budget and names them;
    /// the ceiling counts simflock's own simulators only.
    @Test func simulatorsSimflockDoesNotOwnMakeAClaimOverBudgetNotRefused() {
        #expect(Self.check(State(), [Self.own], budget: 12).admit(prepare: true, addGB: 3.8)
            == .go(shutdowns: [], overBudget: OverBudget(budgetGB: 12, usedGB: 13.8, others: [Self.ownOther])))
        let clone = ListedSimulator(udid: "CLONE", name: "Clone 1 of x", state: .booting, deviceType: Pool.deviceType, runtime: Pool.runtime)
        let cloned = Self.check(State(), [], testing: [clone], budget: 12).admit(prepare: false, addGB: 3.8)
        #expect(cloned == .go(shutdowns: [], overBudget: OverBudget(
            budgetGB: 12, usedGB: 13.8, others: [MemoryUse.Other(udid: "CLONE", name: "Clone 1 of x", set: .testing, state: .booting)]
        )))
        #expect(Self.check(State(), [Self.own], budget: 14).admit(prepare: true, addGB: 3.8) == .go(shutdowns: [], overBudget: nil))
        let mixed = State(simulators: [Pool.record(1)], claims: [Pool.claim(1)])
        let listed = [Self.own, Pool.listed(1, .booted)]
        #expect(Self.check(mixed, listed, budget: 14, ceiling: 18).admit(prepare: true, addGB: 3.8)
            == .go(shutdowns: [], overBudget: OverBudget(budgetGB: 14, usedGB: 17.6, others: [Self.ownOther])))
        #expect(Self.check(mixed, listed, budget: 4, ceiling: 7).admit(prepare: true, addGB: 3.8) == .blocked(.budget(neededGB: 3.8)))
    }

    @Test func theCeilingIsTheBudgetOr75PercentOfTheRAMWhicheverIsHigher() {
        #expect(PoolLimits(config: Config(), physicalMemoryBytes: 24 << 30).ceilingGB == 18)
        #expect(PoolLimits(config: Config(memoryBudget: .gigabytes(20)), physicalMemoryBytes: 24 << 30).ceilingGB == 20)
        #expect(PoolLimits(maxSimulators: 8, budgetGB: 12).ceilingGB == 12)
    }

    /// Over the budget, every warm simulator is shut down (they are a cache), and the claim goes
    /// on; the ceiling still holds them all as shut down.
    @Test func overTheBudgetEveryWarmSimulatorIsShutDownAndTheClaimGoesOn() {
        var records = (1...2).map { Pool.record($0) }
        records[0].lastUsed = Pool.now.addingTimeInterval(-60)
        records[1].lastUsed = Pool.now.addingTimeInterval(-600)
        let state = State(simulators: records + [Pool.record(3)], claims: [Pool.claim(3)])
        let listed = (1...3).map { Pool.listed($0, .booted) }
        // 3 × 3.8 = 11.4 running; budget 6: even with both warm down, 3.8 + 3.8 = 7.6 > 6.
        #expect(Self.check(state, listed, budget: 6, ceiling: 18).admit(prepare: true, addGB: 3.8)
            == .go(shutdowns: [1, 0], overBudget: OverBudget(budgetGB: 6, usedGB: 7.6, others: [])))
        // The ceiling counts the warm ones as down: 3.8 + 3.8 = 7.6 fits 7.6, not 7.5.
        #expect(Self.check(state, listed, budget: 6, ceiling: 7.6).admit(prepare: true, addGB: 3.8)
            == .go(shutdowns: [1, 0], overBudget: OverBudget(budgetGB: 6, usedGB: 7.6, others: [])))
        #expect(Self.check(state, listed, budget: 6, ceiling: 7.5).admit(prepare: true, addGB: 3.8) == .blocked(.budget(neededGB: 3.8)))
    }

    @Test func thePressureGateBlocksCriticalAlwaysAndWarnOnlyOverTheBudget() {
        let running = State(simulators: [Pool.record(1)], claims: [Pool.claim(1)])
        let listed = [Pool.listed(1, .booted)]
        // (budget, ceiling): within (8 → 7.6), over (5 → 7.6 > 5, ceiling 10), over the ceiling (5, 6).
        let within = (budget: 8.0, ceiling: 8.0)
        let over = (budget: 5.0, ceiling: 10.0)
        let overCeiling = (budget: 5.0, ceiling: 6.0)
        let overNote = OverBudget(budgetGB: 5, usedGB: 7.6, others: [])
        let levels: [MemoryPressure?] = [nil, .normal, .warn, .critical]
        for level in levels {
            func admit(_ limits: (budget: Double, ceiling: Double), add: Double) -> LimitCheck.Admission {
                Self.check(running, listed, budget: limits.budget, ceiling: limits.ceiling, pressure: level)
                    .admit(prepare: false, addGB: add)
            }
            #expect(admit(within, add: 3.8) == (level == .critical ? .blocked(.pressure(.critical)) : .go(shutdowns: [], overBudget: nil)))
            let expectedOver: LimitCheck.Admission = switch level {
            case .critical: .blocked(.pressure(.critical))
            case .warn: .blocked(.pressure(.warn))
            default: .go(shutdowns: [], overBudget: overNote)
            }
            #expect(admit(over, add: 3.8) == expectedOver)
            #expect(admit(overCeiling, add: 3.8) == .blocked(.budget(neededGB: 3.8)))
            for limits in [within, over, overCeiling] {
                #expect(admit(limits, add: 0) == .go(shutdowns: [], overBudget: nil))
            }
        }
    }

    @Test func warmSimulatorsAreShutDownLeastRecentlyUsedFirstAndOnlyAsManyAsNeeded() {
        var records = (1...3).map { Pool.record($0) }
        records[0].lastUsed = Pool.now.addingTimeInterval(-60)
        records[1].lastUsed = Pool.now.addingTimeInterval(-600)
        records[2].lastUsed = Pool.now.addingTimeInterval(-300)
        let claimed = Pool.record(4)
        let busy = Pool.record(5, busy: Self.mark(.reset, prepare: false, key: nil))
        let state = State(simulators: records + [claimed, busy], claims: [Pool.claim(4)])
        let listed = (1...5).map { Pool.listed($0, .booted) }
        // 5 × 3.8 = 19 running, plus 3.8 is 22.8: one shut down leaves 19 (budget 20), two 15.2
        // (budget 16), three 11.4 (budget 12).
        #expect(Self.check(state, listed, budget: 20).admit(prepare: true, addGB: 3.8) == .go(shutdowns: [1], overBudget: nil))
        #expect(Self.check(state, listed).admit(prepare: true, addGB: 3.8) == .go(shutdowns: [1, 2], overBudget: nil))
        #expect(Self.check(state, listed, budget: 12).admit(prepare: true, addGB: 3.8) == .go(shutdowns: [1, 2, 0], overBudget: nil))
        #expect(Self.check(state, listed, budget: 7).admit(prepare: true, addGB: 3.8) == .blocked(.budget(neededGB: 3.8)))
        #expect(Self.check(state, listed, budget: 20).admit(prepare: true, addGB: 3.8, keep: [1]) == .go(shutdowns: [2], overBudget: nil))
    }

    @Test func thePrepareLimitIsTwo() {
        let one = State(simulators: [Pool.record(1, busy: Self.mark(.slim, prepare: true))])
        #expect(Self.check(one, []).admit(prepare: true, addGB: 3.8) == .go(shutdowns: [], overBudget: nil))
        let two = State(simulators: [Pool.record(1, busy: Self.mark(.slim, prepare: true)), Pool.record(2, busy: Self.mark(.create, prepare: true))])
        #expect(Self.check(two, []).admit(prepare: true, addGB: 3.8) == .blocked(.prepares))
        #expect(Self.check(two, []).admit(prepare: false, addGB: 3.8) == .go(shutdowns: [], overBudget: nil))
    }

    /// The budget is checked before the slot, so a claim the budget refuses is told so, whatever the prepares do.
    @Test func theBudgetIsCheckedBeforeThePrepareSlot() {
        let two = State(simulators: [Pool.record(1, busy: Self.mark(.slim, prepare: true)), Pool.record(2, busy: Self.mark(.create, prepare: true))])
        // The two prepares' 7.6 GB fill a 10 GB budget: no room, whatever the slots.
        #expect(Self.check(two, [Pool.listed(1, .shutdown)], budget: 10).admit(prepare: true, addGB: 3.8) == .blocked(.budget(neededGB: 3.8)))
        let warm = State(simulators: two.simulators + [Pool.record(3)])
        #expect(Self.check(warm, [Pool.listed(1, .shutdown), Pool.listed(3, .booted)], budget: 12).admit(prepare: true, addGB: 3.8) == .blocked(.prepares))
        let one = State(simulators: [Pool.record(3)])
        #expect(Self.check(one, [Pool.listed(3, .booted)], budget: 4).admit(prepare: false, addGB: 3.8, keepUp: [Pool.udid(3)]) == .blocked(.budget(neededGB: 3.8)))
    }

    // MARK: Eviction

    @Test func theVictimIsTheLeastRecentlyUsedFreePoolSimulator() {
        var records = [
            Pool.record(1), Pool.record(2), Pool.record(3), Pool.record(4, busy: Self.mark(.boot, prepare: false)),
            Pool.record(5, set: "account", dedicated: "app"), Pool.record(6), Pool.record(7, udid: .some(nil)),
            Pool.record(8), Pool.record(9),
        ]
        records[0].lastUsed = Pool.now.addingTimeInterval(-10)
        records[1].lastUsed = Pool.now.addingTimeInterval(-20)
        records[2].lastUsed = Pool.now.addingTimeInterval(-5)
        records[3].lastUsed = Pool.now.addingTimeInterval(-900) // busy
        records[4].lastUsed = Pool.now.addingTimeInterval(-900) // dedicated
        records[5].lastUsed = Pool.now.addingTimeInterval(-900) // claimed
        records[6].reservedUntil = Pool.now.addingTimeInterval(60) // a reservation
        records[7].lastUsed = Pool.now.addingTimeInterval(-900) // shutting down
        records[8].lastUsed = Pool.now.addingTimeInterval(-900) // not listed
        let state = State(simulators: records, claims: [Pool.claim(6)])
        let listed = Reconcile.index(DeviceListing(set: .default, simulators: [
            Pool.listed(1, .shutdown), Pool.listed(2, .booted), Pool.listed(3, .shutdown), Pool.listed(4, .shutdown),
            Pool.listed(5, .shutdown, set: "account"), Pool.listed(6, .booted), Pool.listed(8, .shuttingDown),
        ]))
        #expect(Eviction.victim(in: state, listed: listed) == 1)
        #expect(Eviction.victim(in: state, listed: listed, prefer: [Pool.udid(3)]) == 2)
        let none = State(simulators: [Pool.record(6)], claims: [Pool.claim(6)])
        #expect(Eviction.victim(in: none, listed: listed) == nil)
    }

    // MARK: Reconcile and the eviction's mark

    @Test func aLiveEvictorsVictimIsKeptWhenItVanishesInEitherPhase() {
        for step in [BusyStep.evict, .delete] {
            let state = State(simulators: [Pool.record(1, busy: Self.mark(step, prepare: true))])
            let outcome = Pool.reconcile(state, Pool.listings([]))
            #expect(outcome.state.simulators.count == 1 && outcome.events.isEmpty)
        }
    }

    @Test func aDeadEvictorsVictimThatIsGoneIsDroppedTheDeleteLanded() {
        for step in [BusyStep.evict, .delete] {
            let state = State(simulators: [Pool.record(1, busy: Self.mark(step, prepare: true, owner: Self.dead))])
            let outcome = Pool.reconcile(state, Pool.listings([]))
            #expect(outcome.state.simulators.isEmpty)
            #expect(outcome.events.map(\.summary) == [["event": "drop", "udid": Pool.udid(1), "name": "simflock base 1", "reason": "simulator_gone"]])
        }
        var evicting = Pool.record(2)
        evicting.evicting = true
        #expect(Pool.reconcile(State(simulators: [evicting]), Pool.listings([])).state.simulators.isEmpty)
    }

    /// Once `simctl delete` began, the victim never returns to the pool, however long ago:
    /// nothing bounds an orphaned delete.
    @Test func aDeadDeleteMarkMakesTheRecordEvictingAtOnceAndForGood() {
        var mark = Self.mark(.delete, prepare: true, owner: Self.dead)
        mark.started = Pool.now.addingTimeInterval(-3600)
        let state = State(simulators: [Pool.record(1, busy: mark)])
        for listed in [SimulatorState.shutdown, .booted] {
            let outcome = Pool.reconcile(state, Pool.listings([Pool.listed(1, listed)]))
            let record = outcome.state.simulators.first
            #expect(record?.busy == nil && record?.isEvicting == true)
            #expect(PoolLimits.prepares(in: outcome.state) == 0 && PoolLimits.counted(in: outcome.state) == 1)
            let index = Reconcile.index(DeviceListing(set: .default, simulators: [Pool.listed(1, listed)]))
            #expect(Matching.candidates(in: outcome.state, listed: index, kind: SimulatorKind(set: "base", deviceType: Pool.deviceType, runtime: Pool.runtime), checkout: "/c").isEmpty)
        }
        // An unknown owner (EPERM) keeps its mark.
        let root = ProcessEntry(pid: 1, parentPID: 0, startMicroseconds: 5, name: "launchd")
        let unknown = State(simulators: [Pool.record(1, busy: Self.mark(.delete, prepare: true, owner: root))])
        #expect(Pool.reconcile(unknown, Pool.listings([Pool.listed(1, .shutdown)]), table: Pool.table()).state.simulators.first?.busy != nil)
    }

    @Test func aDeadEvictMarkStillListedStaysForTheGraceThenReturnsToThePool() {
        var mark = Self.mark(.evict, prepare: true, owner: Self.dead)
        mark.started = Pool.now.addingTimeInterval(-10)
        let state = State(simulators: [Pool.record(1, busy: mark)])
        let listings = Pool.listings([Pool.listed(1, .shutdown)])
        let within = Pool.reconcile(state, listings)
        #expect(within.state.simulators.first?.busy?.step == .evict)
        #expect(Timing.standard.evictGrace == 48)
        let past = Pool.reconcile(state, listings, at: Pool.now.addingTimeInterval(39))
        #expect(past.state.simulators.first?.busy == nil && past.state.simulators.first?.isEvicting == false)
        #expect(PoolLimits.prepares(in: past.state) == 0)
        // A start in the future (the clock set back) counts from now: no longer grace.
        var future = mark
        future.started = Pool.now.addingTimeInterval(600)
        let back = Pool.reconcile(State(simulators: [Pool.record(1, busy: future)]), listings, at: Pool.now)
        #expect(back.state.simulators.first?.busy?.started == Pool.now)
    }

    /// Most of `simslim on` is its boot, so a killed one's slot is held while its simulator is Booting,
    /// and freed once it is Booted.
    @Test func aDeadSlimMarkHoldsItsSlotUntilTheSimulatorIsBooted() {
        let state = State(simulators: [Pool.record(1, busy: Self.mark(.slim, prepare: true, owner: Self.dead))])
        for (listed, kept) in [(SimulatorState.shutdown, true), (.booting, true), (.booted, false)] {
            let outcome = Pool.reconcile(state, Pool.listings([Pool.listed(1, listed)]))
            #expect((outcome.state.simulators.first?.busy != nil) == kept, "\(listed)")
        }
    }

    @Test func theNextEvictionTakesAnEvictingRecordFirstAndAvoidsAFailedOne() {
        var records = [Pool.record(1), Pool.record(2), Pool.record(3)]
        records[0].lastUsed = Pool.now.addingTimeInterval(-900)
        records[1].lastUsed = Pool.now.addingTimeInterval(-60)
        records[2].evicting = true
        records[2].lastUsed = Pool.now
        let state = State(simulators: records)
        let listed = Reconcile.index(DeviceListing(set: .default, simulators: (1...3).map { Pool.listed($0, .shutdown) }))
        #expect(Eviction.victim(in: state, listed: listed) == 2)
        #expect(Eviction.victim(in: state, listed: listed, avoid: [Pool.udid(3)]) == 0)
        #expect(Eviction.victim(in: state, listed: listed, avoid: [Pool.udid(3), Pool.udid(1)]) == 1)
    }

    // MARK: The claim wait

    @Test func theWaitCountsWholeMillisecondsAndAClockSetBackNeverStretchesIt() {
        var timing = Timing()
        timing.claimWait = 3
        var wait = ClaimWait(timing: timing, began: Pool.now)
        wait.observe(Pool.now.addingTimeInterval(1.0004))
        #expect(wait.elapsed == 1000 && !wait.isOver)
        // Set back an hour: the pass counts one poll interval, not minus an hour.
        wait.observe(Pool.now.addingTimeInterval(-3600))
        #expect(wait.elapsed == 2000)
        wait.observe(Pool.now.addingTimeInterval(-3599))
        #expect(wait.elapsed == 3000 && wait.isOver && wait.seconds == 3)
    }
}
