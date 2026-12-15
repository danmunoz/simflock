import Foundation
import SimflockCore
import SimflockTestSupport
import Testing

/// Tier 2: the pool's limits with the built `simflock` in several processes on the fake backend.
/// Every test ends with `expectSoundPool`, which also checks the
/// limits over the whole run from the fake's call log (`LimitChecker`). Waits are shortened
/// through `SIMFLOCK_TIMING`.
@Suite struct LimitsProcessTests {
    typealias W = CommandWorld

    static func timing(_ values: [String: Double]) -> [String: String] {
        let body = values.sorted { $0.key < $1.key }.map { "\"\($0.key)\": \($0.value)" }.joined(separator: ", ")
        return [Timing.overrideVariable: "{\(body)}"]
    }

    static func error(_ text: String) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:]
    }

    /// Each of `processes` ended with a claim (exit 0) or a `retry` error (exit 10).
    static func outcomes(_ processes: [BackgroundProcess]) -> (claimed: [[String: Any]], retried: [[String: Any]], other: [String]) {
        var claimed: [[String: Any]] = []
        var retried: [[String: Any]] = []
        var other: [String] = []
        for process in processes {
            guard process.waitForExit(timeout: 60) else {
                other.append("still running")
                continue
            }
            let status = process.process.terminationStatus
            if status == 0, let object = try? JSONSerialization.jsonObject(with: Data(process.stdoutText.utf8)) as? [String: Any] {
                claimed.append(object)
            } else if status == 10, error(process.stderrText)["action"] as? String == "retry" {
                retried.append(error(process.stderrText))
            } else {
                other.append("exit \(status): \(process.stderrText)")
            }
        }
        return (claimed, retried, other)
    }

    /// A live prepare of the test process: a name-only record whose create has not returned.
    static func preparing(_ name: String) -> SimulatorRecord {
        var record = SimulatorRecord(name: name, set: "base", deviceType: W.deviceType, runtime: W.runtime, slimmed: false)
        record.busy = BusyMark(owner: W.liveOwner, claimKey: ClaimKey(checkout: "/x", set: "base", name: name), step: .create,
                               prepare: true, started: W.now())
        return record
    }

    // MARK: Races

    /// 8 claims racing for 2 simulators (`maxSimulators` 2): each gets a claim or a
    /// `retry`, two simulators exist, and no more than two prepares ever overlapped.
    @Test func eightClaimsRacingForTwoSimulatorsEachGetAClaimOrRetry() throws {
        let world = try W(config: #"{"memoryBudgetGB": 64, "maxSimulators": 2}"#)
        try world.backend.control(delay: ["on": 0.4])
        let extra = Self.timing(["claimWait": 1.5, "claimPoll": 0.1])
        let claims = try (1...8).map { try world.start(["claim", "--name", "w\($0)"], extra: extra) }
        let (claimed, retried, other) = Self.outcomes(claims)
        #expect(other.isEmpty, "\(other)")
        #expect(claimed.count == 2 && retried.count == 6)
        #expect(Set(claimed.compactMap { $0["udid"] as? String }).count == 2)
        #expect(retried.allSatisfy { $0["error"] as? String == "pool_busy" && $0["holders"] != nil && $0["next"] != nil })
        #expect(world.calls("create").count == 2)
        try world.expectSoundPool()
    }

    /// 8 claims for 8 new simulators: all are delivered, two prepares at a time, never
    /// three.
    @Test func eightClaimsAtOnceNeverRunMoreThanTwoPrepares() throws {
        let world = try W()
        try world.backend.control(delay: ["on": 0.5])
        let extra = Self.timing(["claimWait": 15, "claimPoll": 0.1])
        let claims = try (1...8).map { try world.start(["claim", "--name", "w\($0)"], extra: extra) }
        let (claimed, _, other) = Self.outcomes(claims)
        #expect(other.isEmpty && claimed.count == 8, "\(other)")
        let prepares = world.timedCalls().filter { $0.step == "on" }.compactMap { call in call.end.map { (call.start, $0) } }
        #expect(prepares.count == 8 && W.mostAtOnce(prepares) <= 2)
        let logged = world.events().compactMap { $0["preparesAtOnce"] as? Int }
        #expect(logged.count == 8 && logged.allSatisfy { (1...2).contains($0) })
        try world.expectSoundPool()
    }

    /// 8 claims under a ceiling that holds two `base` simulators (7.6 of 8 GB:
    /// the 8 GB budget on an 8 GB Mac): two are delivered, the others get `budget_full`, and no
    /// more than two ever ran.
    @Test func eightClaimsUnderACeilingForTwoGetBudgetFull() throws {
        let world = try W(config: #"{"memoryBudgetGB": 8}"#, ramGB: 8)
        try world.backend.control(delay: ["on": 0.3])
        let extra = Self.timing(["claimWait": 1.5, "claimPoll": 0.1])
        let claims = try (1...8).map { try world.start(["claim", "--name", "w\($0)"], extra: extra) }
        let (claimed, retried, other) = Self.outcomes(claims)
        #expect(other.isEmpty, "\(other)")
        #expect(claimed.count == 2 && retried.count == 6)
        // The ceiling is checked before the slot: every refusal is `budget_full`,
        // however long the two prepares take. Its holders are the claims done by then.
        #expect(retried.allSatisfy { $0["error"] as? String == "budget_full" && (($0["holders"] as? [Any])?.count ?? 9) <= 2 })
        try world.expectSoundPool()
    }

    // MARK: The prepare limit

    /// A boot of a slim simulator takes no slot; a re-slim on drift takes one, or waits and fails
    /// with `pool_busy` while two prepares run, and leaves the drifted simulator to be verified.
    @Test func aBootOfASlimSimulatorTakesNoSlotAndAReSlimOnDriftTakesOne() throws {
        let world = try W()
        let slim = try world.slimSimulator("simflock base 1", booted: false)
        // Slimmed with another set's profile: `verify` with `base` reports drift.
        let drifted = try world.slimSimulator("simflock base 2", set: .widgets, booted: false)
        var first = W.record(udid: slim, name: "simflock base 1")
        first.lastUsed = W.now()
        var second = W.record(udid: drifted, name: "simflock base 2")
        second.lastUsed = W.now(-60)
        try world.writeState(State(simulators: [first, second, Self.preparing("simflock base 7"), Self.preparing("simflock base 8")]))
        let start = world.callCount
        let extra = Self.timing(["claimWait": 1, "claimPoll": 0.1])

        let boot = try world.run(["claim", "--name", "a"], extra: extra)
        #expect(boot.status == 0, "\(boot.stderrText)")
        #expect(try W.object(boot)["udid"] as? String == slim)
        // The setup slimmed each once.
        #expect(world.calls("on").count == 2)

        let waiting = try world.run(["claim", "--name", "b"], extra: extra)
        #expect(waiting.status == 10 && Self.error(waiting.stderrText)["error"] as? String == "pool_busy")
        #expect(world.calls("verify", udid: drifted).count == 1 && world.calls("on", udid: drifted).count == 1)
        let left = try #require(try world.readState().simulators.first { $0.udid == drifted })
        #expect(left.busy == nil && !left.slimmed)

        // One prepare ends: the re-slim takes its slot.
        try world.store.withLock { state in state.simulators.removeAll { $0.name == "simflock base 7" } }
        let reslim = try world.run(["claim", "--name", "b"], extra: extra)
        #expect(reslim.status == 0, "\(reslim.stderrText)")
        #expect(try W.object(reslim)["udid"] as? String == drifted)
        #expect(world.calls("on", udid: drifted).count == 2)
        #expect(world.events().last { $0["event"] as? String == "claim" }?["preparesAtOnce"] as? Int == 2)
        try world.expectSoundPool(.init(markOwner: W.liveOwner.pid, firstCall: start))
    }

    /// A killed claim's slot is held only while its orphaned `simslim on` runs (or its
    /// grace lasts), not for the waiting claim's whole wait: the next claim goes on as soon as
    /// one ends, well inside its wait.
    @Test func aDeadHoldersSlotIsFreedWhenItsOrphanEnds() throws {
        let world = try W()
        try world.backend.control(delay: ["on": 2])
        let holders = try ["a", "b"].map { try world.start(["claim", "--name", $0]) }
        #expect(W.waitUntil(timeout: 20) { world.backend.log("delays.jsonl").filter { $0["step"] as? String == "on" }.count == 2 })
        holders.forEach { $0.kill() }
        // The orphans' simulators are Booting, and their slots stay held.
        let status = try W.object(world.run(["status"]))
        let rows = status["simulators"] as? [[String: Any]] ?? []
        #expect(rows.count == 2 && rows.allSatisfy { $0["simctlState"] as? String == "Booting" && $0["state"] as? String == "busy" })
        #expect((status["pool"] as? [String: Any])?["preparing"] as? Int == 2)
        try world.backend.control()
        let began = Date()
        let next = try world.run(["claim", "--name", "c"], extra: Self.timing(["claimWait": 10, "claimPoll": 0.1]))
        #expect(next.status == 0, "\(next.stderrText)")
        #expect(Date().timeIntervalSince(began) < 6)
        // Its first call on a simulator came after an orphan's `simslim on` ended: then it took
        // that simulator, now up and slim, verifying it (no create, no second `on`). An orphan
        // logs its end only as it exits, which on a loaded Mac can come after this claim is done
        // (CI, 2026-12-13); and the slot frees when its simulator shows Booted, just before that
        // exit. So wait for both ends, and allow for that gap.
        #expect(W.waitUntil(timeout: 10) { world.timedCalls().filter { $0.step == "on" }.compactMap(\.end).count == 2 })
        let calls = world.timedCalls()
        let orphanEnds = calls.filter { $0.step == "on" }.compactMap(\.end)
        let first = try #require(calls.first { $0.start > began.timeIntervalSince1970 && !$0.step.hasPrefix("list") })
        #expect(orphanEnds.count == 2 && first.start >= orphanEnds.min()! - 0.5, "\(orphanEnds) \(first.start)")
        #expect(world.calls("create").count == 2 && world.calls("on").count == 2)
        try world.expectSoundPool(.init(allowUnverifiedBoot: true))
    }

    // MARK: Count cap and eviction

    /// Eviction takes the free simulator, never a claimed or busy one (both older),
    /// and with nothing free left the next claim gets `pool_busy`.
    @Test func evictionNeverTakesAClaimedOrBusySimulator() throws {
        let world = try W(config: #"{"memoryBudgetGB": 64, "maxSimulators": 3}"#)
        let claimed = try world.slimSimulator("simflock base 1", booted: true)
        let busy = try world.slimSimulator("simflock base 2", booted: true)
        let free = try world.slimSimulator("simflock intelligence 3", set: .intelligence, booted: false)
        var records = [
            W.record(udid: claimed, name: "simflock base 1"), W.record(udid: busy, name: "simflock base 2"),
            SimulatorRecord(udid: free, name: "simflock intelligence 3", set: "intelligence", deviceType: W.deviceType,
                            runtime: W.runtime, lastUsed: W.now(), slimmed: true),
        ]
        records[0].lastUsed = W.now(-3600)
        records[1].lastUsed = W.now(-3600)
        records[1].busy = BusyMark(owner: W.liveOwner, step: .reset, prepare: false, started: W.now())
        let claim = ClaimRecord(id: "c-00000001", key: ClaimKey(checkout: "/x", set: "base", name: "held"), udid: claimed,
                                owner: W.liveOwner, leaseEnd: W.now(3600))
        try world.writeState(State(simulators: records, claims: [claim]))
        let start = world.callCount
        let made = try world.run(["claim", "--name", "a"])
        #expect(made.status == 0, "\(made.stderrText)")
        #expect(world.calls("delete") == [["delete", free]])
        let refused = try world.run(["claim", "--name", "b"], extra: Self.timing(["claimWait": 0.5, "claimPoll": 0.1]))
        #expect(refused.status == 10 && Self.error(refused.stderrText)["error"] as? String == "pool_busy")
        #expect(world.calls("delete").count == 1)
        #expect(Set(try world.readState().simulators.compactMap(\.udid)).isSuperset(of: [claimed, busy]))
        try world.expectSoundPool(.init(markOwner: W.liveOwner.pid, firstCall: start))
    }

    /// Two claims at a full cap evict two different simulators, one each.
    @Test func twoClaimsAtAFullCapEvictOneSimulatorEach() throws {
        let world = try W(config: #"{"memoryBudgetGB": 64, "maxSimulators": 2}"#)
        let first = try world.slimSimulator("simflock intelligence 1", set: .intelligence, booted: true)
        let second = try world.slimSimulator("simflock intelligence 2", set: .intelligence, booted: false)
        let records = [first, second].enumerated().map { index, udid in
            SimulatorRecord(udid: udid, name: "simflock intelligence \(index + 1)", set: "intelligence", deviceType: W.deviceType,
                            runtime: W.runtime, lastUsed: W.now(Double(-index)), slimmed: true)
        }
        try world.writeState(State(simulators: records))
        try world.backend.control(delay: ["delete": 0.5])
        let claims = try ["a", "b"].map { try world.start(["claim", "--name", $0]) }
        let (claimed, _, other) = Self.outcomes(claims)
        #expect(other.isEmpty && claimed.count == 2, "\(other)")
        #expect(Set(world.calls("delete").map { $0[1] }) == [first, second] && world.calls("delete").count == 2)
        #expect(world.events().filter { $0["event"] as? String == "delete" && $0["result"] as? String == "deleted" }.count == 2)
        try world.expectSoundPool()
    }

    /// A claim killed during its eviction's `simctl delete`: the record
    /// is `evicting` at once and stays so while the orphaned delete runs (here ended only by the
    /// test, after the check), and is dropped when the delete lands.
    @Test func aClaimKilledDuringItsEvictionsDeleteLeavesItEvictingUntilTheDeleteLands() throws {
        let world = try W(config: #"{"memoryBudgetGB": 64, "maxSimulators": 1}"#)
        let victim = try world.slimSimulator("simflock intelligence 1", set: .intelligence, booted: false)
        try world.writeState(State(simulators: [SimulatorRecord(
            udid: victim, name: "simflock intelligence 1", set: "intelligence", deviceType: W.deviceType, runtime: W.runtime,
            slimmed: true
        )]))
        try world.backend.control(delay: ["delete": 600])
        let claim = try world.start(["claim"])
        #expect(world.waitForDelay("delete"))
        claim.kill()
        let status = try W.object(world.run(["status"]))
        #expect((status["simulators"] as? [[String: Any]])?.first?["state"] as? String == "evicting")
        #expect(try world.readState().simulators.first.map { $0.isEvicting && $0.busy == nil } == true)
        // End the orphaned delete's delay: it finishes, and the next command drops the record.
        try world.backend.control(cut: ["delete"])
        #expect(W.waitUntil(timeout: 10) { (try? world.simulatorState(victim)) == nil })
        #expect(try world.run(["status"]).status == 0)
        #expect(try world.readState().simulators.isEmpty)
        #expect(world.events().contains { $0["event"] as? String == "drop" && $0["reason"] as? String == "simulator_gone" })
        let again = try world.run(["claim"])
        #expect(again.status == 0, "\(again.stderrText)")
        try world.expectSoundPool()
    }

    /// An orphaned `simctl delete` far past any grace. No claim ever gets that
    /// simulator; the next claim at the cap deletes it again ("not found" is success) and goes on.
    @Test func anOrphanedDeleteFarPastAnyGraceNeverGivesItsSimulatorBack() throws {
        let world = try W(config: #"{"memoryBudgetGB": 64, "maxSimulators": 2}"#)
        let victim = try world.slimSimulator("simflock intelligence 1", set: .intelligence, booted: false)
        let held = try world.slimSimulator("simflock intelligence 2", set: .intelligence, booted: true)
        var records = [victim, held].enumerated().map { index, udid in
            SimulatorRecord(udid: udid, name: "simflock intelligence \(index + 1)", set: "intelligence", deviceType: W.deviceType,
                            runtime: W.runtime, lastUsed: W.now(Double(index - 600)), slimmed: true)
        }
        records[1].lastUsed = W.now()
        let claim = ClaimRecord(id: "c-00000001", key: ClaimKey(checkout: "/x", set: "intelligence", name: "held"), udid: held,
                                owner: W.liveOwner, leaseEnd: W.now(3600))
        try world.writeState(State(simulators: records, claims: [claim]))
        let start = world.callCount
        try world.backend.control(delay: ["delete": 600])
        let evictor = try world.start(["claim"])
        #expect(world.waitForDelay("delete"))
        evictor.kill()
        // Every grace there is has passed (shortened), and still nobody gets it: a claim of its own
        // kind creates another.
        let short = Self.timing(["resetGrace": 0.1, "createGrace": 0.1, "slimGrace": 0.1, "claimWait": 1, "claimPoll": 0.1])
        Thread.sleep(forTimeInterval: 0.3)
        try Data(#"{"memoryBudgetGB": 64, "maxSimulators": 3}"#.utf8).write(to: world.configFile)
        let same = try world.run(["claim", "intelligence", "--name", "same"], extra: short)
        #expect(same.status == 0, "\(same.stderrText)")
        #expect(try W.object(same)["udid"] as? String != victim)
        #expect(try world.readState().simulators.first { $0.udid == victim }?.isEvicting == true)
        // The orphaned delete never finishes here (it dies; CoreSimulator might have finished it
        // or not): at the cap, the next claim evicts the record first and deletes it again.
        let orphan = try #require(world.backend.log("delays.jsonl").last { $0["step"] as? String == "delete" }?["pid"] as? Int)
        kill(Int32(orphan), SIGKILL)
        try world.backend.control()
        let next = try world.run(["claim", "--name", "next"], extra: short)
        #expect(next.status == 0, "\(next.stderrText)")
        #expect(world.calls("delete").filter { $0.last == victim }.count == 2)
        #expect(try world.readState().simulators.allSatisfy { $0.udid != victim })
        #expect(try world.simulatorState(victim) == nil)
        try world.expectSoundPool(.init(markOwner: W.liveOwner.pid, firstCall: start))
    }

    /// A claim killed during its eviction's `simctl shutdown`: past the grace the
    /// simulator, still there, returns to the pool, and the next claim evicts it again.
    @Test func aClaimKilledDuringItsEvictionsShutdownReturnsTheSimulatorToThePool() throws {
        let world = try W(config: #"{"memoryBudgetGB": 64, "maxSimulators": 1}"#)
        let victim = try world.slimSimulator("simflock intelligence 1", set: .intelligence, booted: true)
        try world.writeState(State(simulators: [SimulatorRecord(
            udid: victim, name: "simflock intelligence 1", set: "intelligence", deviceType: W.deviceType, runtime: W.runtime,
            slimmed: true
        )]))
        try world.backend.control(delay: ["shutdown": 1])
        let claim = try world.start(["claim"])
        #expect(world.waitForDelay("shutdown"))
        claim.kill()
        try world.backend.control()
        let short = Self.timing(["resetGrace": 0.3])
        #expect(W.waitUntil(timeout: 10) { (try? world.simulatorState(victim)) == "Shutdown" })
        Thread.sleep(forTimeInterval: 0.4)
        #expect(try world.run(["status"], extra: short).status == 0)
        let back = try #require(try world.readState().simulators.first)
        #expect(back.udid == victim && back.busy == nil)
        let again = try world.run(["claim"], extra: short)
        #expect(again.status == 0, "\(again.stderrText)")
        #expect(world.calls("delete") == [["delete", victim]])
        try world.expectSoundPool()
    }

    /// At a full cap, a claim racing the release of its own key's claim waits
    /// for the reset and takes the simulator back; it never evicts or creates.
    @Test func atAFullCapTheSameKeyWaitsForItsReleasesResetInsteadOfEvicting() throws {
        let world = try W(config: #"{"memoryBudgetGB": 64, "maxSimulators": 1}"#)
        let first = try world.run(["claim", "--agent", "s1/main"])
        let udid = try #require(try W.object(first)["udid"] as? String)
        try world.backend.control(delay: ["listapps": 1])
        let releasing = try world.start(["release", "--agent", "s1/main"])
        #expect(world.waitForDelay("listapps"))
        let again = try world.run(["claim", "--agent", "s1/main"])
        #expect(again.status == 0, "\(again.stderrText)")
        #expect(try W.object(again)["udid"] as? String == udid)
        #expect(world.calls("delete").isEmpty && world.calls("create").count == 1)
        #expect(releasing.waitForExit(timeout: 30) && releasing.process.terminationStatus == 0)
        try world.backend.control()
        try world.expectSoundPool()
    }

    // MARK: The budget

    /// A booted simulator simflock does not own does not refuse a claim: it goes on over the
    /// budget at once and names it in `others`.
    @Test func aBootedSimulatorSimflockDoesNotOwnMakesTheClaimOverBudget() throws {
        let world = try W(config: #"{"memoryBudgetGB": 12}"#)
        let own = try world.createSimulator("iPhone 17", booted: true)
        let start = world.callCount
        let began = Date()
        let result = try world.run(["claim"])
        #expect(Date().timeIntervalSince(began) < 5)
        #expect(result.status == 0, "\(result.stderrText)")
        let object = try W.object(result)
        #expect(object["overBudget"] as? Bool == true && object["budgetGB"] as? Double == 12 && object["usedGB"] as? Double == 13.8)
        #expect((object["others"] as? [[String: Any]])?.compactMap { $0["udid"] as? String } == [own])
        let event = try #require(world.events().last { $0["event"] as? String == "claim" })
        #expect(event["overBudget"] as? Bool == true)
        try world.expectSoundPool(.init(firstCall: start))
    }

    /// A booted simulator simflock does not own, with room beside it: within the budget.
    @Test func roomBesideASimulatorSimflockDoesNotOwnIsUsed() throws {
        let world = try W(config: #"{"memoryBudgetGB": 14}"#)
        try world.createSimulator("iPhone 17", booted: true)
        let start = world.callCount
        let result = try world.run(["claim"])
        #expect(result.status == 0, "\(result.stderrText)")
        #expect(try W.object(result)["overBudget"] as? Bool == false)
        try world.expectSoundPool(.init(firstCall: start))
    }

    /// A test clone in the testing set counts at the stock cost against the budget.
    @Test func aTestCloneCountsAtTheStockCost() throws {
        let world = try W(config: #"{"memoryBudgetGB": 12}"#)
        let created = try world.backend.runSimctl(["--set", "testing", "create", "Clone 1 of simflock base 1", W.deviceType, W.runtime])
        let clone = created.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
        try world.backend.runSimctl(["--set", "testing", "boot", clone])
        let result = try world.run(["claim"])
        #expect(result.status == 0, "\(result.stderrText)")
        let object = try W.object(result)
        #expect(object["overBudget"] as? Bool == true)
        #expect((object["others"] as? [[String: Any]])?.first?["set"] as? String == "testing")
        try world.expectSoundPool()
    }

    /// A Mac with no testing set: nothing to count there, the claim goes on.
    @Test func aMissingTestingSetCountsNothing() throws {
        let world = try W(config: #"{"memoryBudgetGB": 4}"#)
        try world.backend.control(noTestingSet: true)
        let result = try world.run(["claim"])
        #expect(result.status == 0, "\(result.stderrText)")
        try world.expectSoundPool()
    }

    /// simflock's own simulators fill the ceiling (here the 6 GB budget, on a 6 GB Mac):
    /// `budget_full` after the wait, with the claim that holds the room in `holders`.
    @Test func simflocksOwnSimulatorsFillingTheCeilingGiveBudgetFull() throws {
        let world = try W(config: #"{"memoryBudgetGB": 6}"#, ramGB: 6)
        let first = try world.run(["claim", "--name", "a"])
        #expect(first.status == 0, "\(first.stderrText)")
        let second = try world.run(["claim", "--name", "b"], extra: Self.timing(["claimWait": 0.5, "claimPoll": 0.1]))
        #expect(second.status == 10)
        let error = Self.error(second.stderrText)
        #expect(error["error"] as? String == "budget_full" && error["action"] as? String == "retry")
        #expect(error["next"] as? String == "simflock claim --name b")
        #expect((error["holders"] as? [[String: Any]])?.count == 1 && error["neededGB"] as? Double == 3.8)
        #expect(error["ceilingGB"] as? Double == 6)
        #expect((error["message"] as? String)?.contains("after 3 tries stop and tell the owner") == true)
        #expect(world.calls("create").count == 1)
        try world.expectSoundPool()
    }

    /// The same two claims under the ceiling of a 32 GB Mac (24 GB): the second goes on over the
    /// 6 GB budget and says so.
    @Test func overTheBudgetUnderTheCeilingTheSecondClaimGoesOn() throws {
        let world = try W(config: #"{"memoryBudgetGB": 6}"#)
        #expect(try world.run(["claim", "--name", "a"]).status == 0)
        let second = try world.run(["claim", "--name", "b"])
        #expect(second.status == 0, "\(second.stderrText)")
        let object = try W.object(second)
        #expect(object["overBudget"] as? Bool == true && object["usedGB"] as? Double == 7.6)
        #expect(world.calls("create").count == 2)
        let status = try W.object(try world.run(["status"]))
        let memory = try #require(status["memory"] as? [String: Any])
        #expect(memory["overBudget"] as? Bool == true && memory["ceilingGB"] as? Double == 24 && memory["pressure"] as? String == "normal")
        try world.expectSoundPool()
    }

    /// The first simulator always fits the ceiling, even one smaller than a simulator; the second
    /// does not.
    @Test func theFirstSimulatorFitsACeilingSmallerThanOne() throws {
        let world = try W(config: #"{"memoryBudgetGB": 2}"#, ramGB: 2)
        let first = try world.run(["claim", "--name", "a"])
        #expect(first.status == 0, "\(first.stderrText)")
        #expect(try W.object(first)["overBudget"] as? Bool == true)
        let second = try world.run(["claim", "--name", "b"], extra: Self.timing(["claimWait": 0.3, "claimPoll": 0.1]))
        #expect(second.status == 10 && Self.error(second.stderrText)["error"] as? String == "budget_full")
        try world.expectSoundPool()
    }

    /// A warm simulator is shut down for room before the new one boots.
    @Test func aWarmSimulatorIsShutDownToMakeRoom() throws {
        let world = try W(config: #"{"memoryBudgetGB": 6}"#)
        let first = try world.run(["claim", "--agent", "s1/main"])
        let warm = try #require(try W.object(first)["udid"] as? String)
        #expect(try world.run(["release", "--agent", "s1/main"]).status == 0)
        let start = world.callCount
        let other = try world.run(["claim", "intelligence", "--agent", "s1/main"])
        #expect(other.status == 0, "\(other.stderrText)")
        #expect(try W.object(other)["overBudget"] as? Bool == false)
        #expect(try world.simulatorState(warm) == "Shutdown")
        let steps = world.backend.log("calls.jsonl").dropFirst(start).compactMap { $0["step"] as? String }
        let shutdown = try #require(steps.firstIndex(of: "shutdown"))
        let create = try #require(steps.firstIndex(of: "create"))
        #expect(shutdown < create)
        #expect(world.events().contains { $0["event"] as? String == "shutdown" && $0["reason"] as? String == "budget" })
        try world.expectSoundPool()
    }

    /// Under a ceiling of 6 GB, a warm simulator that will not shut down means no
    /// room: nothing boots past the ceiling, and the claim gets `budget_full`.
    @Test func aWarmSimulatorThatWillNotShutDownUnderTheCeilingMeansBudgetFull() throws {
        let world = try W(config: #"{"memoryBudgetGB": 6}"#, ramGB: 6)
        let first = try world.run(["claim", "--agent", "s1/main"])
        let warm = try #require(try W.object(first)["udid"] as? String)
        #expect(try world.run(["release", "--agent", "s1/main"]).status == 0)
        try world.backend.control(fail: ["shutdown": "error"])
        let other = try world.run(["claim", "intelligence", "--agent", "s1/main"], extra: Self.timing(["claimWait": 0.5, "claimPoll": 0.1]))
        #expect(other.status == 10 && Self.error(other.stderrText)["error"] as? String == "budget_full")
        #expect(world.calls("create").count == 1 && world.calls("shutdown", udid: warm).count == 1)
        #expect(try world.simulatorState(warm) == "Booted")
        try world.backend.control()
        try world.expectSoundPool()
    }

    /// With room under the ceiling, the same failed shutdown only makes the claim over budget.
    @Test func aWarmSimulatorThatWillNotShutDownWithRoomMakesTheClaimOverBudget() throws {
        let world = try W(config: #"{"memoryBudgetGB": 6}"#)
        let first = try world.run(["claim", "--agent", "s1/main"])
        let warm = try #require(try W.object(first)["udid"] as? String)
        #expect(try world.run(["release", "--agent", "s1/main"]).status == 0)
        try world.backend.control(fail: ["shutdown": "error"])
        let other = try world.run(["claim", "intelligence", "--agent", "s1/main"])
        #expect(other.status == 0, "\(other.stderrText)")
        #expect(try W.object(other)["overBudget"] as? Bool == true)
        #expect(try world.simulatorState(warm) == "Booted")
        try world.backend.control()
        try world.expectSoundPool()
    }

    // MARK: The pressure gate

    /// Critical pressure refuses every boot: `memory_pressure` after the wait, nothing created.
    @Test func criticalPressureGivesMemoryPressure() throws {
        let world = try W()
        try world.setPressure(.critical)
        let result = try world.run(["claim"], extra: Self.timing(["claimWait": 0.5, "claimPoll": 0.1]))
        #expect(result.status == 10)
        let error = Self.error(result.stderrText)
        #expect(error["error"] as? String == "memory_pressure" && error["action"] as? String == "retry")
        #expect(error["pressure"] as? String == "critical" && error["next"] as? String == "simflock claim")
        #expect((error["message"] as? String)?.contains("Do not boot a simulator outside the pool") == true)
        #expect(world.calls("create").isEmpty)
        #expect(world.events().last?["reason"] as? String == "memory_pressure")
        try world.expectSoundPool()
    }

    /// The level is read on every pass: pressure that eases during the wait lets the claim go on.
    @Test func pressureThatEasesDuringTheWaitLetsTheClaimThrough() throws {
        let world = try W()
        try world.setPressure(.critical)
        let claim = try world.start(["claim"], extra: Self.timing(["claimWait": 10, "claimPoll": 0.1]))
        Thread.sleep(forTimeInterval: 0.5)
        try world.setPressure(.normal)
        #expect(claim.waitForExit(timeout: 30))
        #expect(claim.process.terminationStatus == 0, "\(claim.stderrText)")
        try world.expectSoundPool()
    }

    /// Warn refuses only a boot over the budget; within it the claim goes on.
    @Test func warnPressureRefusesOnlyABootOverTheBudget() throws {
        let world = try W(config: #"{"memoryBudgetGB": 6}"#)
        try world.setPressure(.warn)
        #expect(try world.run(["claim", "--name", "a"]).status == 0)
        let second = try world.run(["claim", "--name", "b"], extra: Self.timing(["claimWait": 0.5, "claimPoll": 0.1]))
        #expect(second.status == 10)
        let error = Self.error(second.stderrText)
        #expect(error["error"] as? String == "memory_pressure" && error["pressure"] as? String == "warn")
        try world.expectSoundPool()
    }
}
