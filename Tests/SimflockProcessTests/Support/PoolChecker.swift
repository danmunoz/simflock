import Foundation
import SimflockCore
import SimflockTestSupport
import Testing

/// The invariants of the busy-mark protocol and the pool's limits (`LimitChecker`). Run after
/// every tier 2 claim test:
///
///     try world.expectSoundPool()
///
/// It first waits for every fake `simctl`/`simslim` process the test started to end (orphans of
/// a killed `claim` included), then runs `simflock status` so reconcile clears dead marks, then
/// compares the state with the fake world and the call log.
extension CommandWorld {
    struct CheckOptions {
        /// A `boot` or `simslim on` with no later `verify` of the same simulator is allowed.
        var allowUnverifiedBoot = false
        /// Busy marks of this process (the test itself, holding a key in flight) are expected.
        var markOwner: Int32?
        /// Claimed simulators must be booted in the fake world.
        var claimsBooted = true
        /// The call log is read from this line on: the test's own setup calls come before it
        /// (`callCount` after setup).
        var firstCall = 0
    }

    /// The number of fake calls so far: pass it as `firstCall` so setup is not checked.
    var callCount: Int { backend.log("calls.jsonl").count }

    /// Records each violated invariant as an issue of the calling test.
    func expectSoundPool(_ options: CheckOptions = CheckOptions(), sourceLocation: SourceLocation = #_sourceLocation) throws {
        let problems = try checkPool(options)
        #expect(problems.isEmpty, "\(problems)", sourceLocation: sourceLocation)
    }

    /// Every violated invariant, as a sentence; empty when the pool is sound.
    func checkPool(_ options: CheckOptions = CheckOptions()) throws -> [String] {
        var errors: [String] = []
        let pids = Set(backend.log("calls.jsonl").compactMap { $0["pid"] as? Int })
        let ended = Self.waitUntil(timeout: 30) { pids.allSatisfy { !processIsAlive(Int32($0)) } }
        if !ended { errors.append("fake simulator processes still run after 30 s") }

        let status = try run(["status"])
        if status.status != 0 { errors.append("status failed: \(status.stderrText)") }
        let state = (try? readState()) ?? State()

        // one claim per simulator, every claim on a recorded simulator.
        let claimed = state.claims.map(\.udid)
        if Set(claimed).count != claimed.count { errors.append("two claims on one simulator: \(claimed)") }
        if Set(state.claims.map(\.key)).count != state.claims.count { errors.append("two claims with one key") }
        if Set(state.claims.map(\.id)).count != state.claims.count { errors.append("two claims with one ID") }
        for claim in state.claims {
            if claim.id.range(of: #"^c-[0-9a-f]{8}$"#, options: .regularExpression) == nil {
                errors.append("claim ID \(claim.id) is not c- and 4 hex digits")
            }
            if !state.simulators.contains(where: { $0.udid == claim.udid }) { errors.append("claim \(claim.id) on a missing simulator") }
        }
        // no busy mark left once every process ended; every record has its UDID.
        for record in state.simulators {
            if let busy = record.busy, busy.owner.pid != options.markOwner {
                errors.append("busy mark left on \(record.name) (\(busy.step.rawValue), pid \(busy.owner.pid))")
            }
            // A reservation (a dead create past its grace) is the one record allowed without a UDID.
            if record.udid == nil, record.busy == nil, record.reservedUntil == nil {
                errors.append("\(record.name) has no UDID after reconcile")
            }
        }

        // the world's simflock simulators are exactly the state's.
        let devices = try backend.stateDevices().filter { ($0["set"] as? String) == "default" }
        let pool = devices.filter { ($0["name"] as? String)?.hasPrefix("simflock ") == true }
        let worldNames = pool.compactMap { $0["name"] as? String }
        if Set(worldNames).count != worldNames.count { errors.append("two simulators with one name: \(worldNames.sorted())") }
        let recorded = state.simulators.filter { $0.udid != nil }
        if Set(worldNames) != Set(recorded.map(\.name)) {
            errors.append("world \(worldNames.sorted()) != state \(recorded.map(\.name).sorted())")
        }
        let byUDID = Dictionary(devices.compactMap { device in (device["udid"] as? String).map { ($0, device) } }, uniquingKeysWith: { a, _ in a })
        for record in recorded {
            guard let device = byUDID[record.udid!] else {
                errors.append("\(record.name) is recorded but not in the world")
                continue
            }
            if record.slimmed, device["disabled"] == nil { errors.append("\(record.name) is recorded slimmed but is stock") }
            // a claim is never on a simulator still marked released and not reset.
            if claimed.contains(record.udid!), record.dirty { errors.append("claimed \(record.name) is still dirty") }
            // a clean, unclaimed, booted simulator looks reset: no user app runs, and the
            // reset's settings are at their defaults.
            if !record.dirty, !claimed.contains(record.udid!), device["state"] as? String == "Booted" {
                errors += Self.resetLeftovers(record.name, device)
            }
            if options.claimsBooted, claimed.contains(record.udid!), device["state"] as? String != "Booted" {
                errors.append("claimed \(record.name) is \(device["state"] ?? "?"), not booted")
            }
        }

        errors += dedicatedErrors(state: state)
        errors += callLogErrors(options)
        // The prepare limit, the count cap and the budget (LimitChecker.swift).
        errors += limitErrors(state: state)
        for note in backend.log("notes.jsonl") where note["note"] as? String == "terminate-not-running" {
            errors.append("terminate of an app that was not running: \(note["args"] ?? "?")")
        }
        return errors
    }

    /// At most one record per project and dedicated set, named `simflock <project> <set>`,
    /// and at most one listed simulator per dedicated name; a dedicated record is never
    /// `evicting`; simflock never deletes or erases a dedicated simulator.
    func dedicatedErrors(state: State) -> [String] {
        var errors: [String] = []
        let dedicated = state.simulators.filter { $0.dedicatedProject != nil }
        var seen: Set<String> = []
        for record in dedicated {
            let key = "\(record.dedicatedProject!)/\(record.set)"
            if !seen.insert(key).inserted { errors.append("two dedicated records for \(key)") }
            if record.name != "simflock \(record.dedicatedProject!) \(record.set)" {
                errors.append("dedicated record \(record.name) is not named for \(key)")
            }
            if ServiceSet(rawValue: record.set)?.isDedicated != true { errors.append("\(record.name) is dedicated in a pool set") }
            if record.isEvicting { errors.append("dedicated \(record.name) is evicting") }
        }
        for record in state.simulators where record.dedicatedProject == nil && ServiceSet(rawValue: record.set)?.isDedicated == true {
            errors.append("\(record.name) of a dedicated set has no project")
        }
        let names = createdNames()
        for call in timedCalls() where ["delete", "erase"].contains(call.step) && !call.byTest {
            if let udid = call.udid, let name = names[udid]?.name, Self.dedicatedSet(of: name) != nil {
                errors.append("simflock ran \(call.step) on the dedicated simulator \(name)")
            }
        }
        let listed = ((try? backend.stateDevices()) ?? []).filter { ($0["set"] as? String) == "default" }
            .compactMap { $0["name"] as? String }.filter { Self.dedicatedSet(of: $0) != nil }
        for name in Set(listed) where listed.filter({ $0 == name }).count > 1 {
            errors.append("\(listed.filter { $0 == name }.count) listed simulators named \(name)")
        }
        return errors
    }

    /// What a reset would have cleared on a fake device.
    static func resetLeftovers(_ name: String, _ device: [String: Any]) -> [String] {
        var errors: [String] = []
        let running = (device["running"] as? [String] ?? []).filter((device["userApps"] as? [String] ?? []).contains)
        if !running.isEmpty { errors.append("clean \(name) still runs \(running)") }
        let settings = device["settings"] as? [String: String] ?? [:]
        let defaults: [String: String] = ["appearance": "light", "content_size": "large", "increase_contrast": "disabled"]
        for (key, value) in settings where defaults[key] != value {
            errors.append("clean \(name) has \(key) \(value)")
        }
        return errors
    }

    /// Never booted stock: the first call that boots a created simulator is `simslim on`. And
    /// every `simctl boot` or `simslim on` of a simulator that still exists is followed by a
    /// `verify` of it.
    private func callLogErrors(_ options: CheckOptions) -> [String] {
        let calls = Array(backend.log("calls.jsonl").dropFirst(options.firstCall))
        var errors: [String] = []
        var created: Set<String> = []
        var booted: Set<String> = []
        let names = Dictionary(
            ((try? backend.stateDevices()) ?? []).compactMap { device -> (String, String)? in
                guard let name = device["name"] as? String, let udid = device["udid"] as? String else { return nil }
                return (name, udid)
            },
            uniquingKeysWith: { a, _ in a }
        )
        for call in calls where call["step"] as? String == "create" {
            if let name = (call["args"] as? [String])?.dropFirst().first, let udid = names[name] { created.insert(udid) }
        }
        for (index, call) in calls.enumerated() {
            guard let step = call["step"] as? String, let args = call["args"] as? [String], args.count >= 2 else { continue }
            let udid = args[1]
            guard ["boot", "bootstatus", "on"].contains(step) else { continue }
            if created.contains(udid), !booted.contains(udid), step != "on" {
                errors.append("\(udid) was booted stock (\(step) before any simslim on)")
            }
            booted.insert(udid)
            // A simulator deleted since cannot be verified any more.
            guard step != "bootstatus", !options.allowUnverifiedBoot, names.values.contains(udid) else { continue }
            let verified = calls[(index + 1)...].contains { later in
                later["step"] as? String == "verify" && (later["args"] as? [String])?.dropFirst().first == udid
            }
            if !verified { errors.append("\(step) of \(udid) is not followed by a verify") }
        }
        return errors
    }

    /// Calls of one fake step (`create`, `on`, `verify`, `boot`, …), optionally on one UDID.
    func calls(_ step: String, udid: String? = nil) -> [[String]] {
        backend.log("calls.jsonl").filter { $0["step"] as? String == step }.compactMap { $0["args"] as? [String] }
            .filter { args in udid.map { args.dropFirst().first == $0 } ?? true }
    }

    /// Waits until the fake has begun a delay of `step` (its `delay` or `delayAfter`).
    func waitForDelay(_ step: String, timeout: Double = 20) -> Bool {
        Self.waitUntil(timeout: timeout) { backend.log("delays.jsonl").contains { $0["step"] as? String == step } }
    }

    /// A fake simulator already slimmed with the catalog's profile of `set`, booted or not.
    @discardableResult
    func slimSimulator(_ name: String, set: ServiceSet = .base, booted: Bool) throws -> String {
        let udid = try createSimulator(name, booted: false)
        let profile = backend.profiles.appending(path: "catalog-\(set.rawValue).json")
        try Data(set.profile.fileContents).write(to: profile)
        let result = try FoundationProcessRunner().run(ProcessRequest(
            executable: backend.simslimPath, arguments: ["on", udid, "--profile", profile.path(percentEncoded: false)],
            environment: backend.environment
        ))
        precondition(result.succeeded, result.stderrText)
        if !booted { try backend.runSimctl(["shutdown", udid]) }
        return udid
    }

    /// The claim key `simflock claim <set>` in this world's checkout gives, with no device or
    /// runtime flag.
    func key(set: String = "base", name: String? = nil, identity: String? = nil) -> ClaimKey {
        ClaimKey(checkout: checkout.path, set: set, name: name, identity: identity)
    }
}
