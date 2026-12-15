import Foundation

/// Sessions whose `SessionEnd` hook ran (`State.endedSessions`), so that a `claim` still running
/// when its session ended records no claim for it.
///
/// `/clear` in Claude Code ends a session while its process, the claim's owner, lives on. A
/// `claim` the hook could not see (still before its first lock, or preparing its simulator) would
/// otherwise record its claim under the ended session after the hook ran, and hold the simulator
/// until the lease ends. So the hook records every end, and under the lock a `claim` that began
/// before its session's latest end fails with `session_ended` and leaves the simulator free.
///
/// It compares times, never the session alone: in the Claude desktop app a session goes on
/// under the same ID after a `SessionEnd`, and a claim it makes after the end goes through.
public enum EndedSessions {
    /// How long an end is kept: a lease. No `claim` runs that long.
    public static let keepMilliseconds = ClaimTiming.leaseMilliseconds

    /// Records that `session` ended at `ended`, keeping its latest end, and drops the ends past
    /// `keepMilliseconds`.
    static func record(_ session: String, ended: Date, in state: inout State) {
        var ends = (state.endedSessions ?? []).filter { $0.session != session || $0.ended > ended }
        if !ends.contains(where: { $0.session == session }) {
            ends.append(EndedSession(session: session, ended: ended))
        }
        let oldest = Milliseconds.of(ended) - keepMilliseconds
        ends.removeAll { Milliseconds.of($0.ended) < oldest }
        state.endedSessions = ends.isEmpty ? nil : ends
    }

    /// The end of `key`'s session when that session ended after a claim began at `started`, else
    /// nil. A key with no identity, or a claim with no start, has none.
    static func end(of key: ClaimKey, startedAt started: Date?, in state: State) -> Date? {
        guard let started, let session = ClaimRecord.session(of: key.identity),
              let end = state.endedSessions?.first(where: { $0.session == session })?.ended,
              started < end
        else { return nil }
        return end
    }

    /// The `refusal` event of a claim dropped for its session's end.
    static func refusal(_ key: ClaimKey, ended: Date, udid: String? = nil) -> Event {
        Event.refusal(
            key, reason: ErrorID.sessionEnded.rawValue,
            [("sessionEnded", .string(Milliseconds.format(ended)))] + (udid.map { [("udid", .string($0))] } ?? [])
        )
    }

    /// `session_ended`: the session ended while this claim ran, so no claim was recorded. `next`
    /// is the command without its `--agent`: that names the ended session, and a claim run again
    /// with it would be that session's again. The hook adds the current one.
    static func error(_ request: ClaimRequest, ended: Date) -> SimflockError {
        SimflockError(
            .sessionEnded,
            message: "This claim's session (\(ClaimRecord.session(of: request.key.identity) ?? "")) ended at "
                + "\(Milliseconds.format(ended)) while the claim ran (a /clear, say), so simflock recorded no claim and the "
                + "simulator stays free. If this session still needs a simulator, run `next` (the same claim, without "
                + "--agent).",
            next: withoutAgent(request.commandLine)
        )
    }

    /// `commandLine` (as `CommandSkeleton.commandLine` quotes it) without `--agent <value>` or
    /// `--agent=<value>`.
    static func withoutAgent(_ commandLine: String) -> String {
        commandLine.replacing(/\ --agent(?:=|\ )(?:'[^']*'|\S+)/, with: "")
    }
}
