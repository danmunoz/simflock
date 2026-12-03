import Foundation
import SimflockCore
import SimflockTestSupport
import Testing

/// Tier 2: `simflock claim`, the built binary, against the fake simulator backend. The pool
/// checker runs after every test.
@Suite struct ClaimProcessTests {
    typealias W = CommandWorld

    /// The output keys of a claim, in order.
    static let outputKeys = [
        "udid", "name", "set", "device", "runtime", "destination", "leaseMinutes", "resumed", "needsSignIn", "agent", "release",
    ]

    @Test func firstClaimCreatesPreparesAndPrintsTheJSON() throws {
        let world = try W()
        let result = try world.run(["claim", "--agent", "s1/a1"])
        #expect(result.status == 0, "\(result.stderrText)")
        #expect(result.stderr.isEmpty)
        let line = result.stdoutText
        let order = Self.outputKeys.compactMap { line.range(of: "\"\($0)\":")?.lowerBound }
        #expect(order.count == Self.outputKeys.count && order == order.sorted(), "keys out of DESIGN's order: \(line)")
        let object = try W.object(result)
        let udid = try #require(object["udid"] as? String)
        #expect(object["name"] as? String == "simflock base 1")
        #expect(object["set"] as? String == "base")
        #expect(object["device"] as? String == "iPhone 18 Pro")
        #expect(object["runtime"] as? String == "27.2")
        #expect(object["destination"] as? String == "id=\(udid)")
        #expect(object["leaseMinutes"] as? Int == 120)
        #expect(object["resumed"] as? Bool == false)
        #expect(object["needsSignIn"] as? Bool == false)
        #expect(object["agent"] as? String == "s1/a1")
        #expect((object["otherClaims"] as? [Any])?.isEmpty == true)

        // Stored as identifiers; the key holds no device or runtime the caller did not give.
        let state = try world.readState()
        #expect(object["release"] as? String == "simflock release --claim \(state.claims.first?.id ?? "-")")
        let record = try #require(state.simulators.first)
        #expect(record.deviceType == W.deviceType && record.runtime == W.runtime && record.slimmed)
        #expect(state.claims.first?.key == world.key(identity: "s1/a1"))
        #expect(world.calls("create").count == 1 && world.calls("on").count == 1 && world.calls("verify").count == 1)
        let kinds = world.events().compactMap { $0["event"] as? String }
        #expect(kinds == ["create", "slim", "claim"])
        let claimEvent = try #require(world.events().last)
        #expect(claimEvent["path"] as? String == "create" && claimEvent["preparesAtOnce"] as? Int == 1)
        #expect(claimEvent["slowestStep"] is String)
        try world.expectSoundPool()
    }

    @Test func theSameClaimAgainResumesAndRenewsTheLease() throws {
        let world = try W()
        let first = try W.object(try world.run(["claim", "--name", "ui"]))
        let lease = try #require(try world.readState().claims.first?.leaseEnd)
        Thread.sleep(forTimeInterval: 0.05)
        let again = try world.run(["claim", "--name", "ui"])
        #expect(again.status == 0, "\(again.stderrText)")
        let second = try W.object(again)
        #expect(second["udid"] as? String == first["udid"] as? String)
        #expect(second["resumed"] as? Bool == true)
        let claims = try world.readState().claims
        #expect(claims.count == 1)
        #expect(second["release"] as? String == "simflock release --claim \(claims.first?.id ?? "-")")
        #expect(Milliseconds.of(claims[0].leaseEnd) > Milliseconds.of(lease))
        #expect(world.calls("verify").count == 1 && world.calls("boot").isEmpty && world.calls("create").count == 1)
        #expect(world.events().last?["event"] as? String == "resume")
        try world.expectSoundPool()
    }

    @Test func aResumedClaimWhoseSimulatorWasShutDownBootsItAndVerifies() throws {
        let world = try W()
        let udid = try #require(try W.object(try world.run(["claim"]))["udid"] as? String)
        try world.backend.runSimctl(["shutdown", udid])
        let start = world.callCount
        let again = try world.run(["claim"])
        #expect(again.status == 0, "\(again.stderrText)")
        #expect(try W.object(again)["resumed"] as? Bool == true)
        #expect(try world.simulatorState(udid) == "Booted")
        #expect(world.calls("boot", udid: udid).count == 1 && world.calls("verify", udid: udid).count == 2)
        try world.expectSoundPool(.init(firstCall: start))
    }

    @Test func aWarmHandOutSkipsVerify() throws {
        let world = try W()
        let udid = try world.slimSimulator("simflock base 1", booted: true)
        try world.writeState(State(simulators: [W.record(udid: udid, name: "simflock base 1")]))
        let start = world.callCount
        let result = try world.run(["claim"])
        #expect(result.status == 0, "\(result.stderrText)")
        let object = try W.object(result)
        #expect(object["udid"] as? String == udid && object["resumed"] as? Bool == false)
        #expect(world.calls("verify").isEmpty && world.calls("boot").isEmpty && world.calls("on").count == 1)
        try world.expectSoundPool(.init(firstCall: start))
    }

    @Test func everyBootEndsWithVerify() throws {
        let world = try W()
        let udid = try world.slimSimulator("simflock base 1", booted: false)
        try world.writeState(State(simulators: [W.record(udid: udid, name: "simflock base 1")]))
        let start = world.callCount
        let result = try world.run(["claim"])
        #expect(result.status == 0, "\(result.stderrText)")
        #expect(try W.object(result)["udid"] as? String == udid)
        let steps = world.backend.log("calls.jsonl").dropFirst(start).compactMap { $0["step"] as? String }
            .filter { ["boot", "bootstatus", "verify", "on", "create"].contains($0) }
        #expect(steps == ["boot", "bootstatus", "verify"])
        #expect(world.events().contains { $0["event"] as? String == "boot" && $0["result"] as? String == "booted" })
        try world.expectSoundPool(.init(firstCall: start))
    }

    @Test func aBusySimulatorIsNeverHandedOut() throws {
        let world = try W()
        let busy = try world.slimSimulator("simflock base 1", booted: true)
        var record = W.record(udid: busy, name: "simflock base 1")
        // A live process (this test) is resetting it.
        record.busy = BusyMark(owner: W.liveOwner, step: .reset, prepare: false, started: W.now())
        try world.writeState(State(simulators: [record]))
        let start = world.callCount
        let result = try world.run(["claim"])
        #expect(result.status == 0, "\(result.stderrText)")
        let object = try W.object(result)
        #expect(object["udid"] as? String != busy)
        #expect(object["name"] as? String == "simflock base 2")
        #expect(world.backend.log("calls.jsonl").dropFirst(start).allSatisfy { ($0["args"] as? [String])?.contains(busy) != true })
        #expect(try world.readState().simulators.first { $0.udid == busy }?.busy?.owner == W.liveOwner)
        try world.expectSoundPool(.init(markOwner: W.liveOwner.pid, firstCall: start))
    }

    @Test func twoAndFourSameKeyClaimsAtOnceEndAsOneClaimAndOnePrepare() throws {
        for count in [2, 4] {
            let world = try W()
            try world.backend.control(delay: ["on": 1.0])
            let claims = try (0..<count).map { _ in try world.start(["claim", "--agent", "s1/a1"]) }
            for claim in claims { #expect(claim.waitForExit(timeout: 60)) }
            let objects = try claims.map { claim in
                #expect(claim.process.terminationStatus == 0, "\(claim.stderrText)")
                return try #require(try JSONSerialization.jsonObject(with: Data(claim.stdoutText.utf8)) as? [String: Any])
            }
            #expect(Set(objects.compactMap { $0["udid"] as? String }).count == 1)
            #expect(objects.filter { $0["resumed"] as? Bool == false }.count == 1)
            #expect(world.calls("create").count == 1 && world.calls("on").count == 1)
            #expect(try world.readState().claims.count == 1)
            try world.expectSoundPool()
        }
    }

    @Test func differentKeysAtOnceNeverShareASimulatorOrAName() throws {
        let world = try W()
        try world.backend.control(delay: ["create": 0.3, "on": 0.5])
        let names = ["a", "b", "c", "d"]
        let claims = try names.map { try world.start(["claim", "--name", $0]) }
        for claim in claims { #expect(claim.waitForExit(timeout: 60)) }
        let objects = try claims.map { claim in
            #expect(claim.process.terminationStatus == 0, "\(claim.stderrText)")
            return try #require(try JSONSerialization.jsonObject(with: Data(claim.stdoutText.utf8)) as? [String: Any])
        }
        #expect(Set(objects.compactMap { $0["udid"] as? String }).count == 4)
        #expect(Set(objects.compactMap { $0["name"] as? String }) == Set((1...4).map { "simflock base \($0)" }))
        #expect(world.calls("create").count == 4)
        #expect(try world.readState().claims.count == 4)
        try world.expectSoundPool()
    }

    @Test func anotherIdentitysClaimIsNotResumed() throws {
        let world = try W()
        // simflock's parent is this test process, so CLAUDE_PID names it: Claude Code, owner =
        // this process, identity = the session alone (no hook).
        let me = W.liveOwner
        let agent = ["CLAUDE_PID": String(me.pid), "CLAUDE_CODE_SESSION_ID": "s1"]
        let udid = try world.slimSimulator("simflock base 1", booted: true)
        let other = try BackgroundProcess(executable: URL(filePath: "/bin/sleep"), ["30"], environment: [:])
        defer { other.kill() }
        let otherOwner = try #require(SystemProcessTable().lookup(pid: other.process.processIdentifier).entry.map(ProcessRef.init))
        let claim = ClaimRecord(id: "c-00000001", key: world.key(identity: "s1"), udid: udid, owner: otherOwner, leaseEnd: W.now(3600))
        try world.writeState(State(simulators: [W.record(udid: udid, name: "simflock base 1")], claims: [claim]))
        let start = world.callCount

        let refused = try world.run(["claim"], extra: agent)
        #expect(refused.status == 64)
        let error = try #require(try JSONSerialization.jsonObject(with: refused.stderr) as? [String: Any])
        #expect(error["error"] as? String == "usage" && error["action"] as? String == "fix_command")
        #expect(error["next"] as? String == "simflock claim base --name worker-2")
        #expect(try world.readState().claims == [claim])
        #expect(world.events().last?["event"] as? String == "refusal")

        var mine = claim
        mine.owner = me
        try world.writeState(State(simulators: [W.record(udid: udid, name: "simflock base 1")], claims: [mine]))
        let resumed = try world.run(["claim"], extra: agent)
        #expect(resumed.status == 0, "\(resumed.stderrText)")
        #expect(try W.object(resumed)["resumed"] as? Bool == true)
        #expect(try W.object(resumed)["agent"] as? String == "s1")
        let named = try world.run(["claim", "--name", "worker-2"], extra: agent)
        #expect(try W.object(named)["udid"] as? String != udid)
        try world.expectSoundPool(.init(firstCall: start))
    }

    @Test func aUDIDAsDeviceIsUsageWithNext() throws {
        let world = try W()
        let result = try world.run(["claim", "base", "--name", "ui", "--device", "00000000-0000-4000-8000-000000000001"])
        #expect(result.status == 64)
        let error = try #require(try JSONSerialization.jsonObject(with: result.stderr) as? [String: Any])
        #expect(error["error"] as? String == "usage")
        #expect(error["next"] as? String == "simflock claim base --name ui")
        #expect(world.calls("create").isEmpty)
        try world.expectSoundPool()
    }

/// A missing SimSlim is `setup` before anything is created (a claim once created a simulator,
/// then failed at `simslim on`).
    @Test func aMissingSimSlimFailsBeforeAnythingIsCreated() throws {
        let world = try W()
        var hermetic = world.hermetic
        hermetic.simslim = world.backend.root.appending(path: "bin/no-simslim")
        let result = try SimflockLauncher.run(
            ["claim", "base"], hermetic, extra: world.backend.fakeVariables, currentDirectory: world.checkout.url
        )
        #expect(result.status == 12)
        #expect(result.stdout.isEmpty)
        let error = try #require(try JSONSerialization.jsonObject(with: result.stderr) as? [String: Any])
        #expect(error["error"] as? String == "setup")
        #expect(error["action"] as? String == "tell_owner")
        #expect(world.calls("create").isEmpty)
        #expect(!FileManager.default.fileExists(atPath: world.stateFile.path(percentEncoded: false)))
    }

    /// The same key held in flight by a live process past the wait (shortened to 3 s through
    /// the test-only `SIMFLOCK_TIMING`; tier 1 covers the real 30 s): `preparing`, `retry`.
    @Test func theSameKeyInFlightPastTheWaitIsPreparing() throws {
        let world = try W()
        var record = SimulatorRecord(name: "simflock base 1", set: "base", deviceType: W.deviceType, runtime: W.runtime)
        record.busy = BusyMark(owner: W.liveOwner, claimKey: world.key(), step: .create, prepare: true, started: W.now())
        try world.writeState(State(simulators: [record]))
        let began = Date()
        let result = try world.run(["claim"], timeout: 60, extra: [Timing.overrideVariable: #"{"claimWait": 3}"#])
        let seconds = Date().timeIntervalSince(began)
        #expect(result.status == 10)
        let error = try #require(try JSONSerialization.jsonObject(with: result.stderr) as? [String: Any])
        #expect(error["error"] as? String == "preparing" && error["action"] as? String == "retry")
        #expect(error["next"] as? String == "simflock claim")
        #expect((error["message"] as? String)?.contains("another simflock is preparing it") == true)
        #expect(seconds >= 3 && seconds < 30, "waited \(seconds) s")
        #expect(world.calls("create").isEmpty)
        #expect(world.events().last?["reason"] as? String == "preparing")
        try world.expectSoundPool(.init(markOwner: W.liveOwner.pid))
    }
}

extension ProcessLookup {
    var entry: ProcessEntry? {
        if case let .alive(entry) = self { return entry }
        return nil
    }
}
