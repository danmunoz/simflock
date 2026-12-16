import Foundation
import SimflockCore
import SimflockTestSupport
import Testing

/// Tier 2: `simflock status`, the built binary, against the fake simulator backend.
@Suite struct StatusProcessTests {
    typealias W = CommandWorld

    @Test func emptyStatePrintsOneJSONObject() throws {
        let world = try W()
        let result = try world.run(["status"])
        #expect(result.status == 0, "\(result.stderrText)")
        #expect(result.stderr.isEmpty)
        let object = try W.object(result)
        #expect((object["simulators"] as? [Any])?.isEmpty == true)
        #expect((object["claims"] as? [Any])?.isEmpty == true)
        // The test's own config file, not the real one.
        #expect((object["memory"] as? [String: Any])?["budgetGB"] as? Double == 64)
    }

    @Test func fakeSimulatorsPrintOneJSONObject() throws {
        let world = try W()
        let pool = try world.createSimulator("simflock base 1", booted: true)
        let owned = try world.createSimulator("iPhone 18 Pro", booted: true)  // not made by simflock
        try world.writeState(State(
            simulators: [W.record(udid: pool, name: "simflock base 1")],
            claims: [ClaimRecord(
                id: "c-00000001", key: ClaimKey(checkout: "/tmp/app", set: "base"), udid: pool, owner: W.liveOwner,
                leaseEnd: W.now(3600)
            )]
        ))
        let result = try world.run(["status"])
        #expect(result.status == 0, "\(result.stderrText)")
        let object = try W.object(result)
        let simulators = try #require(object["simulators"] as? [[String: Any]])
        #expect(simulators.map { $0["state"] as? String } == ["claimed"])
        #expect(simulators.first?["device"] as? String == "iPhone 18 Pro")
        let claims = try #require(object["claims"] as? [[String: Any]])
        #expect(claims.map { $0["id"] as? String } == ["c-00000001"])
        #expect((claims.first?["leaseMinutes"] as? Int).map { $0 >= 59 } == true)
        let memory = try #require(object["memory"] as? [String: Any])
        #expect(memory["poolGB"] as? Double == 3.8)
        #expect(memory["otherGB"] as? Double == 10)
        #expect((memory["others"] as? [[String: Any]])?.map { $0["udid"] as? String } == [owned])
        #expect((object["pool"] as? [String: Any])?["size"] as? Int == 1)
    }

    @Test func humanPrintsATable() throws {
        let world = try W()
        let udid = try world.createSimulator("simflock base 1", booted: false)
        try world.writeState(State(simulators: [W.record(udid: udid, name: "simflock base 1")]))
        let result = try world.run(["status", "--human"])
        #expect(result.status == 0, "\(result.stderrText)")
        #expect(result.stderr.isEmpty)
        let lines = result.stdoutText.split(separator: "\n", omittingEmptySubsequences: false)
        #expect(lines.first?.hasPrefix("SIMULATOR") == true)
        #expect(lines.contains { $0.hasPrefix("simflock base 1") && $0.contains("shutdown") && $0.contains(udid) })
        #expect(result.stdoutText.contains(" Memory   0.0 of 64.0 GB budget"))
        #expect(!result.stdoutText.hasPrefix("{"))
    }

    @Test func expiredWarmSimulatorIsShutDownAndStaysDown() throws {
        let world = try W()
        let udid = try world.createSimulator("simflock base 1", booted: true)
        try world.writeState(State(simulators: [W.record(udid: udid, name: "simflock base 1", warmSince: W.now(-1200))]))

        let first = try world.run(["status"])
        #expect(first.status == 0, "\(first.stderrText)")
        #expect(try world.simulatorState(udid) == "Shutdown")
        let second = try world.run(["status"])
        #expect(second.status == 0)
        #expect(try world.simulatorState(udid) == "Shutdown")
        #expect(world.shutdownCalls() == [udid])
        let record = try #require(try world.readState().simulators.first)
        #expect(record.busy == nil && record.warmSince == nil)
        let simulators = try #require(try W.object(second)["simulators"] as? [[String: Any]])
        #expect(simulators.first?["state"] as? String == "shutdown")
        #expect(world.events().filter { $0["event"] as? String == "shutdown" }.map { $0["result"] as? String }
            == ["started", "shut_down"])
    }

    /// `status` killed while its shutdown runs. The busy mark is on disk first; the
    /// next `status` clears the dead mark, finishes the job and leaves consistent state.
    @Test func statusKilledDuringItsShutdownIsRepairedByTheNext() throws {
        let world = try W()
        let udid = try world.createSimulator("simflock base 1", booted: true)
        try world.writeState(State(simulators: [W.record(udid: udid, name: "simflock base 1", warmSince: W.now(-1200))]))
        try world.backend.control(delay: ["shutdown": 3])

        let killed = try world.start(["status"])
        #expect(W.waitUntil(timeout: 15) { !world.shutdownCalls().isEmpty })
        // The mark was written, under this simflock's PID, before simctl was called.
        let marked = try #require(try world.readState().simulators.first?.busy)
        #expect(marked.step == .shutdown && marked.owner.pid == killed.process.processIdentifier)
        killed.kill()  // SIGKILL to its process group; simctl has a group of its own and goes on
        let orphan = world.backend.log("calls.jsonl").last?["pid"] as? Int

        try world.backend.control()
        let next = try world.run(["status"])
        #expect(next.status == 0, "\(next.stderrText)")
        _ = try W.object(next)
        if let orphan { #expect(W.waitUntil(timeout: 15) { kill(pid_t(orphan), 0) != 0 }) }

        let last = try world.run(["status"])
        #expect(last.status == 0)
        #expect(try world.simulatorState(udid) == "Shutdown")
        let record = try #require(try world.readState().simulators.first)
        #expect(record.busy == nil && record.warmSince == nil)
        #expect((1...2).contains(world.shutdownCalls().count))
        #expect(try W.object(last)["simulators"].flatMap { ($0 as? [[String: Any]])?.first?["state"] as? String } == "shutdown")
    }

    /// Several `status` runs at once over expired warm simulators shut each down once
    /// and lose no update.
    @Test func concurrentStatusRunsShutEachSimulatorDownOnce() throws {
        let world = try W()
        let expired = try (1...3).map { try world.createSimulator("simflock base \($0)", booted: true) }
        let claimed = try world.createSimulator("simflock base 4", booted: true)
        let orphaned = try world.createSimulator("simflock base 5", booted: true)
        try world.writeState(State(
            simulators: expired.enumerated().map { W.record(udid: $1, name: "simflock base \($0 + 1)", warmSince: W.now(-1200)) }
                + [W.record(udid: claimed, name: "simflock base 4"), W.record(udid: orphaned, name: "simflock base 5")],
            claims: [
                ClaimRecord(id: "c-00000004", key: ClaimKey(checkout: "/tmp/a", set: "base"), udid: claimed, owner: W.liveOwner, leaseEnd: W.now(3600)),
                ClaimRecord(id: "c-00000005", key: ClaimKey(checkout: "/tmp/b", set: "base"), udid: orphaned, owner: W.goneOwner, leaseEnd: W.now(3600)),
            ]
        ))
        try world.backend.control(delay: ["shutdown": 0.5])

        let runs = try (0..<6).map { _ in try world.start(["status"]) }
        for run in runs {
            #expect(run.waitForExit(timeout: 90))
            #expect(run.process.terminationStatus == 0, "\(run.stderrText)")
            #expect(run.stdoutText.split(separator: "\n").count == 1)
        }

        #expect(world.shutdownCalls().sorted() == expired.sorted())
        for udid in expired { #expect(try world.simulatorState(udid) == "Shutdown") }
        #expect(try world.simulatorState(claimed) == "Booted")
        #expect(try world.simulatorState(orphaned) == "Booted")
        let state = try world.readState()
        #expect(state.simulators.count == 5)
        #expect(state.simulators.allSatisfy { $0.busy == nil })
        #expect(state.simulators.filter { expired.contains($0.udid ?? "") }.allSatisfy { $0.warmSince == nil })
        #expect(state.claims.map(\.id) == ["c-00000004"])
        let dropped = try #require(state.simulators.first { $0.udid == orphaned })
        #expect(dropped.dirty && dropped.warmSince != nil)
        let events = world.events()
        #expect(events.filter { $0["event"] as? String == "drop" }.count == 1)
        #expect(events.filter { $0["event"] as? String == "shutdown" }.count == 6)
    }

    @Test func stoppedLockHolderGivesLockTimeoutWithNext() throws {
        let world = try W()
        let holder = try BackgroundHelper(["hold", "600"], home: world.home)
        defer { holder.stop() }
        _ = try #require(HeldLine(holder.firstLine()))
        holder.signal(SIGSTOP)
        let result = try world.run(["status"], timeout: 90)
        #expect(result.status == 10)
        let object = try SimflockBinary.errorObject(result)
        #expect(object["error"] as? String == "lock_timeout")
        #expect(object["next"] as? String == "simflock status")
        #expect((object["message"] as? String)?.contains(String(holder.pid)) == true)
    }

    @Test func slowListingGivesSimctlTimeoutWithNext() throws {
        let world = try W()
        // Past `Simctl.listingTimeout` (30 s).
        try world.backend.control(delay: ["list-devices": 40])
        let result = try world.run(["status", "--human"], timeout: 90)
        #expect(result.status == 10)
        let object = try SimflockBinary.errorObject(result)
        #expect(object["error"] as? String == "simctl_timeout")
        #expect(object["next"] as? String == "simflock status --human")
        #expect(result.stdout.isEmpty)
    }

    /// A Mac with no testing set yet (never ran parallel tests): `status` still works.
    @Test func missingTestingSetDoesNotBreakStatus() throws {
        let world = try W()
        let udid = try world.createSimulator("simflock base 1", booted: true)
        try world.writeState(State(simulators: [W.record(udid: udid, name: "simflock base 1")]))
        try world.backend.control(noTestingSet: true)
        let result = try world.run(["status"])
        #expect(result.status == 0, "\(result.stderrText)")
        let object = try W.object(result)
        #expect((object["memory"] as? [String: Any])?["testingClonesGB"] as? Double == 0)
        #expect((object["simulators"] as? [[String: Any]])?.first?["state"] as? String == "warm")
        #expect(world.backend.log("calls.jsonl").contains { ($0["args"] as? [String])?.first == "--set" })
    }

    @Test(arguments: ["sandbox", "sandbox-device-set"])
    func sandboxFailureGivesSandboxed(_ kind: String) throws {
        let world = try W()
        try world.backend.control(fail: ["list-devices": kind])
        let result = try world.run(["status"])
        #expect(result.status == 12)
        let object = try SimflockBinary.errorObject(result)
        #expect(object["error"] as? String == "sandboxed")
        #expect(object["action"] as? String == "tell_owner")
    }

    /// The real state folder and config file are the same before and after.
    @Test func realStateFolderAndConfigAreNeverTouched() throws {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let real = [
            home.appending(path: "Library/Application Support/simflock"),
            home.appending(path: "Library/Application Support/simflock/state.json"),
            home.appending(path: "Library/Application Support/simflock/state.lock"),
            home.appending(path: "Library/Application Support/simflock/events.jsonl"),
            home.appending(path: ".config/simflock/config.json"),
        ]
        func snapshot() -> [String] {
            real.map { url in
                guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false)) else { return "absent" }
                return "\(attributes[.modificationDate] ?? "-") \(attributes[.size] ?? "-")"
            }
        }
        let before = snapshot()
        let world = try W(config: #"{"memoryBudgetGB": 3, "maxSimulators": 2}"#)
        let result = try world.run(["status"])
        #expect(result.status == 0, "\(result.stderrText)")
        let object = try W.object(result)
        #expect((object["memory"] as? [String: Any])?["budgetGB"] as? Double == 3)
        #expect((object["pool"] as? [String: Any])?["maxSimulators"] as? Int == 2)
        #expect(FileManager.default.fileExists(atPath: world.stateFile.deletingLastPathComponent().appending(path: "state.lock").path(percentEncoded: false)))
        #expect(snapshot() == before)
    }
}
