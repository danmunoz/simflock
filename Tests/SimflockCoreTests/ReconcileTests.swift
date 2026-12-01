import Foundation
import SimflockCore
import SimflockTestSupport
import Testing

/// The four reconcile rules and the manual changes the pool tolerates.
@Suite struct ReconcileTests {
    typealias P = Pool

    // MARK: Rule 1: simulators that no longer exist

    /// Deleted by hand.
    @Test func vanishedSimulatorIsDroppedWithItsClaim() {
        let state = State(simulators: [P.record(1), P.record(2)], claims: [P.claim(1), P.claim(2)])
        let outcome = P.reconcile(state, P.listings([P.listed(2, .booted)]))
        #expect(outcome.state.simulators.map(\.udid) == [P.udid(2)])
        #expect(outcome.state.claims.map(\.udid) == [P.udid(2)])
        #expect(outcome.events.map(\.summary) == [
            ["event": "drop", "udid": P.udid(1), "name": "simflock base 1", "reason": "simulator_gone"],
            ["event": "drop", "udid": P.udid(1), "claimId": "c-00000001", "set": "base",
             "checkout": "/Users/tester/Repos/app", "reason": "simulator_gone"],
        ])
        #expect(outcome.actions.isEmpty)
    }

    // MARK: Rule 2: claims whose owner is gone or whose lease ended

    @Test func deadOwnersClaimIsDroppedAndSimulatorMarkedDirty() {
        let state = State(simulators: [P.record(1)], claims: [P.claim(1)])
        let outcome = P.reconcile(state, P.listings([P.listed(1, .booted)]), table: P.table())
        #expect(outcome.state.claims.isEmpty)
        let record = outcome.state.simulators[0]
        #expect(record.dirty)
        #expect(record.lastReleased == P.now)
        // Booted and now unclaimed: warm, its window starts at the drop.
        #expect(record.warmSince == P.now)
        #expect(outcome.events.map(\.summary).map { $0["reason"] } == ["owner_gone"])
        #expect(outcome.actions.isEmpty)
    }

    @Test func unknownOwnerIsKept() {
        // PID 1 reads as EPERM: unknown, never gone.
        let root = ProcessEntry(pid: 1, parentPID: 0, startMicroseconds: 5, name: "launchd")
        let state = State(simulators: [P.record(1)], claims: [P.claim(1, owner: root)])
        let outcome = P.reconcile(state, P.listings([P.listed(1, .booted)]))
        #expect(outcome.state == state)
        #expect(outcome.events.isEmpty)
    }

    /// `EPERM` never drops a claim by itself, but the lease still ends by time.
    @Test func unknownOwnerWhoseLeaseEndedIsDroppedByLease() {
        let root = ProcessEntry(pid: 1, parentPID: 0, startMicroseconds: 5, name: "launchd")
        let state = State(simulators: [P.record(1)], claims: [P.claim(1, owner: root, leaseEnd: P.now.addingTimeInterval(-1))])
        let outcome = P.reconcile(state, P.listings([P.listed(1, .booted)]))
        #expect(outcome.state.claims.isEmpty)
        #expect(outcome.state.simulators[0].dirty)
        #expect(outcome.events.map(\.summary).map { $0["reason"] } == ["lease"])
    }

    @Test func reusedPIDDropsTheClaim() {
        let reused = ProcessEntry(pid: P.agent.pid, parentPID: 1, startMicroseconds: P.agent.startMicroseconds + 1, name: "zsh")
        let state = State(simulators: [P.record(1)], claims: [P.claim(1)])
        let outcome = P.reconcile(state, P.listings([P.listed(1, .booted)]), table: P.table(reused))
        #expect(outcome.state.claims.isEmpty)
        #expect(outcome.state.simulators[0].dirty)
        #expect(outcome.events.first?.summary["reason"] == "owner_gone")
    }

    @Test func leaseEndedByWallClockIsDropped() {
        let state = State(simulators: [P.record(1), P.record(2)], claims: [
            P.claim(1, leaseEnd: P.now),  // ends exactly now
            P.claim(2, leaseEnd: P.now.addingTimeInterval(0.001)),  // one millisecond left
        ])
        let outcome = P.reconcile(state, P.listings([P.listed(1, .booted), P.listed(2, .booted)]))
        #expect(outcome.state.claims.map(\.udid) == [P.udid(2)])
        #expect(outcome.state.simulators[0].dirty && !outcome.state.simulators[1].dirty)
        #expect(outcome.events.map(\.summary).map { $0["reason"] } == ["lease"])
    }

    /// The clock jumps, as across a sleep: the first command after it ends what ran out.
    @Test func leaseThatEndedDuringSleepIsDroppedAtTheNextCommand() {
        let state = State(simulators: [P.record(1)], claims: [P.claim(1, leaseEnd: P.now.addingTimeInterval(2 * 3600))])
        let before = P.reconcile(state, P.listings([P.listed(1, .booted)]))
        #expect(before.state == state)
        let woke = P.now.addingTimeInterval(9 * 3600)
        let after = P.reconcile(state, P.listings([P.listed(1, .shutdown)]), at: woke)
        #expect(after.state.claims.isEmpty)
        #expect(after.state.simulators[0].dirty)
        #expect(after.state.simulators[0].lastReleased == woke)
        #expect(after.state.simulators[0].warmSince == nil)
        #expect(after.events.map(\.summary).map { $0["reason"] } == ["lease"])
    }

    /// Times are compared in whole milliseconds, so a lease that ends a fraction of a millisecond
    /// after the command's clock reading has ended, as it would after a round trip through
    /// `state.json`.
    @Test func subMillisecondTimesCompareAsTheirMillisecond() {
        let state = State(simulators: [P.record(1)], claims: [P.claim(1, leaseEnd: P.now.addingTimeInterval(0.0004))])
        let outcome = P.reconcile(state, P.listings([P.listed(1, .booted)]))
        #expect(outcome.state.claims.isEmpty)
        #expect(Reconcile.warmWindowIsOver(since: P.now, now: P.now.addingTimeInterval(599.9996)))
        #expect(!Reconcile.warmWindowIsOver(since: P.now, now: P.now.addingTimeInterval(599.999)))
    }

    // MARK: Rule 3: warm simulators past their window

    @Test func warmSimulatorPastItsWindowIsScheduledForShutdown() {
        let since = P.now.addingTimeInterval(-601)
        let state = State(simulators: [P.record(1, warmSince: since)])
        let outcome = P.reconcile(state, P.listings([P.listed(1, .booted)]))
        #expect(outcome.actions == [.shutdown(udid: P.udid(1), name: "simflock base 1")])
        #expect(outcome.state.simulators[0].busy == BusyMark(owner: ProcessRef(P.me), step: .shutdown, prepare: false, started: P.now))
        // The window stays over until the shutdown is recorded.
        #expect(outcome.state.simulators[0].warmSince == since)
        #expect(outcome.events.map(\.summary) == [[
            "event": "shutdown", "udid": P.udid(1), "name": "simflock base 1", "reason": "warm_window",
            "warmSince": "2027-01-15T07:49:59.000Z", "result": "started",
        ]])
    }

    @Test func warmSimulatorInsideItsWindowStaysUp() {
        let state = State(simulators: [P.record(1, warmSince: P.now.addingTimeInterval(-599))])
        let outcome = P.reconcile(state, P.listings([P.listed(1, .booted)]))
        #expect(outcome.state == state)
        #expect(outcome.actions.isEmpty)
    }

    /// Booted by hand while unclaimed. An old release does not
    /// count: the window starts at the first reconcile that sees it booted.
    @Test func handBootedUnclaimedSimulatorGetsItsWindowFromTheFirstSighting() {
        let state = State(simulators: [P.record(1, lastReleased: P.now.addingTimeInterval(-86_400))])
        let listing = P.listings([P.listed(1, .booted)])
        let first = P.reconcile(state, listing)
        #expect(first.state.simulators[0].warmSince == P.now)
        #expect(first.actions.isEmpty)
        let later = P.reconcile(first.state, listing, at: P.now.addingTimeInterval(599))
        #expect(later.actions.isEmpty)
        let past = P.reconcile(first.state, listing, at: P.now.addingTimeInterval(600))
        #expect(past.actions == [.shutdown(udid: P.udid(1), name: "simflock base 1")])
    }

    /// The clock was set back 2 h: a window recorded in the future starts now, so it ends 10 min
    /// after this sighting, not 2 h 10 min.
    @Test func warmWindowRecordedInTheFutureStartsNow() {
        let state = State(simulators: [P.record(1, warmSince: P.now.addingTimeInterval(2 * 3600))])
        let listing = P.listings([P.listed(1, .booted)])
        let first = P.reconcile(state, listing)
        #expect(first.state.simulators[0].warmSince == P.now)
        #expect(first.actions.isEmpty)
        #expect(P.reconcile(first.state, listing).state == first.state)
        #expect(P.reconcile(first.state, listing, at: P.now.addingTimeInterval(599)).actions.isEmpty)
        #expect(P.reconcile(first.state, listing, at: P.now.addingTimeInterval(600)).actions
            == [.shutdown(udid: P.udid(1), name: "simflock base 1")])
    }

    @Test func shutDownSimulatorLosesItsWindow() {
        let state = State(simulators: [P.record(1, warmSince: P.now.addingTimeInterval(-900))])
        let outcome = P.reconcile(state, P.listings([P.listed(1, .shutdown)]))
        #expect(outcome.state.simulators[0].warmSince == nil)
        #expect(outcome.actions.isEmpty)
    }

    @Test func busySimulatorIsNotWarm() {
        let mark = P.busy(.boot, owner: P.agent)
        let state = State(simulators: [P.record(1, busy: mark, warmSince: P.now.addingTimeInterval(-900))])
        let outcome = P.reconcile(state, P.listings([P.listed(1, .booted)]))
        #expect(outcome.state == state)
        #expect(outcome.actions.isEmpty)
    }

    // MARK: Rule 4: busy marks whose process is gone; name-only records

    @Test func deadBusyMarkIsClearedAndAWarmWindowStarts() {
        let gone = ProcessEntry(pid: 777, parentPID: 1, startMicroseconds: 9, name: "simflock")
        let state = State(simulators: [P.record(1, busy: P.busy(.verify, owner: gone)), P.record(2, busy: P.busy(.boot, owner: gone))])
        let outcome = P.reconcile(state, P.listings([P.listed(1, .booted), P.listed(2, .shutdown)]))
        #expect(outcome.state.simulators.map(\.busy) == [nil, nil])
        #expect(outcome.state.simulators[0].warmSince == P.now)
        #expect(outcome.state.simulators[1].warmSince == nil)
        #expect(outcome.actions.isEmpty)
    }

    @Test func liveAndUnknownBusyMarksAreKept() {
        let root = ProcessEntry(pid: 1, parentPID: 0, startMicroseconds: 5, name: "launchd")
        let state = State(simulators: [P.record(1, busy: P.busy(.slim, owner: P.agent)), P.record(2, busy: P.busy(.reset, owner: root))])
        let outcome = P.reconcile(state, P.listings([P.listed(1, .booted), P.listed(2, .booted)]))
        #expect(outcome.state == state)
    }

    /// A shutdown cut short keeps its window over, so the next reconcile schedules it again
    /// instead of granting it another 10 min.
    @Test func cutShortShutdownIsScheduledAgain() {
        let gone = ProcessEntry(pid: 777, parentPID: 1, startMicroseconds: 9, name: "simflock")
        let since = P.now.addingTimeInterval(-700)
        let state = State(simulators: [P.record(1, busy: P.busy(.shutdown, owner: gone), warmSince: since)])
        let booted = P.reconcile(state, P.listings([P.listed(1, .booted)]))
        #expect(booted.actions == [.shutdown(udid: P.udid(1), name: "simflock base 1")])
        #expect(booted.state.simulators[0].busy?.owner == ProcessRef(P.me))
        // The shutdown finished before the command died: nothing is left to do.
        let down = P.reconcile(state, P.listings([P.listed(1, .shutdown)]))
        #expect(down.actions.isEmpty)
        #expect(down.state.simulators[0].busy == nil && down.state.simulators[0].warmSince == nil)
    }

    @Test func nameOnlyRecordIsAdoptedByExactName() {
        let gone = ProcessEntry(pid: 777, parentPID: 1, startMicroseconds: 9, name: "simflock")
        let state = State(simulators: [P.record(1, udid: .some(nil), busy: P.busy(.create, owner: gone))])
        let listing = P.listings([
            P.listed(10, .shutdown, name: "simflock base 10"),  // a prefix match is not a match
            P.listed(11, .shutdown, name: "simflock base 1"),
        ])
        let outcome = P.reconcile(state, listing)
        #expect(outcome.state.simulators.count == 1)
        #expect(outcome.state.simulators[0].udid == P.udid(11))
        #expect(outcome.state.simulators[0].busy == nil)
        #expect(outcome.events.isEmpty)
    }

    /// Past its create grace and its reservation (see `ReconcileOrphanTests`).
    @Test func nameOnlyRecordWithNoSuchSimulatorPastItsReservationIsDropped() {
        let gone = ProcessEntry(pid: 777, parentPID: 1, startMicroseconds: 9, name: "simflock")
        let mark = P.busy(.create, owner: gone, started: P.now.addingTimeInterval(-3600))
        let state = State(simulators: [P.record(1, udid: .some(nil), busy: mark)])
        let outcome = P.reconcile(state, P.listings([P.listed(10, .shutdown, name: "simflock base 10")]))
        #expect(outcome.state.simulators.isEmpty)
        #expect(outcome.events.map(\.summary) == [["event": "drop", "udid": "null", "name": "simflock base 1", "reason": "never_created"]])
    }

    @Test func nameOnlyRecordWithTwoSimulatorsOfThatNameIsDropped() {
        let gone = ProcessEntry(pid: 777, parentPID: 1, startMicroseconds: 9, name: "simflock")
        let state = State(simulators: [P.record(1, udid: .some(nil), busy: P.busy(.create, owner: gone))])
        let listing = P.listings([P.listed(11, .shutdown, name: "simflock base 1"), P.listed(12, .shutdown, name: "simflock base 1")])
        let outcome = P.reconcile(state, listing)
        #expect(outcome.state.simulators.isEmpty)
        #expect(outcome.events.first?.summary["reason"] == "name_ambiguous")
    }

    @Test func nameOnlyRecordWhoseCreatorRunsIsLeftAlone() {
        let state = State(simulators: [P.record(1, udid: .some(nil), busy: P.busy(.create, owner: P.agent))])
        let outcome = P.reconcile(state, P.listings([P.listed(11, .shutdown, name: "simflock base 1")]))
        #expect(outcome.state == state)
    }

    // MARK: A restart, and other manual changes

    /// After a restart every owner is gone and every simulator is shut down.
    @Test func restartDropsEveryOwnedClaim() {
        let other = ProcessEntry(pid: 5151, parentPID: 1, startMicroseconds: 7, name: "codex")
        let state = State(
            simulators: [P.record(1), P.record(2), P.record(3, warmSince: P.now.addingTimeInterval(-60))],
            claims: [P.claim(1), P.claim(2, owner: other)]
        )
        let listing = P.listings([P.listed(1, .shutdown), P.listed(2, .shutdown), P.listed(3, .shutdown)])
        let outcome = P.reconcile(state, listing, table: P.table())
        #expect(outcome.state.claims.isEmpty)
        #expect(outcome.state.simulators.map(\.dirty) == [true, true, false])
        #expect(outcome.state.simulators.allSatisfy { $0.warmSince == nil && $0.busy == nil })
        #expect(outcome.events.map(\.summary).map { $0["reason"] } == ["owner_gone", "owner_gone"])
        #expect(outcome.actions.isEmpty)
    }

    /// Renamed in Xcode. Records match by UDID.
    @Test func renamedSimulatorKeepsItsRecordAndClaim() {
        let state = State(simulators: [P.record(1)], claims: [P.claim(1)])
        let outcome = P.reconcile(state, P.listings([P.listed(1, .booted, name: "My renamed phone")]))
        #expect(outcome.state == state)
        #expect(outcome.events.isEmpty)
    }

    /// Erased by hand. Erase needs it shut down and keeps its UDID and slimming,
    /// so nothing in the listing differs from a shut-down simulator.
    @Test func erasedSimulatorChangesNothing() {
        let state = State(simulators: [P.record(1), P.record(2)], claims: [P.claim(2)])
        let outcome = P.reconcile(state, P.listings([P.listed(1, .shutdown), P.listed(2, .shutdown)]))
        #expect(outcome.state == state)
        #expect(outcome.events.isEmpty)
    }

    /// Shut down by hand while claimed, or by quitting Device Hub. The claim
    /// stays; the same `claim` boots it again.
    @Test func claimedSimulatorShutDownByHandKeepsItsClaim() {
        let state = State(simulators: [P.record(1)], claims: [P.claim(1)])
        let outcome = P.reconcile(state, P.listings([P.listed(1, .shutdown)]))
        #expect(outcome.state == state)
        #expect(outcome.actions.isEmpty)
    }

    @Test func reconcileIsIdempotent() {
        let gone = ProcessEntry(pid: 777, parentPID: 1, startMicroseconds: 9, name: "simflock")
        let state = State(
            simulators: [
                P.record(1), P.record(2, warmSince: P.now.addingTimeInterval(-700)), P.record(3),
                P.record(4, busy: P.busy(.reset, owner: gone)), P.record(5, udid: .some(nil), busy: P.busy(.create, owner: gone)),
                P.record(6, dedicated: "app"),
            ],
            claims: [P.claim(1), P.claim(3, owner: gone), P.claim(7, leaseEnd: P.now)]
        )
        let listing = P.listings([
            P.listed(1, .booted), P.listed(2, .booted), P.listed(3, .booted), P.listed(4, .booted),
            P.listed(15, .shutdown, name: "simflock base 5"), P.listed(6, .booted),
        ])
        let first = P.reconcile(state, listing)
        #expect(!first.events.isEmpty && first.actions.count == 1)
        let second = P.reconcile(first.state, listing)
        #expect(second.state == first.state)
        #expect(second.events.isEmpty)
        #expect(second.actions.isEmpty)
        let decoded = try? StateCoding.decode(StateCoding.encode(first.state), file: URL(filePath: "/tmp/state.json"))
        #expect(decoded == first.state)
    }
}
