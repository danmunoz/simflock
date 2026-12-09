import Foundation

/// The time limits of claims and of reconcile's orphan rule, in seconds. Tests shorten them
/// through the test-only `SIMFLOCK_TIMING` instead of sleeping through the real ones.
public struct Timing: Sendable, Equatable {
    /// How long `claim` waits for its own key in progress (then `preparing`), or for a prepare
    /// slot, room under `maxSimulators` or room in the memory budget (then `pool_busy` or
    /// `budget_full`). Measured with the time each pass reads under the lock.
    public var claimWait: Double = 30
    /// How often a waiting `claim` takes the lock again to look.
    public var claimPoll: Double = 1
    /// How long a dead `create` mark stays while no simulator has its name: `simctl create`
    /// takes about a second.
    public var createGrace: Double = 30
    /// How long a dead `slim` mark stays while its simulator is not up: an orphaned `simslim on`
    /// runs until SimSlim's own boot limit ends it, so that limit plus the kill grace and margin.
    public var slimGrace: Double = Timing.simslimBootLimit + Timing.killGrace + Timing.graceMargin
    /// How long a name-only record past its create grace keeps its name reserved, counted from
    /// its mark's start: an orphaned `simctl create` that finishes within it is adopted.
    public var reservation: Double = 3600
    /// The time limit of each reset call (`listapps`, `spawn … launchctl list`, `terminate`, a
    /// setting): one takes 0.1 to 1.6 s; an idle `terminate` took 11 s; 6.2 s on a Mac slowed by
    /// a security scanner (2026-12-02). Limits are hang guards, set well above the slowest seen.
    public var resetCallTimeout: Double = 30
    /// The time limit of `simctl shutdown`: 2.5 to 3.5 s measured; 10.7 s on a slowed Mac.
    public var shutdownTimeout: Double = 45
    /// The time limit of `simctl erase`: 0.3 s measured.
    public var eraseTimeout: Double = 20
    /// The time limit of `simctl delete` (an eviction): 0.14 to 0.17 s idle, not yet
    /// measured under load, so the same limit as `erase`, the other call that removes a
    /// simulator's data.
    public var deleteTimeout: Double = 20
    /// The time limit of `simctl create`: about a second measured.
    public var createTimeout: Double = 120
    /// The time limit of `simctl boot` and of `simctl bootstatus -b`, each: `bootstatus` took up
    /// to 115 s on a slowed Mac. The same as SimSlim's boot limit.
    public var bootTimeout: Double = Timing.simslimBootLimit
    /// The time limit of `simslim on`: a backstop over SimSlim's own limits
    /// (`simslimBootLimit`, `simslimSpawnLimit`), which judge a stall; 23 to 75 s measured idle,
    /// 82 to 202 s on a Mac slowed by a security scanner.
    public var slimTimeout: Double = Timing.simslimBootLimit + 60
    /// The time limit of `simslim verify`.
    public var verifyTimeout: Double = 60
    /// How long the SessionEnd hook waits for the state lock. Short: the agent may be exiting, and
    /// claim owner's exit and the lease end the claims anyway.
    public var hookLockDeadline: Double = 5
    /// How long the SessionEnd hook waits for the lock when it only reconciles what another
    /// session left overdue: 0, a try-lock. A held lock means a process is already reconciling,
    /// and a burst of session ends must not queue for it.
    public var hookReconcileLockDeadline: Double = 0
    /// Test-only: replaces the three derived graces below (`resetGrace` in `SIMFLOCK_TIMING`).
    public var graceOverride: Double?

    /// SimSlim's `--boot-timeout`: the most `simslim on` may take to boot and reconfigure.
    public static let simslimBootLimit = 600.0
    /// SimSlim's `--spawn-timeout`: the most one `launchctl` transition inside the simulator may
    /// take. A slim that stops making progress fails at this limit, not at the boot limit.
    public static let simslimSpawnLimit = 120.0

    /// What a timed-out call gets between SIGTERM and SIGKILL (`FoundationProcessRunner`).
    public static let killGrace = 1.0
    /// Slack over a call's own limit before reconcile gives its orphan up.
    public static let graceMargin = 2.0

    /// How long a dead `reset` mark stays after its last `simctl` call began: that call may still
    /// run in its orphaned child and must not land on the next claimant's app. No call outlives
    /// its time limit plus the kill grace, so: `resetCallTimeout` + 1 + 2 = 15 s.
    public var resetGrace: Double { graceOverride ?? resetCallTimeout + Self.killGrace + Self.graceMargin }
    /// The same for a dead `erase` mark, whose last call is a `shutdown` or an `erase`: 23 s.
    public var eraseGrace: Double {
        graceOverride ?? max(shutdownTimeout, eraseTimeout) + Self.killGrace + Self.graceMargin
    }
    /// The same for a dead `evict` mark (an eviction before its delete), whose last call is a
    /// `shutdown`: 23 s. Past it the victim returns to the pool. A dead `delete` mark has no
    /// grace: nothing bounds an orphaned `simctl delete` (the limit is the live parent's), so its
    /// victim never returns to the pool (`SimulatorRecord.evicting`).
    public var evictGrace: Double {
        graceOverride ?? shutdownTimeout + Self.killGrace + Self.graceMargin
    }

    public init() {}

    public static let standard = Timing()

    /// Test-only: a JSON object with any of the keys above, for example `{"claimWait": 3}`.
    public static let overrideVariable = "SIMFLOCK_TIMING"

    /// The standard timing, with `SIMFLOCK_TIMING`'s values over it. An unreadable value is
    /// `setup`: a test that set it wrong must not run with the real limits.
    public static func from(environment: some Environment) throws(SimflockError) -> Timing {
        var timing = Timing()
        guard let text = environment.value(overrideVariable), !text.isEmpty else { return timing }
        guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
            throw SimflockError(.setup, message: "\(overrideVariable) is not a JSON object.")
        }
        for (key, value) in object {
            guard let seconds = (value as? NSNumber)?.doubleValue, seconds >= 0 else {
                throw SimflockError(.setup, message: "\(overrideVariable) has \"\(key)\" that is not a number of seconds.")
            }
            switch key {
            case "claimWait": timing.claimWait = seconds
            case "claimPoll": timing.claimPoll = seconds
            case "createGrace": timing.createGrace = seconds
            case "slimGrace": timing.slimGrace = seconds
            case "reservation": timing.reservation = seconds
            case "resetGrace": timing.graceOverride = seconds
            case "resetCallTimeout": timing.resetCallTimeout = seconds
            case "shutdownTimeout": timing.shutdownTimeout = seconds
            case "eraseTimeout": timing.eraseTimeout = seconds
            case "deleteTimeout": timing.deleteTimeout = seconds
            case "createTimeout": timing.createTimeout = seconds
            case "bootTimeout": timing.bootTimeout = seconds
            case "slimTimeout": timing.slimTimeout = seconds
            case "verifyTimeout": timing.verifyTimeout = seconds
            case "hookLockDeadline": timing.hookLockDeadline = seconds
            case "hookReconcileLockDeadline": timing.hookReconcileLockDeadline = seconds
            default: throw SimflockError(.setup, message: "\(overrideVariable) has an unknown key \"\(key)\".")
            }
        }
        return timing
    }
}
