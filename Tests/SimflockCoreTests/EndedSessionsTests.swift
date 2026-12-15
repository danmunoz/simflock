import Foundation
import Synchronization
@testable import SimflockCore
import Testing

/// A `claim` whose session ended while it ran records no claim (`EndedSessions`): the `/clear`
/// limit M3.5 reproduced on 2026-12-15.
@Suite struct EndedSessionsTests {
    typealias B = ClaimBench

    @Test func theLatestEndIsKeptAndOldEndsAreDropped() {
        var state = State()
        let hour = 3600.0
        EndedSessions.record("old", ended: Pool.now, in: &state)
        EndedSessions.record("s1", ended: Pool.now.addingTimeInterval(hour), in: &state)
        EndedSessions.record("s1", ended: Pool.now.addingTimeInterval(2 * hour), in: &state)
        // An earlier end recorded late does not replace a later one.
        EndedSessions.record("s1", ended: Pool.now.addingTimeInterval(1.5 * hour), in: &state)
        #expect(state.endedSessions == [
            EndedSession(session: "old", ended: Pool.now), EndedSession(session: "s1", ended: Pool.now.addingTimeInterval(2 * hour)),
        ])
        // Past a lease, "old" goes.
        EndedSessions.record("s2", ended: Pool.now.addingTimeInterval(2 * hour + 0.001), in: &state)
        #expect(state.endedSessions?.map(\.session) == ["s1", "s2"])
    }

    @Test func onlyAClaimThatBeganBeforeItsSessionsEndHasOne() {
        let state = State(endedSessions: [EndedSession(session: "s1", ended: Pool.now)])
        let key = ClaimKey(checkout: "/tmp/app", set: "base", identity: "s1/a1")
        let earlier = Pool.now.addingTimeInterval(-0.001)
        #expect(EndedSessions.end(of: key, startedAt: earlier, in: state) == Pool.now)
        #expect(EndedSessions.end(of: key, startedAt: Pool.now, in: state) == nil)
        #expect(EndedSessions.end(of: key, startedAt: nil, in: state) == nil)
        #expect(EndedSessions.end(of: ClaimKey(checkout: "/tmp/app", set: "base", identity: "s10/main"), startedAt: earlier, in: state) == nil)
        #expect(EndedSessions.end(of: ClaimKey(checkout: "/tmp/app", set: "base"), startedAt: earlier, in: state) == nil)
    }

    /// `next` drops `--agent`: it names the ended session.
    @Test(arguments: [
        ("simflock claim widgets --agent s1/main", "simflock claim widgets"),
        ("simflock claim --agent s1/main --name x", "simflock claim --name x"),
        ("simflock claim --agent=s1/a1 base", "simflock claim base"),
        ("simflock claim --name 'a b' --agent 's1/odd one'", "simflock claim --name 'a b'"),
        ("simflock claim base", "simflock claim base"),
    ])
    func nextLeavesOutTheAgent(_ line: String, _ expected: String) {
        #expect(EndedSessions.withoutAgent(line) == expected)
    }

    /// The 2026-12-15 case: the hook runs while the claim boots its simulator (it sees no claim
    /// and releases nothing); the claim then records nothing, fails with `session_ended`, and
    /// leaves the simulator free and warm.
    @Test func aSessionEndDuringThePrepareLeavesNoClaim() throws {
        let device = B.device(1, .shutdown)
        let bench = B([device])
        try bench.write(State(simulators: [B.record(device)]))
        let dependencies = bench.dependencies
        let clock = bench.clock
        let outcome = Mutex<SessionEndHook.Outcome?>(nil)
        bench.sims.before.withLock {
            $0 = { call, _ in
                guard call == "simctl boot" else { return }
                clock.advance(1)
                outcome.withLock { $0 = SessionEndHook.run(dependencies, session: "s1", agent: .claudeCode) }
            }
        }
        clock.advance(0.001)
        let error = try #require(throws: SimflockError.self) { try bench.claim(ClaimArguments(agent: "s1/main")) }
        #expect(error.id == .sessionEnded && error.action == .retry && error.next == "simflock claim")
        #expect(outcome.withLock { $0 } == .noClaims)
        let state = try bench.state()
        #expect(state.claims.isEmpty)
        let record = try #require(state.simulators.first)
        #expect(record.busy == nil && !record.dirty && record.warmSince != nil)
        #expect(bench.sims.device(device.udid)?.state == .booted)
        let refusal = try #require(bench.events().last)
        #expect(refusal["event"] as? String == "refusal" && refusal["reason"] as? String == "session_ended")
        #expect(refusal["udid"] as? String == device.udid && refusal["identity"] as? String == "s1/main")
        #expect(bench.events().filter { $0["event"] as? String == "refusal" }.count == 1)
        #expect(!bench.events().contains { $0["event"] as? String == "claim" })
    }

    /// The Claude desktop app goes on under the same session after a `SessionEnd`: a claim that
    /// begins after the end goes through.
    @Test func aClaimAfterTheEndOfItsSessionGoesThrough() throws {
        let device = B.device(1, .booted)
        let bench = B([device])
        try bench.write(State(simulators: [B.record(device)]))
        #expect(SessionEndHook.run(bench.dependencies, session: "s1", agent: .claudeCode) == .noClaims)
        bench.clock.advance(0.001)
        let result = try bench.claim(ClaimArguments(agent: "s1/main"))
        #expect(try bench.state().claims.map(\.id) == [result.claimID])
    }

    /// Under the lock, before anything is taken: a claim that began before its session's end
    /// fails at its next pass, and the other sessions' claims are untouched.
    @Test func aPassAfterTheEndFailsBeforeTakingASimulator() throws {
        let devices = [B.device(1, .booted), B.device(2, .booted)]
        let bench = B(devices)
        var state = State(simulators: devices.map { B.record($0) })
        state.endedSessions = [EndedSession(session: "s1", ended: Pool.now.addingTimeInterval(5))]
        try bench.write(state)
        let error = try #require(throws: SimflockError.self) { try bench.claim(ClaimArguments(agent: "s1/main")) }
        #expect(error.id == .sessionEnded)
        #expect(try bench.state().claims.isEmpty)
        #expect(try bench.state().simulators.allSatisfy { $0.lastUsed == nil })
        let refusal = try #require(bench.events().last)
        #expect(refusal["reason"] as? String == "session_ended" && refusal["udid"] == nil)
        // Another session, and a claim with no identity, are not touched by it.
        _ = try bench.claim(ClaimArguments(agent: "s2/main"))
        _ = try bench.claim(ClaimArguments())
        #expect(try bench.state().claims.count == 2)
    }

    /// A waiter of the ended session's claim leaves with it.
    @Test func theWaiterOfAClaimDroppedForItsEndLeaves() throws {
        let bench = B([B.device(1, .booted)])
        let key = bench.key(identity: "s1/main")
        try bench.write(State(
            simulators: [B.record(B.device(1, .booted))],
            waiters: [Waiter(key: key, blocker: "budget", since: Pool.now, lastSeen: Pool.now)],
            endedSessions: [EndedSession(session: "s1", ended: Pool.now.addingTimeInterval(5))]
        ))
        #expect(throws: SimflockError.self) { try bench.claim(ClaimArguments(agent: "s1/main")) }
        #expect(try bench.state().waiters == nil)
    }
}
