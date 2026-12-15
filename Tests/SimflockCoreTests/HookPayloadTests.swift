import Foundation
@testable import SimflockCore
import SimflockTestSupport
import Testing

/// `HookPayload.decide` on the recorded payloads (scrubbed, `Tests/Fixtures/hooks/`) and
/// on everything else stdin may hold.
@Suite struct HookPayloadTests {
    static let claudeSession = "c0de0003-0000-4000-8000-000000000003"

    static func payload(_ name: String) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Fixture.data("hooks/\(name).json")) as? [String: Any])
    }

    static func decide(_ object: [String: Any]) throws -> HookDecision {
        HookPayload.decide(try JSONSerialization.data(withJSONObject: object))
    }

    static func decide(_ name: String, command: String) throws -> HookDecision {
        var object = try payload(name)
        var input = try #require(object["tool_input"] as? [String: Any])
        input["command"] = command
        object["tool_input"] = input
        return try decide(object)
    }

    /// The one printed line, decoded, with the checks every PreToolUse answer must pass: one
    /// compact line, one object, the hook output shape Claude Code reads.
    static func answer(_ decision: HookDecision) throws -> [String: Any] {
        guard case let .print(line) = decision else {
            Issue.record("expected a rewrite, got \(decision)")
            throw CancellationError()
        }
        #expect(line.hasSuffix("\n") && !line.dropLast().contains("\n"))
        let object = try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        #expect(Set(object.keys) == ["hookSpecificOutput"])
        let specific = try #require(object["hookSpecificOutput"] as? [String: Any])
        // No permissionDecision: the rewrite never approves a command by itself.
        #expect(Set(specific.keys) == ["hookEventName", "updatedInput"])
        #expect(specific["hookEventName"] as? String == "PreToolUse")
        return try #require(specific["updatedInput"] as? [String: Any])
    }

    @Test func claudeMainSessionGetsMain() throws {
        let input = try Self.answer(HookPayload.decide(Fixture.data("hooks/claude-pretooluse-main.json")))
        #expect(input["command"] as? String == "/Users/tester/bin/simflock claim app --agent c0de0001-0000-4000-8000-000000000001/main")
        #expect(input["description"] as? String == "Run simflock claim app (step 1)")
        #expect(input["timeout"] as? Int == HookPayload.claimTimeoutMilliseconds)
        #expect(input.count == 3)
    }

    /// A `simflock claim` call waits up to Claude Code's maximum rather than moving to the
    /// background at the 120 s default; other simflock commands keep their timeout.
    @Test(arguments: [
        // (tool input timeout, run_in_background, command, expected timeout; nil: key absent)
        (nil, false, "simflock claim base", 600_000),
        (120_000, false, "simflock claim base", 600_000),
        (900_000, false, "simflock claim base", 900_000),
        (nil, false, "simflock claim base --agent s/main", 600_000),
        (nil, false, "if true; then simflock claim base; fi", 600_000),
        (nil, false, "rtk proxy simflock claim base", 600_000),
        (nil, true, "simflock claim base", nil),
        (nil, false, "simflock status", nil),
        (nil, false, "simflock release --claim c-1", nil),
        (nil, false, "echo simflock claim base", nil),
    ] as [(Int?, Bool, String, Int?)])
    func aClaimGetsTheLongTimeout(_ timeout: Int?, _ background: Bool, _ command: String, _ expected: Int?) throws {
        var object = try Self.payload("claude-pretooluse-main")
        var input: [String: Any] = ["command": command, "description": "d"]
        if let timeout { input["timeout"] = timeout }
        if background { input["run_in_background"] = true }
        object["tool_input"] = input
        let decision = try Self.decide(object)
        if case .nothing = decision {
            // Nothing to change: no rewrite, and the timeout stays as it was.
            #expect(expected == timeout)
            return
        }
        let answered = try Self.answer(decision)
        #expect(answered["timeout"] as? Int == expected)
        #expect(answered["description"] as? String == "d")
        if command.contains("--agent") {
            // An `--agent` of another session: its value replaced, nothing inserted.
            let session = try #require(object["session_id"] as? String)
            #expect(answered["command"] as? String == command.replacingOccurrences(of: "s/main", with: "\(session)/main"))
        } else if command.hasPrefix("if ") {
            // Nothing inserted: only the timeout changed.
            #expect(answered["command"] as? String == command)
        }
    }

    @Test func claudeSubagentGetsItsAgentID() throws {
        let input = try Self.answer(HookPayload.decide(Fixture.data("hooks/claude-pretooluse-subagent.json")))
        #expect(input["command"] as? String == "simflock claim app --name onboarding --agent \(Self.claudeSession)/a0000000000000001")
        #expect(input["description"] as? String == "Claim a simulator")
    }

    @Test(arguments: ["claude-pretooluse-other", "claude-pretooluse-read", "claude-pretooluse-rtk"])
    func notASimflockCommandIsLeftAlone(_ name: String) throws {
        #expect(HookPayload.decide(Fixture.data("hooks/\(name).json")) == .nothing)
    }

    @Test func aWrappedCommandIsRewritten() throws {
        let input = try Self.answer(try Self.decide("claude-pretooluse-rtk", command: "rtk proxy simflock status"))
        #expect(input["command"] as? String == "rtk proxy simflock status --agent c0de0008-0000-4000-8000-000000000008/main")
    }

    @Test func aChainIsRewrittenWhereSimflockRuns() throws {
        let input = try Self.answer(try Self.decide(
            "claude-pretooluse-subagent", command: "cd app && simflock claim base > out.json 2>&1; cat out.json | jq .udid"
        ))
        #expect(input["command"] as? String
            == "cd app && simflock claim base --agent \(Self.claudeSession)/a0000000000000001 > out.json 2>&1; cat out.json | jq .udid")
    }

    /// Every other tool input field comes back unchanged (`updatedInput` replaces the input).
    @Test func otherToolInputFieldsAreKept() throws {
        var object = try Self.payload("claude-pretooluse-main")
        object["tool_input"] = ["command": "simflock status", "description": "d", "timeout": 600_000, "run_in_background": true]
        let input = try Self.answer(try Self.decide(object))
        #expect(input["description"] as? String == "d" && input["timeout"] as? Int == 600_000)
        #expect(input["run_in_background"] as? Bool == true && input.count == 4)
    }

    @Test(arguments: ["codex-pretooluse-main", "codex-pretooluse-subagent"])
    func codexPreToolUseGetsNothing(_ name: String) throws {
        // Codex does not apply updatedInput and logs the hook as failed.
        #expect(HookPayload.decide(Fixture.data("hooks/\(name).json")) == .nothing)
    }

    @Test func claudeSessionEndReleasesItsSession() {
        #expect(HookPayload.decide(Fixture.data("hooks/claude-sessionend.json"))
            == .sessionEnd(session: Self.claudeSession, agent: .claudeCode))
    }

    @Test func claudeSessionEndWithoutPromptIDIsStillClaude() throws {
        // One recorded Claude SessionEnd had no prompt_id; its transcript is <session>.jsonl.
        var object = try Self.payload("claude-sessionend")
        object["prompt_id"] = nil
        #expect(try Self.decide(object) == .sessionEnd(session: Self.claudeSession, agent: .claudeCode))
    }

    @Test func codexSessionEndReleasesItsSession() {
        #expect(HookPayload.decide(Fixture.data("hooks/codex-sessionend.json"))
            == .sessionEnd(session: "019a000a-0000-7000-8000-00000000000a", agent: .codex))
    }

    /// Codex's memory job ends as a session of its own: it gets nothing, so it never
    /// takes the lock, and the real session's claims are released only by the real SessionEnd.
    @Test func codexMemoryJobSessionEndGetsNothing() {
        #expect(HookPayload.decide(Fixture.data("hooks/codex-memory-sessionend.json")) == .nothing)
    }

    @Test func aPayloadThatMatchesNeitherAgentGetsNothing() throws {
        for name in ["claude-pretooluse-main", "claude-sessionend", "codex-sessionend"] {
            var object = try Self.payload(name)
            object["transcript_path"] = nil
            #expect(try Self.decide(object) == .nothing, "\(name) without transcript_path")
        }
        var bash = try Self.payload("claude-pretooluse-main")
        bash["tool_use_id"] = nil
        #expect(try Self.decide(bash) == .nothing)
        var end = try Self.payload("claude-sessionend")
        end["prompt_id"] = nil
        end["transcript_path"] = "/Users/tester/elsewhere/transcript.jsonl"
        #expect(try Self.decide(end) == .nothing)
        var turn = try Self.payload("codex-pretooluse-main")
        turn["turn_id"] = 7
        #expect(try Self.decide(turn) == .nothing)
        // A memory-job shape with a turn_id is not the memory job's SessionEnd.
        var memory = try Self.payload("codex-memory-sessionend")
        memory["turn_id"] = "x"
        #expect(try Self.decide(memory) == .nothing)
    }

    @Test(arguments: [
        "", "a b", "a/b", "a;rm -rf x", "a$(x)", "a`x`", "a'b", "a\"b", "a\nb", "ü", String(repeating: "a", count: 129),
    ])
    func anAgentIDOutsideTheGrammarMeansNoRewrite(_ bad: String) throws {
        var object = try Self.payload("claude-pretooluse-subagent")
        object["agent_id"] = bad
        #expect(try Self.decide(object) == .nothing)
        var session = try Self.payload("claude-pretooluse-main")
        session["session_id"] = bad
        #expect(try Self.decide(session) == .nothing)
        var end = try Self.payload("codex-sessionend")
        end["session_id"] = bad
        #expect(try Self.decide(end) == .nothing)
    }

    @Test func aLongestValidAgentIDIsUsed() throws {
        var object = try Self.payload("claude-pretooluse-subagent")
        let id = String(repeating: "a", count: 128)
        object["agent_id"] = id
        let input = try Self.answer(try Self.decide(object))
        #expect((input["command"] as? String)?.hasSuffix("--agent \(Self.claudeSession)/\(id)") == true)
    }

    @Test func aNullAgentIDIsTheMainThread() throws {
        var object = try Self.payload("claude-pretooluse-main")
        object["agent_id"] = NSNull()
        let input = try Self.answer(try Self.decide(object))
        #expect((input["command"] as? String)?.hasSuffix("/main") == true)
    }

    @Test(arguments: [0, 1.5, true] as [any Sendable])
    func anAgentIDThatIsNotAStringMeansNoRewrite(_ value: any Sendable) throws {
        var object = try Self.payload("claude-pretooluse-subagent")
        object["agent_id"] = value
        #expect(try Self.decide(object) == .nothing)
    }

    @Test func garbageGetsNothing() {
        let samples: [Data] = [
            Data(), Data("\n".utf8), Data("garbage".utf8), Data("{".utf8), Data("null".utf8), Data("[]".utf8),
            Data("[{\"hook_event_name\":\"PreToolUse\"}]".utf8), Data("\"PreToolUse\"".utf8), Data("42".utf8),
            Data([0xFF, 0xFE, 0x00, 0x80]), Data("{\"hook_event_name\":\"PreToolUse\",\"tool_input\":\"\u{FFFD}\"}".utf8),
            Data(repeating: 0x7B, count: 10_000_000), Data(repeating: UInt8(ascii: "["), count: 500_000),
            Data(String(repeating: #"{"a":"#, count: 100_000).utf8),
        ]
        for sample in samples {
            #expect(HookPayload.decide(sample) == .nothing, "\(sample.prefix(40))")
        }
    }

    @Test func invalidUTF8InsideTheJSONGetsNothing() throws {
        var bytes = Array(try JSONSerialization.data(withJSONObject: try Self.payload("claude-pretooluse-main")))
        let index = try #require(bytes.firstIndex(of: UInt8(ascii: "/")))
        bytes[index] = 0xC3
        #expect(HookPayload.decide(Data(bytes)) == .nothing)
    }

    @Test func aPayloadOverTheLimitIsNotRead() throws {
        var object = try Self.payload("claude-pretooluse-main")
        object["padding"] = String(repeating: "x", count: HookPayload.maxBytes)
        #expect(try Self.decide(object) == .nothing)
    }

    @Test func missingOrWrongFieldsGetNothing() throws {
        let base = try Self.payload("claude-pretooluse-main")
        let changes: [(String, Any?)] = [
            ("hook_event_name", nil), ("hook_event_name", "PostToolUse"), ("hook_event_name", "SubagentStop"),
            ("hook_event_name", "pretooluse"), ("hook_event_name", 1), ("tool_name", "bash"), ("tool_name", "Read"),
            ("tool_name", nil), ("tool_input", nil), ("tool_input", "simflock claim"), ("tool_input", ["cmd": "simflock claim"]),
            ("tool_input", ["command": 1]), ("session_id", nil), ("session_id", 1), ("session_id", NSNull()),
        ]
        for (key, value) in changes {
            var object = base
            object[key] = value
            #expect(try Self.decide(object) == .nothing, "\(key) = \(String(describing: value))")
        }
        for event in ["SessionStart", "Stop", "SubagentStart", "SubagentStop", "UserPromptSubmit", "Notification"] {
            var object = try Self.payload("claude-sessionend")
            object["hook_event_name"] = event
            #expect(try Self.decide(object) == .nothing, "\(event)")
        }
    }

    @Test func aHugeCommandIsLeftAloneQuickly() throws {
        let command = "simflock claim base " + String(repeating: "--name x ", count: 100_000)
        let started = Date()
        #expect(try Self.decide("claude-pretooluse-main", command: command) == .nothing)
        #expect(Date().timeIntervalSince(started) < 2)
    }
}
