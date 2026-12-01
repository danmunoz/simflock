import Foundation
import SimflockCore
import SimflockTestSupport
import Synchronization
import Testing

/// `release` in Core on the in-memory `simctl`: the reset call list, what a release
/// writes, and whose claims each mode may drop.
@Suite struct ReleaseTests {
    typealias B = ClaimBench

    /// A bench with one warm, slimmed simulator claimed by `identity` (through `--agent`).
    func claimed(
        identity: String = "s1/main", name: String? = nil, userApps: [String] = [], running: [String] = []
    ) throws -> (B, ClaimResult) {
        var device = B.device(1, .booted)
        device.userApps = userApps
        device.running = running
        let bench = B([device])
        try bench.write(State(simulators: [B.record(device)]))
        let result = try bench.claim(ClaimArguments(name: name, agent: identity))
        return (bench, result)
    }

    /// Reset on release: the user apps, the running apps, a `terminate` of each user
    /// app that runs and of no other, then the five settings, in that order.
    @Test func resetCallListMatchesDesign() throws {
        let (bench, claim) = try claimed(
            userApps: ["com.example.Idle", "com.example.SampleApp", "com.example.Widgets"],
            running: ["com.example.SampleApp"]
        )
        bench.sims.arguments.withLock { $0 = [] }
        let result = try bench.release(ReleaseArguments(agent: "s1/main"))
        #expect(result.released.map(\.udid) == [claim.udid])
        let udid = claim.udid
        #expect(bench.sims.arguments.withLock { $0 } == [
            ["listapps", udid],
            ["spawn", udid, "launchctl", "list"],
            ["terminate", udid, "com.example.SampleApp"],
            ["status_bar", udid, "clear"],
            ["location", udid, "clear"],
            ["ui", udid, "appearance", "light"],
            ["ui", udid, "content_size", "large"],
            ["ui", udid, "increase_contrast", "disabled"],
        ])
        #expect(bench.sims.device(udid)?.running == [])
    }

    @Test func aSimulatorWithNoUserAppNeedsNoRunningAppListing() throws {
        let (bench, claim) = try claimed()
        bench.sims.arguments.withLock { $0 = [] }
        _ = try bench.release(ReleaseArguments(agent: "s1/main"))
        let steps = bench.sims.arguments.withLock { $0 }.map(\.first)
        #expect(steps == ["listapps", "status_bar", "location", "ui", "ui", "ui"])
        #expect(bench.sims.device(claim.udid)?.settings["appearance"] == "light")
    }

    @Test func aReleaseResetsKeepsItWarmAndRecordsIt() throws {
        let (bench, claim) = try claimed(userApps: ["com.example.App"], running: ["com.example.App"])
        let result = try bench.release(ReleaseArguments(agent: "s1/main"))
        #expect(result.released.map { [$0.udid, $0.set, $0.name, $0.claimID] } == [[claim.udid, "base", "simflock base 1", claim.claimID]])
        #expect(result.held.isEmpty && result.next == nil)
        #expect(result.json.compactLine == #"{"released":[{"udid":"\#(claim.udid)","set":"base","name":"simflock base 1","claimId":"\#(claim.claimID)","work":"reset"}],"held":[]}"#)
        let state = try bench.state()
        let record = try #require(state.simulators.first)
        #expect(state.claims.isEmpty)
        #expect(!record.dirty && record.busy == nil)
        #expect(record.lastReleased == bench.clock.now() && record.warmSince == bench.clock.now())
        #expect(bench.sims.device(claim.udid)?.state == .booted)
        let kinds = bench.events().compactMap { $0["event"] as? String }
        #expect(kinds.suffix(2) == ["release", "reset"])
        let reset = try #require(bench.events().last)
        #expect(reset["result"] as? String == "done" && reset["terminated"] as? [String] == ["com.example.App"])
        #expect(reset["reason"] as? String == "release")
    }

    @Test func aFailedResetIsLoggedAndLeavesItDirty() throws {
        let (bench, claim) = try claimed()
        bench.sims.failing.withLock { $0 = ["simctl location"] }
        let result = try bench.release(ReleaseArguments(agent: "s1/main"))
        #expect(result.released.count == 1)
        let record = try #require(try bench.state().simulators.first)
        #expect(record.dirty && record.busy == nil)
        #expect(bench.events().last?["result"] as? String == "failed")
        // The next claimant resets it before it gets it.
        bench.sims.failing.withLock { $0 = [] }
        bench.sims.arguments.withLock { $0 = [] }
        let again = try bench.claim(ClaimArguments(agent: "s2/main"))
        #expect(again.udid == claim.udid)
        #expect(bench.sims.arguments.withLock { $0 }.contains(["location", claim.udid, "clear"]))
        #expect(try bench.state().simulators.first?.dirty == false)
    }

    @Test func releaseShutdownShutsItDownAndSkipsTheReset() throws {
        let (bench, claim) = try claimed(userApps: ["com.example.App"], running: ["com.example.App"])
        bench.sims.arguments.withLock { $0 = [] }
        _ = try bench.release(ReleaseArguments(shutdown: true, agent: "s1/main"))
        #expect(bench.sims.arguments.withLock { $0 } == [["shutdown", claim.udid]])
        let record = try #require(try bench.state().simulators.first)
        #expect(record.dirty && record.busy == nil && record.warmSince == nil)
        #expect(bench.sims.device(claim.udid)?.state == .shutdown)
        #expect(bench.events().first { $0["event"] as? String == "release" }?["work"] as? String == "shutdown")
        let shutdowns = bench.events().filter { $0["event"] as? String == "shutdown" }
        #expect(shutdowns.first?["reason"] as? String == "release" && shutdowns.last?["result"] as? String == "shut_down")
    }

    @Test func aReleasedSimulatorThatIsShutDownStaysDirtyWithNoCall() throws {
        let (bench, claim) = try claimed()
        bench.sims.devices.withLock { $0[0].state = .shutdown }
        bench.sims.arguments.withLock { $0 = [] }
        let result = try bench.release(ReleaseArguments(agent: "s1/main"))
        #expect(result.released.count == 1)
        #expect(bench.sims.arguments.withLock { $0 }.isEmpty)
        let record = try #require(try bench.state().simulators.first)
        #expect(record.dirty && record.busy == nil && record.udid == claim.udid)
        #expect(result.released.first?.work == "none" && bench.events().last?["work"] as? String == "none")
    }

    /// A wedged simulator cannot hang a release: each reset call has a time limit (12 s), and a
    /// call past it is a failed reset: the mark cleared, `dirty` kept, the event says why.
    @Test func aHangingResetCallEndsTheResetAsFailed() throws {
        let (bench, claim) = try claimed()
        bench.sims.hanging.withLock { $0 = ["simctl ui"] }
        let result = try bench.release(ReleaseArguments(agent: "s1/main"))
        #expect(result.released.map(\.work) == ["reset"])
        #expect(bench.sims.timeouts.withLock { $0 }["simctl ui"] == 12)
        #expect(bench.sims.timeouts.withLock { $0 }["simctl listapps"] == 12)
        let record = try #require(try bench.state().simulators.first { $0.udid == claim.udid })
        #expect(record.dirty && record.busy == nil)
        let event = try #require(bench.events().last)
        #expect(event["result"] as? String == "failed" && (event["message"] as? String)?.contains("took more than 12 s") == true)
    }

    @Test func shutdownAndEraseHaveTheirOwnTimeLimits() throws {
        let (bench, _) = try claimed()
        _ = try bench.release(ReleaseArguments(shutdown: true, agent: "s1/main"))
        #expect(bench.sims.timeouts.withLock { $0 }["simctl shutdown"] == 20)
        _ = try bench.claim(ClaimArguments(erase: true))
        #expect(bench.sims.timeouts.withLock { $0 }["simctl erase"] == 20)
        bench.sims.hanging.withLock { $0 = ["simctl shutdown"] }
        // A wedged shutdown is logged, not reported; the next command tries again.
        let result = try bench.release(ReleaseArguments(shutdown: true))
        #expect(result.released.map(\.work) == ["shutdown"])
        #expect(bench.events().last?["result"] as? String == "failed")
        #expect(try bench.state().simulators.first?.busy == nil)
    }

    // MARK: Whose claim

    /// Three claims in one checkout: s1's parent, s1's subagent, s2's parent.
    func threeClaims() throws -> B {
        let devices = (1...3).map { B.device($0, .booted) }
        let bench = B(devices)
        try bench.write(State(simulators: devices.map { B.record($0) }))
        _ = try bench.claim(ClaimArguments(name: "p", agent: "s1/main"))
        _ = try bench.claim(ClaimArguments(name: "w", agent: "s1/a1"))
        _ = try bench.claim(ClaimArguments(name: "w", agent: "s2/main"))
        return bench
    }

    func identities(_ bench: B) throws -> [String] {
        try bench.state().claims.compactMap(\.key.identity).sorted()
    }

    @Test func aParentReleasesItsSubagentsClaimAndNoOtherSessions() throws {
        let bench = try threeClaims()
        let result = try bench.release(ReleaseArguments(name: "w", agent: "s1/main"))
        #expect(result.released.count == 1)
        #expect(try identities(bench) == ["s1/main", "s2/main"])
    }

    @Test func theCallersOwnClaimComesFirst() throws {
        let bench = try threeClaims()
        // s1/a1 has its own "w": only that one goes, not s2's.
        _ = try bench.release(ReleaseArguments(name: "w", agent: "s1/a1"))
        #expect(try identities(bench) == ["s1/main", "s2/main"])
    }

    @Test func anotherSessionsClaimIsHeldWithItsReason() throws {
        let bench = try threeClaims()
        _ = try bench.release(ReleaseArguments(name: "w", agent: "s1/main"))
        let result = try bench.release(ReleaseArguments(name: "w", agent: "s1/main"))
        #expect(result.released.isEmpty)
        let reasons = Dictionary(uniqueKeysWithValues: result.held.map { ($0.identity ?? "-", $0.reason) })
        #expect(reasons == ["s1/main": "selector", "s2/main": "other_session"])
        // Only the caller's own claim is releasable, so it is the next.
        let own = try #require(result.held.first { $0.identity == "s1/main" })
        #expect(result.next == own.release && own.release == "simflock release --claim \(own.claimID)")
        #expect(try identities(bench) == ["s1/main", "s2/main"])
    }

    @Test func oneHeldClaimItCanReleaseIsTheNext() throws {
        let (bench, claim) = try claimed(name: "ui")
        let result = try bench.release(ReleaseArguments(agent: "s1/main"))
        #expect(result.released.isEmpty)
        #expect(result.held.map(\.claimID) == [claim.claimID])
        #expect(result.held.first?.release == "simflock release --claim \(claim.claimID)")
        #expect(result.next == "simflock release --claim \(claim.claimID)")
        let line = result.json.compactLine
        #expect(line.hasPrefix(#"{"released":[],"held":[{"claimId":"#))
        #expect(line.hasSuffix(#""next":"simflock release --claim \#(claim.claimID)"}"#))
        #expect(line.contains(#""checkout":"#))
    }

    @Test func aCallerWithNoSessionMatchesOnCheckoutAndSelectorsOnly() throws {
        let bench = try threeClaims()
        // No `--agent` and no agent variables, so no session.
        let result = try bench.release(ReleaseArguments(name: "w"))
        #expect(result.released.count == 2)
        #expect(try identities(bench) == ["s1/main"])
    }

    /// A claim made with no session gets no priority over an agent's with the same
    /// selector; both go. The caller is a person in a terminal or a script with no agent.
    @Test func aCallerWithNoSessionReleasesEveryMatchingClaimWhateverItsIdentity() throws {
        let devices = (1...2).map { B.device($0, .booted) }
        let bench = B(devices)
        try bench.write(State(simulators: devices.map { B.record($0) }))
        _ = try bench.claim(ClaimArguments(agent: "s1/main"))
        _ = try bench.claim()
        #expect(try bench.release().released.count == 2)
    }

    @Test func aSessionCallerNeverReleasesAClaimMadeWithNoSession() throws {
        let (bench, _) = try claimed(identity: "s1/main")
        var state = try bench.state()
        state.claims[0].key.identity = nil
        try bench.write(state)
        let result = try bench.release(ReleaseArguments(agent: "s1/main"))
        #expect(result.released.isEmpty && result.held.first?.reason == "other_session")
    }

    @Test func udidReleasesTheSessionsClaimOnThatSimulatorOnly() throws {
        let bench = try threeClaims()
        let state = try bench.state()
        let subagents = try #require(state.claims.first { $0.key.identity == "s1/a1" })
        let others = try #require(state.claims.first { $0.key.identity == "s2/main" })
        let refused = try bench.release(ReleaseArguments(udid: others.udid, agent: "s1/main"))
        #expect(refused.released.isEmpty)
        let done = try bench.release(ReleaseArguments(udid: subagents.udid, agent: "s1/main"))
        #expect(done.released.map(\.udid) == [subagents.udid])
        #expect(try identities(bench) == ["s1/main", "s2/main"])
    }

    /// `--claim` follows the selector rule in any checkout: the caller's own, or its session's for
    /// the parent; never a sibling's or another session's, which it lists with the reason. A
    /// caller with no session releases any claim by its ID.
    @Test func claimIDReleasesWhatTheCallerMayFromAnyFolder() throws {
        var bench = try threeClaims()
        let state = try bench.state()
        let parent = try #require(state.claims.first { $0.key.identity == "s1/main" }?.id)
        let subagent = try #require(state.claims.first { $0.key.identity == "s1/a1" }?.id)
        let other = try #require(state.claims.first { $0.key.identity == "s2/main" }?.id)
        bench.directory = bench.scratch.folder("elsewhere")

        let otherSession = try bench.release(ReleaseArguments(claimID: other, agent: "s1/main"))
        #expect(otherSession.released.isEmpty && otherSession.next == nil)
        #expect(otherSession.held.first { $0.claimID == other }?.reason == "other_session")
        let sibling = try bench.release(ReleaseArguments(claimID: parent, agent: "s1/a2"))
        #expect(sibling.released.isEmpty && sibling.held.first { $0.claimID == parent }?.reason == "other_agent")
        // An agent by its environment (no hook) is its session's parent too.
        bench.variables = [AgentIdentity.claudePIDVariable: "\(Pool.agent.pid)", AgentIdentity.claudeSessionVariable: "s9"]
        #expect(try bench.release(ReleaseArguments(claimID: other)).released.isEmpty)
        bench.variables = [:]
        #expect(try identities(bench) == ["s1/a1", "s1/main", "s2/main"])

        #expect(try bench.release(ReleaseArguments(claimID: subagent, agent: "s1/main")).released.map(\.claimID) == [subagent])
        #expect(try bench.release(ReleaseArguments(claimID: parent, agent: "s1/main")).released.map(\.claimID) == [parent])
        #expect(bench.events().contains { $0["event"] as? String == "release" && $0["match"] as? String == "claim" })
        // A caller with no session releases any claim.
        #expect(try bench.release(ReleaseArguments(claimID: other)).released.map(\.claimID) == [other])
        #expect(try identities(bench).isEmpty)
        let missing = try bench.release(ReleaseArguments(claimID: "c-0000ffff"))
        #expect(missing.released.isEmpty && missing.held.isEmpty && missing.next == nil)
    }

    /// A selector release from another folder drops nothing there and never drops a claim of
    /// another checkout: it lists the caller's own as `other_checkout`, with `next` when there is
    /// exactly one. Another session sees none of them.
    @Test func aReleaseFromAnotherFolderListsTheCallersOwnClaimsAndDropsNone() throws {
        let devices = (1...2).map { B.device($0, .booted) }
        var bench = B(devices)
        try bench.write(State(simulators: devices.map { B.record($0) }))
        let first = try bench.claim(ClaimArguments(name: "ui", agent: "s1/main"))
        bench.directory = bench.scratch.folder("worktree")

        let one = try bench.release(ReleaseArguments(name: "ui", agent: "s1/main"))
        #expect(one.released.isEmpty)
        #expect(one.held.map(\.reason) == ["other_checkout"])
        #expect(one.held.first?.checkout == (try bench.state().claims.first?.key.checkout))
        #expect(one.next == "simflock release --claim \(first.claimID)")
        #expect(try bench.state().claims.count == 1)
        #expect(try bench.release(ReleaseArguments(name: "ui", agent: "s2/main")).held.isEmpty)

        bench.directory = bench.scratch.folder("third")
        let second = try bench.claim(ClaimArguments(name: "ui", agent: "s1/main"))
        bench.directory = bench.scratch.path("worktree")
        let two = try bench.release(ReleaseArguments(name: "ui", agent: "s1/main"))
        #expect(Set(two.held.map(\.claimID)) == [first.claimID, second.claimID] && two.next == nil)
        #expect(try bench.state().claims.count == 2)
    }

    /// A claim from another folder is a claim of its own, and lists the caller's claims from other
    /// checkouts in `otherClaims`; another identity's are never listed.
    @Test func aClaimFromAnotherFolderListsTheCallersOtherClaims() throws {
        let devices = (1...3).map { B.device($0, .booted) }
        var bench = B(devices)
        try bench.write(State(simulators: devices.map { B.record($0) }))
        let first = try bench.claim(ClaimArguments(name: "ui", agent: "s1/main"))
        #expect(first.otherClaims.isEmpty)
        #expect(ClaimResultJSON.fields(first).contains(#""otherClaims":[]"#))
        bench.directory = bench.scratch.folder("worktree")
        let second = try bench.claim(ClaimArguments(name: "ui", agent: "s1/main"))
        #expect(second.claimID != first.claimID && !second.resumed && second.udid != first.udid)
        #expect(second.otherClaims.map(\.claimID) == [first.claimID])
        #expect(second.otherClaims.first?.release == "simflock release --claim \(first.claimID)")
        #expect(second.otherClaims.first?.name == "ui" && second.otherClaims.first?.set == "base")
        #expect(try bench.claim(ClaimArguments(name: "ui", agent: "s2/main")).otherClaims.isEmpty)
    }

    /// The retry scenario: the parent and two subagents each claim `base`; subagent a2 releases
    /// twice. The second call releases nothing: a subagent never frees a sibling's or its
    /// parent's simulator. It lists them as `other_agent`, with no `next`.
    @Test func aSubagentReleasesOnlyItsOwnClaimAlsoWhenItRetries() throws {
        let devices = (1...3).map { B.device($0, .booted) }
        let bench = B(devices)
        try bench.write(State(simulators: devices.map { B.record($0) }))
        for agent in ["s1/main", "s1/a1", "s1/a2"] { _ = try bench.claim(ClaimArguments(agent: agent)) }
        let first = try bench.release(ReleaseArguments(agent: "s1/a2"))
        #expect(first.released.count == 1)
        let again = try bench.release(ReleaseArguments(agent: "s1/a2"))
        #expect(again.released.isEmpty && again.next == nil)
        #expect(again.held.map(\.reason) == ["other_agent", "other_agent"])
        #expect(try identities(bench) == ["s1/a1", "s1/main"])
        let a1 = try #require(try bench.state().claims.first { $0.key.identity == "s1/a1" })
        #expect(try bench.release(ReleaseArguments(udid: a1.udid, agent: "s1/a2")).released.isEmpty)
        #expect(try bench.release(ReleaseArguments(agent: "s1/main")).released.count == 1)
        #expect(try bench.release(ReleaseArguments(agent: "s1/main")).released.map(\.udid) == [a1.udid])
    }

    /// Codex's root thread has `CODEX_THREAD_ID` = `CODEX_SESSION_ID`: it is the parent.
    @Test func codexsRootThreadIsTheSessionsParent() throws {
        let (bench, claim) = try claimed(identity: "s1/t2")
        #expect(try bench.release(ReleaseArguments(agent: "s1/t3")).released.isEmpty)
        #expect(try bench.release(ReleaseArguments(agent: "s1/s1")).released.map(\.udid) == [claim.udid])
    }

    @Test func udidOfAnUnclaimedSimulatorGivesNoNext() throws {
        let (bench, _) = try claimed(name: "ui")
        let result = try bench.release(ReleaseArguments(udid: Pool.udid(9), agent: "s1/main"))
        #expect(result.released.isEmpty && result.held.count == 1 && result.next == nil)
    }

    @Test func badCombinationsAreUsage() throws {
        let bench = B()
        let cases: [(ReleaseArguments, String?)] = [
            (ReleaseArguments(set: "base", claimID: "c-00000001"), "simflock release --claim c-00000001"),
            (ReleaseArguments(udid: "not-a-udid"), "simflock release --help"),
            (ReleaseArguments(name: ""), "simflock release --help"),
            (ReleaseArguments(set: "base", device: Pool.udid(7), shutdown: true), "simflock release base --udid \(Pool.udid(7)) --shutdown"),
            (ReleaseArguments(set: "nope"), nil),
        ]
        for (arguments, next) in cases {
            #expect(throws: Thrown(.usage)) { try catchID { _ = try bench.release(arguments) } }
            do {
                _ = try bench.release(arguments)
            } catch let error as SimflockError {
                if let next { #expect(error.next == next) }
            }
        }
    }

    // MARK: Races

    /// A release while the claim's own claimant boots it again (a resume of a shut-down
    /// simulator): the claimant finds its claim gone when it delivers, starts over, and resets
    /// the now dirty simulator before it hands it out. No claim on a released simulator remains.
    @Test func aReleaseDuringItsClaimantsResumeIsNotUndone() throws {
        let (bench, claim) = try claimed()
        bench.sims.devices.withLock { $0[0].state = .shutdown }
        let dependencies = bench.dependencies
        let released = Mutex<ReleaseResult?>(nil)
        bench.sims.before.withLock {
            $0 = { call, _ in
                guard call == "simctl boot", released.withLock({ $0 }) == nil else { return }
                let result = try? ReleaseCommand.run(
                    dependencies, arguments: ReleaseArguments(agent: "s1/main"), commandLine: "simflock release"
                )
                released.withLock { $0 = result }
            }
        }
        bench.sims.arguments.withLock { $0 = [] }
        let again = try bench.claim(ClaimArguments(agent: "s1/main"))
        #expect(released.withLock { $0 }?.released.map(\.udid) == [claim.udid])
        // No work of its own: the simulator was busy with its claimant's boot.
        #expect(released.withLock { $0 }?.released.map(\.work) == ["none"])
        #expect(again.udid == claim.udid && !again.resumed)
        let calls = bench.sims.arguments.withLock { $0 }.compactMap(\.first)
        #expect(calls.contains("listapps") && calls.last == "ui")
        let state = try bench.state()
        #expect(state.claims.count == 1 && state.simulators.first?.dirty == false && state.simulators.first?.busy == nil)
    }
}

extension JSONValue {
    /// The compact line `Output` prints, without its newline.
    var compactLine: String {
        Output.successLine(self).trimmingCharacters(in: .newlines)
    }
}
