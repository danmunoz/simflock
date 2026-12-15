/// What the agent does after a failure. The exit code repeats it.
public enum ErrorAction: String, Sendable, CaseIterable {
    case retry
    case tellOwner = "tell_owner"
    case fixCommand = "fix_command"
    case reportBug = "report_bug"

    public var exitCode: Int32 {
        switch self {
        case .retry: 10
        case .tellOwner: 12
        case .fixCommand: 64
        case .reportBug: 1
        }
    }
}

/// Every stable error identifier simflock prints.
public enum ErrorID: String, Sendable, CaseIterable {
    // retry
    case poolBusy = "pool_busy"
    case budgetFull = "budget_full"
    /// macOS reports memory pressure: no boot until it eases.
    case memoryPressure = "memory_pressure"
    case preparing
    case lockTimeout = "lock_timeout"
    case simctlTimeout = "simctl_timeout"
    /// The claim's session ended while it ran: no claim was recorded (`EndedSessions`).
    case sessionEnded = "session_ended"
    // tell_owner
    /// Xcode, `simctl`, a runtime or SimSlim is missing, or `config.json` is invalid.
    case setup
    case sandboxed
    case manifestInvalid = "manifest_invalid"
    /// Create, slim or verify failed, and the next `claim` cannot continue it.
    case prepareFailed = "prepare_failed"
    case eraseDedicated = "erase_dedicated"
    case dedicatedRuntimeMissing = "dedicated_runtime_missing"
    /// `uninstall` while claims are live, without `--force`.
    case claimsLive = "claims_live"
    /// `uninstall` run from inside an agent session: only the owner runs it.
    case ownerOnly = "owner_only"
    // fix_command
    case usage
    // report_bug
    /// Any error simflock did not choose.
    case `internal`

    public var action: ErrorAction {
        switch self {
        case .poolBusy, .budgetFull, .memoryPressure, .preparing, .lockTimeout, .simctlTimeout, .sessionEnded:
            .retry
        case .setup, .sandboxed, .manifestInvalid, .prepareFailed, .eraseDedicated,
            .dedicatedRuntimeMissing, .claimsLive, .ownerOnly:
            .tellOwner
        case .usage:
            .fixCommand
        case .internal:
            .reportBug
        }
    }

    public var exitCode: Int32 { action.exitCode }
}

/// A failure simflock reports: one JSON object on stderr and the action's exit code.
public struct SimflockError: Error, Sendable, Equatable {
    /// Keys the error object always owns; extras cannot replace them.
    public static let reservedKeys: Set<String> = ["error", "action", "message", "next"]

    public let id: ErrorID
    /// For people; carries anything the user must do.
    public let message: String
    /// A command the agent can run as written, or nil.
    public let next: String?
    /// Further fields such as `holders`, `sets` or `runtimes`, printed after the fixed ones.
    public let extras: [(String, JSONValue)]

    public init(_ id: ErrorID, message: String, next: String? = nil, extras: [(String, JSONValue)] = []) {
        precondition(
            extras.allSatisfy { !Self.reservedKeys.contains($0.0) },
            "SimflockError extras must not use a reserved key"
        )
        self.id = id
        self.message = message
        self.next = next
        self.extras = extras
    }

    public var action: ErrorAction { id.action }
    public var exitCode: Int32 { id.exitCode }

    public var json: JSONValue {
        var pairs: [(String, JSONValue)] = [
            ("error", .string(id.rawValue)),
            ("action", .string(action.rawValue)),
            ("message", .string(message)),
        ]
        if let next { pairs.append(("next", .string(next))) }
        pairs.append(contentsOf: extras)
        return .object(pairs)
    }

    public static func == (lhs: SimflockError, rhs: SimflockError) -> Bool {
        lhs.json == rhs.json
    }
}
