import Foundation
@testable import SimflockCore
import Testing

/// `Reconcile.hasOverdue`: what the hook's lockless peek counts as worth a reconcile.
@Suite struct OverdueTests {
    typealias P = Pool

    static func overdue(_ state: State, at seconds: Double = 0) -> Bool {
        Reconcile.hasOverdue(in: state, now: P.now.addingTimeInterval(seconds))
    }

    @Test func anEmptyOrFreshStateHasNothingOverdue() {
        #expect(!Self.overdue(State()))
        let state = State(simulators: [P.record(1), P.record(2, warmSince: P.now)], claims: [P.claim(1)])
        #expect(!Self.overdue(state))
    }

    /// A lease ends when its end is at or before now, in whole milliseconds.
    @Test func aLeaseIsOverdueAtItsExactMillisecond() {
        let state = State(simulators: [P.record(1)], claims: [P.claim(1, leaseEnd: P.now)])
        #expect(Self.overdue(state))
        #expect(!Self.overdue(state, at: -0.001))
        #expect(Self.overdue(state, at: 0.001))
        // A fraction of a millisecond past counts as that millisecond, as in reconcile.
        let later = State(simulators: [P.record(1)], claims: [P.claim(1, leaseEnd: P.now.addingTimeInterval(0.0004))])
        #expect(Self.overdue(later))
    }

    @Test func aWarmWindowIsOverAtTenMinutesExactly() {
        let state = State(simulators: [P.record(1, warmSince: P.now)])
        #expect(!Self.overdue(state, at: 599.999))
        #expect(Self.overdue(state, at: 600))
        #expect(Self.overdue(state, at: 3600))
    }

    /// Rule 3 skips a busy or claimed simulator, so the peek does too, and a record without a
    /// UDID or a warm start has no window.
    @Test func aBusyClaimedOrUnwarmedSimulatorIsNotOverdue() {
        let long = P.now.addingTimeInterval(-3600)
        let busy = P.record(1, busy: P.busy(.reset, owner: P.me), warmSince: long)
        let claimed = P.record(2, warmSince: long)
        let noUDID = P.record(3, udid: .some(nil), warmSince: long)
        let cold = P.record(4)
        let state = State(simulators: [busy, claimed, noUDID, cold], claims: [P.claim(2)])
        #expect(!Self.overdue(state))
    }

    @Test func oneOverdueItemAmongFreshOnesIsEnough() {
        let state = State(
            simulators: [P.record(1), P.record(2, warmSince: P.now.addingTimeInterval(-601))], claims: [P.claim(1)]
        )
        #expect(Self.overdue(state))
    }

    /// A start in the future (the clock was set back) is no window; reconcile restarts it.
    @Test func aWarmStartInTheFutureIsNotOverdue() {
        #expect(!Self.overdue(State(simulators: [P.record(1, warmSince: P.now.addingTimeInterval(3600))])))
    }

    @Test func aDedicatedSimulatorPastItsWindowIsOverdue() {
        let state = State(simulators: [P.record(1, set: "account", warmSince: P.now.addingTimeInterval(-601), dedicated: "checkout")])
        #expect(Self.overdue(state))
    }
}
