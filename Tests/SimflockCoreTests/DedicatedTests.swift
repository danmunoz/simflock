import Foundation
@testable import SimflockCore
import SimflockTestSupport
import Synchronization
import Testing

/// Tier 1: dedicated simulators (`account`) end to end in Core, on the in-memory backend
/// one per project and set, matched on those two only,
/// never evicted, deleted or made twice, `needsSignIn`, `dedicated_runtime_missing`, the refused
/// flags, and the second caller's wait. The bench's checkout is a folder
/// named `checkout` outside git, so its project is `checkout`.
@Suite struct DedicatedTests {
    typealias B = ClaimBench

    static let name = "simflock checkout account"
    static let account = ClaimArguments(set: "account")

    static func device(
        _ number: Int, _ state: SimulatorState, name: String = Self.name, runtime: String = Pool.runtime,
        deviceType: String = Pool.deviceType
    ) -> SimWorld.Device {
        SimWorld.Device(udid: Pool.udid(number), name: name, state: state, services: .slim, deviceType: deviceType, runtime: runtime)
    }

    static func record(_ device: SimWorld.Device, project: String = "checkout", dirty: Bool = false, lastUsed: Double = -60) -> SimulatorRecord {
        SimulatorRecord(
            udid: device.udid, name: device.name, set: "account", deviceType: device.deviceType, runtime: device.runtime,
            dedicatedProject: project, lastUsed: Pool.now.addingTimeInterval(lastUsed), slimmed: true, dirty: dirty
        )
    }

    /// A claim on `device` under another checkout's key, owned by `owner`.
    static func otherClaim(on device: SimWorld.Device, id: String = "c-000000aa", owner: ProcessRef? = ProcessRef(Pool.agent)) -> ClaimRecord {
        ClaimRecord(
            id: id, key: ClaimKey(checkout: "/Users/tester/Repos/sample-app-2", set: "account", identity: "s2/main"),
            udid: device.udid, owner: owner, leaseEnd: Pool.now.addingTimeInterval(3600)
        )
    }

    static func config(_ bench: B, _ text: String) throws {
        try Data(text.utf8).write(to: URL(filePath: bench.scratch.path("config.json")))
    }

    static func manifest(_ folder: String, _ text: String) throws {
        try Data(text.utf8).write(to: URL(filePath: folder).appending(path: ".simflock.json"))
    }

    static func thrown(_ body: () throws -> Void) -> SimflockError? {
        do { try body() } catch let error as SimflockError { return error } catch { return nil }
        return nil
    }

    static func extra(_ error: SimflockError?, _ key: String) -> JSONValue? {
        error?.extras.first { $0.0 == key }?.1
    }

    // MARK: One per project and set

    @Test func theFirstClaimCreatesItWithNeedsSignInAndTheNextKeepsIt() throws {
        let bench = B()
        let first = try bench.claim(Self.account)
        #expect(first.name == Self.name && first.set == "account" && first.needsSignIn && !first.resumed)
        #expect(first.release == "simflock release --claim \(first.claimID)")
        #expect(bench.sims.steps == ["simctl create", "simslim on", "simctl bootstatus", "simslim verify"])
        var state = try bench.state()
        let record = try #require(state.simulators.first)
        #expect(record.dedicatedProject == "checkout" && record.set == "account" && record.needsSignIn == nil)
        #expect(state.claims.first?.needsSignIn == true && state.claims.first?.key.deviceType == nil)
        #expect(bench.events().contains { $0["event"] as? String == "claim" && $0["needsSignIn"] as? Bool == true })
        #expect(ClaimResultJSON.fields(first).contains(#""needsSignIn":true"#))
        #expect(first.project == "checkout")
        #expect(ClaimResultJSON.fields(first).contains(#""set":"account","project":"checkout","device":"iPhone 18 Pro""#))

        // The same claim again: still the claim that must sign in.
        let resumed = try bench.claim(Self.account)
        #expect(resumed.resumed && resumed.needsSignIn && resumed.udid == first.udid)

        _ = try bench.release(ReleaseArguments(set: "account"))
        let next = try bench.claim(ClaimArguments(set: "account", name: "ui"))
        #expect(next.udid == first.udid && !next.needsSignIn && !next.resumed)
        #expect(next.release == "simflock release --claim \(next.claimID)")
        #expect(bench.sims.calls("simctl create").count == 1 && bench.sims.calls("simctl delete").isEmpty)
        state = try bench.state()
        #expect(state.simulators.count == 1 && state.claims.first?.needsSignIn == nil)
    }

    @Test func theProjectComesFromTheManifestName() throws {
        let bench = B()
        try Self.manifest(bench.checkout, #"{"name": "sample-app"}"#)
        let result = try bench.claim(Self.account)
        #expect(result.name == "simflock sample-app account")
        #expect(try bench.state().simulators.first?.dedicatedProject == "sample-app")
    }

    /// Two unrelated repositories whose folders have the same
    /// name are one project and share it, unless one sets `name` in its manifest.
    @Test func twoCheckoutsWithOneFolderNameShareItUnlessAManifestNamesOne() throws {
        var bench = B()
        bench.scratch.folder("a/app")
        bench.scratch.folder("b/app")
        bench.scratch.folder("c/app")
        bench.directory = bench.scratch.path("a/app")
        let first = try bench.claim(Self.account)
        #expect(first.name == "simflock app account" && first.project == "app")
        _ = try bench.release(ReleaseArguments(set: "account"))
        bench.directory = bench.scratch.path("b/app")
        let second = try bench.claim(Self.account)
        #expect(second.udid == first.udid && !second.needsSignIn && second.project == "app")
        bench.directory = bench.scratch.path("c/app")
        try Self.manifest(bench.scratch.path("c/app"), #"{"name": "app-c"}"#)
        let third = try bench.claim(Self.account)
        #expect(third.udid != first.udid && third.name == "simflock app-c account" && third.needsSignIn)
        #expect(bench.sims.calls("simctl create").count == 2)
    }

    // MARK: Refused flags

    @Test func refusedFlagsFailBeforeAnythingIsLockedOrCreated() throws {
        let bench = B()
        let erase = Self.thrown { _ = try bench.claim(ClaimArguments(set: "account", erase: true)) }
        #expect(erase?.id == .eraseDedicated && erase?.action == .tellOwner && erase?.next == nil)
        #expect(erase?.message.contains("xcrun simctl delete") == true)
        let both = Self.thrown { _ = try bench.claim(ClaimArguments(set: "account", device: "iPhone 17", erase: true)) }
        #expect(both?.id == .eraseDedicated)
        let device = Self.thrown { _ = try bench.claim(ClaimArguments(set: "account", device: "iPhone 17")) }
        #expect(device?.id == .usage && device?.next == "simflock claim account")
        let runtime = Self.thrown { _ = try bench.claim(ClaimArguments(set: "account", name: "ui", runtime: "27.2")) }
        #expect(runtime?.id == .usage && runtime?.next == "simflock claim account --name ui")
        #expect(runtime?.message.hasPrefix("--runtime is refused on account") == true)
        let deviceAndRuntime = Self.thrown { _ = try bench.claim(ClaimArguments(set: "account", device: "iPhone 17", runtime: "27.2")) }
        #expect(deviceAndRuntime?.message.hasPrefix("--device and --runtime are refused on account") == true)
        let release = Self.thrown { _ = try bench.release(ReleaseArguments(set: "account", device: "iPhone 17")) }
        #expect(release?.id == .usage && release?.next == "simflock release account")
        let releaseShutdown = Self.thrown { _ = try bench.release(ReleaseArguments(set: "account", runtime: "27.2", shutdown: true)) }
        #expect(releaseShutdown?.id == .usage && releaseShutdown?.next == "simflock release account --shutdown")
        // Not one call, not even a listing; no state file written.
        #expect(bench.sims.log.withLock { $0 }.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: bench.scratch.path("home/state.json")))
    }

    @Test func theManifestsDefaultSetIsRefusedTheSame() throws {
        let bench = B()
        try Self.manifest(bench.checkout, #"{"default": "account"}"#)
        let claim = Self.thrown { _ = try bench.claim(ClaimArguments(device: "iPhone 17")) }
        #expect(claim?.id == .usage && claim?.next == "simflock claim")
        let release = Self.thrown { _ = try bench.release(ReleaseArguments(name: "ui", runtime: "27.2")) }
        #expect(release?.id == .usage && release?.next == "simflock release --name ui")
        // A pool set named on the command line still takes them.
        _ = try bench.claim(ClaimArguments(set: "base", device: "iPhone 17"))
        #expect(bench.sims.calls("simctl create").count == 1)
    }

    // MARK: A second caller

    @Test func anotherKeysClaimIsWaitedForThenPoolBusyWithHolders() throws {
        let device = Self.device(1, .booted)
        let bench = B([device])
        try bench.write(State(simulators: [Self.record(device)], claims: [Self.otherClaim(on: device)]))
        let error = Self.thrown { _ = try bench.claim(Self.account) }
        #expect(error?.id == .poolBusy && error?.action == .retry && error?.next == "simflock claim")
        #expect(error?.message.contains("is claimed by c-000000aa") == true)
        guard case let .array(holders)? = Self.extra(error, "holders") else { Issue.record("no holders"); return }
        #expect(holders.count == 1 && holders.first?.compact.contains(#""claimId":"c-000000aa""#) == true)
        #expect(Self.extra(error, "udid") == .string(device.udid))
        #expect(bench.clock.slept.withLock { $0 }.reduce(0, +) >= 30)
        #expect(bench.sims.steps.isEmpty)
        #expect(bench.events().last?["reason"] as? String == "pool_busy")
    }

    @Test func aReleaseDuringTheWaitHandsItOverAfterItsReset() throws {
        let device = Self.device(1, .booted)
        let bench = B([device])
        var record = Self.record(device, dirty: true)
        let released = Self.otherClaim(on: device).key
        record.busy = BusyMark(owner: ProcessRef(Pool.agent), step: .reset, prepare: false, started: Pool.now, releasedKey: released)
        try bench.write(State(simulators: [record]))
        let store = bench.store
        bench.clock.onSleep.withLock {
            $0 = {
                // The release's reset ends: the mark and `dirty` are cleared.
                try? store.withLock { state in
                    state.simulators[0].busy = nil
                    state.simulators[0].dirty = false
                }
            }
        }
        let result = try bench.claim(Self.account)
        #expect(result.udid == device.udid && !result.needsSignIn)
        #expect(bench.sims.steps.isEmpty)
        #expect(bench.clock.slept.withLock { $0 }.count == 1)
    }

    @Test func aDeadHoldersClaimIsDroppedAndTheWaiterGetsItReset() throws {
        var device = Self.device(1, .booted)
        device.userApps = ["com.example.app"]
        device.running = ["com.example.app"]
        let bench = B([device])
        let gone = ProcessRef(pid: 31_337, startMicroseconds: 1)
        try bench.write(State(simulators: [Self.record(device)], claims: [Self.otherClaim(on: device, owner: gone)]))
        let result = try bench.claim(Self.account)
        #expect(result.udid == device.udid)
        #expect(bench.sims.device(device.udid)?.running.isEmpty == true)
        #expect(bench.sims.device(device.udid)?.userApps == ["com.example.app"])
        #expect(bench.sims.calls("simctl create").isEmpty)
        #expect(bench.events().contains { $0["event"] as? String == "drop" && $0["reason"] as? String == "owner_gone" })
    }

    // MARK: Never made twice

    @Test func aLiveCreateOfAnotherKeyIsWaitedForNeverDoubled() throws {
        let bench = B()
        var record = SimulatorRecord(
            name: Self.name, set: "account", deviceType: Pool.deviceType, runtime: Pool.runtime, dedicatedProject: "checkout",
            slimmed: false, needsSignIn: true
        )
        record.busy = BusyMark(owner: ProcessRef(Pool.agent), claimKey: Self.otherClaim(on: Self.device(1, .shutdown)).key,
                               step: .create, prepare: true, started: Pool.now)
        try bench.write(State(simulators: [record]))
        let error = Self.thrown { _ = try bench.claim(Self.account) }
        #expect(error?.id == .poolBusy && error?.message.contains("is being created by another claim") == true)
        #expect(bench.sims.steps.isEmpty)
        #expect(try bench.state().simulators.count == 1)
    }

    @Test func aReservationOfItsNameBlocksCreation() throws {
        let bench = B()
        let record = SimulatorRecord(
            name: Self.name, set: "account", deviceType: Pool.deviceType, runtime: Pool.runtime, dedicatedProject: "checkout",
            slimmed: false, reservedUntil: Pool.now.addingTimeInterval(3000), needsSignIn: true
        )
        try bench.write(State(simulators: [record]))
        let error = Self.thrown { _ = try bench.claim(Self.account) }
        #expect(error?.id == .poolBusy && error?.action == .retry && error?.message.contains("is reserved until") == true)
        #expect(error?.message.contains("`simctl create` of it may still land") == true)
        #expect(Self.extra(error, "reservedUntil") == .string(Milliseconds.format(Pool.now.addingTimeInterval(3000))))
        #expect(Self.extra(error, "name") == .string(Self.name) && Self.extra(error, "udid") == .null)
        #expect(bench.sims.steps.isEmpty)
        #expect(try bench.state().simulators == [record])
    }

    @Test func aStraySimulatorWithItsNameIsNeitherAdoptedNorDoubled() throws {
        let stray = Self.device(7, .shutdown)
        let bench = B([stray])
        let error = Self.thrown { _ = try bench.claim(Self.account) }
        #expect(error?.id == .prepareFailed && error?.message.contains(stray.udid) == true)
        #expect(error?.message.contains("may be this project's signed-in account simulator whose record was lost") == true)
        #expect(error?.message.contains("loses any sign-in") == true)
        #expect(Self.extra(error, "udid") == .string(stray.udid) && Self.extra(error, "name") == .string(Self.name))
        #expect(bench.sims.steps.isEmpty)
        #expect(try bench.state().simulators.isEmpty)
    }

    @Test func aClaimRacingTheCreateOfAnotherKeyWaitsForItNeverDoublesIt() throws {
        let bench = B()
        bench.scratch.folder("checkout-2")
        try Self.manifest(bench.checkout, #"{"name": "sample-app"}"#)
        try Self.manifest(bench.scratch.path("checkout-2"), #"{"name": "sample-app"}"#)
        let other = { () -> B in
            var other = bench
            other.directory = bench.scratch.path("checkout-2")
            return other
        }()
        let racer = Mutex<Result<ClaimResult, Error>?>(nil)
        let once = Mutex(false)
        bench.sims.before.withLock {
            $0 = { call, _ in
                guard call == "simslim on", !once.withLock({ let was = $0; $0 = true; return was }) else { return }
                // While the first claim prepares it, another checkout of the project claims it:
                // it waits (the claim wait polls on the bench's clock), finding it being made.
                racer.withLock { $0 = Result { try other.claim(Self.account) } }
            }
        }
        let first = try bench.claim(Self.account)
        #expect(first.needsSignIn)
        let error = racer.withLock { $0 }.flatMap { result -> SimflockError? in
            if case let .failure(error) = result { return error as? SimflockError }
            return nil
        }
        #expect(error?.id == .poolBusy && error?.message.contains("is being prepared for another claim (step slim") == true)
        #expect(bench.sims.calls("simctl create").count == 1)
    }

    /// The name-only record is gone when `simctl create` returns, and the project has a
    /// dedicated record again: the simulator just created is deleted (a `delete` event, reason
    /// `duplicate`), never left unrecorded beside it, and the claim starts over onto the record.
    @Test func aSimulatorCreatedBesideARecordThatCameBackIsDeleted() throws {
        let other = Self.device(5, .booted)
        let bench = B()
        let store = bench.store
        let sims = bench.sims
        bench.sims.before.withLock {
            $0 = { call, _ in
                guard call == "simctl create" else { return }
                // Meanwhile the name-only record went, and the project's record is back (as if
                // the owner restored the state file).
                sims.devices.withLock { $0.append(other) }
                try? store.withLock { state in
                    state.simulators.removeAll { $0.udid == nil }
                    state.simulators.append(Self.record(other))
                }
            }
        }
        let result = try bench.claim(Self.account)
        #expect(result.udid == other.udid)
        let deleted = bench.sims.calls("simctl delete")
        #expect(deleted.count == 1 && deleted.first != "simctl delete \(other.udid)")
        #expect(bench.sims.devices.withLock { $0 }.map(\.udid) == [other.udid])
        let event = bench.events().first { $0["event"] as? String == "delete" }
        #expect(event?["reason"] as? String == "duplicate" && event?["result"] as? String == "deleted")
        #expect(try bench.state().simulators.map(\.udid) == [other.udid])
    }

    // MARK: Never lost

    @Test func atTheCapItIsNotCountedAndNeverEvicted() throws {
        let old = Self.device(1, .shutdown)
        let pool = SimWorld.Device(udid: Pool.udid(2), name: "simflock intelligence 1", state: .shutdown, services: .slim)
        let bench = B([old, pool])
        try Self.config(bench, #"{"maxSimulators": 1}"#)
        var intelligence = Self.record(pool, lastUsed: -30)
        intelligence.set = "intelligence"
        intelligence.dedicatedProject = nil
        // The dedicated one is the least recently used; the cap of 1 is full with `intelligence`.
        try bench.write(State(simulators: [Self.record(old, lastUsed: -9000), intelligence]))
        let result = try bench.claim()
        #expect(result.name == "simflock base 1")
        #expect(bench.sims.calls("simctl delete") == ["simctl delete \(pool.udid)"])
        #expect(try bench.state().simulators.contains { $0.udid == old.udid && $0.dedicatedProject == "checkout" })
        // The pool is at its cap with a claimed simulator: the dedicated one is still claimed.
        let dedicated = try bench.claim(Self.account)
        #expect(dedicated.udid == old.udid)
        #expect(bench.sims.calls("simctl delete").count == 1)
    }

    @Test func aFullPoolStillCreatesItWithoutEvicting() throws {
        let claimed = SimWorld.Device(udid: Pool.udid(2), name: "simflock base 1", state: .booted, services: .slim)
        let bench = B([claimed])
        try Self.config(bench, #"{"maxSimulators": 1}"#)
        try bench.write(State(simulators: [B.record(claimed)], claims: [ClaimLimitsTests.claim(on: claimed)]))
        let result = try bench.claim(Self.account)
        #expect(result.needsSignIn)
        #expect(bench.sims.calls("simctl delete").isEmpty)
        #expect(PoolLimits.counted(in: try bench.state()) == 1)
    }

    @Test func creatingItTakesAPrepareSlot() throws {
        let bench = B()
        try bench.write(State(simulators: [ClaimLimitsTests.preparing(1), ClaimLimitsTests.preparing(2)]))
        let error = Self.thrown { _ = try bench.claim(Self.account) }
        #expect(error?.id == .poolBusy && Self.extra(error, "preparing") != nil)
        #expect(bench.sims.steps.isEmpty)
        #expect(try bench.state().simulators.count == 2)
    }

    @Test func theFirstSimulatorAlwaysFitsTheBudget() throws {
        let bench = B()
        try Self.config(bench, #"{"memoryBudgetGB": 1}"#)
        #expect(try bench.claim(Self.account).needsSignIn)
    }

    @Test func aFailedResetIsPrepareFailedNamingItAndNeverASecondOne() throws {
        let device = Self.device(1, .booted)
        let bench = B([device])
        try bench.write(State(simulators: [Self.record(device, dirty: true)]))
        bench.sims.failing.withLock { $0 = ["simctl status_bar"] }
        let error = Self.thrown { _ = try bench.claim(Self.account) }
        #expect(error?.id == .prepareFailed && error?.message.contains(Self.name) == true)
        #expect(error?.message.contains("never replaces it") == true)
        #expect(bench.sims.calls("simctl create").isEmpty && bench.sims.calls("simctl delete").isEmpty)
        let record = try #require(try bench.state().simulators.first)
        #expect(record.dirty && record.busy == nil && record.udid == device.udid)
        // The next claim resets it again.
        bench.sims.failing.withLock { $0 = [] }
        #expect(try bench.claim(Self.account).udid == device.udid)
        #expect(try bench.state().simulators.first?.dirty == false)
    }

    @Test func driftIsSlimmedAgainKeepingItsApps() throws {
        var device = Self.device(1, .shutdown)
        device.userApps = ["com.example.app"]
        let bench = B([device])
        try bench.write(State(simulators: [Self.record(device)]))
        bench.sims.driftOnVerify.withLock { $0 = 1 }
        let result = try bench.claim(Self.account)
        #expect(result.udid == device.udid)
        #expect(bench.sims.steps == [
            "simctl boot", "simctl bootstatus", "simslim verify", "simslim on", "simctl bootstatus", "simslim verify",
        ])
        #expect(bench.sims.device(device.udid)?.userApps == ["com.example.app"])
    }

    @Test func itsSimulatorDeletedByHandIsCreatedAgainWithNeedsSignIn() throws {
        let vanished = Self.device(1, .booted)
        let bench = B()
        try bench.write(State(simulators: [Self.record(vanished)], claims: [Self.otherClaim(on: vanished)]))
        let result = try bench.claim(Self.account)
        #expect(result.udid != vanished.udid && result.name == Self.name && result.needsSignIn)
        #expect(bench.events().contains { $0["event"] as? String == "drop" && $0["reason"] as? String == "simulator_gone" })
        #expect(try bench.state().simulators.count == 1)
    }

    @Test func aWarmOneIsShutDownForRoomNeverDeleted() throws {
        let warm = Self.device(1, .booted)
        var bench = B([warm])
        // A 4 GB Mac: the ceiling is the 5 GB budget.
        bench.physicalMemoryBytes = 4 << 30
        try Self.config(bench, #"{"memoryBudgetGB": 5}"#)
        try bench.write(State(simulators: [Self.record(warm)]))
        let result = try bench.claim()
        #expect(result.name == "simflock base 1")
        #expect(bench.sims.device(warm.udid)?.state == .shutdown)
        #expect(bench.sims.calls("simctl delete").isEmpty)
        #expect(try bench.state().simulators.contains { $0.udid == warm.udid })
        // Booting it again needs room the claimed base simulator holds: over the ceiling, `budget_full`.
        let error = Self.thrown { _ = try bench.claim(Self.account) }
        #expect(error?.id == .budgetFull)
        guard case let .array(holders)? = Self.extra(error, "holders") else { Issue.record("no holders"); return }
        #expect(holders.count == 1)
    }

    // MARK: Runtime missing

    @Test func itsRuntimeRemovedIsDedicatedRuntimeMissing() throws {
        let gone = "com.apple.CoreSimulator.SimRuntime.iOS-26-0"
        let device = Self.device(1, .shutdown, runtime: gone)
        let bench = B([device])
        try bench.write(State(simulators: [Self.record(device)]))
        let error = Self.thrown { _ = try bench.claim(Self.account) }
        #expect(error?.id == .dedicatedRuntimeMissing && error?.action == .tellOwner && error?.exitCode == 12)
        #expect(error?.message.contains("xcrun simctl delete \(device.udid)") == true)
        #expect(error?.message.contains("its runtime iOS-26-0") == true)
        #expect(Self.extra(error, "udid") == .string(device.udid) && Self.extra(error, "runtime") == .string(gone))
        #expect(Self.extra(error, "runtimeMissing") == .bool(true) && Self.extra(error, "deviceTypeMissing") == .bool(false))
        #expect(Self.extra(error, "project") == .string("checkout"))
        #expect(bench.sims.steps.isEmpty)
        #expect(bench.events().last?["reason"] as? String == "dedicated_runtime_missing")
        #expect(try bench.state().simulators.map(\.udid) == [device.udid])

        // A manifest that pins the removed runtime still reaches it (not `manifest_invalid`).
        try Self.manifest(bench.checkout, #"{"runtime": "26.0"}"#)
        #expect(Self.thrown { _ = try bench.claim(Self.account) }?.id == .dedicatedRuntimeMissing)
        // The claim's own resume, needing a boot, too.
        let claim = ClaimRecord(id: "c-00000001", key: ClaimKey(checkout: bench.checkout, set: "account"), udid: device.udid,
                                owner: nil, leaseEnd: Pool.now.addingTimeInterval(3600))
        try bench.store.withLock { $0.claims = [claim] }
        #expect(Self.thrown { _ = try bench.claim(Self.account) }?.id == .dedicatedRuntimeMissing)
        #expect(bench.sims.steps.isEmpty)
    }

    @Test func itsDeviceTypeRemovedIsDedicatedRuntimeMissingToo() throws {
        let device = Self.device(1, .shutdown, deviceType: "com.apple.CoreSimulator.SimDeviceType.iPhone-Gone")
        let bench = B([device])
        try bench.write(State(simulators: [Self.record(device)]))
        let error = Self.thrown { _ = try bench.claim(Self.account) }
        #expect(error?.id == .dedicatedRuntimeMissing)
        #expect(Self.extra(error, "deviceTypeMissing") == .bool(true) && Self.extra(error, "runtimeMissing") == .bool(false))
        #expect(error?.message.contains("its device type iPhone-Gone is no longer installed") == true)
    }

    @Test func withNoneYetAnUnresolvableManifestRuntimeIsManifestInvalid() throws {
        let bench = B()
        try Self.manifest(bench.checkout, #"{"runtime": "26.0"}"#)
        #expect(Self.thrown { _ = try bench.claim(Self.account) }?.id == .manifestInvalid)
        #expect(bench.sims.steps.isEmpty)
        #expect(try bench.state().simulators.isEmpty)
    }

    @Test func missingIsReadFromTheCatalogAndTheListing() {
        let catalog = DeviceCatalog(
            deviceTypes: [DeviceType(identifier: Pool.deviceType, name: "iPhone 18 Pro", productFamily: "iPhone", modelIdentifier: "iPhone19,2")],
            runtimes: [Runtime(identifier: Pool.runtime, name: "iOS 27.2", version: "27.2", platform: "iOS", isAvailable: true,
                               supportedDeviceTypes: [Pool.deviceType])]
        )
        let record = Self.record(Self.device(1, .shutdown))
        #expect(Dedicated.missing(record, listed: nil, catalog: catalog) == nil)
        var listed = Pool.listed(1, .shutdown)
        listed.isAvailable = false
        listed.availabilityError = "runtime profile not found"
        #expect(Dedicated.missing(record, listed: listed, catalog: catalog)
            == Dedicated.Missing(runtime: true, deviceType: false, listed: "runtime profile not found"))
        var old = record
        old.runtime = "com.apple.CoreSimulator.SimRuntime.iOS-26-0"
        #expect(Dedicated.missing(old, listed: nil, catalog: catalog)?.runtime == true)
    }
}

/// The claim JSON as printed, for field checks.
enum ClaimResultJSON {
    static func fields(_ result: ClaimResult) -> String { result.json.compact }
}
