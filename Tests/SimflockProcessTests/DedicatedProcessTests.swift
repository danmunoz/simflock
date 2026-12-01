import Foundation
import SimflockCore
import SimflockTestSupport
import Testing

/// Tier 2: dedicated simulators (`account`) with the built `simflock` in several processes on the
/// fake backend. Every test ends with `expectSoundPool`, which also checks that there is at most
/// one record per project and set, that none is `evicting`, and that simflock never deleted one
/// (`dedicatedErrors`).
@Suite struct DedicatedProcessTests {
    typealias W = CommandWorld

    static func timing(_ values: [String: Double]) -> [String: String] { LimitsProcessTests.timing(values) }

    static func error(_ result: ProcessResult) -> [String: Any] { LimitsProcessTests.error(result.stderrText) }

    /// A folder holding a checkout of the project `sample-app` (a manifest names it), outside git.
    static func checkout(_ scratch: ScratchFolder, _ relative: String, project: String = "sample-app") -> URL {
        scratch.folder(relative)
        _ = scratch.write("\(relative)/.simflock.json", #"{"name": "\#(project)"}"#)
        return scratch.url(relative)
    }

    static func udid(_ result: ProcessResult) throws -> String {
        try #require(try W.object(result)["udid"] as? String)
    }

    // MARK: Sharing and eviction

    /// A full pool never evicts it: it is not counted in `maxSimulators`, and eviction takes a
    /// pool simulator, never the dedicated one, even as the least recently used.
    @Test func aFullPoolNeverEvictsIt() throws {
        let world = try W(config: #"{"memoryBudgetGB": 64, "maxSimulators": 1}"#)
        let dedicated = try Self.udid(try world.run(["claim", "account"]))
        #expect(try world.run(["release", "account"]).status == 0)
        let baseResult = try world.run(["claim", "base"])
        #expect(try W.object(baseResult)["project"] == nil)
        let base = try Self.udid(baseResult)
        #expect(try world.run(["release", "base"]).status == 0)
        // At the cap with `base 1` free: an `intelligence` claim evicts it, not the dedicated one.
        let intelligence = try world.run(["claim", "intelligence"])
        #expect(intelligence.status == 0, "\(intelligence.stderrText)")
        #expect(world.calls("delete").map { $0.dropFirst().first } == [base])
        // At the cap with nothing free: `pool_busy`, and still no eviction of the dedicated one.
        let busy = try world.run(["claim", "widgets"], extra: Self.timing(["claimWait": 0.5, "claimPoll": 0.1]))
        #expect(busy.status == 10 && Self.error(busy)["error"] as? String == "pool_busy")
        let again = try world.run(["claim", "account"])
        #expect(try Self.udid(again) == dedicated)
        #expect(try W.object(again)["needsSignIn"] as? Bool == false)
        #expect(world.calls("create").count == 3 && world.calls("delete").count == 1)
        try world.expectSoundPool()
    }

    /// Two checkouts of one project share it, one after the other: the main worktree and a
    /// linked one (real git), and a clone whose manifest names the project.
    @Test func twoCheckoutsOfOneProjectShareItOneAfterTheOther() throws {
        let world = try W()
        let git = ScratchGit()
        try git.repository("sample-app")
        try git.run(["worktree", "add", "-q", "-b", "feature", "../sample-app-feature"], in: "sample-app")
        try git.run(["clone", "-q", "sample-app", "elsewhere"])
        _ = git.scratch.write("elsewhere/.simflock.json", #"{"name": "sample-app"}"#)

        let first = try world.run(["claim", "account"], in: git.scratch.url("sample-app"))
        let object = try W.object(first)
        #expect(object["name"] as? String == "simflock sample-app account" && object["needsSignIn"] as? Bool == true)
        #expect(object["project"] as? String == "sample-app")
        let udid = try Self.udid(first)
        #expect(try world.run(["release", "account"], in: git.scratch.url("sample-app")).status == 0)

        for folder in ["sample-app-feature", "elsewhere"] {
            let next = try world.run(["claim", "account"], in: git.scratch.url(folder))
            #expect(next.status == 0, "\(next.stderrText)")
            #expect(try Self.udid(next) == udid, "\(folder)")
            #expect(try W.object(next)["needsSignIn"] as? Bool == false && W.object(next)["resumed"] as? Bool == false)
            #expect(try world.run(["release", "account"], in: git.scratch.url(folder)).status == 0)
        }
        #expect(world.calls("create").count == 1)

        let status = try W.object(try world.run(["status"]))
        let row = (status["simulators"] as? [[String: Any]])?.first
        #expect(row?["dedicated"] as? String == "sample-app" && row?["set"] as? String == "account")
        let pool = status["pool"] as? [String: Any]
        #expect(pool?["dedicated"] as? Int == 1 && pool?["size"] as? Int == 0)
        try world.expectSoundPool()
    }

    /// The `<proj>/.bare` layout: its worktrees are the project named after the folder holding it.
    @Test func theBareLayoutsWorktreesShareIt() throws {
        let world = try W()
        let git = ScratchGit()
        try git.repository("origin")
        try git.run(["clone", "-q", "--bare", "origin", "proj/.bare"])
        _ = git.scratch.write("proj/.git", "gitdir: ./.bare\n")
        try git.run(["worktree", "add", "-q", "main", "main"], in: "proj")
        try git.run(["worktree", "add", "-q", "-b", "feature", "feature"], in: "proj")
        let first = try world.run(["claim", "account"], in: git.scratch.url("proj/main"))
        #expect(try W.object(first)["name"] as? String == "simflock proj account")
        #expect(try world.run(["release", "account"], in: git.scratch.url("proj/main")).status == 0)
        let second = try world.run(["claim", "account"], in: git.scratch.url("proj/feature"))
        #expect(try Self.udid(second) == Self.udid(first))
        try world.expectSoundPool()
    }

    /// Two unrelated repositories whose folders have the same name are one project (they share it)
    /// unless one sets `name` in its manifest.
    @Test func twoProjectsWithOneFolderNameShareItUnlessOneIsNamed() throws {
        let world = try W()
        let scratch = ScratchFolder(prefix: "simflock-projects")
        let a = URL(filePath: scratch.folder("a/app"))
        let b = URL(filePath: scratch.folder("b/app"))
        let first = try world.run(["claim", "account"], in: a)
        #expect(try world.run(["release", "account"], in: a).status == 0)
        #expect(try W.object(first)["project"] as? String == "app")
        let shared = try world.run(["claim", "account"], in: b)
        #expect(try W.object(shared)["project"] as? String == "app")
        #expect(try Self.udid(shared) == Self.udid(first))
        #expect(try world.run(["release", "account"], in: b).status == 0)
        _ = scratch.write("b/app/.simflock.json", #"{"name": "app-b"}"#)
        let named = try world.run(["claim", "account"], in: b)
        #expect(try W.object(named)["name"] as? String == "simflock app-b account")
        #expect(try Self.udid(named) != Self.udid(first))
        try world.expectSoundPool()
    }

    /// Its runtime removed (an Xcode update): `dedicated_runtime_missing`, never a silent second
    /// one. Once it is deleted by hand, the next claim creates it on the new runtime, needing a
    /// sign-in.
    @Test func itsRuntimeRemovedGivesDedicatedRuntimeMissing() throws {
        let world = try W()
        let udid = try Self.udid(try world.run(["claim", "account"]))
        #expect(try world.run(["release", "account", "--shutdown"]).status == 0)
        try Self.replaceRuntime(world, W.runtime, with: "iOS-28-0", version: "28.0")
        let start = world.callCount

        let missing = try world.run(["claim", "account"])
        #expect(missing.status == 12, "\(missing.stderrText)")
        let error = Self.error(missing)
        #expect(error["error"] as? String == "dedicated_runtime_missing" && error["action"] as? String == "tell_owner")
        #expect(error["udid"] as? String == udid && error["runtime"] as? String == W.runtime)
        #expect(error["runtimeMissing"] as? Bool == true && error["next"] == nil)
        #expect((error["message"] as? String)?.contains("xcrun simctl delete \(udid)") == true)
        let steps = world.backend.log("calls.jsonl").dropFirst(start).compactMap { $0["step"] as? String }
        #expect(steps.allSatisfy { $0.hasPrefix("list") }, "\(steps)")
        let status = try W.object(try world.run(["status"]))
        let older = (status["olderRuntime"] as? [[String: Any]])?.first
        #expect(older?["udid"] as? String == udid && older?["runtimeMissing"] as? Bool == true)

        // Deleted by hand: the next claim makes a new one on the newest runtime.
        try world.backend.runSimctl(["delete", udid])
        let fresh = try world.run(["claim", "account"])
        let object = try W.object(fresh)
        #expect(object["udid"] as? String != udid && object["needsSignIn"] as? Bool == true && object["runtime"] as? String == "28.0")
        try world.expectSoundPool(.init(firstCall: start))
    }

    /// Each refused flag, for `claim` and `release`, before anything is locked or created.
    @Test func eachRefusedFlag() throws {
        let world = try W()
        let cases: [([String], Int32, String, String?)] = [
            (["claim", "account", "--erase"], 12, "erase_dedicated", nil),
            (["claim", "account", "--device", "iPhone 17"], 64, "usage", "simflock claim account"),
            (["claim", "account", "--name", "ui", "--runtime", "27.2"], 64, "usage", "simflock claim account --name ui"),
            (["release", "account", "--device", "iPhone 17"], 64, "usage", "simflock release account"),
            (["release", "account", "--runtime", "27.2", "--shutdown"], 64, "usage", "simflock release account --shutdown"),
        ]
        for (arguments, status, id, next) in cases {
            let result = try world.run(arguments)
            let error = Self.error(result)
            #expect(result.status == status && error["error"] as? String == id, "\(arguments): \(result.stderrText)")
            #expect(error["next"] as? String == next, "\(arguments)")
            #expect(result.stdout.isEmpty)
        }
        #expect(world.backend.log("calls.jsonl").isEmpty)
        #expect(!FileManager.default.fileExists(atPath: world.stateFile.path(percentEncoded: false)))
    }

    // MARK: A second caller

    @Test func aSecondCheckoutWaitsThenGetsPoolBusyWithHolders() throws {
        let world = try W()
        let scratch = ScratchFolder(prefix: "simflock-checkouts")
        let a = Self.checkout(scratch, "a")
        let b = Self.checkout(scratch, "b")
        let first = try world.run(["claim", "account"], in: a)
        #expect(first.status == 0, "\(first.stderrText)")
        let claimID = try #require(try world.readState().claims.first?.id)
        let second = try world.run(["claim", "account"], extra: Self.timing(["claimWait": 1, "claimPoll": 0.1]), in: b)
        #expect(second.status == 10)
        let error = Self.error(second)
        #expect(error["error"] as? String == "pool_busy" && error["next"] as? String == "simflock claim account")
        let holders = error["holders"] as? [[String: Any]]
        #expect(holders?.map { $0["claimId"] as? String } == [claimID])
        #expect(holders?.first?["checkout"] as? String == a.path(percentEncoded: false))
        #expect((error["message"] as? String)?.contains("simflock sample-app account") == true)
        // The same caller again resumes its own claim at once.
        let resumed = try world.run(["claim", "account"], in: a)
        #expect(try W.object(resumed)["resumed"] as? Bool == true)
        #expect(world.calls("create").count == 1)
        try world.expectSoundPool()
    }

    @Test func aReleaseDuringTheWaitHandsItOverAfterItsReset() throws {
        let world = try W()
        let scratch = ScratchFolder(prefix: "simflock-checkouts")
        let a = Self.checkout(scratch, "a")
        let b = Self.checkout(scratch, "b")
        let udid = try Self.udid(try world.run(["claim", "account"], in: a))
        try world.install(udid, apps: ["com.example.app"], running: ["com.example.app"])
        let listings = { world.backend.log("calls.jsonl").filter { $0["step"] as? String == "list-devices" }.count }
        let before = listings()
        let waiter = try world.start(["claim", "account"], extra: Self.timing(["claimWait": 20, "claimPoll": 0.1]), in: b)
        // The waiter has found it claimed and polls: two passes, each listing both sets.
        #expect(W.waitUntil(timeout: 10) { listings() >= before + 4 })
        #expect(try world.run(["release", "account"], in: a).status == 0)
        #expect(waiter.waitForExit(timeout: 30))
        #expect(waiter.process.terminationStatus == 0, "\(waiter.stderrText)")
        let object = try #require(try JSONSerialization.jsonObject(with: Data(waiter.stdoutText.utf8)) as? [String: Any])
        #expect(object["udid"] as? String == udid && object["needsSignIn"] as? Bool == false)
        #expect((try world.device(udid)["running"] as? [String])?.isEmpty == true)
        #expect((try world.device(udid)["userApps"] as? [String]) == ["com.example.app"])
        try world.expectSoundPool()
    }

    @Test func aHolderThatDiedIsDroppedAndTheWaiterGetsIt() throws {
        let world = try W()
        let scratch = ScratchFolder(prefix: "simflock-checkouts")
        let a = Self.checkout(scratch, "a")
        let b = Self.checkout(scratch, "b")
        let udid = try Self.udid(try world.run(["claim", "account"], in: a))
        var state = try world.readState()
        state.claims[0].owner = W.goneOwner
        try world.writeState(state)
        let second = try world.run(["claim", "account"], in: b)
        #expect(second.status == 0, "\(second.stderrText)")
        #expect(try Self.udid(second) == udid)
        #expect(world.events().contains { $0["event"] as? String == "drop" && $0["reason"] as? String == "owner_gone" })
        try world.expectSoundPool()
    }

    // MARK: Never made twice

    /// Four checkouts of one project claim it at once: one simulator is created and one
    /// `create` runs; every claim ends with that simulator or a truthful `pool_busy` (the wait
    /// is long past the prepare, so a waiter sees it claimed, never mid-create).
    @Test func fourCheckoutsAtOnceMakeOneSimulator() throws {
        let world = try W()
        try world.backend.control(delay: ["on": 0.6])
        let scratch = ScratchFolder(prefix: "simflock-checkouts")
        let extra = Self.timing(["claimWait": 4, "claimPoll": 0.1])
        let claims = try (1...4).map { try world.start(["claim", "account"], extra: extra, in: Self.checkout(scratch, "c\($0)")) }
        let (claimed, retried, other) = LimitsProcessTests.outcomes(claims)
        #expect(other.isEmpty, "\(other)")
        #expect(claimed.count + retried.count == 4 && !claimed.isEmpty)
        #expect(Set(claimed.compactMap { $0["udid"] as? String }).count == 1)
        #expect(claimed.filter { $0["needsSignIn"] as? Bool == true }.count == 1)
        #expect(retried.allSatisfy { $0["error"] as? String == "pool_busy" && $0["holders"] != nil })
        #expect(world.calls("create").count == 1)
        #expect(try world.readState().simulators.count == 1)
        try world.expectSoundPool()
    }

    struct Kill: CustomTestStringConvertible, Sendable {
        var step: String
        var delay: [String: Double] = [:]
        var delayAfter: [String: Double] = [:]
        var testDescription: String { "\(step) \(delay.isEmpty ? "after" : "before")" }
    }

    /// A claim killed at each prepare step is continued by the next claim of the project, from
    /// another checkout: no second simulator, and that claim is the one told to sign in.
    @Test(arguments: [
        Kill(step: "create", delay: ["create": 1.5]),
        Kill(step: "create", delayAfter: ["create": 1.5]),
        Kill(step: "on", delay: ["on": 1.5]),
        Kill(step: "on", delayAfter: ["on": 1.5]),
        Kill(step: "verify", delay: ["verify": 1.5]),
    ])
    func aClaimKilledAtEachPrepareStepIsContinuedByTheProject(_ kill: Kill) throws {
        let world = try W()
        let scratch = ScratchFolder(prefix: "simflock-checkouts")
        let a = Self.checkout(scratch, "a")
        let b = Self.checkout(scratch, "b")
        try world.backend.control(delay: kill.delay, delayAfter: kill.delayAfter)
        let first = try world.start(["claim", "account"], in: a)
        #expect(world.waitForDelay(kill.step), "the claim never reached \(kill.step): \(first.stderrText)")
        first.kill()
        try world.backend.control()
        let next = try world.run(["claim", "account"], extra: Self.timing(["claimWait": 15, "claimPoll": 0.1]), in: b)
        #expect(next.status == 0, "\(next.stderrText)")
        let object = try W.object(next)
        #expect(object["name"] as? String == "simflock sample-app account" && object["needsSignIn"] as? Bool == true)
        #expect(world.calls("create").count == 1)
        #expect(try world.readState().simulators.count == 1)
        try world.expectSoundPool()
    }

    // MARK: Never lost

    @Test func itsSimulatorDeletedByHandIsMadeAgainNeedingASignIn() throws {
        let world = try W()
        let udid = try Self.udid(try world.run(["claim", "account"]))
        try world.backend.runSimctl(["delete", udid])
        // Its claim is dropped with it; the same claim again gets a new one, which needs a sign-in.
        let again = try world.run(["claim", "account"])
        let object = try W.object(again)
        #expect(object["udid"] as? String != udid && object["needsSignIn"] as? Bool == true && object["resumed"] as? Bool == false)
        #expect(world.events().contains { $0["event"] as? String == "drop" && $0["reason"] as? String == "simulator_gone" })
        try world.expectSoundPool()
    }

    /// A warm one is shut down for room, never deleted; booting it again needs room under the
    /// ceiling too (here the 5 GB budget, on a 5 GB Mac).
    @Test func aWarmOneIsShutDownForRoomNeverDeleted() throws {
        let world = try W(config: #"{"memoryBudgetGB": 5}"#, ramGB: 5)
        let udid = try Self.udid(try world.run(["claim", "account"]))
        #expect(try world.run(["release", "account"]).status == 0)
        let base = try world.run(["claim", "base"])
        #expect(base.status == 0, "\(base.stderrText)")
        #expect(try world.simulatorState(udid) == "Shutdown")
        let full = try world.run(["claim", "account"], extra: Self.timing(["claimWait": 0.5, "claimPoll": 0.1]))
        #expect(full.status == 10 && Self.error(full)["error"] as? String == "budget_full")
        #expect(world.calls("delete").isEmpty)
        try world.expectSoundPool()
    }

    /// Its reset failing is `prepare_failed` naming it; no second one is made, and the next
    /// claim resets it.
    @Test func aFailedResetIsPrepareFailedAndNeverASecondOne() throws {
        let world = try W()
        let udid = try Self.udid(try world.run(["claim", "account"]))
        #expect(try world.run(["release", "account", "--shutdown"]).status == 0)
        try world.backend.control(fail: ["status_bar": "error"])
        let failed = try world.run(["claim", "account"])
        #expect(failed.status == 12)
        #expect(Self.error(failed)["error"] as? String == "prepare_failed")
        #expect((Self.error(failed)["message"] as? String)?.contains(udid) == true)
        #expect(try world.readState().simulators.first?.dirty == true)
        try world.backend.control()
        #expect(try Self.udid(try world.run(["claim", "account"])) == udid)
        #expect(world.calls("create").count == 1)
        try world.expectSoundPool()
    }

    /// Replaces `identifier` in the fake's runtimes with a new runtime of the same devices.
    static func replaceRuntime(_ world: W, _ identifier: String, with suffix: String, version: String) throws {
        let file = world.backend.home.appending(path: "runtimes.json")
        var object = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        var runtimes = try #require(object["runtimes"] as? [[String: Any]])
        let index = try #require(runtimes.firstIndex { $0["identifier"] as? String == identifier })
        runtimes[index]["identifier"] = "com.apple.CoreSimulator.SimRuntime.\(suffix)"
        runtimes[index]["version"] = version
        runtimes[index]["name"] = "iOS \(version)"
        object["runtimes"] = runtimes
        try JSONSerialization.data(withJSONObject: object).write(to: file)
    }
}

/// Scratch repositories built with the real `git`, with no user or system config.
struct ScratchGit {
    let scratch = ScratchFolder(prefix: "simflock-git")

    func run(_ arguments: [String], in relative: String = "") throws {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/git")
        process.arguments = ["-c", "protocol.file.allow=always", "-c", "init.defaultBranch=main"] + arguments
        process.currentDirectoryURL = URL(filePath: scratch.path(relative), directoryHint: .isDirectory)
        process.environment = [
            "PATH": "/usr/bin:/bin", "HOME": scratch.path, "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.invalid",
            "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.invalid",
        ]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0, "git \(arguments.joined(separator: " ")) in \(relative)")
    }

    /// A repository with one commit.
    func repository(_ relative: String) throws {
        scratch.folder(relative)
        try run(["init", "-q"], in: relative)
        try run(["commit", "-q", "--allow-empty", "-m", "init"], in: relative)
    }
}
