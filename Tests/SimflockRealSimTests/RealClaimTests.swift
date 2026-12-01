import Foundation
import SimflockCore
import Testing

/// Tier 3: the built `simflock claim` and `release` on real `simctl` and SimSlim, in a temporary
/// `SIMFLOCK_HOME` with a config file of its own. It creates and prepares one real simulator,
/// checks `status` shows it claimed and that the same claim resumes it, releases it (reset,
/// still booted, unclaimed), claims it again warm, releases it with `--shutdown`, then deletes
/// exactly the UDIDs its own state file and output name, on every path.
///
///     SIMFLOCK_REAL_SIMS=1 SIMFLOCK_SIMSLIM=$(which simslim) swift test --filter RealSim
@Suite(.enabled(if: RealSim.enabled, "set SIMFLOCK_REAL_SIMS=1 to run the real-simulator tier"), .serialized)
struct RealClaimTests {
    @Test(.timeLimit(.minutes(5)))
    func claimCreatesAndPreparesOneRealSimulator() throws {
        let environment = SystemEnvironment()
        try #require(environment.value(SimSlim.overrideVariable) != nil, "set SIMFLOCK_SIMSLIM to the SimSlim to test")
        let simctl = Simctl(runner: FoundationProcessRunner(), environment: environment)
        let before = Set(try simctl.listDevices().simulators.map(\.udid))

        let folder = FileManager.default.temporaryDirectory.appending(path: "simflock-real-claim-\(UUID().uuidString)")
        let checkout = folder.appending(path: "checkout", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("{}".utf8).write(to: folder.appending(path: "config.json"))
        var variables = ProcessInfo.processInfo.environment
        for name in ["CLAUDE_PID", "CLAUDE_CODE_SESSION_ID", "CODEX_SESSION_ID", "CODEX_THREAD_ID", Simctl.overrideVariable, Timing.overrideVariable] {
            variables[name] = nil
        }
        variables[Paths.homeVariable] = folder.appending(path: "home").path(percentEncoded: false)
        variables[Paths.configVariable] = folder.appending(path: "config.json").path(percentEncoded: false)

        func simflock(_ arguments: [String]) throws -> ProcessResult {
            try FoundationProcessRunner().run(ProcessRequest(
                executable: RealSim.realSimflockBinary, arguments: arguments, environment: variables, timeout: 240, currentDirectory: checkout
            ))
        }

        // Cleanup is registered before simflock first runs. It touches only simulators this run
        // created: the UDIDs in this run's own state.json, and the one `claim` printed.
        let printed = UDIDBox()
        let stateFile = folder.appending(path: "home/state.json")
        defer {
            var mine = Set(printed.udid.map { [$0] } ?? [])
            if let data = try? Data(contentsOf: stateFile), let state = try? StateCoding.decode(data, file: stateFile) {
                mine.formUnion(state.simulators.compactMap(\.udid))
            }
            for udid in mine where !before.contains(udid) {
                _ = try? simctl.shutdown(udid)
                _ = try? simctl.delete(udid)
            }
        }

        let clock = Stopwatch()
        let first = try simflock(["claim"])
        clock.lap("claim (create, slim, verify)")
        let object = (try? JSONSerialization.jsonObject(with: first.stdout)) as? [String: Any]
        let udid = object?["udid"] as? String
        printed.udid = udid
        #expect(first.status == 0, "\(first.stderrText)")
        let created = try #require(udid)
        #expect(!before.contains(created))
        #expect(object?["resumed"] as? Bool == false)
        #expect(try simctl.listDevices().simulator(udid: created)?.state == .booted)
        print("RealSim claim JSON: \(first.stdoutText.trimmingCharacters(in: .newlines))")

        let status = try simflock(["status"])
        clock.lap("status")
        #expect(status.status == 0, "\(status.stderrText)")
        let report = (try? JSONSerialization.jsonObject(with: status.stdout)) as? [String: Any]
        let rows = report?["simulators"] as? [[String: Any]] ?? []
        #expect(rows.map { $0["udid"] as? String } == [created])
        #expect(rows.first?["state"] as? String == "claimed")
        #expect(rows.first?["slimmed"] as? Bool == true)
        #expect((report?["claims"] as? [[String: Any]])?.count == 1)

        let again = try simflock(["claim"])
        clock.lap("claim again (resume)")
        #expect(again.status == 0, "\(again.stderrText)")
        let resumed = (try? JSONSerialization.jsonObject(with: again.stdout)) as? [String: Any]
        #expect(resumed?["udid"] as? String == created && resumed?["resumed"] as? Bool == true)

        // Release: the reset runs, the simulator stays booted and shows unclaimed (warm).
        let released = try simflock(["release"])
        clock.lap("release (reset, stays warm)")
        #expect(released.status == 0, "\(released.stderrText)")
        print("RealSim release JSON: \(released.stdoutText.trimmingCharacters(in: .newlines))")
        let releasedObject = (try? JSONSerialization.jsonObject(with: released.stdout)) as? [String: Any]
        #expect((releasedObject?["released"] as? [[String: Any]])?.compactMap { $0["udid"] as? String } == [created])
        #expect(try simctl.listDevices().simulator(udid: created)?.state == .booted)
        let afterRelease = try simflock(["status"])
        clock.lap("status after release")
        let afterReport = (try? JSONSerialization.jsonObject(with: afterRelease.stdout)) as? [String: Any]
        let afterRow = (afterReport?["simulators"] as? [[String: Any]])?.first
        #expect(afterRow?["state"] as? String == "warm" && afterRow?["dirty"] as? Bool == false)
        #expect((afterReport?["claims"] as? [[String: Any]])?.isEmpty == true)
        print("RealSim status after release JSON: \(afterRelease.stdoutText.trimmingCharacters(in: .newlines))")

        let warm = try simflock(["claim"])
        let warmSeconds = clock.lap("claim again (warm hand-out)")
        #expect(warm.status == 0, "\(warm.stderrText)")
        let warmObject = (try? JSONSerialization.jsonObject(with: warm.stdout)) as? [String: Any]
        #expect(warmObject?["udid"] as? String == created && warmObject?["resumed"] as? Bool == false)
        #expect(warmSeconds < 10, "a warm hand-out took \(warmSeconds) s")
        print("RealSim warm claim JSON: \(warm.stdoutText.trimmingCharacters(in: .newlines))")

        // Release with --shutdown: the simulator is shut down.
        let down = try simflock(["release", "--shutdown"])
        clock.lap("release --shutdown")
        #expect(down.status == 0, "\(down.stderrText)")
        print("RealSim release --shutdown JSON: \(down.stdoutText.trimmingCharacters(in: .newlines))")
        #expect(try simctl.listDevices().simulator(udid: created)?.state == .shutdown)

        #expect(try simctl.delete(created) == .deleted)
        clock.lap("delete")
        #expect(try simctl.listDevices().simulator(udid: created) == nil)
        print("RealSim claim timings: \(clock.report)")
    }
}

extension RealClaimTests {
    /// Real `claim account` creates and prepares the project's dedicated simulator with
    /// the `account` profile and says it needs a sign-in; `status` shows it dedicated; after a
    /// `release` the next `claim account` gets the same UDID and no sign-in request. simflock
    /// never deletes it: the test deletes exactly the UDIDs in its own state file at the end.
    @Test(.timeLimit(.minutes(5)))
    func claimAccountCreatesTheProjectsDedicatedSimulator() throws {
        let environment = SystemEnvironment()
        try #require(environment.value(SimSlim.overrideVariable) != nil, "set SIMFLOCK_SIMSLIM to the SimSlim to test")
        let simctl = Simctl(runner: FoundationProcessRunner(), environment: environment)
        let listedBefore = try simctl.listDevices().simulators
        let before = Set(listedBefore.map(\.udid))
        // A simulator of this name made by hand would be refused (never adopted): stop early.
        try #require(!listedBefore.contains { $0.name == "simflock sample-app account" })

        let folder = FileManager.default.temporaryDirectory.appending(path: "simflock-real-dedicated-\(UUID().uuidString)")
        let checkout = folder.appending(path: "sample-app", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("{}".utf8).write(to: folder.appending(path: "config.json"))
        var variables = ProcessInfo.processInfo.environment
        for name in ["CLAUDE_PID", "CLAUDE_CODE_SESSION_ID", "CODEX_SESSION_ID", "CODEX_THREAD_ID", Simctl.overrideVariable, Timing.overrideVariable] {
            variables[name] = nil
        }
        variables[Paths.homeVariable] = folder.appending(path: "home").path(percentEncoded: false)
        variables[Paths.configVariable] = folder.appending(path: "config.json").path(percentEncoded: false)

        func simflock(_ arguments: [String]) throws -> ProcessResult {
            try FoundationProcessRunner().run(ProcessRequest(
                executable: RealSim.realSimflockBinary, arguments: arguments, environment: variables, timeout: 240, currentDirectory: checkout
            ))
        }
        func object(_ result: ProcessResult) -> [String: Any]? {
            (try? JSONSerialization.jsonObject(with: result.stdout)) as? [String: Any]
        }

        // Cleanup is registered before simflock first runs: the UDIDs in this run's own
        // state.json and the one `claim` printed, never one listed before the run.
        let printed = UDIDBox()
        let stateFile = folder.appending(path: "home/state.json")
        defer {
            var mine = Set(printed.udid.map { [$0] } ?? [])
            if let data = try? Data(contentsOf: stateFile), let state = try? StateCoding.decode(data, file: stateFile) {
                mine.formUnion(state.simulators.compactMap(\.udid))
            }
            for udid in mine where !before.contains(udid) {
                _ = try? simctl.shutdown(udid)
                _ = try? simctl.delete(udid)
            }
        }

        let clock = Stopwatch()
        let first = try simflock(["claim", "account"])
        clock.lap("claim account (create, slim, verify)")
        let created = object(first)
        printed.udid = created?["udid"] as? String
        #expect(first.status == 0, "\(first.stderrText)")
        let udid = try #require(printed.udid)
        #expect(!before.contains(udid))
        #expect(created?["name"] as? String == "simflock sample-app account" && created?["set"] as? String == "account")
        #expect(created?["needsSignIn"] as? Bool == true && created?["resumed"] as? Bool == false)
        #expect(created?["project"] as? String == "sample-app")
        #expect(try simctl.listDevices().simulator(udid: udid)?.state == .booted)
        print("RealSim dedicated claim JSON: \(first.stdoutText.trimmingCharacters(in: .newlines))")

        let status = try simflock(["status"])
        clock.lap("status")
        let report = object(status)
        let row = (report?["simulators"] as? [[String: Any]])?.first
        #expect(row?["udid"] as? String == udid && row?["dedicated"] as? String == "sample-app" && row?["slimmed"] as? Bool == true)
        let pool = report?["pool"] as? [String: Any]
        #expect(pool?["dedicated"] as? Int == 1 && pool?["size"] as? Int == 0)
        print("RealSim dedicated status JSON: \(status.stdoutText.trimmingCharacters(in: .newlines))")

        let released = try simflock(["release", "account"])
        clock.lap("release account (reset, stays warm)")
        #expect(released.status == 0, "\(released.stderrText)")
        print("RealSim dedicated release JSON: \(released.stdoutText.trimmingCharacters(in: .newlines))")

        let again = try simflock(["claim", "account"])
        clock.lap("claim account again (warm, same simulator)")
        #expect(again.status == 0, "\(again.stderrText)")
        #expect(object(again)?["udid"] as? String == udid && object(again)?["needsSignIn"] as? Bool == false)
        print("RealSim dedicated claim again JSON: \(again.stdoutText.trimmingCharacters(in: .newlines))")

        let down = try simflock(["release", "account", "--shutdown"])
        clock.lap("release account --shutdown")
        #expect(down.status == 0, "\(down.stderrText)")
        // simflock never deleted it: it is still listed, shut down.
        #expect(try simctl.listDevices().simulator(udid: udid)?.state == .shutdown)
        #expect(try simctl.delete(udid) == .deleted)
        clock.lap("delete (by the test)")
        print("RealSim dedicated timings: \(clock.report)")
    }
}

/// The UDID `claim` printed, for the cleanup registered before it ran.
final class UDIDBox: @unchecked Sendable {
    var udid: String?
}

extension RealSim {
    /// The built `simflock`, next to the test bundle: only for tier 3, which runs it against
    /// this Mac's real simulators (tiers 1 and 2 start it through `SimflockLauncher`).
    static var realSimflockBinary: URL {
        precondition(enabled, "the real simflock binary runs only with SIMFLOCK_REAL_SIMS=1")
        if let bundle = Bundle.allBundles.first(where: { $0.bundlePath.hasSuffix(".xctest") }) {
            let candidate = bundle.bundleURL.deletingLastPathComponent().appending(path: "simflock")
            if FileManager.default.isExecutableFile(atPath: candidate.path(percentEncoded: false)) { return candidate }
        }
        let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return root.appending(path: ".build/debug/simflock")
    }
}
