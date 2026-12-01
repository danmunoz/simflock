import Foundation

/// The reset on release: only what would confuse the next
/// claimant. On a booted simulator, in order:
///
/// 1. `simctl listapps`: the user apps (`ApplicationType = User`).
/// 2. `simctl spawn <udid> launchctl list`: the apps running now.
/// 3. `simctl terminate` of each user app that runs, and of no other: a `terminate` of an app
///    that is not running took 11 s. One that stopped in between exits 3 and is fine.
/// 4. `status_bar clear`, `location clear`, appearance light, content size `large`, increase
///    contrast off.
///
/// It runs outside the lock, under a `busy` mark with step `reset`. `before` runs before each
/// call that changes the simulator (3 and 4); the caller restamps the mark's `started` there, so
/// an orphaned call of a killed reset is waited for (`Timing.resetGrace`), and stops the reset
/// by throwing when the mark is no longer its own.
struct ResetWork {
    let simctl: Simctl

    struct Report: Sendable, Equatable {
        /// The user apps a `terminate` stopped.
        var terminated: [String]
        /// Every user app installed (step 1): recorded as the simulator's `apps`, the hint
        /// `claim --app` matches on.
        var installed: [String] = []
    }

    func run(_ udid: String, before: () throws -> Void) throws -> Report {
        let userApps = try simctl.userApps(udid)
        let running = userApps.isEmpty ? [] : try simctl.runningApps(udid)
        var terminated: [String] = []
        for step in Simctl.resetSteps(userApps: userApps, running: running) {
            try before()
            let outcome = try simctl.reset(step, udid: udid)
            if case let .terminate(bundleID) = step, outcome == .done { terminated.append(bundleID) }
        }
        return Report(terminated: terminated, installed: userApps)
    }
}

extension Event {
    /// `reset`: `udid`, `name`, `reason` (`release`, `claim`), then `result` (`done` with
    /// `terminated`, or `failed` with `message`) and `seconds`.
    static func reset(udid: String, name: String, reason: String, outcome: Result<ResetWork.Report, SimflockError>, seconds: Double) -> Event {
        var fields: [(String, JSONValue)] = [("udid", .string(udid)), ("name", .string(name)), ("reason", .string(reason))]
        switch outcome {
        case let .success(report):
            fields += [("result", "done"), ("terminated", .array(report.terminated.map(JSONValue.string)))]
        case let .failure(error):
            fields += [("result", "failed"), ("message", .string(error.message))]
        }
        fields.append(("seconds", .double(seconds)))
        return Event(.reset, fields: fields)
    }
}
