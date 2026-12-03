import Foundation

/// One change, as one line of `events.jsonl`.
public struct Event: Sendable {
    public enum Kind: String, Sendable, CaseIterable {
        case claim, resume, release, drop, boot, slim, shutdown, create, delete, refusal, reset, erase, hook
    }

    /// Keys every line owns; `fields` cannot replace them.
    public static let reservedKeys: Set<String> = ["time", "event", "pid"]

    public var kind: Kind
    /// Printed after the fixed keys, in this order.
    public var fields: [(String, JSONValue)]

    public init(_ kind: Kind, fields: [(String, JSONValue)] = []) {
        precondition(fields.allSatisfy { !Self.reservedKeys.contains($0.0) }, "Event fields must not use a reserved key")
        self.kind = kind
        self.fields = fields
    }
}

/// `events.jsonl` in the state folder: one compact JSON object per line, appended while the
/// state lock is held. When a line would take the file past `rotateAtBytes`, the file first
/// becomes `events.1.jsonl`, replacing the one before.
///
/// A line: `{"time":"2026-11-24T10:00:00.123Z","event":"claim","pid":4242,…}`.
public struct EventLog: Sendable {
    public static let fileName = "events.jsonl"
    public static let rotatedFileName = "events.1.jsonl"
    public static let defaultRotateAtBytes = 5 * 1024 * 1024

    public let file: URL
    public let rotatedFile: URL
    public let rotateAtBytes: Int
    private let clock: any Clock
    private let pid: Int32

    /// `pid` is the writing process, printed in each line.
    public init(folder: URL, clock: any Clock, pid: Int32, rotateAtBytes: Int = Self.defaultRotateAtBytes) {
        self.file = folder.appending(path: Self.fileName, directoryHint: .notDirectory)
        self.rotatedFile = folder.appending(path: Self.rotatedFileName, directoryHint: .notDirectory)
        self.rotateAtBytes = rotateAtBytes
        self.clock = clock
        self.pid = pid
    }

    public func line(for event: Event) -> String {
        let pairs: [(String, JSONValue)] = [
            ("time", .string(Milliseconds.format(clock.now()))),
            ("event", .string(event.kind.rawValue)),
            ("pid", .int(Int(pid))),
        ] + event.fields
        return JSONValue.object(pairs).compact + "\n"
    }

    /// Appends one line per event. Call it with the state lock held: rotation is not safe
    /// against another writer.
    public func append(_ events: [Event]) throws(SimflockError) {
        guard !events.isEmpty else { return }
        let bytes = Array(events.map(line(for:)).joined().utf8)
        let path = file.path(percentEncoded: false)

        var info = stat()
        if stat(path, &info) == 0, info.st_size > 0, Int(info.st_size) + bytes.count > rotateAtBytes {
            guard rename(path, rotatedFile.path(percentEncoded: false)) == 0 else {
                throw SandboxErrors.stateFolder("rename", path: path, errno: errno)
            }
        }

        try write(bytes, to: path)
    }

    /// Appends one event without the state lock, for a failure that kept the lock from this
    /// process (a `SessionEnd` hook's `lock_timeout`). It never rotates, so it cannot race a
    /// rotation; one short `O_APPEND` write does not interleave with another writer's line.
    public func appendWithoutLock(_ event: Event) throws(SimflockError) {
        try write(Array(line(for: event).utf8), to: file.path(percentEncoded: false))
    }

    private func write(_ bytes: [UInt8], to path: String) throws(SimflockError) {
        let fd = open(path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw SandboxErrors.stateFolder("open", path: path, errno: errno) }
        defer { close(fd) }
        try StateFiles.writeAll(bytes, to: fd, path: path)
    }
}
