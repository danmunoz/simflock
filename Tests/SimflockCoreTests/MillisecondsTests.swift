import Foundation
import SimflockCore
import Testing

/// State timestamps survive `state.json` to the millisecond.
@Suite struct MillisecondsTests {
    @Test func formatsTheExactMillisecond() {
        #expect(Milliseconds.format(Date(timeIntervalSince1970: 1_800_000_000.123)) == "2027-01-15T08:00:00.123Z")
        #expect(Milliseconds.format(Date(timeIntervalSince1970: 1_800_000_000.9996)) == "2027-01-15T08:00:01.000Z")
        #expect(Milliseconds.format(Date(timeIntervalSince1970: 1_800_000_007.918)) == "2027-01-15T08:00:07.918Z")
    }

    /// Foundation's ISO 8601 style loses a millisecond on most of these; simflock's must not.
    @Test func canonicalTimesRoundTripExactly() {
        for step in 0..<20_000 {
            let date = Milliseconds.date(1_800_000_000_000 + Int64(step) * 7919)
            let back = Milliseconds.parse(Milliseconds.format(date))
            #expect(back == date)
            if back != date { return }
        }
    }

    @Test func parsesWithoutAFraction() {
        #expect(Milliseconds.parse("2027-01-15T08:00:00Z") == Date(timeIntervalSince1970: 1_800_000_000))
        #expect(Milliseconds.parse("yesterday") == nil)
    }

    @Test func stateRoundTripKeepsEveryDate() throws {
        let now = Milliseconds.canonical(Date(timeIntervalSince1970: 1_800_000_007.9184))
        let record = SimulatorRecord(
            udid: "U", name: "simflock base 1", set: "base", deviceType: "d", runtime: "r", lastUsed: now,
            lastReleased: now, warmSince: now
        )
        let state = State(simulators: [record])
        let back = try StateCoding.decode(StateCoding.encode(state), file: URL(filePath: "/tmp/state.json"))
        #expect(back == state)
    }
}
