import Foundation

/// State timestamps are whole milliseconds, ISO 8601 in UTC. Every comparison of stored times goes through `milliseconds`, and every time
/// simflock stores is `canonical`, so a time read back from `state.json` is the same `Date` as
/// the one written. Foundation's ISO 8601 style truncates the fraction and loses a millisecond on
/// most round trips, so simflock formats the fraction itself.
public enum Milliseconds {
    /// Milliseconds since 1970, rounded to the nearest one.
    public static func of(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded())
    }

    public static func date(_ milliseconds: Int64) -> Date {
        Date(timeIntervalSince1970: Double(milliseconds) / 1000)
    }

    /// `date` rounded to its millisecond.
    public static func canonical(_ date: Date) -> Date {
        self.date(of(date))
    }

    /// `2026-11-24T10:00:00.123Z`.
    public static func format(_ date: Date) -> String {
        let total = of(date)
        let seconds = total >= 0 ? total / 1000 : (total - 999) / 1000
        let fraction = total - seconds * 1000
        let whole = Date(timeIntervalSince1970: Double(seconds)).formatted(.iso8601)
        // `.iso8601` prints `…:SSZ`; the fraction goes before the `Z`.
        return String(whole.dropLast()) + String(format: ".%03lldZ", fraction)
    }

    /// Parses ISO 8601 with or without a fraction, rounded to its millisecond.
    public static func parse(_ text: String) -> Date? {
        if let date = try? fractional.parse(text) { return canonical(date) }
        if let date = try? Date(text, strategy: .iso8601) { return canonical(date) }
        return nil
    }

    private static let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
}
