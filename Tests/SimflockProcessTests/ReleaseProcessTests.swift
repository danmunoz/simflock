import Foundation
import SimflockCore
import SimflockTestSupport
import Testing

/// Tier 2: `simflock release`, the built binary, against the fake simulator backend: its output,
/// whose claims it gives back, the reset and its time budget. The pool checker runs after every
/// test.
@Suite struct ReleaseProcessTests {
    typealias W = CommandWorld

    /// Claims one simulator as `agent` and returns its UDID.
    func claim(_ world: W, _ arguments: [String] = [], agent: String? = "s1/main", in directory: URL? = nil) throws -> String {
        let result = try world.run(["claim"] + arguments + (agent.map { ["--agent", $0] } ?? []), in: directory)
        #expect(result.status == 0, "\(result.stderrText)")
        return try #require(try W.object(result)["udid"] as? String)
    }

    func release(_ world: W, _ arguments: [String] = [], agent: String? = "s1/main", in directory: URL? = nil) throws -> [String: Any] {
        let result = try world.run(["release"] + arguments + (agent.map { ["--agent", $0] } ?? []), in: directory)
        #expect(result.status == 0, "\(result.stderrText)")
        #expect(result.stderr.isEmpty)
        return try W.object(result)
    }

    static func released(_ object: [String: Any]) -> [String] {
        (object["released"] as? [[String: Any]] ?? []).compactMap { $0["udid"] as? String }
    }

    static func held(_ object: [String: Any]) -> [[String: Any]] {
        object["held"] as? [[String: Any]] ?? []
    }

    // MARK: Output

    @Test func releaseWithNoClaimExitsZeroAndListsWhatTheCheckoutHolds() throws {
        let world = try W()
        let empty = try world.run(["release"])
        #expect(empty.status == 0 && empty.stdoutText == #"{"released":[],"held":[]}"# + "\n")

        let udid = try claim(world, ["--name", "ui"])
        let result = try world.run(["release", "--agent", "s1/main"])
        #expect(result.status == 0, "\(result.stderrText)")
        let object = try W.object(result)
        #expect(Self.released(object).isEmpty)
        let held = Self.held(object)
        #expect(held.count == 1)
        #expect(held.first?["udid"] as? String == udid && held.first?["reason"] as? String == "selector")
        let id = try #require(try world.readState().claims.first?.id)
        #expect(held.first?["release"] as? String == "simflock release --claim \(id)")
        #expect(held.first?["identity"] as? String == "s1/main" && held.first?["name"] as? String == "simflock base 1")
        #expect(held.first?["checkout"] is String)
        #expect(object["next"] as? String == "simflock release --claim \(id)")
        let order = ["released", "held", "next"].compactMap { result.stdoutText.range(of: "\"\($0)\":")?.lowerBound }
        #expect(order.count == 3 && order == order.sorted())
        #expect(try world.readState().claims.count == 1)
        try world.expectSoundPool()
    }

    /// The reset, on a simulator with four user apps of which
    /// two run, and changed settings. The fake takes 11 s for a `terminate` of an app that is not
    /// running (as measured), so one such call would break the budget.
    @Test func releaseResetsWithinItsBudgetAndKeepsTheSimulatorWarm() throws {
        let world = try W()
        let udid = try claim(world)
        let apps = ["com.example.A", "com.example.B", "com.example.C", "com.example.D"]
        try world.install(udid, apps: apps, running: ["com.example.B", "com.example.D"])
        for arguments in [["ui", udid, "appearance", "dark"], ["status_bar", udid, "override", "--time", "9:41"], ["location", udid, "set", "1,2"],
                          ["ui", udid, "content_size", "extra-large"], ["ui", udid, "increase_contrast", "enabled"]] {
            try world.backend.runSimctl(arguments)
        }
        // About what each call took on a slim simulator (4.6 s for the whole reset).
        let perCall = ["listapps", "spawn", "terminate", "status_bar", "location", "ui"].map { ($0, 0.4) }
        try world.backend.control(delay: Dictionary(uniqueKeysWithValues: perCall))
        let start = world.callCount
        let began = Date()
        let object = try release(world)
        let seconds = Date().timeIntervalSince(began)
        #expect(seconds < Self.resetBudget, "the release took \(seconds) s")
        #expect(Self.released(object) == [udid])
        let entry = (object["released"] as? [[String: Any]])?.first
        #expect(entry?["set"] as? String == "base" && entry?["name"] as? String == "simflock base 1" && entry?["claimId"] is String)
        #expect(Self.held(object).isEmpty && object["next"] == nil)

        let terminated = world.backend.log("calls.jsonl").dropFirst(start).filter { $0["step"] as? String == "terminate" }
            .compactMap { ($0["args"] as? [String])?.last }
        #expect(terminated == ["com.example.B", "com.example.D"])
        let device = try world.device(udid)
        #expect(device["state"] as? String == "Booted" && (device["running"] as? [String])?.isEmpty == true)
        #expect(device["settings"] as? [String: String] == ["appearance": "light", "content_size": "large", "increase_contrast": "disabled"])
        let state = try world.readState()
        let record = try #require(state.simulators.first)
        #expect(state.claims.isEmpty && !record.dirty && record.busy == nil)
        #expect(record.lastReleased != nil && record.warmSince != nil)
        let kinds = world.events().compactMap { $0["event"] as? String }
        #expect(kinds.suffix(2) == ["release", "reset"])
        try world.backend.control()
        let status = try W.object(try world.run(["status"]))
        let row = (status["simulators"] as? [[String: Any]])?.first
        #expect(row?["state"] as? String == "warm" && row?["dirty"] as? Bool == false)
        try world.expectSoundPool(.init(firstCall: start))
    }

    /// The reset's time budget: 10 s.
    static let resetBudget = 10.0

    @Test func releaseShutdownShutsItDownAndTheNextClaimResetsIt() throws {
        let world = try W()
        let udid = try claim(world)
        try world.install(udid, apps: ["com.example.A"], running: ["com.example.A"])
        try world.backend.runSimctl(["ui", udid, "appearance", "dark"])
        let object = try release(world, ["--shutdown"])
        #expect(Self.released(object) == [udid])
        #expect(try world.simulatorState(udid) == "Shutdown")
        #expect(world.calls("listapps").isEmpty)
        let record = try #require(try world.readState().simulators.first)
        #expect(record.dirty && record.busy == nil && record.warmSince == nil)
        let shutdowns = world.events().filter { $0["event"] as? String == "shutdown" }
        #expect(shutdowns.first?["reason"] as? String == "release" && shutdowns.last?["result"] as? String == "shut_down")

        let again = try claim(world, agent: "s2/main")
        #expect(again == udid)
        #expect(world.calls("listapps", udid: udid).count == 1)
        #expect(try world.device(udid)["settings"] as? [String: String] == ["appearance": "light", "content_size": "large", "increase_contrast": "disabled"])
        try world.expectSoundPool()
    }

    @Test func aDeviceGivenAsAUDIDIsUsageWithUdidNext() throws {
        let world = try W()
        let udid = "00000000-0000-4000-8000-000000000001"
        let result = try world.run(["release", "base", "--device", udid])
        #expect(result.status == 64)
        let error = try #require(try JSONSerialization.jsonObject(with: result.stderr) as? [String: Any])
        #expect(error["error"] as? String == "usage" && error["next"] as? String == "simflock release base --udid \(udid)")
    }

    // MARK: Whose claim

    @Test func aParentReleasesItsSubagentsClaimOfTheSameSession() throws {
        let world = try W()
        let udid = try claim(world, ["--name", "w"], agent: "s1/a1")
        let object = try release(world, ["--name", "w"], agent: "s1/main")
        #expect(Self.released(object) == [udid])
        #expect(try world.readState().claims.isEmpty)
        #expect(world.events().contains { $0["event"] as? String == "release" && $0["match"] as? String == "session" && $0["by"] as? String == "s1/main" })
        try world.expectSoundPool()
    }

    /// The retry scenario: the parent and two subagents of one session each hold a `base`
    /// claim; subagent a2 runs `release` twice. The second call frees nothing.
    @Test func aSubagentsRetriedReleaseNeverFreesItsSiblingsOrItsParentsSimulator() throws {
        let world = try W()
        let parent = try claim(world, agent: "s1/main")
        let sibling = try claim(world, agent: "s1/a1")
        let own = try claim(world, agent: "s1/a2")
        #expect(Self.released(try release(world, agent: "s1/a2")) == [own])
        let retry = try release(world, agent: "s1/a2")
        #expect(Self.released(retry).isEmpty && retry["next"] == nil)
        #expect(Set(Self.held(retry).compactMap { $0["udid"] as? String }) == [parent, sibling])
        #expect(Self.held(retry).allSatisfy { $0["reason"] as? String == "other_agent" })
        #expect(Set(try world.readState().claims.map(\.udid)) == [parent, sibling])
        try world.expectSoundPool()
    }

    /// A wedged simulator cannot hang a release: a reset call past its time limit (shortened
    /// here) is ended, the reset is logged as failed, the mark is cleared and `dirty` stays.
    @Test func aResetCallPastItsTimeLimitEndsTheRelease() throws {
        let world = try W()
        let udid = try claim(world)
        try world.backend.control(delay: ["ui": 20])
        let began = Date()
        let result = try world.run(["release", "--agent", "s1/main"], extra: [Timing.overrideVariable: #"{"resetCallTimeout": 0.5}"#])
        #expect(Date().timeIntervalSince(began) < 10)
        #expect(result.status == 0, "\(result.stderrText)")
        #expect(Self.released(try W.object(result)) == [udid])
        let record = try #require(try world.readState().simulators.first)
        #expect(record.dirty && record.busy == nil)
        let event = try #require(world.events().last { $0["event"] as? String == "reset" })
        #expect(event["result"] as? String == "failed" && (event["message"] as? String)?.contains("took more than 0.5 s") == true)
        try world.backend.control()
        try world.expectSoundPool()
    }

    @Test func anotherSessionsClaimInTheSameCheckoutIsHeld() throws {
        let world = try W()
        let udid = try claim(world, ["--name", "w"], agent: "s2/main")
        let object = try release(world, ["--name", "w"], agent: "s1/main")
        #expect(Self.released(object).isEmpty)
        #expect(Self.held(object).map { $0["reason"] as? String } == ["other_session"])
        #expect(object["next"] == nil)
        // Not by its UDID either.
        #expect(Self.released(try release(world, ["--udid", udid], agent: "s1/main")).isEmpty)
        #expect(try world.readState().claims.map(\.udid) == [udid])
        try world.expectSoundPool()
    }

    @Test func anotherCheckoutsClaimIsNotReleasedBySelectors() throws {
        let world = try W()
        let other = ScratchFolder(prefix: "simflock-checkout-other")
        let udid = try claim(world, agent: "s1/a1")
        let elsewhere = try release(world, agent: "s1/main", in: other.url)
        #expect(Self.released(elsewhere).isEmpty && Self.held(elsewhere).isEmpty)
        // Another session's caller, elsewhere, by UDID: no. Another subagent of the session: no.
        #expect(Self.released(try release(world, ["--udid", udid], agent: "s9/main", in: other.url)).isEmpty)
        #expect(Self.released(try release(world, ["--udid", udid], agent: "s1/a7", in: other.url)).isEmpty)
        // The session's parent, elsewhere, by UDID: yes.
        #expect(Self.released(try release(world, ["--udid", udid], agent: "s1/main", in: other.url)) == [udid])
        try world.expectSoundPool()
    }

    /// A caller with no session matches on checkout and the selectors only.
    @Test func aCallerWithNoSessionReleasesByCheckoutAndSelectors() throws {
        let world = try W()
        let other = ScratchFolder(prefix: "simflock-checkout-other")
        let udid = try claim(world, ["--name", "w"], agent: "s1/a1")
        #expect(Self.released(try release(world, ["--name", "w"], agent: nil, in: other.url)).isEmpty)
        #expect(Self.released(try release(world, ["--name", "w"], agent: nil)) == [udid])
        #expect(world.events().contains { $0["event"] as? String == "release" && $0["match"] as? String == "checkout" })
        try world.expectSoundPool()
    }

    /// The printed release, `--claim <id>`, works from another folder for the agent that made the
    /// claim; another session gets it listed as `other_session`; a caller with no session clears any claim.
    @Test func releaseByClaimIDWorksFromAnyFolderForTheCallerItBelongsTo() throws {
        let world = try W()
        let other = ScratchFolder(prefix: "simflock-checkout-other")
        let first = try W.object(try world.run(["claim", "--name", "ui", "--agent", "s2/main"]))
        let printed = try #require(first["release"] as? String)
        let id = try #require(try world.readState().claims.first?.id)
        #expect(printed == "simflock release --claim \(id)")

        // Another session, by `--agent` or by its environment (this test process as `CLAUDE_PID`).
        let byHook = try world.run(["release", "--claim", id, "--agent", "s1/main"], in: other.url)
        let fromEnvironment = try world.run(["release", "--claim", id], extra: [
            AgentIdentity.claudePIDVariable: "\(getpid())", AgentIdentity.claudeSessionVariable: "s1",
        ], in: other.url)
        for refused in [byHook, fromEnvironment] {
            #expect(refused.status == 0, "\(refused.stderrText)")
            let object = try W.object(refused)
            #expect(Self.released(object).isEmpty && object["next"] == nil)
            #expect(Self.held(object).first { $0["claimId"] as? String == id }?["reason"] as? String == "other_session")
        }
        #expect(try world.readState().claims.count == 1)

        // A selector release from the other folder lists it, with `next`, and drops nothing.
        let listed = try release(world, ["--name", "ui"], agent: "s2/main", in: other.url)
        #expect(Self.released(listed).isEmpty && listed["next"] as? String == printed)
        #expect(Self.held(listed).map { $0["reason"] as? String } == ["other_checkout"])

        // The agent itself, from the other folder.
        let udid = try #require(first["udid"] as? String)
        #expect(Self.released(try release(world, ["--claim", id], agent: "s2/main", in: other.url)) == [udid])
        #expect(try world.readState().claims.isEmpty)
        try world.expectSoundPool()

        // A caller with no session clears another's claim by its ID.
        _ = try world.run(["claim", "--agent", "s3/main"])
        let third = try #require(try world.readState().claims.first?.id)
        #expect(Self.released(try release(world, ["--claim", third], agent: nil, in: other.url)).count == 1)
        try world.expectSoundPool()
    }

    // MARK: Races

    /// The claim waits for the release's reset to end and then takes that simulator, reset,
    /// rather than create (or, at `maxSimulators`, evict) another. It is never handed out while
    /// the reset runs.
    @Test func releaseAndAClaimOfTheSameKeyAtOnceNeverShareTheResettingSimulator() throws {
        let world = try W()
        let udid = try claim(world)
        try world.backend.control(delay: ["listapps": 1.5])
        let releasing = try world.start(["release", "--agent", "s1/main"])
        #expect(world.waitForDelay("listapps"))
        let again = try world.run(["claim", "--agent", "s1/main"])
        #expect(again.status == 0, "\(again.stderrText)")
        #expect(try W.object(again)["udid"] as? String == udid)
        #expect(world.calls("create").count == 1)
        let kinds = world.events().compactMap { event -> String? in
            guard let kind = event["event"] as? String, ["reset", "claim"].contains(kind) else { return nil }
            return kind == "reset" ? "reset:\(event["reason"] as? String ?? "")" : kind
        }
        #expect(kinds == ["claim", "reset:release", "claim"])
        #expect(releasing.waitForExit(timeout: 30) && releasing.process.terminationStatus == 0)
        try world.backend.control()
        try world.expectSoundPool()
    }

    @Test func releaseTwiceAtOnceReleasesOnce() throws {
        let world = try W()
        let udid = try claim(world)
        try world.backend.control(delay: ["listapps": 1.5])
        let first = try world.start(["release", "--agent", "s1/main"])
        #expect(world.waitForDelay("listapps"))
        let second = try release(world)
        #expect(Self.released(second).isEmpty && Self.held(second).isEmpty)
        #expect(first.waitForExit(timeout: 30) && first.process.terminationStatus == 0)
        let object = try #require(try JSONSerialization.jsonObject(with: Data(first.stdoutText.utf8)) as? [String: Any])
        #expect(Self.released(object) == [udid])
        #expect(world.events().filter { $0["event"] as? String == "release" }.count == 1)
        try world.backend.control()
        try world.expectSoundPool()
    }

    /// The claimant boots its shut-down simulator again (a resume) while a release drops the
    /// claim: the release stands, and the claimant starts over, resetting the simulator before it
    /// hands it out as a new claim.
    @Test func releaseOfAClaimWhoseSimulatorItsClaimantIsBootingIsNotUndone() throws {
        let world = try W()
        let udid = try claim(world)
        try world.backend.runSimctl(["shutdown", udid])
        try world.backend.control(delay: ["boot": 2])
        let resuming = try world.start(["claim", "--agent", "s1/main"])
        #expect(world.waitForDelay("boot"))
        let object = try release(world)
        #expect(Self.released(object) == [udid])
        #expect(resuming.waitForExit(timeout: 60) && resuming.process.terminationStatus == 0, "\(resuming.stderrText)")
        let output = try #require(try JSONSerialization.jsonObject(with: Data(resuming.stdoutText.utf8)) as? [String: Any])
        #expect(output["udid"] as? String == udid && output["resumed"] as? Bool == false)
        #expect(world.calls("listapps", udid: udid).count == 1)
        let state = try world.readState()
        #expect(state.claims.count == 1 && state.simulators.first?.dirty == false)
        try world.backend.control()
        try world.expectSoundPool()
    }

    @Test func releaseShutdownRacingAClaimThatWantsItWarm() throws {
        let world = try W()
        let udid = try claim(world, ["--name", "a"])
        try world.backend.control(delay: ["shutdown": 2])
        let releasing = try world.start(["release", "--name", "a", "--shutdown", "--agent", "s1/main"])
        #expect(world.waitForDelay("shutdown"))
        let other = try world.run(["claim", "--name", "b", "--agent", "s1/main"])
        #expect(other.status == 0, "\(other.stderrText)")
        #expect(try W.object(other)["udid"] as? String != udid)
        #expect(releasing.waitForExit(timeout: 30) && releasing.process.terminationStatus == 0)
        #expect(try world.simulatorState(udid) == "Shutdown")
        try world.backend.control()
        try world.expectSoundPool()
    }

    /// The simulator is deleted by hand while its reset runs. Reconcile drops its record;
    /// the reset finds its mark gone and stops, with no crash and nothing written for it.
    @Test func aSimulatorDeletedDuringItsResetEndsTheResetQuietly() throws {
        let world = try W()
        let udid = try claim(world)
        try world.backend.control(delay: ["status_bar": 1.5])
        let releasing = try world.start(["release", "--agent", "s1/main"])
        #expect(world.waitForDelay("status_bar"))
        try world.backend.runSimctl(["delete", udid])
        #expect(try world.run(["status"]).status == 0)
        #expect(releasing.waitForExit(timeout: 30) && releasing.process.terminationStatus == 0, "\(releasing.stderrText)")
        #expect(releasing.stdoutText.contains(udid))
        #expect(try world.readState().simulators.isEmpty)
        try world.backend.control()
        try world.expectSoundPool()
    }
}
