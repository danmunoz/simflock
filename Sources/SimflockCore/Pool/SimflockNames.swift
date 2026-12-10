import Foundation

/// The two names simflock gives its simulators, read back: `simflock <set> <n>` for a pool
/// simulator (`Matching.name`) and `simflock <project> <set>` for a dedicated one
/// (`Dedicated.name`). Only the exact text simflock writes matches: a set that is not in the
/// catalog, a pool name with a dedicated set, a dedicated name with a pool set, a number with a
/// sign or a leading zero, or another prefix is not simflock's.
enum SimflockNames {
    enum Kind: Sendable, Equatable {
        case pool(set: ServiceSet, number: Int)
        case dedicated(project: String, set: ServiceSet)

        var set: ServiceSet {
            switch self {
            case let .pool(set, _), let .dedicated(_, set): set
            }
        }

        var project: String? {
            if case let .dedicated(project, _) = self { return project }
            return nil
        }
    }

    static func parse(_ name: String) -> Kind? {
        if let (set, number) = parsePool(name) { return .pool(set: set, number: number) }
        if let (project, set) = DoctorRepair.parseDedicatedName(name) { return .dedicated(project: project, set: set) }
        return nil
    }

    /// `simflock <set> <n>`: a set that is not dedicated, and `n` a positive number as
    /// `Matching.name` prints it.
    static func parsePool(_ name: String) -> (set: ServiceSet, number: Int)? {
        let words = name.split(separator: " ", omittingEmptySubsequences: false)
        guard words.count == 3, words[0] == "simflock", let set = ServiceSet(rawValue: String(words[1])), !set.isDedicated,
              let number = Int(words[2]), number > 0, Matching.name(set: set.rawValue, number: number) == name
        else { return nil }
        return (set, number)
    }

    /// Listed simulators named like simflock's that no record holds: neither by UDID nor, for a
    /// name-only record, by name. Dedicated names first, then pool names, each by name.
    static func strays(in state: State, listing: DeviceListing) -> [(simulator: ListedSimulator, kind: Kind)] {
        let recorded = Set(state.simulators.compactMap(\.udid))
        let reserved = Set(state.simulators.filter { $0.udid == nil }.map(\.name))
        let found = listing.simulators.compactMap { simulator -> (simulator: ListedSimulator, kind: Kind)? in
            guard !recorded.contains(simulator.udid), !reserved.contains(simulator.name), let kind = parse(simulator.name) else { return nil }
            return (simulator, kind)
        }
        return found.sorted { left, right in
            let leftDedicated = left.kind.project != nil
            if leftDedicated != (right.kind.project != nil) { return leftDedicated }
            return (left.simulator.name, left.simulator.udid) < (right.simulator.name, right.simulator.udid)
        }
    }
}
