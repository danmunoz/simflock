import Foundation

/// `simflock status [--human]`: the pool as reconcile left it. It locks, reconciles and runs the
/// slow work reconcile decided like any command, and changes nothing else.
public enum StatusCommand {
    public static func run(_ dependencies: Dependencies, commandLine: String) throws -> StatusReport {
        let skeleton = CommandSkeleton(dependencies: dependencies, commandLine: commandLine)
        do {
            let config = try Config.load(paths: dependencies.paths)
            let snapshot = try skeleton.run { state, _, context in
                Snapshot(
                    state: state, now: context.now, listings: context.listings,
                    owners: Dictionary(state.claims.compactMap { claim in claim.owner.map { (claim.id, context.processes.liveness(of: $0)) } },
                                       uniquingKeysWith: { first, _ in first })
                )
            }
            // Device type and runtime names are display only, and need no lock.
            let catalog = try dependencies.simctl.catalog()
            return StatusReport(
                snapshot: snapshot, catalog: catalog, config: config,
                physicalMemoryBytes: dependencies.physicalMemoryBytes, freeDiskBytes: dependencies.freeDiskBytes(),
                pressure: dependencies.memoryPressure(),
                slow: SlowReport.read(paths: dependencies.paths, now: snapshot.now, timing: dependencies.timing)
            )
        } catch {
            throw skeleton.withNext(error)
        }
    }

    /// The state and the listings as they were under the lock.
    struct Snapshot {
        var state: State
        var now: Date
        var listings: Listings
        var owners: [String: Liveness]
    }
}

/// What `status` prints, computed once; `json` and `table` are two views of it.
public struct StatusReport: Sendable {
    public struct SimulatorRow: Sendable {
        public var udid: String?
        public var name: String
        public var set: String
        /// `busy`, `evicting`, `reserved`, `claimed`, `warm` or `shutdown`.
        public var state: String
        /// As `simctl` lists it, or nil for a record with no UDID yet.
        public var simctlState: String?
        public var device: String
        public var runtime: String
        public var dedicatedProject: String?
        public var slimmed: Bool
        public var dirty: Bool
        public var lastCheckout: String?
        /// The user apps (bundle IDs) its last reset found installed (`SimulatorRecord.apps`).
        public var apps: [String]
        public var claimID: String?
        public var warmMinutesLeft: Int?
        public var busy: BusyMark?
    }

    public struct ClaimRow: Sendable {
        public var id: String
        public var udid: String
        public var simulator: String?
        public var key: ClaimKey
        /// The device type and runtime the claim asked for, as display values; nil when it took the default.
        public var device: String?
        public var runtime: String?
        public var owner: ProcessRef?
        /// `alive`, `gone` or `unknown`, read when the report was taken. Reconcile dropped every
        /// claim whose owner was gone then, so `gone` means it ended since.
        public var ownerState: String
        public var leaseMinutes: Int
    }

    public struct OlderRuntimeRow: Sendable {
        public var udid: String?
        public var name: String
        public var project: String
        public var set: String
        public var runtime: String
        /// The newest usable runtime for its device type, or nil when there is none.
        public var newest: String?
        /// Its runtime is no longer installed: it cannot boot.
        public var runtimeMissing: Bool
    }

    public var simulators: [SimulatorRow]
    public var claims: [ClaimRow]
    public var memory: MemoryUse
    public var ceilingGB: Double
    public var pressure: MemoryPressure?
    public var freeDiskGB: Double?
    public var poolDiskGB: Double
    /// Claims in progress whose simulator is not listed running yet, as a claim's budget check
    /// counts them (`Commitment.pendingGB`).
    public var pendingGB: Double
    public var poolSize: Int
    public var dedicatedCount: Int
    public var maxSimulators: Int
    /// Prepares in flight (`PoolLimits.prepares`), against `PoolLimits.prepareLimit`.
    public var preparing: Int
    public var olderRuntime: [OlderRuntimeRow]
    /// Set when the event log says simulator work is slow on this Mac.
    public var slow: SlowReport?

    init(
        snapshot: StatusCommand.Snapshot, catalog: DeviceCatalog, config: Config, physicalMemoryBytes: UInt64,
        freeDiskBytes: Int64?, pressure: MemoryPressure? = nil, slow: SlowReport? = nil
    ) {
        self.slow = slow
        let state = snapshot.state
        let listed = Reconcile.index(snapshot.listings.devices)
        let claimByUDID = Dictionary(state.claims.map { ($0.udid, $0) }, uniquingKeysWith: { first, _ in first })
        let nowMS = Milliseconds.of(snapshot.now)

        simulators = state.simulators.map { record in
            let entry = record.udid.flatMap { listed[$0] }
            let claim = record.udid.flatMap { claimByUDID[$0] }
            let condition: String = if record.busy != nil {
                "busy"
            } else if record.isEvicting {
                // Its delete began and may still land: never handed out again.
                "evicting"
            } else if record.udid == nil {
                // A name kept for a dead claim's `simctl create` that may still finish.
                "reserved"
            } else if claim != nil {
                "claimed"
            } else if entry?.state.isUp == true {
                "warm"
            } else {
                "shutdown"
            }
            var warmLeft: Int?
            if condition == "warm", let since = record.warmSince {
                let left = Milliseconds.of(since) + Int64(Reconcile.warmWindow * 1000) - nowMS
                warmLeft = Int(max(0, left) / 60_000)
            }
            return SimulatorRow(
                udid: record.udid, name: record.name, set: record.set, state: condition,
                simctlState: entry.map { $0.state.description },
                device: catalog.deviceType(identifier: record.deviceType)?.name ?? Self.shortName(record.deviceType),
                runtime: catalog.runtime(identifier: record.runtime)?.version ?? Self.shortName(record.runtime),
                dedicatedProject: record.dedicatedProject, slimmed: record.slimmed, dirty: record.dirty,
                lastCheckout: record.lastCheckout, apps: record.apps ?? [], claimID: claim?.id, warmMinutesLeft: warmLeft,
                busy: record.busy
            )
        }

        claims = state.claims.map { claim in
            let left = Milliseconds.of(claim.leaseEnd) - nowMS
            return ClaimRow(
                id: claim.id, udid: claim.udid, simulator: state.simulators.first { $0.udid == claim.udid }?.name,
                key: claim.key,
                device: claim.key.deviceType.map { catalog.deviceType(identifier: $0)?.name ?? Self.shortName($0) },
                runtime: claim.key.runtime.map { catalog.runtime(identifier: $0)?.version ?? Self.shortName($0) },
                owner: claim.owner,
                ownerState: Self.ownerState(snapshot.owners[claim.id]),
                leaseMinutes: Int(max(0, left) / 60_000)
            )
        }

        let commitment = Budget.commitment(
            state: state, listings: snapshot.listings,
            budgetGB: config.memoryBudget.gigabytes(physicalMemoryBytes: physicalMemoryBytes)
        )
        memory = commitment.use
        pendingGB = commitment.pendingGB
        ceilingGB = PoolLimits(config: config, physicalMemoryBytes: physicalMemoryBytes).ceilingGB
        self.pressure = pressure
        preparing = PoolLimits.prepares(in: state)
        freeDiskGB = freeDiskBytes.map { Double($0) / 1_073_741_824 }
        let sizes = state.simulators.compactMap { $0.udid.flatMap { listed[$0]?.dataPathSize } }
        poolDiskGB = Double(sizes.reduce(0, +)) / 1_073_741_824
        poolSize = state.simulators.filter { $0.dedicatedProject == nil }.count
        dedicatedCount = state.simulators.count - poolSize
        maxSimulators = config.maxSimulators

        olderRuntime = state.simulators.compactMap { record in
            guard let project = record.dedicatedProject else { return nil }
            let newest = catalog.runtimes(supporting: record.deviceType).first
            let installed = catalog.runtime(identifier: record.runtime).map(DeviceCatalog.isUsable) ?? false
            guard !installed || (newest != nil && newest?.identifier != record.runtime) else { return nil }
            return OlderRuntimeRow(
                udid: record.udid, name: record.name, project: project, set: record.set,
                runtime: catalog.runtime(identifier: record.runtime)?.version ?? Self.shortName(record.runtime),
                newest: newest?.version, runtimeMissing: !installed
            )
        }
    }

    /// How a claim's owner prints: `alive`, `gone` or `unknown`.
    public static func ownerState(_ liveness: Liveness?) -> String {
        switch liveness {
        case .alive: "alive"
        case .gone: "gone"
        case .unknown, nil: "unknown"
        }
    }

    /// The last part of an identifier the catalog no longer has (`iOS-26-0`).
    static func shortName(_ identifier: String) -> String {
        identifier.split(separator: ".").last.map(String.init) ?? identifier
    }
}
