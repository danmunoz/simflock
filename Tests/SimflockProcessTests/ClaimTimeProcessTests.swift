import Foundation
import SimflockCore
import SimflockTestSupport
import Testing

/// Tier 2: the time one `claim` takes.
@Suite struct ClaimTimeProcessTests {
    typealias W = CommandWorld
    typealias L = LimitsProcessTests

    /// With every fake step at its measured worst (scaled by 1/5), one `claim` whose slots free
    /// only for its last pass inside the wait ends inside 120 s. The values, unscaled: a listing
    /// 12 s, and a prepare of 75 s (`create` 7 s, `simslim on` 54 s, `bootstatus` 7 s, `verify`
    /// 7 s). The claim waits 30 s, polling each 1 s, each pass with its own 12 s listing: passes at
    /// 0, 13 and 26 s. The slots are freed during its second pass, so its third (the last that
    /// starts inside the wait) takes one: 26 + 12 + 75 = 113 s. The test checks that arithmetic on
    /// the fake's call log, not on the wall clock, which gets only a generous ceiling: busy cores
    /// slow process start-up.
    @Test func oneClaimAtTheMeasuredWorstEndsInsideTheToolCall() throws {
        let scale = 0.2
        let listing = 12 * scale
        let steps = ["create": 7 * scale, "on": 54 * scale, "bootstatus": 7 * scale, "verify": 7 * scale]
        let world = try W()
        try world.writeState(State(simulators: [L.preparing("simflock base 7"), L.preparing("simflock base 8")]))
        try world.backend.control(delay: steps, delayAfter: ["list-devices": listing])
        let wait = 30 * scale
        let extra = L.timing(["claimWait": wait, "claimPoll": 1 * scale])
        let first = world.callCount
        let began = Date().timeIntervalSince1970
        let claim = try world.start(["claim"], extra: extra)
        // Its second pass has begun (and holds the lock for its listing): free the slots, which
        // its third pass sees.
        func passes() -> [W.Call] {
            Array(world.timedCalls().filter { $0.step == "list-devices" && $0.set == "default" && $0.start >= began && !$0.byTest })
        }
        #expect(W.waitUntil(timeout: 30) { passes().count >= 2 })
        try world.store.withLock { state in state.simulators.removeAll { $0.busy?.owner == W.liveOwner } }
        #expect(claim.waitForExit(timeout: 120))
        let elapsed = Date().timeIntervalSince1970 - began
        #expect(claim.process.terminationStatus == 0, "\(claim.stderrText)")

        let calls = Array(world.timedCalls().dropFirst(first)).filter { !$0.byTest }
        let create = try #require(calls.first { $0.step == "create" })
        let deciding = try #require(passes().last { $0.start < create.start })
        let pass = deciding.start - began
        #expect(passes().filter { $0.start < create.start }.count == 3)
        #expect(pass >= 2 * listing && pass < wait, "deciding pass at \(pass / scale) s unscaled")
        var previousEnd = deciding.end ?? .infinity
        for step in ["create", "on", "bootstatus", "verify"] {
            let call = try #require(calls.first { $0.step == step && $0.start >= previousEnd - 0.01 })
            let end = try #require(call.end)
            #expect(end - call.start >= steps[step]! - 0.01, "\(step)")
            previousEnd = end
        }
        let model = pass + listing + steps.values.reduce(0, +)
        #expect(model < 120 * scale, "\(model / scale) s unscaled")
        // The wall clock, with room for slow process start-up.
        #expect(elapsed < model + 60 * scale, "\(elapsed / scale) s unscaled")
        try world.backend.control()
        try world.expectSoundPool()
    }
}
