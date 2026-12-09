import Foundation
import SimflockCore
import SimflockTestSupport
import Synchronization
import Testing

/// Tier 1: `claim` end to end in Core, on an in-memory `simctl` and `simslim`: each path of
/// matching, each continuation branch, resume and its lease, the same key in flight, refusals.
@Suite struct ClaimTests {
    typealias B = ClaimBench

    @Test func noSimulatorCreatesOneAndPreparesItWithOneBoot() throws {
        let bench = B()
        let result = try bench.claim()
        #expect(result.name == "simflock base 1" && result.device == "iPhone 18 Pro" && result.runtime == "27.2")
        #expect(!result.resumed && result.agent == nil && result.release == "simflock release --claim c-00000001")
        #expect(result.claimID == "c-00000001")
        #expect(bench.sims.steps == ["simctl create", "simslim on", "simctl bootstatus", "simslim verify"])
        let state = try bench.state()
        let record = try #require(state.simulators.first)
        #expect(record.udid == result.udid && record.slimmed && record.busy == nil && record.lastCheckout == bench.checkout)
        #expect(state.claims.map(\.key) == [bench.key()])
        #expect(state.claims.first?.owner == nil)
        #expect(state.claims.first?.leaseEnd == ClaimTiming.leaseEnd(from: bench.clock.now()))
        #expect(bench.events().compactMap { $0["event"] as? String } == ["create", "slim", "claim"])
        #expect(bench.events().last?["preparesAtOnce"] as? Int == 1)
    }

    @Test func theNameIsRecordedBeforeSimctlCreateRuns() throws {
        let bench = B()
        let seen = Mutex<[SimulatorRecord]>([])
        let store = bench.store
        bench.sims.before.withLock {
            $0 = { call, _ in
                guard call == "simctl create" else { return }
                // The lock is free while create runs; the record is already there, name only.
                seen.withLock { $0 = (try? store.withLock { $0 })?.simulators ?? [] }
            }
        }
        _ = try bench.claim()
        let records = seen.withLock { $0 }
        #expect(records.count == 1)
        #expect(records.first?.name == "simflock base 1" && records.first?.udid == nil)
        #expect(records.first?.busy?.step == .create && records.first?.busy?.prepare == true)
        #expect(records.first?.busy?.claimKey == bench.key() && records.first?.busy?.owner == ProcessRef(Pool.me))
    }

    @Test func warmSlimmedSimulatorIsHandedOutWithoutVerify() throws {
        let device = B.device(1, .booted)
        let bench = B([device])
        try bench.write(State(simulators: [B.record(device)]))
        let result = try bench.claim()
        #expect(result.udid == device.udid && !result.resumed)
        #expect(bench.sims.steps.isEmpty)
        #expect(try bench.state().simulators.first?.lastCheckout == bench.checkout)
    }

    @Test func shutDownSlimmedSimulatorIsBootedThenVerified() throws {
        let device = B.device(1, .shutdown)
        let bench = B([device])
        try bench.write(State(simulators: [B.record(device)]))
        _ = try bench.claim()
        #expect(bench.sims.steps == ["simctl boot", "simctl bootstatus", "simslim verify"])
        #expect(bench.events().contains { $0["event"] as? String == "boot" && $0["result"] as? String == "booted" })
    }

    @Test func neverSlimmedAndShutDownIsSlimmedNeverBootedStock() throws {
        let device = B.device(1, .shutdown, services: .stock)
        let bench = B([device])
        try bench.write(State(simulators: [B.record(device, slimmed: false)]))
        _ = try bench.claim()
        #expect(bench.sims.steps == ["simslim on", "simctl bootstatus", "simslim verify"])
        #expect(try bench.state().simulators.first?.slimmed == true)
        let slim = bench.events().first { $0["event"] as? String == "slim" }
        #expect(slim?["result"] as? String == "done" && slim?["udid"] as? String == device.udid)
        #expect(slim?["name"] != nil && slim?["seconds"] != nil)
    }

    @Test func neverRecordedSlimButBootedSlimIsVerifiedNotSlimmedAgain() throws {
        // A killed `simslim on` booted it slim before its record said so.
        let device = B.device(1, .booted, services: .slim)
        let bench = B([device])
        try bench.write(State(simulators: [B.record(device, slimmed: false)]))
        _ = try bench.claim()
        #expect(bench.sims.steps == ["simctl bootstatus", "simslim verify"])
        #expect(try bench.state().simulators.first?.slimmed == true)
    }

    @Test func neverRecordedSlimAndBootedStockIsSlimmed() throws {
        let device = B.device(1, .booted, services: .stock)
        let bench = B([device])
        try bench.write(State(simulators: [B.record(device, slimmed: false)]))
        _ = try bench.claim()
        #expect(bench.sims.steps == ["simctl bootstatus", "simslim verify", "simslim on", "simctl bootstatus", "simslim verify"])
    }

    @Test func driftIsSlimmedOnceThenVerifiedAgain() throws {
        let device = B.device(1, .shutdown)
        let bench = B([device])
        try bench.write(State(simulators: [B.record(device)]))
        bench.sims.driftOnVerify.withLock { $0 = 1 }
        _ = try bench.claim()
        #expect(bench.sims.steps == [
            "simctl boot", "simctl bootstatus", "simslim verify", "simslim on", "simctl bootstatus", "simslim verify",
        ])
    }

    @Test func driftAfterSimslimOnIsPrepareFailedAndTheMarkIsCleared() throws {
        let device = B.device(1, .shutdown)
        let bench = B([device])
        try bench.write(State(simulators: [B.record(device)]))
        bench.sims.driftOnVerify.withLock { $0 = 2 }
        #expect(throws: Thrown(.prepareFailed)) { try catchID { try bench.claim() } }
        let state = try bench.state()
        #expect(state.simulators.first?.busy == nil && state.claims.isEmpty)
    }

    @Test func aFailedCreateDropsTheNameOnlyRecord() throws {
        let bench = B()
        bench.sims.failing.withLock { $0 = ["simctl create"] }
        #expect(throws: Thrown(.prepareFailed)) { try catchID { try bench.claim() } }
        #expect(try bench.state().simulators.isEmpty)
        #expect(bench.events().last?["reason"] as? String == "never_created")
    }

    @Test func aSimulatorShutDownBeforeVerifyIsBootedOnceMore() throws {
        let device = B.device(1, .shutdown)
        let bench = B([device])
        try bench.write(State(simulators: [B.record(device)]))
        let shutOnce = Mutex(false)
        let sims = bench.sims
        sims.before.withLock {
            $0 = { call, arguments in
                guard call == "simslim verify", !shutOnce.withLock({ $0 }) else { return }
                shutOnce.withLock { $0 = true }
                sims.devices.withLock { list in
                    for index in list.indices where list[index].udid == arguments[1] { list[index].state = .shutdown }
                }
            }
        }
        _ = try bench.claim()
        #expect(bench.sims.steps.suffix(3) == ["simctl boot", "simctl bootstatus", "simslim verify"])
        #expect(bench.sims.steps.filter { $0 == "simctl boot" }.count == 2)
    }

    // MARK: Resume

    @Test func theSameKeyResumesRenewsTheLeaseAndRecordsTheNewOwner() throws {
        let device = B.device(1, .booted)
        var bench = B([device])
        bench.variables = ["CLAUDE_PID": String(Pool.agent.pid), "CLAUDE_CODE_SESSION_ID": "s1"]
        bench.table.add(ProcessEntry(pid: Pool.me.pid, parentPID: Pool.agent.pid, startMicroseconds: Pool.me.startMicroseconds, name: "simflock"))
        let old = ClaimRecord(id: "c-00007f2a", key: bench.key(identity: "s1"), udid: device.udid, owner: nil, leaseEnd: Pool.now.addingTimeInterval(60))
        try bench.write(State(simulators: [B.record(device)], claims: [old]))
        bench.clock.advance(0.0005)  // half a millisecond: the lease is whole milliseconds
        let result = try bench.claim()
        #expect(result.resumed && result.claimID == "c-00007f2a" && result.agent == "s1")
        let claim = try #require(try bench.state().claims.first)
        #expect(Milliseconds.of(claim.leaseEnd) == Milliseconds.of(bench.clock.now()) + 7_200_000)
        #expect(claim.owner == ProcessRef(Pool.agent))
        #expect(bench.sims.steps.isEmpty)
        #expect(bench.events().last?["event"] as? String == "resume")
    }

    @Test func aResumedClaimOnAShutDownSimulatorBootsIt() throws {
        let device = B.device(1, .shutdown)
        let bench = B([device])
        let claim = ClaimRecord(id: "c-00000042", key: bench.key(), udid: device.udid, owner: nil, leaseEnd: Pool.now.addingTimeInterval(60))
        try bench.write(State(simulators: [B.record(device)], claims: [claim]))
        let result = try bench.claim()
        #expect(result.resumed && result.claimID == "c-00000042")
        #expect(bench.sims.steps == ["simctl boot", "simctl bootstatus", "simslim verify"])
        #expect(try bench.state().claims.count == 1)
    }

    @Test func anotherLiveOwnersClaimIsRefusedWithNext() throws {
        let device = B.device(1, .booted)
        var bench = B([device])
        bench.variables = ["CLAUDE_PID": String(Pool.agent.pid), "CLAUDE_CODE_SESSION_ID": "s1"]
        bench.table.add(ProcessEntry(pid: Pool.me.pid, parentPID: Pool.agent.pid, startMicroseconds: Pool.me.startMicroseconds, name: "simflock"))
        let other = ProcessEntry(pid: 5151, parentPID: 1, startMicroseconds: 1_799_000_000_000_000, name: "2.1.317")
        bench.table.add(other)
        let claim = ClaimRecord(id: "c-00000001", key: bench.key(identity: "s1"), udid: device.udid, owner: ProcessRef(other), leaseEnd: Pool.now.addingTimeInterval(60))
        try bench.write(State(simulators: [B.record(device)], claims: [claim]))
        do {
            _ = try bench.claim()
            Issue.record("expected a refusal")
        } catch let error as SimflockError {
            #expect(error.id == .usage && error.next == "simflock claim base --name worker-2")
        }
        #expect(try bench.state().claims == [claim])
        #expect(bench.events().last?["reason"] as? String == "other_owner")
    }

    // MARK: The same key in flight

    @Test func theSameKeyInFlightWaitsThenFailsWithPreparing() throws {
        let bench = B()
        var record = SimulatorRecord(name: "simflock base 1", set: "base", deviceType: Pool.deviceType, runtime: Pool.runtime)
        record.busy = BusyMark(owner: ProcessRef(Pool.agent), claimKey: bench.key(), step: .create, prepare: true, started: Pool.now)
        try bench.write(State(simulators: [record]))
        do {
            _ = try bench.claim()
            Issue.record("expected preparing")
        } catch let error as SimflockError {
            #expect(error.id == .preparing && error.next == "simflock claim")
        }
        let slept = bench.clock.slept.withLock { $0 }
        #expect(slept.count == 30 && slept.allSatisfy { $0 == Timing.standard.claimPoll })
        #expect(!bench.sims.steps.contains("simctl create"))
        #expect(bench.events().last?["event"] as? String == "refusal")
    }

    @Test func theSameKeyInFlightIsReturnedResumedWhenItIsDelivered() throws {
        let device = B.device(1, .booted)
        let bench = B([device])
        var record = B.record(device)
        record.busy = BusyMark(owner: ProcessRef(Pool.agent), claimKey: bench.key(), step: .verify, prepare: false, started: Pool.now)
        try bench.write(State(simulators: [record]))
        let store = bench.store
        let key = bench.key()
        bench.clock.onSleep.withLock {
            $0 = {
                // The other process delivers its claim while this one waits.
                try? store.withLock { state in
                    state.simulators[0].busy = nil
                    state.claims = [ClaimRecord(id: "c-00000abc", key: key, udid: device.udid, owner: nil, leaseEnd: Pool.now.addingTimeInterval(7200))]
                }
            }
        }
        let result = try bench.claim()
        #expect(result.resumed && result.claimID == "c-00000abc" && result.udid == device.udid)
        #expect(bench.clock.slept.withLock { $0 }.count == 1)
        #expect(bench.sims.steps.isEmpty)
    }

    // MARK: Records taken mid-prepare

    @Test func aSimulatorDeletedMidPrepareStartsTheClaimOver() throws {
        let bench = B()
        let sims = bench.sims
        let deleted = Mutex(false)
        sims.before.withLock {
            $0 = { call, arguments in
                guard call == "simslim on", !deleted.withLock({ $0 }) else { return }
                deleted.withLock { $0 = true }
                sims.devices.withLock { $0.removeAll { $0.udid == arguments[1] } }
            }
        }
        let result = try bench.claim()
        #expect(bench.sims.calls("simctl create").count == 2)
        let state = try bench.state()
        #expect(state.simulators.map(\.udid) == [result.udid] && state.claims.count == 1)
    }

    @Test func aRecordDroppedMidPrepareDoesNotCrashTheSecondLock() throws {
        let bench = B()
        let store = bench.store
        let dropped = Mutex(false)
        bench.sims.before.withLock {
            $0 = { call, _ in
                guard call == "simslim verify", !dropped.withLock({ $0 }) else { return }
                dropped.withLock { $0 = true }
                try? store.withLock { $0.simulators = [] }
            }
        }
        let result = try bench.claim()
        // The orphaned simulator is listed with its name, so the new one takes the next name.
        #expect(result.name == "simflock base 2")
        #expect(try bench.state().claims.count == 1)
    }

    @Test func aStaleClaimantNeverOverwritesANewerMark() throws {
        let bench = B()
        let store = bench.store
        let newer = BusyMark(owner: ProcessRef(Pool.agent), claimKey: bench.key(), step: .reset, prepare: false, started: Pool.now)
        let taken = Mutex(false)
        bench.sims.before.withLock {
            $0 = { call, _ in
                guard call == "simslim verify", !taken.withLock({ $0 }) else { return }
                taken.withLock { $0 = true }
                // Another (live) process took the record over while this one verified.
                try? store.withLock { $0.simulators[0].busy = newer }
            }
        }
        #expect(throws: Thrown(.preparing)) { try catchID { try bench.claim() } }
        let state = try bench.state()
        #expect(state.simulators.first?.busy == newer)
        #expect(state.claims.isEmpty)
    }

    // MARK: Inputs

    @Test func refusedInputs() throws {
        let bench = B()
        #expect(throws: Thrown(.usage)) { try catchID { try bench.claim(ClaimArguments(name: "")) } }
        #expect(throws: Thrown(.usage)) { try catchID { try bench.claim(ClaimArguments(agent: "no-slash")) } }
        do {
            _ = try bench.claim(ClaimArguments(set: "base", name: "ui", device: "00000000-0000-4000-8000-000000000001", runtime: "27.2"))
        } catch let error as SimflockError {
            #expect(error.id == .usage && error.next == "simflock claim base --name ui --runtime 27.2")
        }
        #expect(bench.sims.steps.isEmpty)
    }

    // MARK: --app

    static let app = "com.example.app"

    /// A free simulator record with `apps` recorded, in `set`, with another device type when given.
    func appRecord(
        _ device: SimWorld.Device, apps: [String]? = [app], set: String = "base", deviceType: String? = nil,
        dedicated: String? = nil, evicting: Bool? = nil, lastUsed: Double? = nil
    ) -> SimulatorRecord {
        var record = B.record(device, lastUsed: lastUsed.map { Pool.now.addingTimeInterval($0) })
        record.apps = apps
        record.set = set
        record.dedicatedProject = dedicated
        record.evicting = evicting
        if let deviceType { record.deviceType = deviceType }
        return record
    }

    func object(_ result: ClaimResult) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(result.json.compact.utf8)) as? [String: Any])
    }

    @Test func claimAppTakesAShutDownSimulatorThatHasItOverAWarmOneThatDoesNot() throws {
        let warm = B.device(1, .booted)
        var shut = B.device(2, .shutdown)
        shut.userApps = [Self.app]
        let bench = B([warm, shut])
        try bench.write(State(simulators: [appRecord(warm, apps: nil, lastUsed: -1), appRecord(shut, lastUsed: -500)]))
        let result = try bench.claim(ClaimArguments(app: Self.app))
        #expect(result.udid == shut.udid && result.appInstalled == true)
        let json = try object(result)
        #expect(json["appInstalled"] as? Bool == true && json["appElsewhere"] == nil)
        let keys = result.json.compact
        let installed = try #require(keys.range(of: #""appInstalled""#)).lowerBound
        #expect(try #require(keys.range(of: #""otherClaims""#)).lowerBound < installed)
        #expect(installed < (try #require(keys.range(of: #""overBudget""#)).lowerBound))
    }

    @Test func claimAppListsTheSimulatorsElsewhereThatHaveItWhenThisOneDoesNot() throws {
        let free = B.device(1, .booted)
        let widgets = B.device(2, .booted)
        let iphone17 = B.device(3, .shutdown)
        let bench = B([free, widgets, iphone17])
        let held = Pool.claim(2, id: "c-0000beef")
        try bench.write(State(
            simulators: [
                appRecord(free, apps: nil),
                appRecord(widgets, set: "widgets"),
                appRecord(iphone17, deviceType: "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro"),
            ],
            claims: [held]
        ))
        let result = try bench.claim(ClaimArguments(app: Self.app))
        #expect(result.udid == free.udid && result.appInstalled == false)
        #expect(result.appElsewhere.map(\.name) == ["simflock base 2", "simflock base 3"])
        #expect(result.appElsewhere.map(\.set) == ["widgets", "base"])
        #expect(result.appElsewhere.map(\.device) == ["iPhone 18 Pro", "iPhone 17 Pro"])
        #expect(result.appElsewhere.map(\.runtime) == ["27.2", "27.2"])
        #expect(result.appElsewhere.map(\.claimed) == [true, false])
        let elsewhere = try #require(try object(result)["appElsewhere"] as? [[String: Any]])
        #expect(elsewhere.count == 2 && elsewhere[0]["claimed"] as? Bool == true && elsewhere[0]["set"] as? String == "widgets")
        #expect(elsewhere[1]["device"] as? String == "iPhone 17 Pro")
    }

    @Test func claimWithoutAppOrResumedPrintsNeitherAppKey() throws {
        let device = B.device(1, .booted)
        let bench = B([device])
        try bench.write(State(simulators: [appRecord(device, apps: nil)]))
        let plain = try bench.claim()
        #expect(plain.appInstalled == nil && plain.appElsewhere.isEmpty)
        let json = try object(plain)
        #expect(json["appInstalled"] == nil && json["appElsewhere"] == nil)
        // The same key again with --app resumes: the caller has changed the simulator since.
        let again = try bench.claim(ClaimArguments(app: Self.app))
        #expect(again.resumed && again.appInstalled == nil)
        let resumed = try object(again)
        #expect(resumed["appInstalled"] == nil && resumed["appElsewhere"] == nil)
    }

    @Test func eraseTurnsTheAppPreferenceOff() throws {
        let warm = B.device(1, .booted)
        var shut = B.device(2, .shutdown)
        shut.userApps = [Self.app]
        let bench = B([warm, shut])
        try bench.write(State(simulators: [appRecord(warm, apps: nil, lastUsed: -1), appRecord(shut, lastUsed: -500)]))
        let result = try bench.claim(ClaimArguments(erase: true, app: Self.app))
        #expect(result.udid == warm.udid)
    }

    @Test func theClaimEventLogsTheAppAndWhetherItIsInstalledOnlyForANewClaimWithApp() throws {
        let device = B.device(1, .booted)
        let bench = B([device])
        try bench.write(State(simulators: [appRecord(device)]))
        _ = try bench.claim(ClaimArguments(app: Self.app))
        let claimed = try #require(bench.events().last { $0["event"] as? String == "claim" })
        #expect(claimed["app"] as? String == Self.app && claimed["appInstalled"] as? Bool == true)
        _ = try bench.claim(ClaimArguments(app: Self.app))
        let resume = try #require(bench.events().last)
        #expect(resume["event"] as? String == "resume" && resume["app"] == nil && resume["appInstalled"] == nil)
        _ = try bench.release()
        _ = try bench.claim()
        let plain = try #require(bench.events().last)
        #expect(plain["event"] as? String == "claim" && plain["app"] == nil && plain["appInstalled"] == nil)
    }

    @Test func appElsewhereSkipsEvictingAndOtherProjectsDedicatedSimulators() throws {
        let free = B.device(1, .booted)
        let others = (2...5).map { B.device($0, .shutdown) }
        let bench = B([free] + others)
        try bench.write(State(simulators: [
            appRecord(free, apps: nil),
            appRecord(others[0], evicting: true),  // being deleted
            appRecord(others[1], set: "account", dedicated: "another-project"),
            appRecord(others[2], set: "account", dedicated: "checkout"),  // this project's own
            appRecord(others[3], apps: ["com.example.other"]),
        ]))
        let result = try bench.claim(ClaimArguments(app: Self.app))
        #expect(result.udid == free.udid && result.appInstalled == false)
        #expect(result.appElsewhere.map(\.name) == ["simflock base 4"])
        #expect(result.appElsewhere.first?.set == "account")
    }

    // MARK: --app: case and projectApps

    func projectRecord(_ device: SimWorld.Device, apps: [String]?, project: String? = "checkout") -> SimulatorRecord {
        var record = appRecord(device, apps: apps)
        record.lastProject = project
        return record
    }

    @Test func claimAppMatchesTheBundleIDIgnoringCase() throws {
        let warm = B.device(1, .booted)
        var shut = B.device(2, .shutdown)
        shut.userApps = ["com.dmdev.fossilVault"]
        let bench = B([warm, shut])
        try bench.write(State(simulators: [
            appRecord(warm, apps: nil, lastUsed: -1), appRecord(shut, apps: ["com.dmdev.fossilVault"], lastUsed: -500),
        ]))
        let result = try bench.claim(ClaimArguments(app: "com.dmdev.fossilvault"))
        #expect(result.udid == shut.udid && result.appInstalled == true)
        #expect(try object(result)["projectApps"] == nil)
    }

    @Test func appElsewhereMatchesTheBundleIDIgnoringCase() throws {
        let free = B.device(1, .booted)
        let other = B.device(2, .shutdown)
        let bench = B([free, other])
        try bench.write(State(
            simulators: [appRecord(free, apps: nil), appRecord(other, apps: ["com.dmdev.fossilVault"])],
            claims: [Pool.claim(2, id: "c-0000beef")]  // held, so the claim cannot take it
        ))
        let result = try bench.claim(ClaimArguments(app: "COM.DMDEV.FOSSILVAULT"))
        #expect(result.appInstalled == false && result.appElsewhere.map(\.name) == ["simflock base 2"])
        #expect(result.projectApps == nil)
    }

    @Test func aWrongBundleIDPrintsTheProjectsAppsWithoutRunnersSortedAndCapped() throws {
        let free = B.device(1, .booted)
        let others = (2...3).map { B.device($0, .shutdown) }
        let bench = B([free] + others)
        try bench.write(State(simulators: [
            projectRecord(free, apps: nil),
            projectRecord(others[0], apps: ["com.dmdev.fossilVault", "com.dmdev.FossilVaultUITests.xctrunner"]),
            projectRecord(others[1], apps: ["com.dmdev.fossilVault", "com.x.b", "com.x.a"], project: "another"),
        ]))
        let result = try bench.claim(ClaimArguments(app: "com.danmunoz.FossilVault"))
        #expect(result.appInstalled == false && result.appElsewhere.isEmpty)
        #expect(result.projectApps == ["com.dmdev.fossilVault"])
        let json = try object(result)
        #expect(json["projectApps"] as? [String] == ["com.dmdev.fossilVault"])
        let keys = result.json.compact
        let elsewhere = try #require(keys.range(of: #""appElsewhere""#)).lowerBound
        let project = try #require(keys.range(of: #""projectApps""#)).lowerBound
        let budget = try #require(keys.range(of: #""overBudget""#)).lowerBound
        #expect(elsewhere < project && project < budget)
    }

    @Test func projectAppsKeepsAtMostFiveEachOnce() throws {
        let free = B.device(1, .booted)
        let other = B.device(2, .shutdown)
        let bench = B([free, other])
        let many = (1...7).map { "com.x.app\($0)" }
        try bench.write(State(simulators: [projectRecord(free, apps: many), projectRecord(other, apps: many.reversed())]))
        let result = try bench.claim(ClaimArguments(app: Self.app))
        #expect(result.projectApps == Array(many.prefix(5)))
    }

    @Test func aProjectWithNoRecordedAppsPrintsAnEmptyProjectApps() throws {
        let free = B.device(1, .booted)
        let bench = B([free])
        try bench.write(State(simulators: [appRecord(free, apps: nil)]))
        let result = try bench.claim(ClaimArguments(app: Self.app))
        #expect(result.projectApps == [])
        #expect(try object(result)["projectApps"] as? [Any] != nil)
    }

    @Test func claimWithoutAppPrintsNeitherAppElsewhereNorProjectApps() throws {
        let free = B.device(1, .booted)
        let bench = B([free])
        try bench.write(State(simulators: [projectRecord(free, apps: ["com.x.a"])]))
        let result = try bench.claim()
        #expect(result.projectApps == nil)
        let json = try object(result)
        #expect(json["appElsewhere"] == nil && json["projectApps"] == nil)
    }
}
