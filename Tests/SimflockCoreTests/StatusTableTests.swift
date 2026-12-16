import Foundation
@testable import SimflockCore
import SimflockTestSupport
import Testing

/// Tier 1: `status --human` as text at width 78 with colour off.
@Suite struct StatusTableTests {
    typealias P = Pool
    static let home = "/Users/tester"


    static func text(_ report: StatusReport, width: Int = 78, style: TerminalStyle = .plain) -> String {
        report.table(home: home, width: width, style: style)
    }

    func report(_ simulators: [SimulatorRecord], claims: [ClaimRecord] = [], listed: [ListedSimulator], memory: UInt64 = 32, pressure: MemoryPressure? = nil) throws -> StatusReport {
        let scratch = ScratchFolder()
        let deps = StatusTests().dependencies(scratch, CommandSkeletonTests.FakeSimctl(listed), memory: memory, pressure: pressure)
        try deps.stateStore.withLock { $0 = State(simulators: simulators, claims: claims) }
        return try StatusCommand.run(deps, commandLine: "simflock status")
    }

    @Test func aPopulatedPoolOverBudgetWithADedicatedSimulatorOnAGoneRuntime() throws {
        var dedicated = P.record(4, set: "account", dedicated: "app")
        dedicated.runtime = "com.apple.CoreSimulator.SimRuntime.iOS-26-0"  // no longer installed
        let listed = [
            P.listed(1, .booted), P.listed(2, .booted), P.listed(3, .shutdown), P.listed(4, .booted, set: "account"),
            ListedSimulator(udid: "OWN-1", name: "iPhone 18 Pro", state: .booted, deviceType: P.deviceType, runtime: P.runtime),
        ]
        let report = try report(
            [P.record(1, lastReleased: P.now), P.record(2, warmSince: P.now.addingTimeInterval(-150)), P.record(3), dedicated],
            claims: [P.claim(1, leaseEnd: P.now.addingTimeInterval(112 * 60 + 30))], listed: listed, memory: 32, pressure: .warn
        )
        #expect(Self.text(report) == """
        SIMULATOR           STATE     SET      DEVICE         RUNTIME   CLAIM       NOTE                                    UDID
        simflock base 1     claimed   base     iPhone 18 Pro  27.2      c-00000001                                          00000000-0000-4000-8000-000000000001
        simflock base 2     warm      base     iPhone 18 Pro  27.2      -           shuts down in 7 min                     00000000-0000-4000-8000-000000000002
        simflock base 3     shutdown  base     iPhone 18 Pro  27.2      -                                                   00000000-0000-4000-8000-000000000003
        simflock account 4  warm      account  iPhone 18 Pro  iOS-26-0  -           shuts down in 10 min, dedicated to app  00000000-0000-4000-8000-000000000004

        CLAIM       SIMULATOR        CHECKOUT     IDENTITY  NAME  OWNER         LEASE
        c-00000001  simflock base 1  ~/Repos/app  s1/main   -     4242 (alive)  112 min

         Memory   21.6 of 16.0 GB budget · ! over budget by 5.6 · ceiling 24.0
                  pressure warn
                  pool 11.6 · test clones 0.0 · other simulators 10.0
                  iPhone 18 Pro (default set, Booted): 10.0 GB
         Disk     123.0 GB free · the pool takes 1.9 GB
         Pool     3 of 8 simulators · 1 dedicated · 0 of 2 prepares running

         Dedicated on an older runtime
           simflock account 4 (app): its runtime iOS-26-0 is not installed

        """)
        let coloured = Self.text(report, style: .coloured)
        #expect(coloured.contains("\u{1B}[31m! over budget by 5.6\u{1B}[0m"))
        #expect(TerminalText.stripped(coloured) == Self.text(report))
    }

    @Test func anEmptyPoolSaysSoAndHasNoClaims() throws {
        let report = try report([], listed: [])
        #expect(Self.text(report) == """
        No simulators in the pool yet. An agent's first `simflock claim` creates one.

        No claims.

         Memory   0.0 of 16.0 GB budget · ceiling 24.0 · pressure unknown
                  pool 0.0 · test clones 0.0 · other simulators 0.0
         Disk     123.0 GB free · the pool takes 0.0 GB
         Pool     0 of 8 simulators · 0 dedicated · 0 of 2 prepares running

        """)
    }

    @Test func preparesInFlightPendingMemoryAndBusyRows() throws {
        let key = ClaimKey(checkout: "/Users/tester/Repos/app", set: "base")
        let creating = P.record(3, udid: .some(nil), busy: BusyMark(owner: ProcessRef(P.agent), claimKey: key, step: .create, prepare: true, started: P.now))
        let booting = P.record(2, busy: BusyMark(owner: ProcessRef(P.agent), claimKey: key, step: .boot, prepare: false, started: P.now))
        let report = try report([P.record(1), booting, creating], claims: [P.claim(1)], listed: [P.listed(1, .booted), P.listed(2, .shutdown)], memory: 32)
        #expect(Self.text(report) == """
        SIMULATOR        STATE    SET   DEVICE         RUNTIME  CLAIM       NOTE                UDID
        simflock base 1  claimed  base  iPhone 18 Pro  27.2     c-00000001                      00000000-0000-4000-8000-000000000001
        simflock base 2  busy     base  iPhone 18 Pro  27.2     -           boot by pid 4242    00000000-0000-4000-8000-000000000002
        simflock base 3  busy     base  iPhone 18 Pro  27.2     -           create by pid 4242  -

        CLAIM       SIMULATOR        CHECKOUT     IDENTITY  NAME  OWNER         LEASE
        c-00000001  simflock base 1  ~/Repos/app  s1/main   -     4242 (alive)  60 min

         Memory   3.8 of 16.0 GB budget · ceiling 24.0 · pressure unknown
                  pool 3.8 · test clones 0.0 · other simulators 0.0
                  7.6 GB more for claims in progress
         Disk     123.0 GB free · the pool takes 0.9 GB
         Pool     3 of 8 simulators · 0 dedicated · 1 of 2 prepares running

        """)
    }

    @Test func theSlowBlockKeepsTheHintTheMedianAndEveryNearLimitEvent() throws {
        var report = try report([], listed: [])
        report.slow = SlowReport(
            medianSlimSeconds: 100, slimRuns: 3,
            nearLimit: [
                .init(event: "boot", name: "simflock base 1", seconds: 190, limitSeconds: 240, time: "2026-12-16T10:00:00.000Z"),
                .init(event: "shutdown", name: "simflock base 2", seconds: 55.5, limitSeconds: 60, time: "2026-12-16T09:00:00.000Z"),
            ]
        )
        #expect(Self.text(report) == """
        No simulators in the pool yet. An agent's first `simflock claim` creates one.

        No claims.

         Memory   0.0 of 16.0 GB budget · ceiling 24.0 · pressure unknown
                  pool 0.0 · test clones 0.0 · other simulators 0.0
         Disk     123.0 GB free · the pool takes 0.0 GB
         Pool     0 of 8 simulators · 0 dedicated · 0 of 2 prepares running

         Slow     Simulator work on this Mac is slow. If a security scanner (for
                  example Microsoft Defender) runs here, ask for
                  ~/Library/Developer/CoreSimulator and
                  /Library/Developer/CoreSimulator to be excluded from real-time
                  scanning.
                  simslim on: median 100.0 s over 3 runs
                  boot simflock base 1: 190.0 s of 240.0 s at 2026-12-16T10:00:00.000Z
                  shutdown simflock base 2: 55.5 s of 60.0 s at
                  2026-12-16T09:00:00.000Z

        """)
        report.slow?.medianSlimSeconds = nil
        #expect(!Self.text(report).contains("simslim on"))
    }

    /// A row is never cut to the width: a UDID stays copyable.
    @Test func tableRowsAreNeverCutToTheWidth() throws {
        let report = try report([P.record(1)], listed: [P.listed(1, .booted)])
        let narrow = Self.text(report, width: 30)
        #expect(narrow.contains(Pool.udid(1)))
        #expect(narrow.split(separator: "\n").contains { $0.count > 30 && $0.hasPrefix("simflock base 1") })
    }
}
