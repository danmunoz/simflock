import Foundation
import SimflockCore
import SimflockTestSupport
import Synchronization
import Testing

/// Tier 1: a `claim` resets a `dirty` simulator before it hands it out, and `--erase` erases
/// once, when the claim is made.
@Suite struct ClaimResetEraseTests {
    typealias B = ClaimBench

    static let resetSteps = ["simctl listapps", "simctl spawn", "simctl terminate", "simctl status_bar", "simctl location", "simctl ui", "simctl ui", "simctl ui"]

    func dirty(_ state: SimulatorState) throws -> B {
        var device = B.device(1, state)
        device.userApps = ["com.example.App"]
        device.running = state == .booted ? ["com.example.App"] : []
        let bench = B([device])
        var record = B.record(device)
        record.dirty = true
        try bench.write(State(simulators: [record]))
        return bench
    }

    @Test func aWarmDirtySimulatorIsResetWithNoVerify() throws {
        let bench = try dirty(.booted)
        let result = try bench.claim()
        #expect(result.udid == Pool.udid(1) && !result.resumed)
        #expect(bench.sims.steps == Self.resetSteps)
        let record = try #require(try bench.state().simulators.first)
        #expect(!record.dirty && record.busy == nil)
        let kinds = bench.events().compactMap { $0["event"] as? String }
        #expect(kinds == ["reset", "claim"])
        #expect(bench.events().last?["path"] as? String == "reset")
        #expect(bench.events().first?["reason"] as? String == "claim")
        // The reset records the apps it found, and the claim this project.
        #expect(record.apps == ["com.example.App"])
        #expect(record.lastProject == "checkout")
    }

    @Test func aShutDownDirtySimulatorIsBootedVerifiedThenReset() throws {
        let bench = try dirty(.shutdown)
        _ = try bench.claim()
        // Nothing runs after a boot, so no `terminate`.
        #expect(bench.sims.steps == ["simctl boot", "simctl bootstatus", "simslim verify", "simctl listapps", "simctl spawn",
                                     "simctl status_bar", "simctl location", "simctl ui", "simctl ui", "simctl ui"])
        #expect(try bench.state().simulators.first?.dirty == false)
        #expect(bench.events().last?["path"] as? String == "boot")
    }

    /// A dirty simulator whose reset fails stays dirty, and this `claim` moves on: affinity would
    /// pick it first every time, so it is skipped for the rest of the claim, which creates or
    /// takes another simulator.
    @Test func aFailedResetMovesTheClaimOnToAnotherSimulator() throws {
        let bench = try dirty(.booted)
        bench.sims.failing.withLock { $0 = ["simctl ui \(Pool.udid(1))"] }
        let result = try bench.claim()
        #expect(result.udid != Pool.udid(1) && result.name == "simflock base 2")
        let state = try bench.state()
        let failed = try #require(state.simulators.first { $0.udid == Pool.udid(1) })
        #expect(failed.dirty && failed.busy == nil)
        #expect(state.claims.map(\.udid) == [result.udid])
        let resets = bench.events().filter { $0["event"] as? String == "reset" }
        #expect(resets.map { $0["result"] as? String } == ["failed"] && resets.first?["udid"] as? String == Pool.udid(1))
    }

    @Test func aSecondFailedResetIsPrepareFailedNamingBothAndErase() throws {
        var devices = [B.device(1, .booted), B.device(2, .booted)]
        for index in devices.indices { devices[index].userApps = ["com.example.App"] }
        let bench = B(devices)
        try bench.write(State(simulators: devices.map { device in
            var record = B.record(device, lastCheckout: bench.checkout)
            record.dirty = true
            return record
        }))
        bench.sims.failing.withLock { $0 = ["simctl location"] }
        do {
            _ = try bench.claim(ClaimArguments(name: "ui"))
            Issue.record("expected prepare_failed")
        } catch let error as SimflockError {
            #expect(error.id == .prepareFailed)
            #expect(error.message.contains("simflock base 1") && error.message.contains("simflock base 2"))
            #expect(error.message.contains("simflock claim base --name ui --erase"))
        }
        let state = try bench.state()
        #expect(state.claims.isEmpty && state.simulators.allSatisfy { $0.dirty && $0.busy == nil })
    }

    /// A same-key claim waiting on its own killed reset names the call that may still run.
    @Test func waitingOnADeadResetMarkNamesTheResetCall() throws {
        var bench = try dirty(.booted)
        bench.timing.graceOverride = 3600
        var state = try bench.state()
        state.simulators[0].busy = BusyMark(
            owner: ProcessRef(pid: 999_999, startMicroseconds: 1), claimKey: bench.key(), step: .reset, prepare: false,
            started: bench.clock.now()
        )
        try bench.write(state)
        do {
            _ = try bench.claim()
            Issue.record("expected preparing")
        } catch let error as SimflockError {
            #expect(error.id == .preparing)
            #expect(error.message.contains("reset call") && !error.message.contains("simslim on"))
        }
    }

    @Test func aResumedClaimIsNeverReset() throws {
        let bench = try dirty(.booted)
        _ = try bench.claim()
        let before = bench.sims.steps.count
        let again = try bench.claim()
        #expect(again.resumed && bench.sims.steps.count == before)
    }

    /// The claim's reset restamps its mark before each call, so reconcile's orphan grace
    /// counts from the last call.
    @Test func eachResetCallRestampsTheMark() throws {
        let bench = try dirty(.booted)
        let store = bench.store
        let clock = bench.clock
        let stamps = MutexBox<[Date]>([])
        bench.sims.before.withLock {
            $0 = { call, _ in
                guard ["simctl terminate", "simctl ui"].contains(call) else { return }
                stamps.update { $0.append((try? store.withLock { $0 })?.simulators.first?.busy?.started ?? .distantPast) }
                clock.advance(1)
            }
        }
        _ = try bench.claim()
        let seen = stamps.value
        #expect(seen.count == 4 && seen == seen.sorted() && Set(seen).count == 4)
    }

    /// A release's reset records the installed apps; the next `claim --app` takes the simulator
    /// that has the app over a warmer-used one without it, and a bad bundle ID is `usage`.
    @Test func releaseRecordsAppsAndClaimAppPrefersTheSimulatorThatHasIt() throws {
        var withApp = B.device(1, .booted)
        withApp.userApps = ["com.example.brand-b"]
        var other = B.device(2, .booted)
        other.userApps = ["com.example.brand-a"]
        let bench = B([withApp, other])
        var hasApp = B.record(withApp, lastUsed: Pool.now.addingTimeInterval(-500))
        hasApp.apps = ["com.example.brand-b"]
        try bench.write(State(simulators: [hasApp, B.record(other, lastCheckout: bench.checkout, lastUsed: Pool.now)]))
        // Without --app, this checkout's simulator comes first.
        #expect(try bench.claim().udid == other.udid)
        _ = try bench.release()
        #expect(try bench.state().simulators.first { $0.udid == other.udid }?.apps == ["com.example.brand-a"])
        // With --app, the one that has it, although the other is this checkout's.
        let result = try bench.claim(ClaimArguments(app: "com.example.brand-b"))
        #expect(result.udid == withApp.udid)
        #expect(result.release == "simflock release --claim \(result.claimID)")
        #expect(throws: SimflockError.self) { try bench.claim(ClaimArguments(name: "w2", app: "/tmp/App.app")) }
    }

    @Test func eraseOnAnExistingSimulatorShutsDownErasesBootsAndVerifies() throws {
        let bench = try dirty(.booted)
        let result = try bench.claim(ClaimArguments(erase: true))
        #expect(!result.resumed)
        #expect(bench.sims.steps == ["simctl shutdown", "simctl erase", "simctl boot", "simctl bootstatus", "simslim verify"])
        #expect(bench.sims.device(Pool.udid(1))?.userApps == [])
        let state = try bench.state()
        #expect(state.claims.first?.erase == true)
        #expect(state.simulators.first?.dirty == false)
        #expect(state.simulators.first?.apps == nil)
        #expect(bench.events().compactMap { $0["event"] as? String } == ["erase", "boot", "claim"])
        #expect(bench.events().last?["path"] as? String == "erase")
    }

    @Test func theSameEraseClaimAgainDoesNotEraseAgain() throws {
        let bench = try dirty(.shutdown)
        _ = try bench.claim(ClaimArguments(erase: true))
        let erases = bench.sims.calls("simctl erase").count
        let again = try bench.claim(ClaimArguments(erase: true))
        #expect(again.resumed && bench.sims.calls("simctl erase").count == erases && erases == 1)
        // A resume without --erase is a resume too.
        #expect(try bench.claim().resumed)
    }

    @Test func eraseOnAClaimMadeWithoutItIsUsageNamingTheRelease() throws {
        let bench = try dirty(.booted)
        let made = try bench.claim(ClaimArguments(name: "ui"))
        do {
            _ = try bench.claim(ClaimArguments(name: "ui", erase: true))
            Issue.record("expected usage")
        } catch let error as SimflockError {
            #expect(error.id == .usage)
            #expect(error.next == "simflock release --claim \(made.claimID)")
            #expect(error.next == made.release)
            #expect(error.message.contains("simflock claim base --name ui --erase"))
        }
        #expect(bench.sims.calls("simctl erase").isEmpty)
        #expect(bench.events().last?["reason"] as? String == "erase_on_existing")
    }

    @Test func aNewSimulatorIsNotErasedButTheClaimRecordsErase() throws {
        let bench = B()
        _ = try bench.claim(ClaimArguments(erase: true))
        #expect(bench.sims.calls("simctl erase").isEmpty && bench.sims.calls("simctl shutdown").isEmpty)
        #expect(try bench.state().claims.first?.erase == true)
    }

    @Test func eraseOfASimulatorNeverSlimmedSlimsItAfterwardsAndNeverBootsItStock() throws {
        let device = B.device(1, .booted, services: .stock)
        let bench = B([device])
        try bench.write(State(simulators: [B.record(device, slimmed: false)]))
        _ = try bench.claim(ClaimArguments(erase: true))
        #expect(bench.sims.steps == ["simctl shutdown", "simctl erase", "simslim on", "simctl bootstatus", "simslim verify"])
    }

    @Test func aFailedEraseIsPrepareFailedAndTheSameClaimErasesAgain() throws {
        let bench = try dirty(.booted)
        bench.sims.failing.withLock { $0 = ["simctl erase"] }
        #expect(throws: Thrown(.prepareFailed)) { try catchID { _ = try bench.claim(ClaimArguments(erase: true)) } }
        #expect(try bench.state().claims.isEmpty)
        bench.sims.failing.withLock { $0 = [] }
        _ = try bench.claim(ClaimArguments(erase: true))
        #expect(bench.sims.calls("simctl erase").count == 2)
        #expect(try bench.state().claims.first?.erase == true)
    }
}

/// A value shared with a `@Sendable` closure in a test.
final class MutexBox<Value: Sendable>: Sendable {
    private let storage: Mutex<Value>
    init(_ value: Value) { storage = Mutex(value) }
    var value: Value { storage.withLock { $0 } }
    func update(_ body: (inout Value) -> Void) { storage.withLock { body(&$0) } }
}
