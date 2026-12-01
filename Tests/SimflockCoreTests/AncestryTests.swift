import Foundation
import SimflockCore
import SimflockTestSupport
import Testing

/// Builds a fake process tree: each tuple is (pid, parent, name), started in order.
func processTree(current: Int32 = 1000, _ processes: [(Int32, Int32, String)]) -> FakeProcessTable {
    let entries = processes.enumerated().map { index, process in
        ProcessEntry(pid: process.0, parentPID: process.1, startMicroseconds: 1_800_000_000_000_000 + UInt64(index) * 1_000, name: process.2)
    }
    return FakeProcessTable(currentPID: current, entries: entries)
}

@Suite struct AncestryTests {
    @Test func walkStopsBeforeLaunchd() {
        let table = processTree([(50, 1, "Claude"), (100, 50, "2.1.317"), (200, 100, "zsh"), (1000, 200, "simflock")])
        let ancestry = Ancestry(from: 1000, in: table)
        #expect(ancestry.chain.map(\.pid) == [1000, 200, 100, 50])
        #expect(ancestry.end == .root)
    }

    @Test func walkStopsAtPIDZero() {
        let table = processTree([(5, 0, "kernel child"), (1000, 5, "simflock")])
        let ancestry = Ancestry(from: 1000, in: table)
        #expect(ancestry.chain.map(\.pid) == [1000, 5])
        #expect(ancestry.end == .root)
    }

    @Test(arguments: [Int32(0), 1])
    func walkFromLaunchdOrKernelIsEmpty(_ pid: Int32) {
        let ancestry = Ancestry(from: pid, in: FakeProcessTable())
        #expect(ancestry.chain.isEmpty)
        #expect(ancestry.end == .root)
    }

    @Test func missingParentEndsTheWalk() {
        let table = processTree([(200, 150, "zsh"), (1000, 200, "simflock")])
        let ancestry = Ancestry(from: 1000, in: table)
        #expect(ancestry.chain.map(\.pid) == [1000, 200])
        #expect(ancestry.end == .gone(pid: 150))
    }

    @Test func missingStartProcessGivesAnEmptyChain() {
        let ancestry = Ancestry(from: 4242, in: FakeProcessTable())
        #expect(ancestry.chain.isEmpty)
        #expect(ancestry.end == .gone(pid: 4242))
    }

    @Test func unreadableParentEndsTheWalkAsUnknown() {
        let table = processTree([(200, 150, "zsh"), (1000, 200, "simflock")])
        table.markUnreadable(pid: 150)
        let ancestry = Ancestry(from: 1000, in: table)
        #expect(ancestry.chain.map(\.pid) == [1000, 200])
        #expect(ancestry.end == .unknown(pid: 150, errno: EPERM))
    }

    @Test func repeatedPIDEndsTheWalk() {
        let table = processTree([(10, 11, "a"), (11, 10, "b"), (1000, 10, "simflock")])
        let ancestry = Ancestry(from: 1000, in: table)
        #expect(ancestry.chain.map(\.pid) == [1000, 10, 11])
        #expect(ancestry.end == .repeated(pid: 10))
    }

    @Test func processThatIsItsOwnParentEndsTheWalk() {
        let table = processTree([(10, 10, "a"), (1000, 10, "simflock")])
        let ancestry = Ancestry(from: 1000, in: table)
        #expect(ancestry.chain.map(\.pid) == [1000, 10])
        #expect(ancestry.end == .repeated(pid: 10))
    }

    @Test func depthCapEndsAnEndlessChain() {
        // 2 ← 3 ← … ← 200: deeper than the cap.
        let table = processTree(current: 200, (2...200).map { (Int32($0), Int32($0 - 1), "p") })
        let ancestry = Ancestry(from: 200, in: table)
        #expect(ancestry.chain.count == Ancestry.defaultMaxDepth)
        #expect(ancestry.chain.first?.pid == 200)
        #expect(ancestry.end == .depthLimit)

        let short = Ancestry(from: 200, in: table, maxDepth: 3)
        #expect(short.chain.map(\.pid) == [200, 199, 198])
        #expect(short.end == .depthLimit)
    }
}

@Suite struct LivenessTests {
    static let entry = ProcessEntry(pid: 4242, parentPID: 1, startMicroseconds: 1_800_000_000_123_456, name: "2.1.317")

    @Test func sameStartTimeIsAlive() {
        let table = FakeProcessTable(entries: [Self.entry])
        #expect(table.liveness(of: ProcessRef(Self.entry)) == .alive)
    }

    @Test(arguments: [UInt64(1_800_000_000_123_455), 1_800_000_000_123_457, 1_800_000_001_123_456])
    func livePIDWithAnotherStartTimeIsGone(_ start: UInt64) {
        let table = FakeProcessTable(entries: [Self.entry])
        #expect(table.liveness(of: ProcessRef(pid: 4242, startMicroseconds: start)) == .gone)
    }

    @Test func missingPIDIsGone() {
        #expect(FakeProcessTable().liveness(of: ProcessRef(Self.entry)) == .gone)
    }

    @Test func unreadablePIDIsUnknownNotGone() {
        let table = FakeProcessTable(entries: [Self.entry])
        table.markUnreadable(pid: 4242)
        #expect(table.liveness(of: ProcessRef(Self.entry)) == .unknown)
        #expect(table.liveness(of: ProcessRef(pid: 1, startMicroseconds: 5)) == .unknown)
    }

    @Test func referenceWithoutStartTimeIsUnknownWhileThePIDRuns() {
        let table = FakeProcessTable(entries: [Self.entry])
        #expect(table.liveness(of: ProcessRef(pid: 4242, startMicroseconds: 0)) == .unknown)
        table.remove(pid: 4242)
        #expect(table.liveness(of: ProcessRef(pid: 4242, startMicroseconds: 0)) == .gone)
    }

    @Test func currentProcessFallsBackToNoStartTime() {
        let table = FakeProcessTable(currentPID: 4242, entries: [Self.entry])
        #expect(table.currentProcess() == ProcessRef(Self.entry))
        table.remove(pid: 4242)
        #expect(table.currentProcess() == ProcessRef(pid: 4242, startMicroseconds: 0))
    }

    @Test func startTimeJoinsSecondsAndMicroseconds() {
        #expect(ProcessEntry.startMicroseconds(seconds: 1_795_537_609, microseconds: 705_953) == 1_795_537_609_705_953)
    }
}
