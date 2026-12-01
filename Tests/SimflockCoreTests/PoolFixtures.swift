import Foundation
import SimflockCore
import SimflockTestSupport

/// Hand-built state, listings and processes for reconcile and the command skeleton.
enum Pool {
    static let deviceType = "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro"
    static let runtime = "com.apple.CoreSimulator.SimRuntime.iOS-27-2"
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    /// simflock itself.
    static let me = ProcessEntry(pid: 1000, parentPID: 1, startMicroseconds: 1_799_999_000_000_000, name: "simflock")
    /// An agent that owns claims.
    static let agent = ProcessEntry(pid: 4242, parentPID: 1, startMicroseconds: 1_799_990_000_000_000, name: "2.1.317")

    static func udid(_ number: Int) -> String {
        String(format: "00000000-0000-4000-8000-%012d", number)
    }

    static func record(
        _ number: Int, set: String = "base", udid: String?? = nil, busy: BusyMark? = nil, warmSince: Date? = nil,
        lastReleased: Date? = nil, dirty: Bool = false, dedicated: String? = nil
    ) -> SimulatorRecord {
        SimulatorRecord(
            udid: udid ?? Self.udid(number), name: "simflock \(set) \(number)", set: set, deviceType: deviceType,
            runtime: runtime, dedicatedProject: dedicated, lastReleased: lastReleased, slimmed: true, dirty: dirty,
            busy: busy, warmSince: warmSince
        )
    }

    static func listed(_ number: Int, _ state: SimulatorState, name: String? = nil, set: String = "base") -> ListedSimulator {
        ListedSimulator(
            udid: udid(number), name: name ?? "simflock \(set) \(number)", state: state, deviceType: deviceType,
            runtime: runtime, dataPathSize: 500_000_000
        )
    }

    static func listings(_ devices: [ListedSimulator], testing: [ListedSimulator] = []) -> Listings {
        Listings(devices: DeviceListing(set: .default, simulators: devices), testing: DeviceListing(set: .testing, simulators: testing))
    }

    static func claim(
        _ number: Int, id: String? = nil, owner: ProcessEntry = agent, leaseEnd: Date = now.addingTimeInterval(3600)
    ) -> ClaimRecord {
        ClaimRecord(
            id: id ?? String(format: "c-%08x", number),
            key: ClaimKey(checkout: "/Users/tester/Repos/app", set: "base", identity: "s1/main"),
            udid: udid(number), owner: ProcessRef(owner), leaseEnd: leaseEnd
        )
    }

    static func busy(_ step: BusyStep, owner: ProcessEntry, started: Date = now.addingTimeInterval(-30)) -> BusyMark {
        BusyMark(owner: ProcessRef(owner), step: step, prepare: step == .create || step == .slim, started: started)
    }

    static func table(_ entries: ProcessEntry...) -> FakeProcessTable {
        FakeProcessTable(currentPID: me.pid, entries: [me] + entries)
    }

    static func reconcile(
        _ state: State, _ listings: Listings, table: FakeProcessTable = table(agent), at time: Date = now
    ) -> ReconcileOutcome {
        Reconcile.run(state, listings: listings, processes: table, now: time, me: ProcessRef(me))
    }

    /// `simctl list -j devices` output for these simulators.
    static func listingJSON(_ simulators: [ListedSimulator]) -> Data {
        var byRuntime: [String: [[String: Any]]] = [:]
        for simulator in simulators {
            var entry: [String: Any] = [
                "udid": simulator.udid, "name": simulator.name, "state": simulator.state.description,
                "deviceTypeIdentifier": simulator.deviceType, "isAvailable": simulator.isAvailable,
            ]
            if let size = simulator.dataPathSize { entry["dataPathSize"] = size }
            byRuntime[simulator.runtime, default: []].append(entry)
        }
        return try! JSONSerialization.data(withJSONObject: ["devices": byRuntime])
    }
}

extension Event {
    /// The event as its line's fields, with the kind first, for comparisons.
    var summary: [String: String] {
        var result = ["event": kind.rawValue]
        for (key, value) in fields {
            if case let .string(text) = value { result[key] = text } else { result[key] = value.compact }
        }
        return result
    }
}
