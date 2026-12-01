import Foundation

/// Times the steps of one prepare, for the event log: its duration, its slowest step and how
/// many prepares ran at once.
struct StepTimer {
    let clock: any Clock
    /// Prepares running, this one included, when this one began: when the claim decided (a
    /// create, a first `simslim on`), or when a re-slim took its slot.
    var preparesAtOnce: Int
    let began: Date
    var steps: [(BusyStep, Double)] = []
    /// A `simctl create` or `simslim on` ran: the work is a prepare.
    var prepared = false
    /// A `simslim on` ran.
    var slimmed = false
    /// A `simctl boot` ran.
    var booted = false

    /// What the slow work took, for the `claim` event: the most it ran of `create`, `slim`,
    /// `erase`, `boot`, `verify` (a simulator that was up), then `reset` (a warm, dirty one).
    var path: String {
        if steps.contains(where: { $0.0 == .create }) { return "create" }
        if slimmed { return "slim" }
        if steps.contains(where: { $0.0 == .erase }) { return "erase" }
        if booted { return "boot" }
        return steps.contains(where: { $0.0 == .verify }) ? "verify" : "reset"
    }

    init(clock: any Clock, preparesAtOnce: Int) {
        self.clock = clock
        self.preparesAtOnce = preparesAtOnce
        began = clock.now()
    }

    var last: Double { steps.last?.1 ?? 0 }

    mutating func time<T>(_ step: BusyStep, _ body: () throws -> T) rethrows -> T {
        let start = clock.now()
        defer { steps.append((step, Self.seconds(from: start, to: clock.now()))) }
        return try body()
    }

    var fields: [(String, JSONValue)] {
        var fields: [(String, JSONValue)] = [("seconds", .double(Self.seconds(from: began, to: clock.now())))]
        guard prepared else { return fields }
        var totals: [BusyStep: Double] = [:]
        for (step, seconds) in steps { totals[step, default: 0] += seconds }
        if let slowest = totals.max(by: { $0.value < $1.value }) {
            fields += [("slowestStep", .string(slowest.key.rawValue)), ("slowestSeconds", .double(slowest.value))]
        }
        fields.append(("preparesAtOnce", .int(preparesAtOnce)))
        return fields
    }

    /// Tenths of a second, never negative.
    static func seconds(from start: Date, to end: Date) -> Double {
        max(0, (end.timeIntervalSince(start) * 10).rounded() / 10)
    }
}
