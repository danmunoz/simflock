import Foundation
import SimflockCore
import SimflockTestSupport
import Testing

/// Reconcile rule 4 for a dead `claim` whose orphaned `simctl create` or `simslim on`
/// may still run in its own process group, the name reservation after it, and rule 2 for a claim
/// with no owner.
@Suite struct ReconcileOrphanTests {
    typealias P = Pool
    static let dead = ProcessEntry(pid: 7777, parentPID: 1, startMicroseconds: 1, name: "simflock")
    static let key = ClaimKey(checkout: "/Users/tester/Repos/app", set: "base")

    func mark(_ step: BusyStep, secondsAgo: Double) -> BusyMark {
        BusyMark(owner: ProcessRef(Self.dead), claimKey: Self.key, step: step, prepare: true, started: P.now.addingTimeInterval(-secondsAgo))
    }

    @Test func aNameOnlyRecordWaitsForItsOrphanedCreateWithinTheGrace() {
        let record = P.record(1, udid: .some(nil), busy: mark(.create, secondsAgo: 5))
        let outcome = P.reconcile(State(simulators: [record]), P.listings([]))
        #expect(outcome.state.simulators == [record])
        #expect(outcome.events.isEmpty)
    }

    @Test func pastTheGraceTheKeyIsFreedButTheNameStaysReserved() {
        let record = P.record(1, udid: .some(nil), busy: mark(.create, secondsAgo: 30))
        let outcome = P.reconcile(State(simulators: [record]), P.listings([]))
        let kept = outcome.state.simulators.first
        #expect(kept?.busy == nil && kept?.udid == nil)
        #expect(kept?.reservedUntil == P.now.addingTimeInterval(3600 - 30))
        #expect(outcome.events.isEmpty)
        // Choosing a name does not pick a reserved one again.
        #expect(Matching.newName(set: "base", state: outcome.state, listed: []) == "simflock base 2")
        // Matching never selects it.
        #expect(Matching.candidates(
            in: outcome.state, listed: [:], kind: SimulatorKind(set: "base", deviceType: P.deviceType, runtime: P.runtime),
            checkout: Self.key.checkout
        ).isEmpty)
    }

    @Test func aReservationIsAdoptedWhenItsSimulatorAppears() {
        var record = P.record(1, udid: .some(nil))
        record.reservedUntil = P.now.addingTimeInterval(600)
        let outcome = P.reconcile(State(simulators: [record]), P.listings([P.listed(1, .shutdown)]))
        #expect(outcome.state.simulators.first?.udid == P.udid(1))
        #expect(outcome.state.simulators.first?.reservedUntil == nil)
    }

    @Test func aReservationExpiresWithADrop() {
        var record = P.record(1, udid: .some(nil))
        record.reservedUntil = P.now
        let outcome = P.reconcile(State(simulators: [record]), P.listings([]))
        #expect(outcome.state.simulators.isEmpty)
        #expect(outcome.events.map(\.summary).first?["reason"] == "never_created")
    }

    @Test func aDeadCreateMarkWithItsUDIDRecordedIsClearedAtOnce() {
        var record = P.record(1, busy: mark(.create, secondsAgo: 1))
        record.slimmed = false
        let outcome = P.reconcile(State(simulators: [record]), P.listings([P.listed(1, .shutdown)]))
        #expect(outcome.state.simulators.first?.busy == nil)
    }

    @Test func theGracesComeFromTiming() {
        var timing = Timing()
        timing.createGrace = 2
        let record = P.record(1, udid: .some(nil), busy: mark(.create, secondsAgo: 3))
        let outcome = Reconcile.run(
            State(simulators: [record]), listings: P.listings([]), processes: P.table(P.agent), now: P.now, me: ProcessRef(P.me),
            timing: timing
        )
        #expect(outcome.state.simulators.first?.busy == nil && outcome.state.simulators.first?.reservedUntil != nil)
    }

    @Test func theOrphansSimulatorIsAdoptedOnceListed() {
        let record = P.record(1, udid: .some(nil), busy: mark(.create, secondsAgo: 2))
        let outcome = P.reconcile(State(simulators: [record]), P.listings([P.listed(1, .shutdown)]))
        #expect(outcome.state.simulators.first?.udid == P.udid(1))
        #expect(outcome.state.simulators.first?.busy == nil)
    }

    @Test func anOrphanedSimslimOnKeepsItsMarkUntilTheSimulatorIsUp() {
        var record = P.record(1, busy: mark(.slim, secondsAgo: 60))
        record.slimmed = false
        let waiting = P.reconcile(State(simulators: [record]), P.listings([P.listed(1, .shutdown)]))
        #expect(waiting.state.simulators.first?.busy == record.busy)
        let up = P.reconcile(State(simulators: [record]), P.listings([P.listed(1, .booted)]))
        #expect(up.state.simulators.first?.busy == nil)
        #expect(up.state.simulators.first?.warmSince == P.now)
        let late = P.reconcile(State(simulators: [P.record(1, busy: mark(.slim, secondsAgo: Timing.standard.slimGrace))]), P.listings([P.listed(1, .shutdown)]))
        #expect(late.state.simulators.first?.busy == nil)
    }

    @Test func aClaimWithNoOwnerEndsOnlyByItsLease() {
        var claim = P.claim(1)
        claim.owner = nil
        let kept = P.reconcile(State(simulators: [P.record(1)], claims: [claim]), P.listings([P.listed(1, .booted)]))
        #expect(kept.state.claims == [claim])
        claim.leaseEnd = P.now
        let ended = P.reconcile(State(simulators: [P.record(1)], claims: [claim]), P.listings([P.listed(1, .booted)]))
        #expect(ended.state.claims.isEmpty)
        #expect(ended.events.map(\.summary).first?["reason"] == "lease")
    }

    @Test func otherStepsOfADeadProcessAreClearedAtOnce() {
        for step in [BusyStep.boot, .verify, .shutdown] {
            let outcome = P.reconcile(State(simulators: [P.record(1, busy: mark(step, secondsAgo: 1))]), P.listings([P.listed(1, .shutdown)]))
            #expect(outcome.state.simulators.first?.busy == nil, "\(step)")
        }
    }

    /// A killed reset or erase: its last `simctl` call may still run in its orphaned child, so
    /// the mark stays for its grace after that call began (the call's time limit, the kill grace
    /// and a margin: 30 + 1 + 2 = 33 s for a reset, 45 + 1 + 2 = 48 s for an erase), then goes;
    /// `dirty` stays either way.
    @Test func aDeadResetOrEraseMarkStaysForItsGraceThenGoes() {
        #expect(Timing.standard.resetGrace == 33 && Timing.standard.eraseGrace == 48)
        for (step, grace) in [(BusyStep.reset, 33.0), (.erase, 48)] {
            var record = P.record(1, busy: mark(step, secondsAgo: grace - 1), dirty: true)
            let kept = P.reconcile(State(simulators: [record]), P.listings([P.listed(1, .booted)]))
            #expect(kept.state.simulators.first?.busy?.step == step, "\(step)")
            record.busy = mark(step, secondsAgo: grace)
            let cleared = P.reconcile(State(simulators: [record]), P.listings([P.listed(1, .booted)]))
            let after = cleared.state.simulators.first
            #expect(after?.busy == nil && after?.dirty == true, "\(step)")
            #expect(after?.warmSince == P.now, "\(step)")
        }
    }

    /// The clock was set back: a dead mark that started "in the future" would keep its orphan
    /// grace for as long as the clock moved. Its start becomes now, so the grace ends 33 s later.
    @Test func aDeadMarkStartedInTheFutureCountsItsGraceFromNow() {
        let record = P.record(1, busy: mark(.reset, secondsAgo: -3600), dirty: true)
        let first = P.reconcile(State(simulators: [record]), P.listings([P.listed(1, .booted)]))
        #expect(first.state.simulators.first?.busy?.started == P.now)
        let later = P.reconcile(first.state, P.listings([P.listed(1, .booted)]), at: P.now.addingTimeInterval(33))
        #expect(later.state.simulators.first?.busy == nil)
        #expect(later.state.simulators.first?.dirty == true)
    }
}
