import Foundation
import SimflockCore
import SimflockTestSupport
import Testing

@Suite struct EventLogTests {
    static func read(_ url: URL) throws -> [String] {
        try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map(String.init)
    }

    func log(_ home: TemporaryStateFolder, clock: FakeClock = FakeClock(), limit: Int = EventLog.defaultRotateAtBytes) throws -> EventLog {
        try FileManager.default.createDirectory(at: home.folder, withIntermediateDirectories: true)
        return EventLog(folder: home.folder, clock: clock, pid: 4242, rotateAtBytes: limit)
    }

    @Test func lineShape() throws {
        let home = TemporaryStateFolder()
        defer { withExtendedLifetime(home) {} }
        let log = try log(home)
        let line = log.line(for: Event(.drop, fields: [("udid", "U1"), ("reason", "owner_gone"), ("prepare", false)]))
        #expect(line == #"{"time":"2027-01-15T08:00:00.000Z","event":"drop","pid":4242,"udid":"U1","reason":"owner_gone","prepare":false}"# + "\n")
    }

    @Test func defaultLimitIsFiveMegabytes() {
        #expect(EventLog.defaultRotateAtBytes == 5 * 1024 * 1024)
    }

    @Test func appendsOneLinePerEvent() throws {
        let home = TemporaryStateFolder()
        defer { withExtendedLifetime(home) {} }
        let clock = FakeClock()
        let log = try log(home, clock: clock)
        try log.append([Event(.claim), Event(.boot)])
        clock.advance(seconds: 1.5)
        try log.append([Event(.release)])
        try log.append([])
        let lines = try Self.read(log.file)
        #expect(lines.count == 3)
        #expect(lines[2].hasPrefix(#"{"time":"2027-01-15T08:00:01.500Z","event":"release""#))
    }

    /// Lines here are 70 bytes. With a 250-byte limit, the fourth line would pass it, so the
    /// first three move to `events.1.jsonl`; later rotations replace that file.
    @Test func rotatesAtTheSizeLimit() throws {
        let home = TemporaryStateFolder()
        defer { withExtendedLifetime(home) {} }
        let log = try log(home, limit: 250)
        let lineSize = log.line(for: Event(.create, fields: [("n", 0)])).utf8.count
        #expect(lineSize == 70)

        for n in 1...3 { try log.append([Event(.create, fields: [("n", .int(n))])]) }
        #expect(!FileManager.default.fileExists(atPath: log.rotatedFile.path(percentEncoded: false)))
        try log.append([Event(.create, fields: [("n", 4)])])
        #expect(try Self.read(log.rotatedFile).count == 3)
        #expect(try Self.read(log.file) == [log.line(for: Event(.create, fields: [("n", 4)])).trimmingCharacters(in: .newlines)])

        for n in 5...7 { try log.append([Event(.create, fields: [("n", .int(n))])]) }
        let rotated = try Self.read(log.rotatedFile)
        #expect(rotated.count == 3)
        #expect(rotated.first?.hasSuffix(#""n":4}"#) == true)
        #expect(try Self.read(log.file).count == 1)
        let size = try FileManager.default.attributesOfItem(atPath: log.file.path(percentEncoded: false))[.size] as? Int
        #expect((size ?? .max) <= 250)
    }

    @Test func lineLargerThanTheLimitIsStillWritten() throws {
        let home = TemporaryStateFolder()
        defer { withExtendedLifetime(home) {} }
        let log = try log(home, limit: 10)
        try log.append([Event(.claim)])
        try log.append([Event(.release)])
        #expect(try Self.read(log.file).count == 1)
        #expect(try Self.read(log.rotatedFile).count == 1)
    }
}
