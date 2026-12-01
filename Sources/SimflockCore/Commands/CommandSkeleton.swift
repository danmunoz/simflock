import Foundation

/// The steps every locking command takes: lock, read, list both device sets, reconcile, the
/// command's change, atomic write, append events, unlock, then the slow work reconcile decided.
///
/// Used by `claim`, `release`, `status`, `hook` on `SessionEnd`, `doctor` and `uninstall`. `setup`,
/// `--help`, `--version` and `hook` on `PreToolUse` (or anything it ignores) never build one.
public struct CommandSkeleton: Sendable {
    public struct Context: Sendable {
        /// The command's one reading of the clock, taken under the lock, in whole milliseconds.
        public let now: Date
        public let listings: Listings
        /// This process; the owner of the busy marks it writes.
        public let me: ProcessRef
        public let processes: any ProcessTable
    }

    public let dependencies: Dependencies
    /// The command as the caller typed it (`simflock status --human`): the `next` of a `retry`
    /// error the lock or the listing throws.
    public let commandLine: String

    public init(dependencies: Dependencies, commandLine: String) {
        self.dependencies = dependencies
        self.commandLine = commandLine
    }

    /// Runs `change` under the lock on the reconciled state. When `change` throws, the
    /// reconciled state is still written and its slow work still runs; then the error is thrown.
    public func run<T>(_ change: (inout State, inout [Event], Context) throws -> T) throws -> T {
        try run { (state: inout State, events: inout [Event], _: inout [PostUnlockAction], context: Context) in
            try change(&state, &events, context)
        }
    }

    /// As `run`, and the command adds slow work of its own (a release's reset or shutdown),
    /// already marked `busy` for this process in `state`. It runs after the unlock, after
    /// reconcile's, before `run` returns. A `change` that throws adds none.
    public func run<T>(_ change: (inout State, inout [Event], inout [PostUnlockAction], Context) throws -> T) throws -> T {
        do {
            let store = dependencies.stateStore
            let simctl = dependencies.simctl
            let processes = dependencies.processTable
            let me = processes.currentProcess()
            let (outcome, actions) = try store.withLock { state, events -> (Result<T, any Error>, [PostUnlockAction]) in
                let now = Milliseconds.canonical(dependencies.clock.now())
                let listed = try simctl.listBothSets()
                let listings = Listings(devices: listed.devices, testing: listed.testing)
                let reconciled = Reconcile.run(
                    state, listings: listings, processes: processes, now: now, me: me, timing: dependencies.timing
                )
                state = reconciled.state
                events = reconciled.events
                let context = Context(now: now, listings: listings, me: me, processes: processes)
                do {
                    var actions = reconciled.actions
                    return (.success(try change(&state, &events, &actions, context)), actions)
                } catch {
                    state = reconciled.state
                    events = reconciled.events
                    return (.failure(error), reconciled.actions)
                }
            }
            PostUnlockWork(simctl: simctl, store: store, clock: dependencies.clock, me: me).run(actions)
            return try outcome.get()
        } catch {
            throw withNext(error)
        }
    }

    /// `lock_timeout`, `simctl_timeout` and `preparing` with `next` set to this command: the lock,
    /// `Simctl` and `SimSlim` throw them without one, since they do not know the command. Any other
    /// error is unchanged.
    public func withNext(_ error: any Error) -> any Error {
        guard let error = error as? SimflockError, error.next == nil,
              error.id == .lockTimeout || error.id == .simctlTimeout || error.id == .preparing
        else { return error }
        return SimflockError(error.id, message: error.message, next: commandLine, extras: error.extras)
    }

    /// `simflock` and the arguments, quoted for a POSIX shell where they need it.
    public static func commandLine(_ arguments: [String]) -> String {
        (["simflock"] + arguments.map(shellQuoted)).joined(separator: " ")
    }

    static func shellQuoted(_ argument: String) -> String {
        let plain = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_./=:,@%+")
        if !argument.isEmpty, argument.unicodeScalars.allSatisfy(plain.contains) { return argument }
        return "'" + argument.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
