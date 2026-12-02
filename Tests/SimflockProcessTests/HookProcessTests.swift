import Foundation
import SimflockCore
import SimflockTestSupport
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

    /// A session that holds no claim, while other sessions hold some and another process holds
    /// the lock: the hook reads the state without the lock and returns, with no fake call. (The
    /// bound only guards against waiting out a lock deadline.)
    @Test func sessionEndOfASessionWithNoClaimsTakesNoLock() throws {
        let world = try W()
        _ = try claim(world, "s2/main")
        let start = world.callCount
        let holder = try BackgroundHelper(["hold", "600"], home: world.home)
        defer { holder.stop() }
        #expect(holder.firstLine()?.hasPrefix("HELD") == true)
        let began = Date()
        #expect(try Self.hook(world, Self.payload("claude-sessionend"), timeout: 30).isEmpty)
        #expect(Date().timeIntervalSince(began) < 4)
        #expect(world.callCount == start)
        holder.stop()
        #expect(try world.readState().claims.count == 1)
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

    /// SessionEnd while `claim` and `release` of the same session run: all end well, the other
    /// session's claim stays, and the pool is sound.
    @Test func sessionEndRacingClaimAndReleaseOfThatSession() throws {
        let session = Self.claudeSession
        for _ in 0..<3 {
            let world = try W()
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
            try Self.hook(world, Self.payload("claude-sessionend"))
            for racer in racers {
                #expect(racer.waitForExit(timeout: 60))
                #expect(racer.process.terminationStatus == 0, "\(racer.stderrText)")
            }
            let state = try world.readState()
            #expect(state.claims.contains { $0.udid == theirs && $0.key.identity == "s2/main" })
            // A claim of the ended session left now was delivered after the hook's release.
            #expect(!state.claims.contains { $0.key.identity == "\(session)/main" })
            try world.expectSoundPool(.init(firstCall: start))
        }
    }

    /// SessionEnd while a `claim` of that session is mid-prepare: the hook does not touch the
    /// busy simulator, the claim finishes, and its claim stands (it ends by owner exit or lease).
    @Test func sessionEndDuringAPrepareLeavesTheClaimantAlone() throws {
        let world = try W()
        try world.backend.control(delay: ["on": 2])
        let claimant = try world.start(["claim", "--agent", "\(Self.claudeSession)/a1"])
        #expect(W.waitUntil(timeout: 20) { (try? world.readState())?.simulators.contains { $0.busy?.step == .slim } == true })
        let began = Date()
        #expect(try Self.hook(world, Self.payload("claude-sessionend")).isEmpty)
        #expect(Date().timeIntervalSince(began) < 5)
        #expect(try world.readState().simulators.contains { $0.busy?.step == .slim })
        #expect(claimant.waitForExit(timeout: 60))
        #expect(claimant.process.terminationStatus == 0, "\(claimant.stderrText)")
        #expect(try world.readState().claims.map(\.key.identity) == ["\(Self.claudeSession)/a1"])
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
        let text = (try? String(contentsOf: world.home.url.appending(path: TraceLog.fileName), encoding: .utf8)) ?? ""
        return text.split(separator: "\n").compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
            .filter { $0["event"] as? String == "hook" }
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
