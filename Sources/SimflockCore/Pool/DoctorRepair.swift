import Foundation

/// A pool simulator whose runtime or device type is no longer installed: it cannot boot, no
/// claim matches it, and it holds a place under `maxSimulators` until an eviction picks it.
public struct RuntimeMissingRow: Sendable, Equatable {
    public var udid: String
    public var name: String
    public var set: String
    /// As `status` prints it: the version, or the identifier's last part once it is gone.
    public var runtime: String
    public var runtimeMissing: Bool
    public var deviceTypeMissing: Bool
    /// Why `doctor --fix` leaves it (a claim holds it, or work runs on it), or nil.
    public var held: String?
}

/// A listed simulator with a dedicated simulator's name and no record: `claim` neither takes it
/// nor makes a second (`prepare_failed`). It may be the project's signed-in simulator whose
/// record was lost with the state folder.
public struct StrayRow: Sendable, Equatable {
    public var udid: String
    public var name: String
    public var project: String
    public var set: String
    public var state: String

    /// The command that records it as that project's dedicated simulator.
    public var adopt: String { "simflock doctor --adopt \(CommandSkeleton.shellQuoted(name))" }
}

/// What `doctor --fix` and `doctor --adopt` change in the pool. Neither ever deletes, erases or
/// shuts down a dedicated simulator.
enum DoctorRepair {
    /// A pool simulator `--fix` deletes, marked `busy` for this process.
    typealias Target = MarkedDelete.Target

    static let deleteReason = "runtime_missing"

    // MARK: Pool simulators on missing runtimes

    static func runtimeMissing(in state: State, listed: [String: ListedSimulator], catalog: DeviceCatalog) -> [RuntimeMissingRow] {
        state.simulators.compactMap { record in
            guard record.dedicatedProject == nil, let udid = record.udid,
                  let missing = Dedicated.missing(record, listed: listed[udid], catalog: catalog)
            else { return nil }
            return RuntimeMissingRow(
                udid: udid, name: record.name, set: record.set,
                runtime: catalog.runtime(identifier: record.runtime)?.version ?? StatusReport.shortName(record.runtime),
                runtimeMissing: missing.runtime, deviceTypeMissing: missing.deviceType, held: held(record, in: state)
            )
        }
    }

    private static func held(_ record: SimulatorRecord, in state: State) -> String? {
        if let claim = state.claims.first(where: { $0.udid == record.udid }) { return "claimed by \(claim.id)" }
        if let busy = record.busy { return "busy (step \(busy.step.rawValue), pid \(busy.owner.pid))" }
        return nil
    }

    /// Under the lock: marks every pool simulator on a missing runtime that nothing holds, for
    /// the delete that follows the unlock (`MarkedDelete`).
    static func markRuntimeMissing(_ state: inout State, context: CommandSkeleton.Context, catalog: DeviceCatalog) -> [Target] {
        let listed = Reconcile.index(context.listings.devices)
        let rows = runtimeMissing(in: state, listed: listed, catalog: catalog).filter { $0.held == nil }
        return rows.compactMap { row in
            state.simulators.firstIndex { $0.udid == row.udid }.flatMap { MarkedDelete.mark(&state, at: $0, listed: listed[row.udid], context: context) }
        }
    }

    // MARK: Dedicated strays

    /// `simflock <project> <set>` with a dedicated set, as `Dedicated.name` writes it. A pool
    /// simulator's name (`simflock base 3`) ends in a number, never in a set.
    static func parseDedicatedName(_ name: String) -> (project: String, set: ServiceSet)? {
        let prefix = "simflock "
        guard name.hasPrefix(prefix), let space = name.lastIndex(of: " "), space > name.index(name.startIndex, offsetBy: prefix.count - 1)
        else { return nil }
        let project = String(name[name.index(name.startIndex, offsetBy: prefix.count)..<space])
        guard !project.isEmpty, let set = ServiceSet(rawValue: String(name[name.index(after: space)...])), set.isDedicated,
              Dedicated.name(project: project, set: set.rawValue) == name
        else { return nil }
        return (project, set)
    }

    /// Listed simulators named like a dedicated one, with no record of theirs and none for that
    /// project and set (a name-only record, a reservation included, is a record).
    static func strays(in state: State, listing: DeviceListing) -> [StrayRow] {
        let recorded = Set(state.simulators.compactMap(\.udid))
        return listing.simulators.compactMap { simulator in
            guard !recorded.contains(simulator.udid), let (project, set) = parseDedicatedName(simulator.name),
                  Dedicated.index(in: state, project: project, set: set.rawValue) == nil,
                  !state.simulators.contains(where: { $0.name == simulator.name })
            else { return nil }
            return StrayRow(
                udid: simulator.udid, name: simulator.name, project: project, set: set.rawValue, state: simulator.state.description
            )
        }
    }

    /// Under the lock: records the one stray named exactly `name` as its project's dedicated
    /// simulator. The exact name is the owner's consent, as for no other simulator simflock did
    /// not record creating. It is `dirty` and not `slimmed`, so the first claim verifies it (and
    /// slims it only when it has drifted) and resets it; a reset keeps apps, data and the
    /// keychain, so a sign-in survives. Everything else is `usage`.
    static func adopt(
        _ name: String, _ state: inout State, _ events: inout [Event], context: CommandSkeleton.Context
    ) throws(SimflockError) -> StrayRow {
        func refuse(_ message: String) -> SimflockError {
            SimflockError(.usage, message: "--adopt \(CommandSkeleton.shellQuoted(name)): \(message)", next: "simflock doctor")
        }
        guard let (project, set) = parseDedicatedName(name) else {
            throw refuse(
                "this is not a dedicated simulator's name. doctor adopts only a simulator named `simflock <project> <set>` "
                    + "with a dedicated set (\(ServiceSet.allCases.filter(\.isDedicated).map(\.rawValue).joined(separator: ", "))); "
                    + "`simflock doctor` lists the ones it found."
            )
        }
        if let index = Dedicated.index(in: state, project: project, set: set.rawValue) {
            let record = state.simulators[index]
            throw refuse(
                "simflock already has a record of \(project)'s \(set.rawValue) simulator (\(record.udid ?? "being created")), "
                    + "so there is nothing to adopt."
            )
        }
        let found = strays(in: state, listing: context.listings.devices).filter { $0.name == name }
        guard let stray = found.first, let listed = context.listings.devices.simulator(udid: stray.udid) else {
            throw refuse("no simulator with exactly this name is listed without a record. `xcrun simctl list devices` shows the names.")
        }
        guard found.count == 1 else {
            throw refuse(
                "\(found.count) simulators have this name (\(found.map(\.udid).joined(separator: ", "))). Rename or delete the "
                    + "ones that are not the project's, then run this again."
            )
        }
        var record = SimulatorRecord(
            udid: stray.udid, name: stray.name, set: set.rawValue, deviceType: listed.deviceType, runtime: listed.runtime,
            dedicatedProject: project, lastUsed: context.now, slimmed: false, dirty: true
        )
        if listed.state.isUp { record.warmSince = context.now }
        state.simulators.append(record)
        events.append(Event(.create, fields: [
            ("udid", .string(stray.udid)), ("name", .string(stray.name)), ("set", .string(set.rawValue)),
            ("deviceType", .string(listed.deviceType)), ("runtime", .string(listed.runtime)),
            ("reason", "adopt"), ("project", .string(project)),
        ]))
        return stray
    }
}
