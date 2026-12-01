import Foundation
import SimflockCore

/// The invariants `expectSoundPool` checks after every tier 2 test, from the fake's call
/// log (when each call started and ended) and simflock's state and event log:
/// - at most `PoolLimits.prepareLimit` prepares overlapping in time: a prepare runs from its
///   `simctl create` (or, with no create, its `simslim on`) to the end of the first `verify` of
///   that simulator after its `on`; with no such `verify`, to the end of the `on`, or of the
///   `create` when no `on` followed; a call with no logged end (killed) is open until the check.
///   Every `claim` line's `preparesAtOnce`, and the prepare marks in the final state, are at
///   most the limit too;
/// - never more `simflock …` simulators in the default set than `maxSimulators`, counting a
///   simulator from the start of its `create` to the end of its `delete`, nor more records in
///   the final state; a dedicated simulator (`simflock <project> <set>`) is not counted;
/// - no boot or `simslim on` simflock starts takes simflock's own running simulators past the
///   ceiling, unless it is the only one of them running (the first simulator always fits). The
///   budget is soft, so it is not an invariant. A running simulator costs its set's figure when
///   it is named `simflock <set> <n>` (or is a dedicated one), from the start of its boot or `on`
///   until a `shutdown` or `delete` took it down (the fake's `down` note: a failed shutdown frees
///   nothing); simulators simflock does not own never count against the ceiling;
/// - once simflock began a `simctl delete` of a simulator, simflock never boots it or runs
///   `simslim on` on it again, and no claim is on an `evicting` record.
/// The test's own setup calls (`"by":"test"`) are counted but never checked.
extension CommandWorld {
    /// `maxSimulators`, the budget and the ceiling from this world's config file (`auto` is half
    /// the RAM, the ceiling 75 % of it when that is higher), with the RAM the launcher pins.
    var configLimits: PoolLimits {
        let object = (try? JSONSerialization.jsonObject(with: Data(contentsOf: configFile))) as? [String: Any] ?? [:]
        let ram = ramGB.map { UInt64($0 * 1_073_741_824) } ?? (SimflockLauncher.pinsRAM
            ? UInt64(SimflockLauncher.testRAMGB * 1_073_741_824) : ProcessInfo.processInfo.physicalMemory)
        let budget = (object["memoryBudgetGB"] as? NSNumber)?.doubleValue ?? Double(ram) / 1_073_741_824 / 2
        return PoolLimits(
            maxSimulators: (object["maxSimulators"] as? Int) ?? Config.defaultMaxSimulators, budgetGB: budget,
            ceilingGB: PoolLimits.ceiling(budgetGB: budget, physicalMemoryBytes: ram)
        )
    }

    struct Call {
        var pid: Int
        var step: String
        var udid: String?
        var set: String
        var start: Double
        var end: Double?
        var byTest: Bool
        var args: [String]
    }

    /// The fake's calls in the order they started, with their ends where they exited.
    func timedCalls() -> [Call] {
        var ends: [Int: [Double]] = [:]
        for line in backend.log("ends.jsonl") {
            guard let pid = line["pid"] as? Int, let time = line["time"] as? Double else { continue }
            ends[pid, default: []].append(time)
        }
        return backend.log("calls.jsonl").compactMap { line -> Call? in
            guard let step = line["step"] as? String, var args = line["args"] as? [String], let time = line["time"] as? Double
            else { return nil }
            var set = "default"
            if args.first == "--set", args.count >= 2 {
                set = args[1]
                args.removeFirst(2)
            }
            // simctl: <subcommand> <udid> …; simslim: <on|verify> <udid> ….
            let udid = args.count >= 2 && !step.hasPrefix("list") && step != "create" ? args[1] : nil
            // A PID is reused only after the call's process ended; the first end at or after
            // the start is its own.
            let end = (line["pid"] as? Int).flatMap { pid in ends[pid]?.filter { $0 >= time - 0.001 }.min() }
            return Call(
                pid: line["pid"] as? Int ?? 0, step: step, udid: udid, set: set, start: time, end: end,
                byTest: line["by"] as? String == "test", args: args
            )
        }.sorted { $0.start < $1.start }
    }

    /// Every created simulator's name and set, by UDID.
    func createdNames() -> [String: (name: String, set: String)] {
        var names: [String: (String, String)] = [:]
        for note in backend.log("notes.jsonl") where note["note"] as? String == "created" {
            guard let args = note["args"] as? [String], args.count == 3 else { continue }
            names[args[1]] = (args[0], args[2])
        }
        return names
    }

    /// The UDID each `create` call made, by the call's PID.
    func createdByPID() -> [Int: String] {
        var made: [Int: String] = [:]
        for note in backend.log("notes.jsonl") where note["note"] as? String == "created" {
            guard let args = note["args"] as? [String], args.count == 3, let pid = note["pid"] as? Int else { continue }
            made[pid] = args[1]
        }
        return made
    }

    /// When a simulator went down (a `shutdown` or `delete` that took it down).
    func downs() -> [(time: Double, udid: String)] {
        backend.log("notes.jsonl").compactMap { note in
            guard note["note"] as? String == "down", let args = note["args"] as? [String], let udid = args.first,
                  let time = note["time"] as? Double
            else { return nil }
            return (time, udid)
        }.sorted { $0.time < $1.time }
    }

    /// The prepares simflock ran, as (start, end) intervals.
    func prepareIntervals(_ calls: [Call]) -> [(Double, Double)] {
        let now = Date().timeIntervalSince1970
        let made = createdByPID()
        // A `verify` of the simulator after the `on`, before anything else prepares or boots it.
        func end(ofOn index: Int) -> Double {
            let on = calls[index]
            for later in calls[(index + 1)...] where later.udid == on.udid && !later.byTest {
                if later.step == "verify" { return later.end ?? now }
                if ["on", "boot", "create", "delete"].contains(later.step) { break }
            }
            return on.end ?? now
        }
        var intervals: [(Double, Double)] = []
        var counted: Set<Int> = []
        for (index, call) in calls.enumerated() where call.step == "create" && !call.byTest && call.set == "default" {
            guard let udid = made[call.pid],
                  let on = calls[(index + 1)...].firstIndex(where: { $0.step == "on" && $0.udid == udid && !$0.byTest })
            else {
                intervals.append((call.start, call.end ?? now))
                continue
            }
            counted.insert(on)
            intervals.append((call.start, end(ofOn: on)))
        }
        for (index, call) in calls.enumerated() where call.step == "on" && !call.byTest && !counted.contains(index) {
            intervals.append((call.start, end(ofOn: index)))
        }
        return intervals
    }

    func limitErrors(state: State) -> [String] {
        let limits = configLimits
        let calls = timedCalls()
        let names = createdNames()
        var errors: [String] = []

        // Prepares overlapping in time.
        let most = Self.mostAtOnce(prepareIntervals(calls))
        if most > PoolLimits.prepareLimit { errors.append("\(most) prepares overlapped in time") }
        for line in events() where (line["preparesAtOnce"] as? Int ?? 0) > PoolLimits.prepareLimit {
            errors.append("a claim began with \(line["preparesAtOnce"] ?? "?") prepares at once")
        }
        if PoolLimits.prepares(in: state) > PoolLimits.prepareLimit { errors.append("more prepare marks than the limit") }

        // The count cap.
        var count = 0
        var counts: [(Double, Int)] = []
        for call in calls where call.set == "default" {
            // A dedicated simulator (`simflock <project> <set>`) is not counted.
            if call.step == "create", let name = call.args.dropFirst().first, name.hasPrefix("simflock "),
               Self.dedicatedSet(of: name) == nil {
                counts.append((call.start, 1))
            } else if call.step == "delete", let udid = call.udid, let name = names[udid]?.name, name.hasPrefix("simflock "),
                      Self.dedicatedSet(of: name) == nil {
                counts.append((call.end ?? .infinity, -1))
            }
        }
        for (_, change) in counts.sorted(by: { $0.0 != $1.0 ? $0.0 < $1.0 : $0.1 < $1.1 }) {
            count += change
            if count > limits.maxSimulators { errors.append("\(count) pool simulators at once, maxSimulators \(limits.maxSimulators)") }
        }
        if PoolLimits.counted(in: state) > limits.maxSimulators { errors.append("more records than maxSimulators") }

        // The ceiling, at each boot simflock started, over simflock's own simulators.
        var up: [String: Double] = [:]
        var downs = self.downs()
        for call in calls {
            for down in downs where down.time <= call.start { up[down.udid] = nil }
            downs.removeAll { $0.time <= call.start }
            guard let udid = call.udid else { continue }
            switch call.step {
            case "boot", "on":
                let name = names[udid]?.name ?? ""
                guard name.hasPrefix("simflock ") else { continue }
                let cost = Self.cost(ofName: name)
                up[udid] = cost
                let total = up.values.reduce(0, +)
                if !call.byTest, up.count > 1, Budget.centi(total) > Budget.centi(limits.ceilingGB) {
                    errors.append("\(call.step) of \(name) took simflock's running simulators to \(total) GB, ceiling \(limits.ceilingGB) GB")
                }
            default:
                break
            }
        }

        // A delete that began is never undone.
        for (index, call) in calls.enumerated() where call.step == "delete" && !call.byTest {
            for later in calls[(index + 1)...] where later.udid == call.udid && !later.byTest && ["boot", "on"].contains(later.step) {
                errors.append("\(later.step) of \(call.udid ?? "?") after simflock began deleting it")
            }
        }
        let claimedUDIDs = Set(state.claims.map(\.udid))
        for record in state.simulators where record.isEvicting && record.udid.map(claimedUDIDs.contains) == true {
            errors.append("a claim is on \(record.name), which is evicting")
        }
        return errors
    }

    /// The dedicated set of a dedicated simulator's name (`simflock <project> <set>`), else nil;
    /// a pool simulator's name ends in its number (`simflock <set> <n>`).
    static func dedicatedSet(of name: String) -> String? {
        let parts = name.split(separator: " ")
        guard parts.count >= 3, parts[0] == "simflock", let set = ServiceSet(rawValue: String(parts[parts.count - 1])),
              set.isDedicated
        else { return nil }
        return set.rawValue
    }

    /// What a simulator of this name costs: its set's figure when simflock named it, else stock.
    static func cost(ofName name: String) -> Double {
        if let set = dedicatedSet(of: name) { return Budget.cost(of: set) }
        let parts = name.split(separator: " ")
        return parts.count == 3 && parts[0] == "simflock" ? Budget.cost(of: String(parts[1])) : Budget.stockCostGB
    }

    /// The most intervals that hold one instant.
    static func mostAtOnce(_ intervals: [(Double, Double)]) -> Int {
        var edges: [(time: Double, change: Int)] = []
        for (start, end) in intervals {
            edges.append((start, 1))
            edges.append((end, -1))
        }
        // An end before a start at the same instant: touching intervals do not overlap.
        edges.sort { left, right in left.time != right.time ? left.time < right.time : left.change < right.change }
        var current = 0
        var most = 0
        for edge in edges {
            current += edge.change
            most = max(most, current)
        }
        return most
    }
}
