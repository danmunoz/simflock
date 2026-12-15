import Foundation
import SimflockCore
import SimflockTestSupport
import Synchronization
import Testing

/// Tier 2: `simflock hook`, the built binary, fed the recorded payloads (scrubbed) on stdin,
/// against the fake simulator backend. The pool checker runs after every test that claims.
@Suite struct HookProcessTests {
    typealias W = CommandWorld

    static let claudeSession = "c0de0003-0000-4000-8000-000000000003"
    static let codexSession = "019a000a-0000-7000-8000-00000000000a"

    /// A recorded payload with some fields replaced.
    static func payload(_ name: String, _ changes: [String: Any] = [:]) throws -> Data {
        var object = try #require(try JSONSerialization.jsonObject(with: Fixture.data("hooks/\(name).json")) as? [String: Any])
        object.merge(changes) { $1 }
        return try JSONSerialization.data(withJSONObject: object)
    }

    /// A recorded PreToolUse with its Bash command replaced.
    static func bash(_ name: String, _ command: String) throws -> Data {
        var object = try #require(try JSONSerialization.jsonObject(with: Fixture.data("hooks/\(name).json")) as? [String: Any])
        var input = try #require(object["tool_input"] as? [String: Any])
        input["command"] = command
        object["tool_input"] = input
        return try JSONSerialization.data(withJSONObject: object)
    }

    /// Runs `simflock hook` with `input` and checks what every run must hold: exit 0, nothing on
    /// stderr, stdout empty or one JSON object on one line. Returns stdout.
    @discardableResult
    static func hook(_ world: W, _ input: Data, timeout: Double = 60, sourceLocation: SourceLocation = #_sourceLocation) throws -> String {
        let result = try world.run(["hook"], timeout: timeout, input: input)
        #expect(result.status == 0 && !result.signaled && !result.timedOut, sourceLocation: sourceLocation)
        #expect(result.stderr.isEmpty, "\(result.stderrText)", sourceLocation: sourceLocation)
        let text = result.stdoutText
        if !text.isEmpty {
            #expect(text.hasSuffix("\n") && !text.dropLast().contains("\n"), sourceLocation: sourceLocation)
            #expect((try? JSONSerialization.jsonObject(with: result.stdout)) is [String: Any], sourceLocation: sourceLocation)
        }
        return text
    }

    func claim(_ world: W, _ agent: String, _ arguments: [String] = [], in directory: URL? = nil) throws -> String {
        let result = try world.run(["claim"] + arguments + ["--agent", agent], in: directory)
        #expect(result.status == 0, "\(result.stderrText)")
        return try #require(try W.object(result)["udid"] as? String)
    }

    // MARK: SessionEnd

    @Test(arguments: [("claude-sessionend", claudeSession), ("codex-sessionend", codexSession)])
    func sessionEndReleasesThatSessionsClaimsAndNoOther(_ name: String, _ session: String) throws {
        let world = try W()
        let other = ScratchFolder(prefix: "simflock-checkout")
        let mine = [try claim(world, "\(session)/main"), try claim(world, "\(session)/a1", ["--name", "ui"]),
                    try claim(world, "\(session)/a2", in: other.url)]
        let theirs = [try claim(world, "s2/main"), try claim(world, "\(session)x/main"), try claim(world, "s3/\(session)")]
        let start = world.callCount
        #expect(try Self.hook(world, Self.payload(name)).isEmpty)
        let state = try world.readState()
        #expect(Set(state.claims.map(\.udid)) == Set(theirs))
        for udid in mine {
            let record = try #require(state.simulators.first { $0.udid == udid })
            #expect(!record.dirty && record.busy == nil && record.lastReleased != nil)
            #expect(try world.simulatorState(udid) == "Booted")
        }
        let reset = Set(world.backend.log("calls.jsonl").dropFirst(start).filter { $0["step"] as? String == "listapps" }
            .compactMap { ($0["args"] as? [String])?.last })
        #expect(reset == Set(mine))
        let releases = world.events().filter { $0["event"] as? String == "release" }
        #expect(releases.count == 3 && releases.allSatisfy { $0["match"] as? String == "session_end" && $0["by"] as? String == session })
        #expect(mine.contains(try claim(world, "\(session)/main")))
        try world.expectSoundPool(.init(firstCall: start))
    }

    /// Codex's memory job ends as a session of its own: it releases nothing, not even when the
    /// real session has claims, and takes no lock.
    @Test func codexMemoryJobSessionEndReleasesNothing() throws {
        let world = try W()
        _ = try claim(world, "\(Self.codexSession)/\(Self.codexSession)")
        let start = world.callCount
        #expect(try Self.hook(world, Self.payload("codex-memory-sessionend")).isEmpty)
        #expect(try world.readState().claims.count == 1)
        #expect(world.callCount == start)
        try world.expectSoundPool(.init(firstCall: start))
    }

    @Test func sessionEndWithNoClaimsIsQuiet() throws {
        let world = try W()
        #expect(try Self.hook(world, Self.payload("claude-sessionend")).isEmpty)
        // Nothing to release: no lock taken, so no state folder, lock or state file made.
        #expect(!FileManager.default.fileExists(atPath: world.home.url.appending(path: StateStore.lockFileName).path(percentEncoded: false)))
        #expect(!FileManager.default.fileExists(atPath: world.stateFile.path(percentEncoded: false)))
        #expect(world.events().isEmpty && world.callCount == 0)
    }

    /// A session that holds no claim, while other sessions hold some: the hook records its end
    /// under the lock, with no fake call, and changes nothing else.
    @Test func sessionEndOfASessionWithNoClaimsRecordsItsEndAndListsNothing() throws {
        let world = try W()
        _ = try claim(world, "s2/main")
        let start = world.callCount
        var before = try world.readState()
        #expect(try Self.hook(world, Self.payload("claude-sessionend"), timeout: 30).isEmpty)
        #expect(world.callCount == start)
        var after = try world.readState()
        #expect(after.endedSessions?.map(\.session) == [Self.claudeSession])
        before.endedSessions = nil
        after.endedSessions = nil
        #expect(after == before)
    }

    /// A SessionEnd of a session with no claim, while another session's lease has lapsed: the
    /// hook runs the ordinary reconcile, which drops that claim (`drop`, `reason` `lease`).
    @Test func sessionEndOfAnotherSessionEndsALapsedLease() throws {
        let world = try W(config: Self.traceOn)
        let udid = try world.createSimulator("simflock base 1", booted: true)
        try world.writeState(State(
            simulators: [W.record(udid: udid, name: "simflock base 1")],
            claims: [ClaimRecord(
                id: "c-00000001", key: ClaimKey(checkout: "/tmp/app", set: "base", identity: "s9/main"), udid: udid,
                owner: W.liveOwner, leaseEnd: W.now(-60)
            )]
        ))
        #expect(try Self.hook(world, Self.payload("claude-sessionend")).isEmpty)
        let state = try world.readState()
        #expect(state.claims.isEmpty)
        let drops = world.events().filter { $0["event"] as? String == "drop" }
        #expect(drops.map { $0["reason"] as? String } == ["lease"] && drops.first?["claimId"] as? String == "c-00000001")
        #expect(!world.events().contains { $0["event"] as? String == "hook" })
        #expect(Self.hookLines(world).map { $0["result"] as? String } == ["reconciled"])
    }

    /// The same, for a warm simulator past its window: it is shut down.
    @Test func sessionEndOfASessionWithNoClaimsShutsDownAnExpiredWarmSimulator() throws {
        let world = try W()
        let udid = try world.createSimulator("simflock base 1", booted: true)
        try world.writeState(State(simulators: [W.record(udid: udid, name: "simflock base 1", warmSince: W.now(-1200))]))
        #expect(try Self.hook(world, Self.payload("claude-sessionend")).isEmpty)
        #expect(try world.simulatorState(udid) == "Shutdown")
        let shutdowns = world.events().filter { $0["event"] as? String == "shutdown" }
        #expect(shutdowns.first?["reason"] as? String == "warm_window")
        #expect(shutdowns.map { $0["result"] as? String } == ["started", "shut_down"])
    }

    /// Nothing overdue (a live claim, a fresh warm window): the end is recorded, and nothing
    /// else: no event and no simulator call.
    @Test func sessionEndWithNothingOverdueRecordsTheEndAndCallsNothing() throws {
        let world = try W(config: Self.traceOn)
        let pool = try world.createSimulator("simflock base 1", booted: true)
        let warm = try world.createSimulator("simflock base 2", booted: true)
        try world.writeState(State(
            simulators: [W.record(udid: pool, name: "simflock base 1"), W.record(udid: warm, name: "simflock base 2", warmSince: W.now(-60))],
            claims: [ClaimRecord(
                id: "c-00000001", key: ClaimKey(checkout: "/tmp/app", set: "base", identity: "s9/main"), udid: pool,
                owner: W.liveOwner, leaseEnd: W.now(3600)
            )]
        ))
        let before = try world.readState()
        let start = world.callCount
        #expect(try Self.hook(world, Self.payload("claude-sessionend")).isEmpty)
        var after = try world.readState()
        #expect(after.endedSessions?.map(\.session) == [Self.claudeSession])
        after.endedSessions = nil
        #expect(after == before)
        #expect(world.callCount == start && world.events().isEmpty)
        #expect(Self.hookLines(world).map { $0["result"] as? String } == ["no_claims"])
    }

    /// Something overdue but the lock held by another process: the record of the end gives up at
    /// the hook's deadline, exit 0, nothing on stderr, a `hook` event, and no reconcile.
    @Test func sessionEndWithAHeldLockGivesUpOnTheRecordQuietly() throws {
        let world = try W(config: Self.traceOn)
        let udid = try world.createSimulator("simflock base 1", booted: true)
        try world.writeState(State(
            simulators: [W.record(udid: udid, name: "simflock base 1")],
            claims: [ClaimRecord(
                id: "c-00000001", key: ClaimKey(checkout: "/tmp/app", set: "base", identity: "s9/main"), udid: udid,
                owner: W.liveOwner, leaseEnd: W.now(-60)
            )]
        ))
        let holder = try BackgroundHelper(["hold", "600"], home: world.home)
        defer { holder.stop() }
        #expect(holder.firstLine()?.hasPrefix("HELD") == true)
        let began = Date()
        let result = try world.run(
            ["hook"], timeout: 30, extra: [Timing.overrideVariable: #"{"hookLockDeadline": 0.5}"#],
            input: Self.payload("claude-sessionend")
        )
        #expect(result.status == 0 && result.stdout.isEmpty && result.stderr.isEmpty)
        #expect(Date().timeIntervalSince(began) < 4)
        holder.stop()
        #expect(try world.readState().claims.count == 1)
        #expect(world.events().last?["error"] as? String == "lock_timeout")
        let lines = Self.hookLines(world)
        #expect(lines.map { $0["result"] as? String } == ["failed"] && lines.first?["error"] as? String == "lock_timeout")
    }

    /// An app quit: ten SessionEnds of sessions with no claim and one of a session with a claim,
    /// all at once, with another session's lapsed claim in the state. The no-claim ones only
    /// try-lock, so none queues against the one that releases: the lapsed claim is dropped
    /// once, the session's claim is released, nothing fails.
    @Test func aBurstOfSessionEndsDoesNotCrowdOutTheOneHoldingClaims() throws {
        let world = try W()
        let mine = try claim(world, "\(Self.claudeSession)/main")
        let lapsed = try world.createSimulator("simflock base 2", booted: true)
        var state = try world.readState()
        state.simulators.append(W.record(udid: lapsed, name: "simflock base 2"))
        state.claims.append(ClaimRecord(
            id: "c-0000000a", key: ClaimKey(checkout: "/tmp/app", set: "base", identity: "s9/main"), udid: lapsed,
            owner: W.liveOwner, leaseEnd: W.now(-60)
        ))
        try world.writeState(state)
        let claimed = try Self.payload("claude-sessionend")
        let others = try (1...10).map { try Self.payload("claude-sessionend", ["session_id": "burst-\($0)"]) }
        let results = Mutex<[ProcessResult]>([])
        let began = Date()
        DispatchQueue.concurrentPerform(iterations: 11) { index in
            guard let result = try? world.run(["hook"], timeout: 60, input: index == 0 ? claimed : others[index - 1]) else { return }
            results.withLock { $0.append(result) }
        }
        let wall = Date().timeIntervalSince(began)
        let all = results.withLock { $0 }
        #expect(all.count == 11 && all.allSatisfy { $0.status == 0 && $0.stderr.isEmpty && $0.stdout.isEmpty })
        #expect(wall < 5, "wall \(wall) s")
        let after = try world.readState()
        #expect(after.claims.isEmpty, "\(after.claims.map(\.id)) of \(mine)")
        let events = world.events()
        #expect(events.filter { $0["event"] as? String == "drop" && $0["reason"] as? String == "lease" }.count == 1)
        #expect(events.filter { $0["event"] as? String == "release" && $0["match"] as? String == "session_end" }.count == 1)
        #expect(!events.contains { $0["event"] as? String == "hook" })
    }

    /// A session with claims while another process holds the lock: the hook gives up after its
    /// short deadline (`SIMFLOCK_TIMING` `hookLockDeadline`), quietly, and logs a `hook` event.
    @Test func sessionEndGivesUpOnAHeldLockQuietly() throws {
        let world = try W()
        _ = try claim(world, "\(Self.claudeSession)/main")
        let holder = try BackgroundHelper(["hold", "600"], home: world.home)
        defer { holder.stop() }
        #expect(holder.firstLine()?.hasPrefix("HELD") == true)
        let result = try world.run(
            ["hook"], timeout: 30, extra: [Timing.overrideVariable: #"{"hookLockDeadline": 0.5}"#],
            input: Self.payload("claude-sessionend")
        )
        #expect(result.status == 0 && result.stdout.isEmpty && result.stderr.isEmpty)
        holder.stop()
        #expect(try world.readState().claims.count == 1)
        let hook = world.events().last
        #expect(hook?["event"] as? String == "hook" && hook?["error"] as? String == "lock_timeout")
    }

    /// The agent closed the hook's stdout before the answer: no SIGPIPE, still exit 0.
    @Test func aClosedStdoutStillExitsZero() throws {
        let world = try W()
        let payload = world.checkout.write("payload.json", String(decoding: Fixture.data("hooks/claude-pretooluse-main.json"), as: UTF8.self))
        // `true` exits at once; the hook starts 0.5 s later and writes into a pipe with no reader.
        let result = try SimflockLauncher.runInShell(
            #"{ sleep 0.5; "$1" hook < "$2"; echo "status=$?" >&2; } | true"#, world.hermetic, arguments: [payload]
        )
        #expect(result.stderrText == "status=0\n", "\(result.stderrText)")
    }

    /// SessionEnd while `claim` and `release` of the same session run: the release ends well, each
    /// claim either finished before the hook (which then released it) or fails with
    /// `session_ended`, so no claim of the session is left; the other session's claim stays, and
    /// the pool is sound.
    @Test func sessionEndRacingClaimAndReleaseOfThatSession() throws {
        let session = Self.claudeSession
        for _ in 0..<3 {
            let world = try W(config: Self.traceOn)
            try world.backend.control(delay: ["on": 0.4, "listapps": 0.2])
            let theirs = try claim(world, "s2/main")
            _ = try claim(world, "\(session)/main")
            _ = try claim(world, "\(session)/a1")
            let start = world.callCount
            let racers = [
                try world.start(["claim", "--agent", "\(session)/a2"]),
                try world.start(["release", "--agent", "\(session)/main"]),
                try world.start(["claim", "--name", "x", "--agent", "\(session)/a1"]),
            ]
            // Both claims began before the end: each has run its first `simctl` call, which
            // comes after the claim notes its start.
            let claimers = [racers[0], racers[2]].map { Int($0.process.processIdentifier) }
            #expect(W.waitUntil(timeout: 20) {
                let running = Set(Self.traceLines(world).filter { $0["event"] as? String == "run" }.compactMap { $0["pid"] as? Int })
                return claimers.allSatisfy(running.contains)
            })
            try Self.hook(world, Self.payload("claude-sessionend"))
            for racer in racers {
                #expect(racer.waitForExit(timeout: 60))
                let status = racer.process.terminationStatus
                #expect(status == 0 || status == 10 && racer.stderrText.contains("session_ended"), "\(racer.stderrText)")
            }
            let state = try world.readState()
            #expect(state.claims.contains { $0.udid == theirs && $0.key.identity == "s2/main" })
            #expect(!state.claims.contains { $0.session == session }, "\(state.claims.map(\.key))")
            try world.expectSoundPool(.init(firstCall: start))
        }
    }

    /// SessionEnd while a `claim` of that session is mid-prepare (M3.5's `/clear` case): the
    /// hook does not touch the busy simulator; the claim finishes its prepare, records no claim,
    /// and fails with `session_ended`, leaving the simulator free.
    @Test func sessionEndDuringAPrepareEndsTheClaim() throws {
        let world = try W()
        try world.backend.control(delay: ["on": 2])
        let claimant = try world.start(["claim", "--agent", "\(Self.claudeSession)/a1"])
        #expect(W.waitUntil(timeout: 20) { (try? world.readState())?.simulators.contains { $0.busy?.step == .slim } == true })
        let began = Date()
        #expect(try Self.hook(world, Self.payload("claude-sessionend")).isEmpty)
        #expect(Date().timeIntervalSince(began) < 5)
        #expect(try world.readState().simulators.contains { $0.busy?.step == .slim })
        #expect(claimant.waitForExit(timeout: 60))
        #expect(claimant.process.terminationStatus == 10, "\(claimant.stderrText)")
        #expect(claimant.stderrText.contains(#""error":"session_ended""#))
        // `next` leaves out the `--agent` of the ended session.
        let refusal = try JSONSerialization.jsonObject(with: Data(claimant.stderrText.utf8)) as? [String: Any]
        #expect(refusal?["next"] as? String == "simflock claim")
        let state = try world.readState()
        #expect(state.claims.isEmpty)
        #expect(state.simulators.allSatisfy { $0.busy == nil })
        try world.expectSoundPool()
    }

    // MARK: PreToolUse

    @Test func preToolUseRewritesTheRecordedPayloads() throws {
        let world = try W()
        let main = try Self.hook(world, Fixture.data("hooks/claude-pretooluse-main.json"))
        #expect(main.contains(#""command":"\/Users\/tester\/bin\/simflock claim app --agent c0de0001-0000-4000-8000-000000000001\/main""#)
            || main.contains(#""command":"/Users/tester/bin/simflock claim app --agent c0de0001-0000-4000-8000-000000000001/main""#))
        let sub = try Self.hook(world, Fixture.data("hooks/claude-pretooluse-subagent.json"))
        #expect(sub.contains("simflock claim app --name onboarding --agent \(Self.claudeSession)/a0000000000000001"))
        for name in ["claude-pretooluse-other", "claude-pretooluse-read", "claude-pretooluse-rtk", "codex-pretooluse-main",
                     "codex-pretooluse-subagent"] {
            #expect(try Self.hook(world, Fixture.data("hooks/\(name).json")).isEmpty, "\(name)")
        }
    }

    /// PreToolUse takes no lock and runs no `simctl`: with the state lock held by another process
    /// it answers at once, and the fake backend logs no call. The memory job's SessionEnd, which
    /// does nothing, does not wait for the lock either.
    @Test func preToolUseTakesNoLockAndRunsNoSimctl() throws {
        let world = try W()
        let holder = try BackgroundHelper(["hold", "600"], home: world.home)
        defer { holder.stop() }
        #expect(holder.firstLine()?.hasPrefix("HELD") == true)
        let inputs = [
            try Self.bash("claude-pretooluse-subagent", "cd app && simflock claim base | jq .udid"),
            Fixture.data("hooks/claude-pretooluse-main.json"),
            Fixture.data("hooks/claude-pretooluse-other.json"),
            Fixture.data("hooks/codex-memory-sessionend.json"),
        ]
        for input in inputs {
            let began = Date()
            try Self.hook(world, input, timeout: 10)
            // Generous: it guards against waiting for the lock (a 30 s deadline), not milliseconds.
            #expect(Date().timeIntervalSince(began) < 10)
        }
        #expect(world.callCount == 0)
        #expect(!FileManager.default.fileExists(atPath: world.stateFile.path(percentEncoded: false)))
    }

    /// The built binary's PreToolUse time, over 20 runs. It runs before every Bash call.
    @Test func preToolUseIsFast() throws {
        let world = try W()
        let input = Fixture.data("hooks/claude-pretooluse-subagent.json")
        var times: [Double] = []
        for _ in 0..<20 {
            let began = Date()
            try Self.hook(world, input)
            times.append(Date().timeIntervalSince(began))
        }
        // Generous under load: it catches a lock wait or a listing, not a slow launch. The manual
        // check measures milliseconds; `preToolUseTakesNoLockAndRunsNoSimctl` proves no lock.
        let median = times.sorted()[times.count / 2]
        #expect(median < 5, "median \(median) s")
    }

    // MARK: Anything else on stdin

    // MARK: Trace

    /// The `hook` lines of this world's `trace.jsonl`.
    static func hookLines(_ world: W) -> [[String: Any]] {
        traceLines(world).filter { $0["event"] as? String == "hook" }
    }

    /// Every line of this world's `trace.jsonl`.
    static func traceLines(_ world: W) -> [[String: Any]] {
        let text = (try? String(contentsOf: world.home.url.appending(path: TraceLog.fileName), encoding: .utf8)) ?? ""
        return text.split(separator: "\n").compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
    }

    static let traceOn = #"{"memoryBudgetGB": 64, "trace": true}"#

    /// With `"trace": true` in the config file the hook says what it did: every SessionEnd, and a
    /// PreToolUse it rewrote. One it left alone gets no line.
    @Test func withTheTraceOnTheHookSaysWhatItDid() throws {
        let world = try W(config: Self.traceOn)
        try Self.hook(world, Fixture.data("hooks/claude-pretooluse-subagent.json"))
        try Self.hook(world, Fixture.data("hooks/claude-pretooluse-read.json"))
        try Self.hook(world, Self.payload("claude-sessionend"))
        _ = try claim(world, "\(Self.claudeSession)/main")
        _ = try claim(world, "\(Self.claudeSession)/a1", ["--name", "ui"])
        try Self.hook(world, Self.payload("claude-sessionend"))
        try Self.hook(world, Self.payload("codex-memory-sessionend"))

        let lines = Self.hookLines(world)
        #expect(lines.map { $0["hookEvent"] as? String } == ["PreToolUse", "SessionEnd", "SessionEnd", "SessionEnd"])
        #expect(lines.map { $0["result"] as? String } == ["rewrote", "no_claims", "released", "ignored"])
        #expect(lines[0]["agentId"] as? String == "a0000000000000001" && lines[0]["session"] as? String == Self.claudeSession)
        #expect(lines[2]["claims"] as? Int == 2 && lines[2]["agent"] as? String == "claude-code")
        #expect(lines.allSatisfy { $0["seconds"] is Double && $0["pid"] is Int })
        #expect(try world.readState().claims.isEmpty)
    }

    /// The config file is the only switch. Without `trace` there, nothing is written, not even
    /// with `SIMFLOCK_TRACE=1` in the environment; with it, a command is traced like a hook.
    @Test func onlyTheConfigFileTurnsTheTraceOn() throws {
        let off = try W()
        let traceFile = off.home.url.appending(path: TraceLog.fileName).path(percentEncoded: false)
        for input in [Fixture.data("hooks/claude-pretooluse-main.json"), try Self.payload("claude-sessionend")] {
            let result = try off.run(["hook"], extra: ["SIMFLOCK_TRACE": "1"], input: input)
            #expect(result.status == 0 && result.stderr.isEmpty, "\(result.stderrText)")
        }
        #expect(try off.run(["status"], extra: ["SIMFLOCK_TRACE": "1"]).status == 0)
        #expect(!FileManager.default.fileExists(atPath: traceFile))

        let on = try W(config: Self.traceOn)
        #expect(try on.run(["status"]).status == 0)
        let text = try String(contentsOf: on.home.url.appending(path: TraceLog.fileName), encoding: .utf8)
        #expect(text.contains(#""event":"start""#) && text.contains(#""args":["status"]"#))
    }

    @Test func garbageOnStdinExitsZeroWithNoOutput() throws {
        let world = try W()
        var garbage = Data(count: 10 << 20)
        garbage.withUnsafeMutableBytes { bytes in
            for index in bytes.indices { bytes[index] = UInt8(truncatingIfNeeded: index &* 2_654_435_761 >> 13) }
        }
        let inputs: [Data] = [
            Data(), Data("garbage\n".utf8), Data([0xFF, 0xFE, 0xC3]), Data("[1,2]".utf8), Data("null".utf8),
            Data(#"{"hook_event_name":"SessionEnd"}"#.utf8), Data(#"{"hook_event_name":"Stop","session_id":"x"}"#.utf8),
            garbage, Data(repeating: UInt8(ascii: "["), count: 2 << 20), Data(repeating: UInt8(ascii: "["), count: 500_000),
        ]
        for input in inputs {
            let began = Date()
            #expect(try Self.hook(world, input).isEmpty)
            #expect(Date().timeIntervalSince(began) < 5)
        }
        #expect(world.callCount == 0)
    }

    /// No stdin at all (`/dev/null`) is an empty payload.
    @Test func noStdinExitsZeroWithNoOutput() throws {
        let world = try W()
        let result = try world.run(["hook"])
        #expect(result.status == 0 && result.stdout.isEmpty && result.stderr.isEmpty)
    }
}
