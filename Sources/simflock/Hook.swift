import ArgumentParser
import Foundation
import SimflockCore

/// `simflock hook`: reads one hook payload on stdin. It always exits 0 and prints nothing on
/// stderr: a hook that fails must never block or disturb the agent.
struct HookCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "hook",
        abstract: "Run as a Claude Code or Codex hook; reads the hook JSON on stdin.",
        discussion: "For Claude Code's PreToolUse and SessionEnd hooks and Codex's SessionEnd hook; not for agents or "
            + "people to run. It always exits 0 and prints nothing on stderr. On SessionEnd it releases the session's "
            + "claims and records the end, so that a claim of the session still running records none; with none, it reconciles (one try at the lock; skipped quietly when it is held) when another session's lease has lapsed or a "
            + "warm simulator is past its window. With the trace on (\"trace\": true in the config file) it writes a hook line to trace.jsonl for every "
            + "SessionEnd and for each PreToolUse it rewrote. simflock setup --help shows the hook entries."
    )

    func run() {
        let started = Date()
        let payload = StandardInput.read(limit: HookPayload.maxBytes)
        let decision = HookPayload.decide(payload)
        var sessionEnd: SessionEndHook.Outcome?
        switch decision {
        case .nothing:
            break
        case let .print(line):
            StandardOutput.writeIgnoringErrors(line)
        case let .sessionEnd(session, agent):
            do {
                sessionEnd = SessionEndHook.run(try Live.dependencies(), session: session, agent: agent)
            } catch {
                sessionEnd = .failed(Output.simflockError(for: error).id.rawValue)
            }
        }
        // With the trace on only: what this hook did (`HookTrace`).
        guard let trace = Live.trace,
              let fields = HookTrace.fields(
                  payload: payload, decision: decision, sessionEnd: sessionEnd,
                  seconds: TraceLog.seconds(from: started, to: Date())
              )
        else { return }
        trace.write("hook", fields)
    }
}

/// The hook's stdout, which the agent may have closed.
enum StandardOutput {
    /// Writes `text`; a write that fails (a closed pipe: `EPIPE` with no SIGPIPE, since
    /// `F_SETNOSIGPIPE` is set first) is dropped, and the hook still exits 0. Not `FileHandle`,
    /// which raises an exception on a failed write.
    static func writeIgnoringErrors(_ text: String) {
        _ = fcntl(STDOUT_FILENO, F_SETNOSIGPIPE, 1)
        var bytes = Array(text.utf8)[...]
        while !bytes.isEmpty {
            let written = bytes.withUnsafeBytes { Darwin.write(STDOUT_FILENO, $0.baseAddress, $0.count) }
            if written < 0, errno == EINTR { continue }
            guard written > 0 else { return }
            bytes = bytes.dropFirst(written)
        }
    }
}

/// The hook's stdin.
enum StandardInput {
    /// All of stdin, or empty when it is a terminal or holds more than `limit` bytes. It reads
    /// to the end either way, so the agent writing the payload never meets a closed pipe.
    static func read(limit: Int) -> Data {
        guard isatty(STDIN_FILENO) == 0 else { return Data() }
        var data = Data()
        var tooLarge = false
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(STDIN_FILENO, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { break }
            if !tooLarge {
                data.append(contentsOf: buffer[0..<count])
                if data.count > limit {
                    tooLarge = true
                    data = Data()
                }
            }
        }
        return tooLarge ? Data() : data
    }
}
