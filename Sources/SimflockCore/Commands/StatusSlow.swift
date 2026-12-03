import Foundation

/// Whether simulator work on this Mac is slow, read from the event log (a corporate scanner can
/// slow every boot): the slow-step rule behind `status`'s `slow` key.
public struct SlowReport: Sendable, Equatable {
    public struct NearLimit: Sendable, Equatable {
        public var event: String
        public var name: String
        public var seconds: Double
        public var limitSeconds: Double
        public var time: String
    }

    public static let window: TimeInterval = 7 * 24 * 3600
    public static let medianThreshold = 90.0
    public static let minimumSlimRuns = 3
    public static let nearLimitShare = 0.8
    public static let maxNearLimit = 5
    public static let hint =
        "Simulator work on this Mac is slow. If a security scanner (for example Microsoft Defender) runs here, "
        + "ask for ~/Library/Developer/CoreSimulator and /Library/Developer/CoreSimulator to be excluded from "
        + "real-time scanning."

    public var medianSlimSeconds: Double?
    public var slimRuns: Int
    public var nearLimit: [NearLimit]

    /// The report for the lines of `events.jsonl` (unparseable lines are skipped), or nil when
    /// the Mac does not look slow. Only the last 7 days count.
    public static func evaluate(lines: [String], now: Date, timing: Timing) -> SlowReport? {
        let since = now.addingTimeInterval(-window)
        var slims: [Double] = []
        var near: [(Date, NearLimit)] = []
        // The log holds up to 5 MiB: parse only the lines that can count.
        for line in lines where line.contains("\"seconds\"") {
            guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let kind = object["event"] as? String,
                  let text = object["time"] as? String, let time = Milliseconds.parse(text), time >= since,
                  let seconds = (object["seconds"] as? NSNumber)?.doubleValue
            else { continue }
            if kind == "slim", object["result"] as? String == "done" { slims.append(seconds) }
            let limit: Double
            switch kind {
            case "slim": limit = timing.slimTimeout
            case "boot": limit = 2 * timing.bootTimeout  // `simctl boot` plus `bootstatus`
            case "shutdown": limit = timing.shutdownTimeout
            default: continue
            }
            if seconds >= nearLimitShare * limit {
                near.append((time, NearLimit(
                    event: kind, name: object["name"] as? String ?? "", seconds: seconds, limitSeconds: limit, time: text
                )))
            }
        }
        let median = Self.median(slims)
        let slowSlims = slims.count >= minimumSlimRuns && (median ?? 0) >= medianThreshold
        guard slowSlims || !near.isEmpty else { return nil }
        let recent = near.sorted { $0.0 > $1.0 }.prefix(maxNearLimit).map(\.1)
        return SlowReport(medianSlimSeconds: median, slimRuns: slims.count, nearLimit: recent)
    }

    /// Reads the current `events.jsonl` without the state lock: it is append-only.
    public static func read(paths: Paths, now: Date, timing: Timing) -> SlowReport? {
        let file = paths.stateFolder.appending(path: EventLog.fileName, directoryHint: .notDirectory)
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        return evaluate(lines: text.split(separator: "\n").map(String.init), now: now, timing: timing)
    }

    static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let middle = sorted.count / 2
        return sorted.count % 2 == 1 ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2
    }

    public var json: JSONValue {
        .object([
            ("medianSlimSeconds", medianSlimSeconds.map { .double(StatusReport.tenths($0)) } ?? .null),
            ("slimRuns", .int(slimRuns)),
            ("nearLimit", .array(nearLimit.map { entry in
                .object([
                    ("event", .string(entry.event)), ("name", .string(entry.name)),
                    ("seconds", .double(entry.seconds)), ("limitSeconds", .double(entry.limitSeconds)),
                    ("time", .string(entry.time)),
                ])
            })),
            ("hint", .string(Self.hint)),
        ])
    }
}
