import Foundation

/// `simflock claim [<set>] [--name n] [--device d] [--runtime r] [--erase] [--app id]`: the caller's
/// claim for the key, renewed, or a new one on a free or new simulator, reset first when it is
/// `dirty` and erased first with `--erase`.
///
/// Inputs are read outside the lock; `ClaimPlanner` decides under it. A decision to wait sleeps
/// `Timing.claimPoll` and looks again until `Timing.claimWait` is over. Slow work runs after the
/// unlock in `PrepareWork`; a prepare that loses its record starts over, twice at most. A dedicated
/// set refuses `--erase`, `--device` and `--runtime`, and a failed reset of its simulator is
/// `prepare_failed` at once.
public enum ClaimCommand {
    /// How many times a claim starts over after losing its record mid-prepare.
    static let restarts = 2

    public static func run(
        _ dependencies: Dependencies, arguments: ClaimArguments, commandLine: String,
        random: @escaping () -> UInt32 = { UInt32.random(in: .min ... .max) }
    ) throws -> ClaimResult {
        let skeleton = CommandSkeleton(dependencies: dependencies, commandLine: commandLine)
        // First: a session that ends from here on ends this claim too.
        let started = Milliseconds.canonical(dependencies.clock.now())
        do {
            var (request, catalog, profile, config) = try inputs(dependencies, arguments: arguments, commandLine: commandLine)
            request.started = started
            let limits = PoolLimits(config: config, physicalMemoryBytes: dependencies.physicalMemoryBytes)
            // Before the claim stamps the simulator it hands out with this project: `projectApps`
            // counts that one only if this project used it before.
            let before = dependencies.stateStore.peekWithoutLock()
            let delivery = try claim(
                dependencies, request: request, profile: profile, limits: limits, skeleton: skeleton, random: random
            )
            var result = ClaimResult(
                claim: delivery.claim, record: delivery.record, resumed: delivery.resumed, overBudget: delivery.overBudget,
                catalog: catalog
            )
            // A resume ignores `--app`: the caller has been installing on that simulator.
            let app = delivery.resumed ? nil : request.app
            result.appInstalled = app.map { delivery.record.has(app: $0) }
            // Read without the lock, for the output only: every write replaces the state file whole.
            if let state = dependencies.stateStore.peekWithoutLock() {
                result.otherClaims = ClaimResult.otherClaims(of: delivery.claim, in: state)
                if let app, result.appInstalled == false {
                    result.appElsewhere = ClaimResult.appElsewhere(
                        app, besides: delivery.claim.udid, project: request.project, in: state, catalog: catalog
                    )
                    if result.appElsewhere.isEmpty {
                        let previous = before?.simulators.first { $0.udid == delivery.claim.udid }?.lastProject
                        result.projectApps = ClaimResult.appsOfProject(
                            request.project, in: state, handedOut: delivery.claim.udid,
                            handedOutWasProjects: previous != nil && previous == request.project
                        )
                    }
                }
            }
            return result
        } catch {
            throw skeleton.withNext(error)
        }
    }

    /// Everything a claim reads before it locks.
    static func inputs(
        _ dependencies: Dependencies, arguments: ClaimArguments, commandLine: String
    ) throws -> (ClaimRequest, DeviceCatalog, URL, Config) {
        let agent = try arguments.agent.map { text throws(SimflockError) in try AgentArgument(parsing: text) }
        if let name = arguments.name, name.isEmpty {
            throw SimflockError(.usage, message: "--name is empty. Leave it out, or give a name.", next: "simflock claim --help")
        }
        try ClaimArguments.checkApp(arguments.app)
        let environment = dependencies.environment
        let identity = AgentIdentity.resolve(environment: environment, processTable: dependencies.processTable, argument: agent)
        let checkout = try Checkout.find(from: environment.currentDirectory)
        let manifest = try Manifest.find(for: checkout)
        let set = try arguments.set.map { name throws(SimflockError) in try ServiceSet.named(name) }
            ?? manifest?.defaultSet ?? ServiceSet.default
        try Dedicated.refuseFlags(
            command: "claim", set: set, typedSet: arguments.set, name: arguments.name, device: arguments.device,
            runtime: arguments.runtime, erase: arguments.erase
        )
        let config = try Config.load(paths: dependencies.paths)
        let catalog = try dependencies.simctl.catalog()
        let requestArguments = RequestArguments(
            command: "claim", set: arguments.set, name: arguments.name, device: arguments.device, runtime: arguments.runtime
        )
        let resolver = RequestResolver(catalog: catalog, config: config)
        let request: ClaimRequest
        if set.isDedicated {
            // An existing dedicated simulator matches on project and set only, so device and runtime
            // may fail to resolve (a runtime removed by an Xcode update) and still reach it.
            let project = manifest?.name ?? checkout.project
            do {
                let resolved = try resolver.resolve(requestArguments, checkout: checkout, manifest: manifest)
                request = ClaimRequest(
                    resolved: resolved, name: arguments.name, identity: identity, commandLine: commandLine, catalog: catalog
                )
            } catch {
                request = ClaimRequest(
                    key: ClaimKey(checkout: checkout.root, set: set.rawValue, name: arguments.name, identity: identity.claimIdentity),
                    kind: SimulatorKind(set: set.rawValue, deviceType: "", runtime: ""), identity: identity,
                    commandLine: commandLine, erase: false,
                    dedicated: DedicatedRequest(project: project, set: set, creation: .failure(error), catalog: catalog)
                )
            }
        } else {
            let resolved = try resolver.resolve(requestArguments, checkout: checkout, manifest: manifest)
            var pool = ClaimRequest(
                resolved: resolved, name: arguments.name, identity: identity, commandLine: commandLine, erase: arguments.erase,
                app: arguments.app, catalog: catalog
            )
            pool.manifestDiffers = resolver.manifestDiffers(resolved, arguments: requestArguments)
            request = pool
        }
        // Before anything is locked or created: found late, a claim would create a simulator it cannot prepare.
        _ = try dependencies.simslim.executable()
        let profile = try ProfileStore(paths: dependencies.paths).ensure(set)
        return (request, catalog, profile, config)
    }

    /// `prepare_failed` after the resets of `failed` did not succeed.
    static func resetFailure(_ failed: [ResetFailed], request: ClaimRequest) -> SimflockError {
        let names = failed.map { "\($0.name) (\($0.udid)): \($0.error.message)" }.joined(separator: "; ")
        return SimflockError(
            .prepareFailed,
            message: "The reset of a released simulator failed, and it stays dirty: \(names) "
                + "`\(ClaimRequest.command("claim", key: request.key, name: request.key.name)) --erase` erases one instead "
                + "of resetting it."
        )
    }

    static func claim(
        _ dependencies: Dependencies, request: ClaimRequest, profile: URL, limits: PoolLimits, skeleton: CommandSkeleton,
        random: @escaping () -> UInt32
    ) throws -> Delivery {
        let clock = dependencies.clock
        // One wait for the whole claim, across its restarts.
        var wait = ClaimWait(timing: dependencies.timing, began: Milliseconds.canonical(clock.now()))
        var restarts = 0
        var failedResets: [ResetFailed] = []
        var avoid = ClaimAvoid()
        var passes = 0
        var waits = 0
        var waitedSeconds = 0.0
        var outcome = "error"
        let loopStart = clock.now()
        defer {
            dependencies.trace?.write("claimLoop", [
                ("outcome", .string(outcome)), ("passes", .int(passes)), ("waits", .int(waits)),
                ("waitedSeconds", .double((waitedSeconds * 1000).rounded() / 1000)), ("restarts", .int(restarts)),
                ("seconds", .double(TraceLog.seconds(from: loopStart, to: clock.now()))),
            ])
        }
        func traceRestart(_ reason: String, _ message: String) {
            dependencies.trace?.write("claimRestart", [("reason", .string(reason)), ("message", .string(message))])
        }
        while true {
            passes += 1
            avoid.resets = Set(failedResets.map(\.udid))
            // Before the lock.
            let pressure = dependencies.memoryPressure()
            let decision = try skeleton.run { state, events, actions, context in
                wait.observe(context.now)
                // Its session ended after it began: no claim, no wait.
                if let ended = EndedSessions.end(of: request.key, startedAt: request.started, in: state) {
                    Waiters.remove(request.key, from: &state)
                    events.append(EndedSessions.refusal(request.key, ended: ended))
                    return ClaimDecision.fail(EndedSessions.error(request, ended: ended))
                }
                let decision = ClaimPlanner(
                    request: request, context: context, wait: wait, limits: limits, pressure: pressure, random: random,
                    avoid: avoid
                ).decide(&state, &events, &actions)
                // A claim that got a simulator, or work that brings one up, waits no more.
                switch decision {
                case .deliver, .work: Waiters.remove(request.key, from: &state)
                case .wait, .fail: break
                }
                return decision
            }
            switch decision {
            case let .deliver(delivery):
                outcome = "delivered"
                return delivery
            case let .fail(error):
                outcome = "failed: \(error.id.rawValue)"
                throw error
            case .wait:
                waits += 1
                let slept = clock.now()
                clock.sleep(seconds: dependencies.timing.claimPoll)
                waitedSeconds += clock.now().timeIntervalSince(slept)
            case let .work(job):
                let work = PrepareWork(
                    store: dependencies.stateStore, simctl: dependencies.simctl, simslim: dependencies.simslim, clock: clock,
                    me: dependencies.processTable.currentProcess(), profile: profile,
                    request: request, random: random, timing: dependencies.timing,
                    processes: dependencies.processTable, claimWait: job.wait
                )
                do {
                    let delivery = try work.run(job)
                    outcome = "prepared"
                    return delivery
                } catch let failed as ResetFailed where request.dedicated != nil {
                    // A dedicated simulator has no other to move on to.
                    throw Dedicated.resetFailure(failed, request: request)
                } catch let failed as ResetFailed {
                    // Affinity would pick the same dirty simulator again: move on, within the restart cap.
                    failedResets.append(failed)
                    restarts += 1
                    traceRestart("reset_failed", "\(failed.udid): \(failed.error.message)")
                    guard failedResets.count < 2, restarts <= Self.restarts else {
                        throw resetFailure(failedResets, request: request)
                    }
                } catch let failed as BudgetShutdownFailed {
                    // Decide again within the wait, not counting on those.
                    avoid.shutdowns.formUnion(failed.udids)
                    traceRestart("budget_shutdown_failed", failed.udids.sorted().joined(separator: ", "))
                } catch let failed as EvictionFailed {
                    avoid.evictions.insert(failed.udid)
                    restarts += 1
                    traceRestart("eviction_failed", "\(failed.udid): \(failed.error.message)")
                    guard restarts <= Self.restarts else {
                        throw SimflockError(
                            .prepareFailed,
                            message: "simflock could not delete a simulator to make room under maxSimulators: "
                                + "\(failed.error.message)"
                        )
                    }
                } catch is PrepareLost {
                    restarts += 1
                    traceRestart("prepare_lost", "")
                    guard restarts <= Self.restarts else {
                        throw SimflockError(
                            .preparing,
                            message: "The simulator being prepared was removed (deleted by hand?) \(restarts) times; "
                                + "run the same command again.",
                            next: request.commandLine
                        )
                    }
                }
            }
        }
    }
}
