import Foundation
import SimflockCore
import SimflockTestSupport
import Testing

/// Tier 1: the `slow` section of `status`, read from the event log.
@Suite struct StatusSlowTests {
    let now = Pool.now
    let timing = Timing.standard

    func line(_ event: String, _ seconds: Double, ago: TimeInterval = 60, result: String? = nil, name: String = "simflock base 1") -> String {
        var fields = #""time":"\#(Milliseconds.format(now.addingTimeInterval(-ago)))","event":"\#(event)","pid":1,"name":"\#(name)""#
        if let result { fields += #","result":"\#(result)""# }
        return "{\(fields),\"seconds\":\(seconds)}"
    }

    func evaluate(_ lines: [String]) -> SlowReport? { SlowReport.evaluate(lines: lines, now: now, timing: timing) }

    @Test func noEventsIsNotSlow() {
        #expect(evaluate([]) == nil)
    }

    @Test func threeSlowSlimsReportTheirMedian() throws {
        let report = try #require(evaluate([100, 95, 120].map { line("slim", $0, result: "done") }))
        #expect(report.medianSlimSeconds == 100 && report.slimRuns == 3)
        #expect(report.json.compact.contains(#""medianSlimSeconds":100.0,"slimRuns":3,"nearLimit":[],"hint":"Simulator work"#))
    }

    @Test func twoSlowSlimsAreNotEnough() {
        #expect(evaluate([200, 200].map { line("slim", $0, result: "done") }) == nil)
    }

    @Test func fastSlimsAreNotSlow() {
        #expect(evaluate([30, 40, 50, 60].map { line("slim", $0, result: "done") }) == nil)
    }

    @Test func aBootNearItsLimitIsReported() throws {
        let seconds = 2 * timing.bootTimeout * 0.85
        let report = try #require(evaluate([line("boot", seconds, result: "booted")]))
        #expect(report.medianSlimSeconds == nil && report.slimRuns == 0)
        #expect(report.nearLimit.map(\.event) == ["boot"] && report.nearLimit.first?.limitSeconds == 2 * timing.bootTimeout)
        #expect(report.json.compact.contains(#""medianSlimSeconds":null"#))
    }

    @Test func aBootWellUnderItsLimitAndAResetAreIgnored() {
        #expect(evaluate([line("boot", timing.bootTimeout * 0.5), line("reset", 10_000)]) == nil)
    }

    @Test func nearLimitKeepsTheFiveMostRecent() throws {
        let lines = (1...7).map { line("shutdown", timing.shutdownTimeout, ago: Double($0) * 100, name: "sim \($0)") }
        let report = try #require(evaluate(lines))
        #expect(report.nearLimit.map(\.name) == ["sim 1", "sim 2", "sim 3", "sim 4", "sim 5"])
    }

    @Test func eventsOlderThanSevenDaysAreIgnored() {
        let old = 8 * 24 * 3600.0
        let lines = [100, 100, 100].map { line("slim", $0, ago: old, result: "done") } + [line("boot", 10_000, ago: old)]
        #expect(evaluate(lines) == nil)
    }

    @Test func failedSlimsDoNotCountForTheMedian() {
        let report = evaluate([100, 100].map { line("slim", $0, result: "done") } + [line("slim", 100, result: "failed")])
        #expect(report == nil)
    }

    @Test func unparseableLinesAreSkipped() throws {
        let lines = ["not json", "{\"event\":", ""] + [100, 100, 100].map { line("slim", $0, result: "done") }
        #expect(try #require(evaluate(lines)).slimRuns == 3)
    }

    @Test func statusReadsTheLogAndOmitsTheKeyWhenNotSlow() throws {
        let scratch = ScratchFolder()
        let simctl = CommandSkeletonTests.FakeSimctl([])
        let deps = StatusTests().dependencies(scratch, simctl)
        #expect(try !StatusCommand.run(deps, commandLine: "simflock status").json.compact.contains(#""slow""#))
        scratch.write("home/events.jsonl", ([100, 100, 100].map { line("slim", $0, result: "done") } + ["junk"]).joined(separator: "\n") + "\n")
        let report = try StatusCommand.run(deps, commandLine: "simflock status")
        #expect(report.slow?.medianSlimSeconds == 100)
        #expect(report.json.compact.contains(#""slow":{"medianSlimSeconds":100.0"#))
        let text = report.table(home: "/Users/tester", width: 78)
        #expect(text.contains(" Slow     Simulator work on this Mac is slow."))
        #expect(text.contains("          simslim on: median 100.0 s over 3 runs\n"))
    }
}
