import Foundation
@testable import SimflockCore
import SimflockTestSupport
import Testing

/// Tier 1: `uninstall`'s pool side: the names it reads as simflock's, what it lists and in what
/// order, its refusals, the deletes and their failures.
@Suite struct UninstallTests {
    typealias B = ClaimBench

    // MARK: Names

    @Test func aPoolNameIsSetAndNumber() {
        #expect(SimflockNames.parse("simflock base 3") == .pool(set: .base, number: 3))
        #expect(SimflockNames.parse("simflock widgets 12") == .pool(set: .widgets, number: 12))
        #expect(SimflockNames.parse("simflock app account") == .dedicated(project: "app", set: .account))
        #expect(SimflockNames.parse("simflock my app account") == .dedicated(project: "my app", set: .account))
    }

    @Test(arguments: [
        "simflock base x", "simflock", "simflock base", "mysimflock base 1", "simflock base 0", "simflock base 01",
        "simflock base -1", "simflock base +1", "simflock base 1 ", " simflock base 1", "simflock  base 1", "Simflock base 1",
        "simflock account 2", "simflock app base", "simflock app nosuch", "simflock nosuch 1", "iPhone 18 Pro",
        "simflock-base 1", "simflock base 1 2",
    ])
    func anythingElseIsNotSimflocks(_ name: String) {
        #expect(SimflockNames.parse(name) == nil, "\(name)")
    }

    // MARK: The listing

    @Test func theListingPutsDedicatedFirstThenThePoolThenStraysApart() throws {
        let dedicated = Un.dedicated(1)
        let pool = B.device(2, .shutdown)
        let reserved = Pool.record(3, udid: .some(nil))
        let strayPool = Un.listed(4, "simflock base 9", state: .booted)
        let strayDedicated = Un.listed(5, "simflock other account")
        let mine = Un.listed(6, "iPhone 18 Pro")
        let bench = Un.bench([pool, strayPool, dedicated.device, strayDedicated, mine])
        var reservation = reserved
        reservation.reservedUntil = Pool.now.addingTimeInterval(1800)
        try bench.write(State(simulators: [B.record(pool), reservation, dedicated.record]))
        let before = bench.sims.devices.withLock { $0 }

        let report = try Un.run(bench, .init(dryRun: true))
        #expect(report.result == .wouldDelete)
        #expect(report.simulators.map(\.name) == [
            Un.dedicatedName, "simflock base 2", "simflock base 3", "simflock other account", "simflock base 9",
        ])
        #expect(report.simulators.map(\.group) == [.dedicated, .pool, .pool, .stray, .stray])
        #expect(report.simulators.map(\.result) == ["would_delete", "would_delete", "would_drop", "would_delete", "would_delete"])
        #expect(Un.row(report, "simflock base 3")?.udid == nil && Un.row(report, "simflock base 3")?.state == "reserved")
        #expect(Un.row(report, "simflock other account")?.project == "other")
        #expect(Un.row(report, "simflock base 9")?.state == "Booted")
        #expect(!report.simulators.contains { $0.name == "iPhone 18 Pro" })
        #expect(report.notes.contains(UninstallReport.strayText) && report.notes.contains(UninstallReport.dedicatedText))
        // A dry run deletes, shuts down and forgets nothing.
        #expect(bench.sims.devices.withLock { $0 } == before)
        #expect(bench.sims.calls("simctl delete").isEmpty && bench.sims.calls("simctl shutdown").isEmpty)
        #expect(try bench.state().simulators.count == 3)
        let object = try Un.object(report)
        #expect(object.count == 8)
        let first = try #require((object["simulators"] as? [[String: Any]])?.first)
        #expect(first["group"] as? String == "dedicated" && first["project"] as? String == Un.project)
    }

    @Test func theTerminalTextShowsTheGroupsInOrderAndWhatIsKept() throws {
        let dedicated = Un.dedicated(1)
        let bench = Un.bench([dedicated.device, B.device(2, .shutdown), Un.listed(3, "simflock base 9")])
        Un.setUp(bench)
        bench.scratch.write(".config/simflock/notes.txt", "mine\n")
        try bench.write(State(simulators: [dedicated.record, B.record(B.device(2, .shutdown))]))
        let text = try Un.run(bench, .init(dryRun: true)).text(home: "/Users/tester", width: 78)
        let order = ["Dedicated simulators (1)", "Pool simulators (1)", "Named like simflock's, not recorded (1)", "Files (", "Manifests kept:"]
        let positions = order.compactMap { text.range(of: $0)?.lowerBound }
        #expect(positions.count == order.count && positions == positions.sorted(), "\(text)")
        #expect(text.contains("   - simflock app account (\(Pool.udid(1)), Shutdown)"))
        #expect(text.contains("remove from hooks.PreToolUse"))
        #expect(text.contains("kept: ") && text.contains("notes.txt"))
        #expect(!text.contains("Next"))
    }

    @Test func aDryRunWithNoStateFolderCreatesNone() throws {
        let bench = Un.bench([Un.listed(1, "simflock base 1")])
        let report = try Un.run(bench, .init(dryRun: true))
        #expect(report.simulators.map(\.group) == [.stray])
        #expect(!Un.exists(bench, "home"))
        #expect(Un.item(report, "state_folder")?.result == "unchanged")
    }

    // MARK: Refusals

    // MARK: Who may run it

    /// A world with one recorded simulator and every setup item, to see that nothing went.
    static func ownedWorld() throws -> ClaimBench {
        let bench = Un.bench([B.device(1, .shutdown)])
        Un.setUp(bench)
        try bench.write(State(simulators: [B.record(B.device(1, .shutdown))]))
        return bench
    }

    static func expectOwnerOnly(_ bench: ClaimBench, naming agent: String) {
        let before = Un.snapshot(bench)
        for request in [UninstallCommand.Request(), .init(force: true)] {
            let error = Un.thrown { _ = try Un.run(bench, request) }
            #expect(error?.id == .ownerOnly && error?.next == nil, "\(String(describing: error))")
            #expect(error?.message.contains(agent) == true)
            // No flag is named: an agent must not be told how to get past it.
            #expect(error?.message.contains("--yes") == false && error?.message.contains("--force") == false)
        }
        #expect(Un.snapshot(bench) == before)
        #expect(bench.sims.calls("simctl delete").isEmpty && bench.sims.calls("simctl list").isEmpty)
    }

    /// `CLAUDE_PID` names a running process: the caller is a Claude Code session.
    @Test func aClaudeCodeSessionCannotUninstallWhateverTheFlags() throws {
        var bench = try Self.ownedWorld()
        bench.variables[AgentIdentity.claudePIDVariable] = String(Pool.agent.pid)
        Self.expectOwnerOnly(bench, naming: "Claude Code")
        #expect(try Un.run(bench, .init(dryRun: true)).result == .wouldDelete)
    }

    /// A process named `codex` among the ancestors: the caller is a Codex session.
    @Test func aCodexSessionCannotUninstallWhateverTheFlags() throws {
        let bench = try Self.ownedWorld()
        bench.table.add(ProcessEntry(pid: Pool.me.pid, parentPID: 5000, startMicroseconds: Pool.me.startMicroseconds, name: "simflock"))
        bench.table.add(ProcessEntry(pid: 5000, parentPID: 1, startMicroseconds: Pool.agent.startMicroseconds, name: "codex"))
        Self.expectOwnerOnly(bench, naming: "Codex")
        #expect(try Un.run(bench, .init(dryRun: true)).result == .wouldDelete)
    }

    /// The tests' own way through, which no release build reads.
    @Test func theTestOnlyVariableLetsARunThroughInsideAnAgentSession() throws {
        var bench = try Self.ownedWorld()
        bench.variables[AgentIdentity.claudePIDVariable] = String(Pool.agent.pid)
        bench.variables[UninstallCommand.ownerOverrideVariable] = "1"
        #expect(try Un.run(bench).result == .done)
    }

    @Test func liveClaimsRefuseWithoutForceAndNothingChanges() throws {
        let device = B.device(1, .booted)
        let bench = Un.bench([device])
        Un.setUp(bench)
        try bench.write(State(simulators: [B.record(device)], claims: [Pool.claim(1)]))
        let before = Un.snapshot(bench)

        for dryRun in [false, true] {
            let error = try #require(Un.thrown { _ = try Un.run(bench, .init(dryRun: dryRun)) })
            #expect(error.id == .claimsLive && error.action == .tellOwner && error.next == nil)
            #expect(error.message.contains("simflock uninstall --force"))
            let claims = try #require(error.extras.first { $0.0 == "claims" }?.1.arrayValue)
            #expect(claims.first?["claimId"]?.stringValue == Pool.claim(1).id)
        }
        #expect(Un.snapshot(bench) == before)
        #expect(bench.sims.calls("simctl delete").isEmpty)
    }

    @Test func forceReleasesTheClaimsThenDeletes() throws {
        let device = B.device(1, .booted)
        let bench = Un.bench([device])
        try bench.write(State(simulators: [B.record(device)], claims: [Pool.claim(1)]))

        let listed = try Un.run(bench, .init(dryRun: true, force: true))
        #expect(listed.claims.map(\.result) == ["would_release"])
        let report = try Un.run(bench, .init(force: true))
        #expect(report.result == .done, "\(report.simulators) \(report.files)")
        #expect(report.claims.map(\.result) == ["released"])
        #expect(Un.row(report, "simflock base 1")?.result == "deleted")
        #expect(bench.sims.devices.withLock { $0 }.isEmpty)
        #expect(bench.sims.calls("simctl").filter { !$0.hasPrefix("simctl list") }
            == ["simctl shutdown \(device.udid)", "simctl delete \(device.udid)"])
        #expect(!Un.exists(bench, "home"))
    }

    @Test func aClaimMadeAfterTheQuestionRefusesEvenWithForce() throws {
        let device = B.device(1, .shutdown)
        let bench = Un.bench([device])
        try bench.write(State(simulators: [B.record(device)]))
        let error = Un.thrown {
            _ = try Un.run(bench, .init(force: true)) { _ in
                try? bench.store.withLock { $0.claims = [Pool.claim(1)] }
                return .yes
            }
        }
        #expect(error?.id == .claimsLive)
        #expect(error?.message.contains("new since") == true)
        #expect(bench.sims.calls("simctl delete").isEmpty)
    }

    @Test func anotherSimflocksWorkIsPoolBusyAndRetried() throws {
        let device = B.device(1, .booted)
        let bench = Un.bench([device])
        var record = B.record(device)
        record.busy = Pool.busy(.reset, owner: Pool.agent)
        try bench.write(State(simulators: [record]))
        let error = try #require(Un.thrown { _ = try Un.run(bench) })
        #expect(error.id == .poolBusy && error.action == .retry && error.next == "simflock uninstall --yes")
        #expect(error.extras.first { $0.0 == "busy" } != nil)
        #expect(bench.sims.calls("simctl delete").isEmpty && Un.exists(bench, "home/state.json"))
    }

    @Test func aCancelledRunChangesNothing() throws {
        let device = B.device(1, .shutdown)
        let bench = Un.bench([device])
        Un.setUp(bench)
        try bench.write(State(simulators: [B.record(device)]))
        let before = Un.snapshot(bench)
        let report = try Un.run(bench) { _ in .no }
        #expect(report.result == .cancelled)
        #expect(Un.snapshot(bench) == before)
        #expect(bench.sims.devices.withLock { $0 }.count == 1)
    }

    // MARK: Deleting

    @Test func aRealRunDeletesEverySimflockSimulatorAndOnlyThose() throws {
        let dedicated = Un.dedicated(1, state: .booted)
        let pool = B.device(2, .shutdown)
        let stray = Un.listed(3, "simflock base 7", state: .booted)
        let mine = Un.listed(4, "iPhone 18 Pro", state: .booted)
        let other = Un.listed(5, "simflock base x")
        let bench = Un.bench([dedicated.device, pool, stray, mine, other])
        var record = dedicated.record
        record.warmSince = Pool.now
        var reservation = Pool.record(9, udid: .some(nil))
        reservation.reservedUntil = Pool.now.addingTimeInterval(1800)
        try bench.write(State(simulators: [record, B.record(pool), reservation]))

        let report = try Un.run(bench)
        #expect(report.result == .done)
        #expect(report.simulators.map(\.result) == ["deleted", "deleted", "dropped", "deleted"])
        #expect(bench.sims.devices.withLock { $0 }.map(\.name).sorted() == ["iPhone 18 Pro", "simflock base x"])
        // Dedicated first, then the pool, then the stray; each booted one shut down before its delete.
        #expect(bench.sims.calls("simctl").filter { !$0.hasPrefix("simctl list") } == [
            "simctl shutdown \(dedicated.device.udid)", "simctl delete \(dedicated.device.udid)", "simctl delete \(pool.udid)",
            "simctl shutdown \(stray.udid)", "simctl delete \(stray.udid)",
        ])
        #expect(!Un.exists(bench, "home"))
    }

    @Test func aFailedDeleteKeepsItsRecordAndTheStateFolderAndASecondRunFinishes() throws {
        let first = B.device(1, .shutdown)
        let second = B.device(2, .shutdown)
        let bench = Un.bench([first, second])
        Un.setUp(bench)
        try bench.write(State(simulators: [B.record(first), B.record(second)]))
        bench.sims.failing.withLock { _ = $0.insert("simctl delete \(first.udid)") }

        let report = try Un.run(bench)
        #expect(report.result == .incomplete)
        #expect(Un.row(report, "simflock base 1")?.result == "failed" && Un.row(report, "simflock base 1")?.message != nil)
        #expect(Un.row(report, "simflock base 2")?.result == "deleted")
        let state = try #require(Un.item(report, "state_folder"))
        #expect(state.result == "left" && state.message?.contains("stay for the run that finishes") == true)
        #expect(try bench.state().simulators.map(\.udid) == [first.udid])
        #expect(try bench.state().simulators.first?.isEvicting == true)
        let event = try #require(bench.events().last { $0["event"] as? String == "delete" && $0["udid"] as? String == first.udid })
        #expect(event["reason"] as? String == "uninstall" && event["result"] as? String == "failed")
        // Everything else went in the same run.
        #expect(!Un.exists(bench, ".claude/skills/simflock") && !Un.exists(bench, ".config/simflock"))
        #expect(report.next.first?.contains("run simflock uninstall again") == true)

        bench.sims.failing.withLock { $0.removeAll() }
        let again = try Un.run(bench)
        #expect(again.result == .done)
        #expect(again.simulators.map(\.result) == ["deleted"])
        #expect(bench.sims.devices.withLock { $0 }.isEmpty && !Un.exists(bench, "home"))
    }

    @Test func aFailedStrayDeleteIsReportedAndLogged() throws {
        let stray = Un.listed(1, "simflock base 4")
        let bench = Un.bench([stray])
        try bench.write(State())
        bench.sims.failing.withLock { _ = $0.insert("simctl delete \(stray.udid)") }
        let report = try Un.run(bench)
        #expect(report.result == .incomplete)
        #expect(Un.row(report, "simflock base 4")?.result == "failed")
        // Only a complete run removes the state folder: the event log that says what failed stays.
        let state = try #require(Un.item(report, "state_folder"))
        #expect(state.result == "left" && state.message != nil)
        let event = try #require(bench.events().last { $0["event"] as? String == "delete" })
        #expect(event["reason"] as? String == "stray" && event["result"] as? String == "failed" && event["udid"] as? String == stray.udid)
        bench.sims.failing.withLock { $0.removeAll() }
        let again = try Un.run(bench)
        #expect(again.result == .done && again.simulators.map(\.result) == ["deleted"])
        #expect(!Un.exists(bench, "home"))
    }

    /// A run killed after its marks and before its deletes (Ctrl-C, an agent's timeout) leaves
    /// marks reconcile clears: a dead `delete` mark would make every survivor `evicting` for
    /// good, and a dedicated simulator that still exists could never be claimed again.
    @Test func theMarksOfAKilledRunAreClearedAndNoSurvivorIsEvicting() throws {
        let dedicated = Un.dedicated(1)
        let pool = B.device(2, .shutdown)
        let bench = Un.bench([dedicated.device, pool])
        try bench.write(State(simulators: [dedicated.record, B.record(pool)]))
        let skeleton = CommandSkeleton(dependencies: bench.dependencies, commandLine: "simflock uninstall --yes")
        let taken = try skeleton.run { state, events, actions, context in
            let plan = UninstallPool.plan(state, listings: context.listings, now: context.now)
            return UninstallPool.take(&state, &events, &actions, context: context, approved: plan.simulators)
        }
        #expect(taken.recorded.count == 2)
        var state = try bench.state()
        #expect(state.simulators.allSatisfy { $0.busy?.step == .evict })
        // The process dies here: its marks stay, and their owner is gone.
        for index in state.simulators.indices { state.simulators[index].busy?.owner = ProcessRef(pid: 7777, startMicroseconds: 1) }
        try bench.write(state)
        bench.clock.advance(bench.timing.evictGrace + 1)
        let after = try skeleton.run { state, _, _ in state }
        #expect(after.simulators.count == 2)
        #expect(after.simulators.allSatisfy { $0.busy == nil && !$0.isEvicting }, "\(after.simulators)")
    }

    /// The `delete` step is written for one simulator at a time, just before its own delete.
    @Test func aRunMarksDeleteOnlyForTheSimulatorItIsDeleting() throws {
        let first = B.device(1, .shutdown)
        let second = B.device(2, .shutdown)
        let bench = Un.bench([first, second])
        try bench.write(State(simulators: [B.record(first), B.record(second)]))
        bench.sims.failing.withLock { _ = $0.insert("simctl delete \(first.udid)") }
        _ = try Un.run(bench)
        // The failed one's delete began; nothing says so of any other record.
        #expect(try bench.state().simulators.map(\.isEvicting) == [true])
    }

    @Test func aSimulatorThatAppearsAfterTheQuestionIsSkippedNotDeleted() throws {
        let bench = Un.bench([B.device(1, .shutdown)])
        try bench.write(State(simulators: [B.record(B.device(1, .shutdown))]))
        let report = try Un.run(bench) { _ in
            bench.sims.devices.withLock { $0.append(Un.listed(2, "simflock base 2")) }
            return .yes
        }
        #expect(report.result == .incomplete)
        #expect(Un.row(report, "simflock base 1")?.result == "deleted")
        #expect(Un.row(report, "simflock base 2")?.result == "skipped")
        #expect(bench.sims.devices.withLock { $0 }.map(\.name) == ["simflock base 2"])
    }

    @Test func aSecondRunAfterACompleteOneDeletesNothing() throws {
        let bench = Un.bench([B.device(1, .shutdown), Un.listed(2, "iPhone 18 Pro")])
        Un.setUp(bench)
        try bench.write(State(simulators: [B.record(B.device(1, .shutdown))]))
        #expect(try Un.run(bench).result == .done)
        let before = Un.snapshot(bench)
        let calls = bench.sims.calls("simctl delete").count

        let again = try Un.run(bench)
        #expect(again.result == .done && again.simulators.isEmpty && again.claims.isEmpty)
        #expect(Set(again.files.map(\.result)).isSubset(of: ["unchanged", "left"]), "\(again.files)")
        #expect(!again.hasWork)
        #expect(Un.snapshot(bench) == before)
        #expect(bench.sims.calls("simctl delete").count == calls)
    }
}
