import Foundation
@testable import SimflockCore
import SimflockTestSupport
import Testing

/// `HookTrace.fields`: the trace's `hook` line for the recorded payloads (`Tests/Fixtures/hooks/`).
@Suite struct HookTraceTests {
    typealias H = HookPayloadTests

    /// The line's fields for a payload, decided as the hook decides it.
    static func fields(
        _ object: [String: Any], sessionEnd: SessionEndHook.Outcome? = nil, seconds: Double = 0.012
    ) throws -> [String: Any]? {
        let payload = try JSONSerialization.data(withJSONObject: object)
        guard let fields = HookTrace.fields(
            payload: payload, decision: HookPayload.decide(payload), sessionEnd: sessionEnd, seconds: seconds
        ) else { return nil }
        return try JSONSerialization.jsonObject(with: Data(JSONValue.object(fields).compact.utf8)) as? [String: Any]
    }

    static func bash(_ name: String, _ command: String) throws -> [String: Any] {
        var object = try H.payload(name)
        var input = try #require(object["tool_input"] as? [String: Any])
        input["command"] = command
        object["tool_input"] = input
        return object
    }

    @Test func aRewrittenPreToolUseGetsALineWithItsSessionAndAgentAndNoCommand() throws {
        let main = try #require(try Self.fields(try Self.bash("claude-pretooluse-main", "simflock claim base")))
        #expect(Set(main.keys) == ["hookEvent", "agent", "session", "agentId", "result", "seconds"])
        #expect(main["hookEvent"] as? String == "PreToolUse" && main["agent"] as? String == "claude-code")
        #expect(main["session"] as? String == "c0de0001-0000-4000-8000-000000000001")
        #expect(main["agentId"] as? String == "main" && main["result"] as? String == "rewrote")
        #expect(main["seconds"] as? Double == 0.012)

        let subagent = try #require(try Self.fields(try Self.bash("claude-pretooluse-subagent", "simflock release --claim c-1")))
        #expect(subagent["agentId"] as? String == "a0000000000000001" && subagent["session"] as? String == H.claudeSession)
    }

    /// The hook runs on every Bash call of every agent: one it leaves alone gets no line.
    @Test func aPreToolUseTheHookLeavesAloneGetsNoLine() throws {
        #expect(try Self.fields(try Self.bash("claude-pretooluse-main", "ls -la")) == nil)
        #expect(try Self.fields(try H.payload("claude-pretooluse-read")) == nil)
        #expect(try Self.fields(try Self.bash("codex-pretooluse-main", "simflock claim base")) == nil)
    }

    @Test func aSessionEndAlwaysGetsALineSayingWhatItDid() throws {
        let payload = try H.payload("claude-sessionend")
        let released = try #require(try Self.fields(payload, sessionEnd: .released(2)))
        #expect(released["hookEvent"] as? String == "SessionEnd" && released["agent"] as? String == "claude-code")
        #expect(released["session"] as? String == H.claudeSession && released["reason"] as? String == "other")
        #expect(released["result"] as? String == "released" && released["claims"] as? Int == 2)

        let none = try #require(try Self.fields(payload, sessionEnd: .noClaims))
        #expect(none["result"] as? String == "no_claims" && none["claims"] == nil && none["error"] == nil)

        let reconciled = try #require(try Self.fields(payload, sessionEnd: .reconciled))
        #expect(reconciled["result"] as? String == "reconciled" && reconciled["claims"] == nil && reconciled["error"] == nil)
        let skipped = try #require(try Self.fields(payload, sessionEnd: .skipped("lock_timeout")))
        #expect(skipped["result"] as? String == "skipped" && skipped["error"] as? String == "lock_timeout")

        let failed = try #require(try Self.fields(payload, sessionEnd: .failed("lock_timeout")))
        #expect(failed["result"] as? String == "failed" && failed["error"] as? String == "lock_timeout")

        let codex = try #require(try Self.fields(try H.payload("codex-sessionend"), sessionEnd: .noClaims))
        #expect(codex["agent"] as? String == "codex" && codex["result"] as? String == "no_claims")
    }

    /// Codex's memory job, and a SessionEnd of no agent the hook knows: seen, and left alone.
    @Test func aSessionEndTheHookIgnoresSaysSo() throws {
        let memory = try #require(try Self.fields(try H.payload("codex-memory-sessionend")))
        #expect(memory["result"] as? String == "ignored" && memory["agent"] as? String == "other")
        #expect(memory["session"] as? String == "019a0011-0000-7000-8000-000000000011")

        var unknown = try H.payload("claude-sessionend")
        unknown["transcript_path"] = "/somewhere/else.txt"
        unknown["prompt_id"] = nil
        let line = try #require(try Self.fields(unknown))
        #expect(line["result"] as? String == "ignored" && line["agent"] is NSNull && line["reason"] as? String == "other")
    }

    @Test func anythingThatIsNotAHookPayloadGetsNoLine() throws {
        for text in ["", "not json", "[]", "{}", #"{"hook_event_name":"Stop","session_id":"s"}"#] {
            let payload = Data(text.utf8)
            #expect(HookTrace.fields(payload: payload, decision: HookPayload.decide(payload), seconds: 0) == nil)
        }
    }
}
