import Foundation

/// What a claim of a dedicated set needs beyond a pool claim's: the project, the
/// one simulator's name, and how a new one would be made.
public struct DedicatedRequest: Sendable {
    /// The manifest's `name`, else the project derived from the checkout.
    public var project: String
    /// `simflock <project> <set>`.
    public var name: String
    /// The kind a new dedicated simulator is created with (the project's device and runtime:
    /// manifest or default), or why they do not resolve now. Used only when it must be created:
    /// an existing one matches on project and set alone, so a manifest's runtime that an Xcode
    /// update removed still finds it (and then reports `dedicated_runtime_missing`).
    public var creation: Result<SimulatorKind, SimflockError>
    /// The installed device types and runtimes, to tell a dedicated simulator whose runtime (or
    /// device type) is gone.
    public var catalog: DeviceCatalog

    public init(project: String, set: ServiceSet, creation: Result<SimulatorKind, SimflockError>, catalog: DeviceCatalog) {
        self.project = project
        self.name = Dedicated.name(project: project, set: set.rawValue)
        self.creation = creation
        self.catalog = catalog
    }
}

/// Dedicated simulators. One per project and
/// dedicated set, matched on those two only; never evicted, deleted or made twice; out of
/// `maxSimulators`; its running cost counts in the budget like any simulator.
enum Dedicated {
    static func name(project: String, set: String) -> String { "simflock \(project) \(set)" }

    /// The record of `project`'s simulator of `set`. There is at most one: a claim creates one
    /// only when there is none, under the lock, and records its name before `simctl create`.
    static func index(in state: State, project: String, set: String) -> Int? {
        state.simulators.firstIndex { $0.dedicatedProject == project && $0.set == set }
    }

    /// What of the simulator is no longer installed, or nil when it can boot.
    struct Missing: Equatable {
        var runtime: Bool
        var deviceType: Bool
        /// The listing's reason, when it lists the simulator as unavailable.
        var listed: String?
    }

    /// Its runtime (an Xcode update removes the old one) or device type is no longer usable, or
    /// the listing reports it unavailable: it cannot boot.
    static func missing(_ record: SimulatorRecord, listed: ListedSimulator?, catalog: DeviceCatalog) -> Missing? {
        let runtime = !(catalog.runtime(identifier: record.runtime).map(DeviceCatalog.isUsable) ?? false)
        let deviceType = catalog.deviceType(identifier: record.deviceType) == nil
        let unavailable = listed.map { !$0.isAvailable } ?? false
        guard runtime || deviceType || unavailable else { return nil }
        // The listing's reason is about its runtime in every case seen (`runtime profile not found`).
        return Missing(runtime: runtime || !deviceType, deviceType: deviceType, listed: unavailable ? listed?.availabilityError : nil)
    }

    /// `dedicated_runtime_missing` (`tell_owner`): simflock never re-creates it, which would lose
    /// the sign-in. The message gives two ways out.
    static func runtimeMissing(_ record: SimulatorRecord, _ missing: Missing, project: String) -> SimflockError {
        let udid = record.udid ?? "?"
        let runtime = StatusReport.shortName(record.runtime)
        let deviceType = StatusReport.shortName(record.deviceType)
        var gone: [String] = []
        if missing.runtime { gone.append("its runtime \(runtime)") }
        if missing.deviceType { gone.append("its device type \(deviceType)") }
        let install = gone.joined(separator: " and ")
        return SimflockError(
            .dedicatedRuntimeMissing,
            message: "This project's dedicated \(record.set) simulator, \(record.name) (\(udid)), cannot boot: \(install) "
                + "\(gone.count == 1 ? "is" : "are") no longer installed (an Xcode update removes old runtimes)"
                + (missing.listed.map { "; simctl says: \($0)" } ?? "") + ". simflock does not replace it, since a new one "
                + "would not have its sign-in. Ask the owner to install \(install) again (Xcode, Settings, Components) to "
                + "keep the sign-in, or to delete it with `xcrun simctl delete \(udid)`: the next claim then creates it on "
                + "the newest runtime and says \"needsSignIn\": true.",
            extras: [
                ("udid", .string(udid)), ("name", .string(record.name)), ("project", .string(project)),
                ("set", .string(record.set)), ("runtime", .string(record.runtime)), ("deviceType", .string(record.deviceType)),
                ("runtimeMissing", .bool(missing.runtime)), ("deviceTypeMissing", .bool(missing.deviceType)),
                ("delete", .string("xcrun simctl delete \(udid)")),
            ]
        )
    }

    /// `prepare_failed` when the reset of the dedicated simulator failed. A pool claim moves on
    /// to another simulator; a dedicated one has no other, and a second would lose the sign-in.
    /// It stays `dirty`, so the next claim resets it again.
    static func resetFailure(_ failed: ResetFailed, request: ClaimRequest) -> SimflockError {
        SimflockError(
            .prepareFailed,
            message: "The reset of this project's dedicated \(request.key.set) simulator, \(failed.name) (\(failed.udid)), "
                + "failed: \(failed.error.message) It stays dirty, and the next claim resets it again; simflock never replaces "
                + "it, since a new one would not have its sign-in. If it keeps failing, the owner can shut it down with "
                + "`xcrun simctl shutdown \(failed.udid)` and claim it again."
        )
    }

    /// Why the dedicated simulator in `record` cannot be taken now, or nil when it is free.
    static func unavailable(_ record: SimulatorRecord, state: State, listed: ListedSimulator?, context: CommandSkeleton.Context) -> String? {
        if let busy = record.busy {
            let orphan = context.processes.liveness(of: busy.owner) == .gone
            if orphan { return "is held while a killed simflock's \(ClaimPlanner.orphanedCall(busy.step)) may still run on it" }
            if busy.claimKey != nil, record.udid == nil { return "is being created by another claim (pid \(busy.owner.pid))" }
            if busy.claimKey != nil { return "is being prepared for another claim (step \(busy.step.rawValue), pid \(busy.owner.pid))" }
            return "is busy (step \(busy.step.rawValue), pid \(busy.owner.pid); a release's reset takes a few seconds)"
        }
        guard let udid = record.udid else {
            let until = record.reservedUntil.map { " until \(Milliseconds.format($0))" } ?? ""
            return "is reserved\(until): a killed claim's `simctl create` of it may still land (it is then adopted), and a "
                + "dedicated simulator is never made twice, so no claim creates it before the reservation ends"
        }
        if let claim = state.claims.first(where: { $0.udid == udid }) {
            let who = claim.key.identity.map { "identity \($0)" } ?? "no identity"
            let name = claim.key.name.map { ", --name \($0)" } ?? ""
            return "is claimed by \(claim.id) (checkout \(claim.key.checkout), \(who)\(name))"
        }
        if record.isEvicting { return "is marked evicting, which a dedicated simulator never should be" }
        guard let listed, listed.state == .shutdown || listed.state.isUp else {
            return "is \(listed?.state.description ?? "not listed") in simctl"
        }
        return nil
    }

    /// `--erase` (`erase_dedicated`), `--device` and `--runtime` (`usage`) on a dedicated set,
    /// for `claim` and `release`, before anything is locked or created. `--device` and
    /// `--runtime` would ask for another simulator, and a dedicated set has one; `next` is the
    /// same command without them.
    static func refuseFlags(
        command: String, set: ServiceSet, typedSet: String?, name: String?, device: String?, runtime: String?,
        erase: Bool = false, trailing: [String] = []
    ) throws(SimflockError) {
        guard set.isDedicated else { return }
        if erase {
            throw SimflockError(
                .eraseDedicated,
                message: "--erase is refused on \(set.rawValue): its simulator is dedicated to this project and holds its "
                    + "sign-in, which an erase would remove. Only the owner decides that, by deleting it (`xcrun simctl delete "
                    + "<udid>`; `simflock status` lists it); the next claim then creates a new one that needs a sign-in. "
                    + "`simflock claim \(set.rawValue)` without --erase gives it reset, with its apps and data kept."
            )
        }
        guard device != nil || runtime != nil else { return }
        let flags = [device.map { _ in "--device" }, runtime.map { _ in "--runtime" }].compactMap { $0 }.joined(separator: " and ")
        var words = ["simflock", command]
        if let typedSet { words.append(CommandSkeleton.shellQuoted(typedSet)) }
        if let name { words += ["--name", CommandSkeleton.shellQuoted(name)] }
        throw SimflockError(
            .usage,
            message: "\(flags) \(device != nil && runtime != nil ? "are" : "is") refused on \(set.rawValue): its simulator is "
                + "dedicated to this project, one per project, and keeps the project's device and runtime (the manifest's or "
                + "the default) for as long as it exists, so its sign-in is kept. Leave \(device != nil && runtime != nil ? "them" : "it") out.",
            next: (words + trailing).joined(separator: " ")
        )
    }
}

extension ClaimPlanner {
    /// A dedicated set's claim, after the same key's work in progress and its own claim:
    /// the project's one simulator of the set, matched on project and set only.
    /// - None: create it (`createDedicated`).
    /// - Its runtime or device type gone: `dedicated_runtime_missing`, at once.
    /// - Claimed under another key, busy, being created, reserved, or neither up nor shut down:
    ///   wait for it, then `pool_busy` with `holders`. A release during the
    ///   wait hands it over after its reset; a holder that died is dropped by reconcile.
    /// - Free: taken as any free simulator (`take`): warm, booted, slimmed or reset first. Its
    ///   reset keeps apps, data and the keychain, so the sign-in survives.
    /// Never evicted, never created beside an existing one, not counted in `maxSimulators`.
    func decideDedicated(
        _ dedicated: DedicatedRequest, _ state: inout State, _ events: inout [Event], listed: [String: ListedSimulator]
    ) -> ClaimDecision {
        guard let index = Dedicated.index(in: state, project: dedicated.project, set: request.kind.set) else {
            return createDedicated(dedicated, &state, &events)
        }
        let record = state.simulators[index]
        let entry = record.udid.flatMap { listed[$0] }
        if record.udid != nil, let missing = Dedicated.missing(record, listed: entry, catalog: dedicated.catalog) {
            return refuse(Dedicated.runtimeMissing(record, missing, project: dedicated.project), &events)
        }
        if let why = Dedicated.unavailable(record, state: state, listed: entry, context: context) {
            return waitOrFail(.dedicated(name: record.name, why: why), &state, &events)
        }
        switch take(index, listed: entry?.state ?? .shutdown, &state, &events) {
        case let .decided(decision): return decision
        case let .blocked(blocker): return waitOrFail(blocker, &state, &events)
        }
    }

    /// The project's first simulator of the set: its name-only record, `busy` with step
    /// `create` and `needsSignIn`, before `simctl create`, so a racing claim of the same project
    /// waits for it rather than make a second. No count cap and no eviction; the budget and a
    /// prepare slot as for any create.
    private func createDedicated(_ dedicated: DedicatedRequest, _ state: inout State, _ events: inout [Event]) -> ClaimDecision {
        let kind: SimulatorKind
        switch dedicated.creation {
        case let .success(resolved): kind = resolved
        case let .failure(error): return .fail(error)
        }
        // A same-named simulator with no record is neither adopted (it may not be simflock's) nor joined by a second one.
        if let stray = context.listings.devices.simulators.first(where: { $0.name == dedicated.name }) {
            return refuse(SimflockError(
                .prepareFailed,
                message: "A simulator named \"\(dedicated.name)\" (\(stray.udid)) exists that simflock has no record of. It may "
                    + "be this project's signed-in \(kind.set) simulator whose record was lost (for example, the state folder "
                    + "was removed), so simflock neither takes it (it touches only simulators it recorded creating) nor creates "
                    + "a second one with that name. Ask the owner: deleting it (`xcrun simctl delete \(stray.udid)`) loses any "
                    + "sign-in on it; renaming it keeps it, and the next claim creates a new one that needs a sign-in.",
                extras: [("udid", .string(stray.udid)), ("name", .string(stray.name))]
            ), &events)
        }
        let targets: [EvictionTarget]
        let overBudget: OverBudget?
        switch check(state).admit(prepare: true, addGB: Budget.cost(of: kind.set), keepUp: avoid.shutdowns) {
        case let .blocked(blocker):
            return waitOrFail(blocker, &state, &events)
        case let .go(shutdowns, over):
            targets = LimitCheck.shutDown(shutdowns, &state, &events, context: context)
            overBudget = over
        }
        var record = SimulatorRecord(
            name: dedicated.name, set: kind.set, deviceType: kind.deviceType, runtime: kind.runtime,
            dedicatedProject: dedicated.project, lastUsed: context.now, lastCheckout: key.checkout, slimmed: false, needsSignIn: true
        )
        record.busy = BusyMark(owner: context.me, claimKey: key, step: .create, prepare: true, started: context.now)
        state.simulators.append(record)
        return .work(job(PrepareJob(
            udid: nil, name: dedicated.name, kind: kind, slimmed: false, state: .shutdown, resumed: false,
            preparesAtOnce: PoolLimits.prepares(in: state)
        ), shutdowns: targets, overBudget: overBudget))
    }
}
