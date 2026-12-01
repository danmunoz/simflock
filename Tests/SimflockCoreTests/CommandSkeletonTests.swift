import Foundation
import SimflockCore
import SimflockTestSupport
import Synchronization
import Testing

/// Tier 1: the command skeleton with a fake `simctl` behind a fake runner.
@Suite struct CommandSkeletonTests {
    typealias P = Pool

    /// A fake `simctl` answering from `devices` (default set) and `clones` (testing set); a
    /// `shutdown` runs `onShutdown` first, then marks the simulator shut down.
    final class FakeSimctl: Sendable {
        let devices: Mutex<[ListedSimulator]>
        let clones: [ListedSimulator]
        let onShutdown: @Sendable (String) -> Void
        let listingTimesOut: Bool

        init(
            _ devices: [ListedSimulator], clones: [ListedSimulator] = [], listingTimesOut: Bool = false,
            onShutdown: @escaping @Sendable (String) -> Void = { _ in }
        ) {
            self.devices = Mutex(devices)
            self.clones = clones
            self.onShutdown = onShutdown
            self.listingTimesOut = listingTimesOut
        }

        func handle(_ request: ProcessRequest) throws -> ProcessResult {
            let arguments = Array(request.arguments.dropFirst())  // `simctl` behind xcrun
            switch arguments {
            case ["list", "-j", "devices"]:
                if listingTimesOut { return ProcessResult(status: 15, signaled: true, timedOut: true) }
                return ProcessResult(stdout: P.listingJSON(devices.withLock { $0 }))
            case ["--set", "testing", "list", "-j", "devices"]:
                return ProcessResult(stdout: P.listingJSON(clones))
            case ["list", "-j", "devicetypes"]:
                return ProcessResult(stdout: Fixture.data("simctl/devicetypes.json"))
            case ["list", "-j", "runtimes"]:
                return ProcessResult(stdout: Fixture.data("simctl/runtimes.json"))
            default:
                guard arguments.first == "shutdown", arguments.count == 2 else {
                    return ProcessResult(status: 64, stderr: Data("unexpected \(arguments)".utf8))
                }
                onShutdown(arguments[1])
                devices.withLock { list in
                    for index in list.indices where list[index].udid == arguments[1] { list[index].state = .shutdown }
                }
                return ProcessResult()
            }
        }
    }

    let scratch = ScratchFolder()
    let clock = FakeClock(now: Pool.now)

    func dependencies(_ simctl: FakeSimctl, table: FakeProcessTable = Pool.table(Pool.agent), lockDeadline: Double = 30) -> Dependencies {
        let environment = FakeEnvironment(variables: ["SIMFLOCK_HOME": scratch.path("home")])
        let runner = FakeProcessRunner { try simctl.handle($0) }
        return Dependencies(
            environment: environment, processTable: table, runner: runner, clock: clock,
            physicalMemoryBytes: 32 * 1_073_741_824, freeDiskBytes: { 200 * 1_073_741_824 }, lockDeadline: lockDeadline
        )
    }

    func write(_ state: State, _ dependencies: Dependencies) throws {
        try dependencies.stateStore.withLock { stored in stored = state }
    }

    func read(_ dependencies: Dependencies) throws -> State {
        try dependencies.stateStore.withLock { $0 }
    }

    func events(_ dependencies: Dependencies) -> [[String: Any]] {
        let file = dependencies.paths.stateFolder.appending(path: "events.jsonl")
        let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        return text.split(separator: "\n").compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
    }

    /// The busy mark is on disk before `simctl shutdown` starts, and gone after.
    @Test func shutdownRunsAfterTheBusyMarkIsWrittenAndIsRecordedAfter() throws {
        let stateFile = Mutex<URL?>(nil)
        let seen = Mutex<State?>(nil)
        let simctl = FakeSimctl([P.listed(1, .booted)]) { _ in
            // The lock is free while the shutdown runs: read what another command would see.
            if let file = stateFile.withLock({ $0 }), let data = try? Data(contentsOf: file) {
                seen.withLock { $0 = try? StateCoding.decode(data, file: file) }
            }
        }
        let deps = dependencies(simctl)
        stateFile.withLock { $0 = deps.stateStore.stateFile }
        try write(State(simulators: [P.record(1, warmSince: P.now.addingTimeInterval(-601))]), deps)

        let skeleton = CommandSkeleton(dependencies: deps, commandLine: "simflock status")
        try skeleton.run { _, _, _ in () }

        let during = try #require(seen.withLock { $0 })
        #expect(during.simulators[0].busy?.step == .shutdown)
        #expect(during.simulators[0].busy?.owner == ProcessRef(P.me))
        let after = try read(deps)
        #expect(after.simulators[0].busy == nil)
        #expect(after.simulators[0].warmSince == nil)
        let shutdowns = events(deps).filter { $0["event"] as? String == "shutdown" }
        #expect(shutdowns.map { $0["result"] as? String } == ["started", "shut_down"])

        // The next command finds it shut down and does nothing.
        try skeleton.run { _, _, _ in () }
        #expect(try read(deps) == after)
        #expect(events(deps).count == 2)
    }

    /// A `PostUnlockWork` whose `simctl shutdown` fails with an error simflock did not choose.
    func failingShutdownWork(_ deps: Dependencies, me: ProcessEntry = Pool.me) -> PostUnlockWork {
        let runner = FakeProcessRunner { request in
            request.arguments.contains("shutdown")
                ? ProcessResult(status: 1, stderr: Data("An error was encountered processing the command (code=999):\nboom\n".utf8))
                : ProcessResult()
        }
        let simctl = Simctl(runner: runner, environment: deps.environment)
        return PostUnlockWork(simctl: simctl, store: deps.stateStore, clock: clock, me: ProcessRef(me))
    }

    /// A failed shutdown clears the mark and keeps the window over, so the next command
    /// schedules it again.
    @Test func failedShutdownClearsTheMarkAndIsScheduledAgain() throws {
        let deps = dependencies(FakeSimctl([]))
        let since = P.now.addingTimeInterval(-700)
        try write(State(simulators: [P.record(1, busy: P.busy(.shutdown, owner: P.me), warmSince: since)]), deps)
        failingShutdownWork(deps).run([.shutdown(udid: P.udid(1), name: "simflock base 1")])
        let after = try read(deps)
        #expect(after.simulators[0].busy == nil)
        #expect(after.simulators[0].warmSince == since)
        let logged = events(deps)
        #expect(logged.map { $0["result"] as? String } == ["failed"])
        #expect((logged.first?["message"] as? String)?.contains("boom") == true)
        #expect((logged.first?["seconds"] as? Double).map { $0 >= 0 } == true)
        let next = P.reconcile(after, P.listings([P.listed(1, .booted)]))
        #expect(next.actions == [.shutdown(udid: P.udid(1), name: "simflock base 1")])
    }

    /// A mark that is no longer this process's (another command took over after a reconcile
    /// cleared it) is left alone, and nothing is written or logged.
    @Test func shutdownResultIsNotRecordedOverAnotherProcesssMark() throws {
        let deps = dependencies(FakeSimctl([]))
        let state = State(simulators: [P.record(1, busy: P.busy(.shutdown, owner: P.agent), warmSince: P.now.addingTimeInterval(-700))])
        try write(state, deps)
        failingShutdownWork(deps).run([.shutdown(udid: P.udid(1), name: "simflock base 1")])
        #expect(try read(deps) == state)
        #expect(events(deps).isEmpty)
    }

    @Test func changeSeesTheReconciledStateAndItsWriteIsKept() throws {
        let deps = dependencies(FakeSimctl([P.listed(1, .booted)]), table: P.table())
        try write(State(simulators: [P.record(1)], claims: [P.claim(1)]), deps)
        let skeleton = CommandSkeleton(dependencies: deps, commandLine: "simflock status")
        let seenClaims = try skeleton.run { state, _, context -> Int in
            #expect(context.now == P.now)
            state.simulators[0].lastCheckout = "/changed"
            return state.claims.count
        }
        #expect(seenClaims == 0)
        let stored = try read(deps)
        #expect(stored.simulators[0].lastCheckout == "/changed" && stored.simulators[0].dirty)
    }

    /// A change that throws still leaves reconcile's changes written.
    @Test func failedChangeStillWritesTheReconciledState() throws {
        let deps = dependencies(FakeSimctl([P.listed(1, .booted)]), table: P.table())
        try write(State(simulators: [P.record(1)], claims: [P.claim(1)]), deps)
        let skeleton = CommandSkeleton(dependencies: deps, commandLine: "simflock claim base")
        #expect(throws: Thrown(.poolBusy)) {
            try catchID {
                try skeleton.run { state, _, _ in
                    state.simulators.removeAll()
                    throw SimflockError(.poolBusy, message: "busy")
                }
            }
        }
        let stored = try read(deps)
        #expect(stored.claims.isEmpty && stored.simulators.count == 1 && stored.simulators[0].dirty)
    }

    @Test func listingTimeoutGetsTheCommandAsNext() throws {
        let deps = dependencies(FakeSimctl([], listingTimesOut: true))
        let skeleton = CommandSkeleton(dependencies: deps, commandLine: "simflock status --human")
        do {
            try skeleton.run { _, _, _ in () }
            Issue.record("expected simctl_timeout")
        } catch let error as SimflockError {
            #expect(error.id == .simctlTimeout)
            #expect(error.next == "simflock status --human")
        }
    }

    @Test func lockTimeoutGetsTheCommandAsNext() throws {
        let deps = dependencies(FakeSimctl([]), lockDeadline: 0.2)
        try FileManager.default.createDirectory(at: deps.paths.stateFolder, withIntermediateDirectories: true)
        // flock locks belong to the open file, so a second open in this process waits too.
        let held = try deps.stateStore.lock.acquire(holder: ProcessRef(P.agent))
        let skeleton = CommandSkeleton(dependencies: deps, commandLine: "simflock status")
        do {
            try skeleton.run { _, _, _ in () }
            Issue.record("expected lock_timeout")
        } catch let error as SimflockError {
            #expect(error.id == .lockTimeout)
            #expect(error.next == "simflock status")
            #expect(error.message.contains("4242"))
        }
        held.release()
    }

    @Test func otherErrorsKeepTheirNext() {
        let skeleton = CommandSkeleton(dependencies: dependencies(FakeSimctl([])), commandLine: "simflock status")
        let usage = SimflockError(.usage, message: "m", next: "simflock --help")
        #expect(skeleton.withNext(usage) as? SimflockError == usage)
        let sandboxed = SimflockError(.sandboxed, message: "m")
        #expect(skeleton.withNext(sandboxed) as? SimflockError == sandboxed)
    }

    @Test func commandLineQuotesWhatTheShellWouldSplit() {
        #expect(CommandSkeleton.commandLine(["status", "--human"]) == "simflock status --human")
        #expect(CommandSkeleton.commandLine(["claim", "base", "--name", "ui worker", "--agent", "s/a"])
            == "simflock claim base --name 'ui worker' --agent s/a")
        #expect(CommandSkeleton.commandLine(["release", "--name", "it's", ""]) == "simflock release --name 'it'\\''s' ''")
    }
}
