import Foundation
@testable import SimflockCore
import Testing

/// The lock inside one process. `flock` locks belong to an open file description, so a second
/// `open` of the same file in this process stands in for another process.
@Suite struct StateLockTests {
    static let holder = ProcessRef(pid: 4242, startMicroseconds: 1_800_000_000_000_001)

    /// Opens and locks `file` the way another process would; returns the descriptor.
    static func lockElsewhere(_ file: URL) throws -> Int32 {
        let fd = open(file.path(percentEncoded: false), O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        try #require(fd >= 0)
        try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
        return fd
    }

    static func lockFile() throws -> (TemporaryStateFolder, URL) {
        let home = TemporaryStateFolder()
        try FileManager.default.createDirectory(at: home.folder, withIntermediateDirectories: true)
        return (home, home.file(StateStore.lockFileName))
    }

    @Test func holderIsRecordedWhileHeldAndClearedOnRelease() throws {
        let (home, file) = try Self.lockFile()
        defer { withExtendedLifetime(home) {} }
        let held = try StateLock(file: file).acquire(holder: Self.holder)
        let record = try JSONDecoder().decode(ProcessRef.self, from: Data(contentsOf: file))
        #expect(record == Self.holder)
        held.release()
        #expect(try Data(contentsOf: file).isEmpty)
    }

    @Test func descriptorIsCloseOnExec() throws {
        let (home, file) = try Self.lockFile()
        defer { withExtendedLifetime(home) {} }
        let held = try StateLock(file: file).acquire(holder: Self.holder)
        #expect(fcntl(held.fd, F_GETFD) & FD_CLOEXEC != 0)
        held.release()
    }

    @Test func releaseLetsTheNextAcquireThrough() throws {
        let (home, file) = try Self.lockFile()
        defer { withExtendedLifetime(home) {} }
        let lock = StateLock(file: file, deadline: 0.2)
        for _ in 0..<3 {
            let held = try lock.acquire(holder: Self.holder)
            held.release()
        }
    }

    /// The deadline must fire on the waiting call even after Foundation `Process` has run,
    /// which leaves Dispatch threads in the process (a process-wide timer signal could be
    /// delivered to one of them instead).
    @Test func deadlineFiresAfterAChildWasSpawned() throws {
        let child = try FoundationProcessRunner().run(ProcessRequest(executable: URL(filePath: "/usr/bin/true")))
        #expect(child.succeeded)

        let (home, file) = try Self.lockFile()
        defer { withExtendedLifetime(home) {} }
        let other = try Self.lockElsewhere(file)
        defer { close(other) }
        try Data(#"{"pid":31337,"startMicroseconds":1800000000000000}"#.utf8).write(to: file)

        let started = ContinuousClock.now
        #expect {
            _ = try StateLock(file: file, deadline: 0.3).acquire(holder: Self.holder)
        } throws: { error in
            guard let error = error as? SimflockError else { return false }
            return error.id == .lockTimeout && error.action == .retry && error.message.contains("process 31337 ")
                && error.message.contains("more than 0.3 s")
        }
        let waited = started.duration(to: .now)
        #expect(waited >= .milliseconds(300))
        #expect(waited < .seconds(3))
    }

    @Test func timeoutWithNoHolderRecordSaysSo() throws {
        let (home, file) = try Self.lockFile()
        defer { withExtendedLifetime(home) {} }
        let other = try Self.lockElsewhere(file)
        defer { close(other) }
        #expect {
            _ = try StateLock(file: file, deadline: 0.1).acquire(holder: Self.holder)
        } throws: { error in
            (error as? SimflockError)?.message == "Another process has held simflock's state lock for more than 0.1 s."
        }
    }

    /// A waiter abandoned at the deadline gives the lock back as soon as it gets it.
    @Test func abandonedWaiterDoesNotKeepTheLock() throws {
        let (home, file) = try Self.lockFile()
        defer { withExtendedLifetime(home) {} }
        let other = try Self.lockElsewhere(file)
        #expect(throws: SimflockError.self) {
            _ = try StateLock(file: file, deadline: 0.1).acquire(holder: Self.holder)
        }
        flock(other, LOCK_UN)
        close(other)
        // The abandoned waiter takes the lock and drops it again; then this gets it.
        let held = try StateLock(file: file, deadline: 5).acquire(holder: Self.holder)
        held.release()
    }

    /// The holder lets go on a thread of its own, not on a Dispatch queue: on a loaded CI runner
    /// the shared pool can be busy past the deadline, and the waiter would time out.
    @Test func waiterGetsTheLockWhenTheHolderLetsGo() throws {
        let (home, file) = try Self.lockFile()
        defer { withExtendedLifetime(home) {} }
        let other = try Self.lockElsewhere(file)
        Thread.detachNewThread {
            usleep(200_000)
            flock(other, LOCK_UN)
            close(other)
        }
        let started = ContinuousClock.now
        let held = try StateLock(file: file, deadline: 5).acquire(holder: Self.holder)
        #expect(started.duration(to: .now) >= .milliseconds(150))
        held.release()
    }
}
