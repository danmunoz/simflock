/// `--agent <session>/<agent>`: the identity Claude Code's PreToolUse hook appends. `agent` is the
/// hook's `agent_id`, or `main` on the main thread.
public struct AgentArgument: Sendable, Hashable, CustomStringConvertible {
    /// The agent part on Claude Code's main thread, whose hook payload has no `agent_id`.
    public static let mainAgent = "main"
    public static let maxPartLength = 128

    public let session: String
    public let agent: String

    /// Each part is 1 to 128 of `A-Z a-z 0-9 . _ -`.
    public init(session: String, agent: String) throws(SimflockError) {
        try Self.validate(session, part: "session")
        try Self.validate(agent, part: "agent")
        self.session = session
        self.agent = agent
    }

    /// Parses `<session>/<agent>`: exactly one `/`, both parts valid.
    public init(parsing text: String) throws(SimflockError) {
        let parts = text.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else {
            throw Self.invalid(text, "it must be <session>/<agent>, with one '/'")
        }
        do {
            try self.init(session: String(parts[0]), agent: String(parts[1]))
        } catch {
            throw Self.invalid(text, error.message)
        }
    }

    public var description: String { "\(session)/\(agent)" }

    private static func validate(_ value: String, part: String) throws(SimflockError) {
        guard !value.isEmpty else {
            throw SimflockError(.usage, message: "the \(part) part is empty")
        }
        guard value.utf8.count <= maxPartLength else {
            throw SimflockError(.usage, message: "the \(part) part is longer than \(maxPartLength) characters")
        }
        guard value.utf8.allSatisfy(isAllowed) else {
            throw SimflockError(.usage, message: "the \(part) part may hold only letters, digits, '.', '_' and '-'")
        }
    }

    private static func isAllowed(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
             UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "."), UInt8(ascii: "_"), UInt8(ascii: "-"):
            true
        default:
            false
        }
    }

    private static func invalid(_ text: String, _ reason: String) -> SimflockError {
        SimflockError(.usage, message: "--agent '\(text)' is not valid: \(reason).")
    }
}
