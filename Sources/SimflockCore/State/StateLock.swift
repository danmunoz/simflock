import Foundation
import Synchronization

/// The exclusive `flock` on `state.lock`.
///
/// The wait is a blocking `flock(LOCK_EX)` on a waiter thread, bounded by a deadline that the
/// calling thread keeps with a semaphore. A deadline of 0 makes one non-blocking attempt and
/// fails at once. No signal and no timer: a process-wide `SIGALRM` may
/// reach a thread other than the one blocked in `flock`, and its default action kills the
/// process. If the deadline passes first, the waiter thread is abandoned: it keeps the
/// descriptor, and when it gets the lock later it unlocks and closes it at once.
public struct StateLock: Sendable {
    /// Twice `Simctl.listingTimeout`: every command lists the simulators under the lock, so a
    /// waiter outlasts one holder whose listing runs to its limit, and most of a second.
    public static let defaultDeadline = 2 * Simctl.listingTimeout

    public let file: URL
    public let deadline: Double

    public init(file: URL, deadline: Double = Self.defaultDeadline) {
        self.file = file
        self.deadline = deadline
    }

    /// The lock, held until `release()` or until this value is dropped.
    public struct Held: ~Copyable {
        let fd: Int32

        /// Clears the holder record, unlocks and closes.
        public consuming func release() {
            StateLock.unlock(fd)
            discard self
        }

        deinit { StateLock.unlock(fd) }
    }

    /// The most times `acquire` opens the lock file again because the one it locked was replaced.
    static let maxReopens = 8

    /// Takes the lock and writes `holder` into the lock file. `prepare` runs before each open of
    /// the file: it makes the folder.
    ///
    /// `uninstall` unlinks the lock file while it holds the lock. A process that had the file
    /// open by then gets a lock on a file no path names any more, which excludes nobody: the
    /// next process creates a new file and locks that. So the lock counts only when the locked
    /// descriptor is still the file at the path; otherwise it is dropped and the file opened again.
    public func acquire(
        holder: ProcessRef, prepare: () throws(SimflockError) -> Void = { () throws(SimflockError) in }
    ) throws(SimflockError) -> Held {
        let path = file.path(percentEncoded: false)
        for _ in 0...Self.maxReopens {
            try prepare()
            // O_CLOEXEC: a spawned child must not inherit the lock and keep holding it after simflock exits.
            let fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw SandboxErrors.stateFolder("open", path: path, errno: errno) }

            switch Self.tryLock(fd) {
            case 0:
                break
            case EWOULDBLOCK:
                // A deadline of 0 is a try-lock: the one `LOCK_NB` attempt above, no waiter thread.
                guard deadline > 0 else {
                    close(fd)
                    throw timeoutError()
                }
                try waitForLock(fd)
            case let code:
                close(fd)
                throw SandboxErrors.stateFolder("flock", path: path, errno: code)
            }
            if Self.isFile(fd, at: path) {
                Self.writeHolder(holder, to: fd)
                return Held(fd: fd)
            }
            flock(fd, LOCK_UN)
            close(fd)
        }
        throw timeoutError()
    }

    /// Whether `fd` is still the file `path` names: not unlinked, not replaced.
    static func isFile(_ fd: Int32, at path: String) -> Bool {
        var held = stat()
        var named = stat()
        guard fstat(fd, &held) == 0, held.st_nlink > 0, stat(path, &named) == 0 else { return false }
        return held.st_dev == named.st_dev && held.st_ino == named.st_ino
    }

    private static func tryLock(_ fd: Int32) -> Int32 {
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            if errno != EINTR { return errno }
        }
        return 0
    }

    /// Blocks in `flock(LOCK_EX)` on a waiter thread until it returns or the deadline passes.
    /// On return without an error the lock is held on `fd`; on a throw `fd` is no longer ours.
    private func waitForLock(_ fd: Int32) throws(SimflockError) {
        let waiter = LockWaiter()
        Thread.detachNewThread {
            var result: Int32 = 0
            while flock(fd, LOCK_EX) != 0 {
                if errno != EINTR {
                    result = errno
                    break
                }
            }
            if waiter.finish(result) {
                // Abandoned at the deadline: nobody else will use this descriptor.
                if result == 0 { flock(fd, LOCK_UN) }
                close(fd)
            }
        }
        if waiter.done.wait(timeout: .now() + max(deadline, 0)) == .timedOut, waiter.abandon() {
            throw timeoutError()
        }
        let result = waiter.result
        if result != 0 {
            close(fd)
            throw SandboxErrors.stateFolder("flock", path: file.path(percentEncoded: false), errno: result)
        }
    }

    /// `lock_timeout`, naming the holder recorded in the lock file when there is one.
    func timeoutError() -> SimflockError {
        let seconds = String(format: "%g", deadline)
        let holder = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(ProcessRef.self, from: $0) }
        guard let holder else {
            return SimflockError(.lockTimeout, message: "Another process has held simflock's state lock for more than \(seconds) s.")
        }
        var started = ""
        if holder.startMicroseconds > 0 {
            let date = Date(timeIntervalSince1970: Double(holder.startMicroseconds) / 1_000_000)
            started = " (started \(date.formatted(.iso8601)))"
        }
        return SimflockError(
            .lockTimeout,
            message: "simflock process \(holder.pid)\(started) has held the state lock "
                + "for more than \(seconds) s. If that process is stopped (SIGSTOP, or a job suspended with Ctrl-Z), "
                + "it blocks every simflock command until it is resumed or ends."
        )
    }

    /// Records the holder as one JSON line, so a waiter that times out can name it.
    private static func writeHolder(_ holder: ProcessRef, to fd: Int32) {
        let line = Array((JSONValue.object([
            ("pid", .int(Int(holder.pid))),
            ("startMicroseconds", .int(Int(holder.startMicroseconds))),
        ]).compact + "\n").utf8)
        // Best effort: it only improves the timeout message.
        _ = ftruncate(fd, 0)
        _ = line.withUnsafeBytes { pwrite(fd, $0.baseAddress, $0.count, 0) }
    }

    fileprivate static func unlock(_ fd: Int32) {
        _ = ftruncate(fd, 0)
        flock(fd, LOCK_UN)
        close(fd)
    }
}

/// The hand-over between the calling thread and the waiter thread.
private final class LockWaiter: Sendable {
    private enum Phase {
        case waiting
        case finished(Int32)
        case abandoned
    }

    private let phase = Mutex(Phase.waiting)
    let done = DispatchSemaphore(value: 0)

    /// Called by the waiter thread when `flock` returns. True when the caller already gave up.
    func finish(_ result: Int32) -> Bool {
        let abandoned = phase.withLock { phase in
            if case .abandoned = phase { return true }
            phase = .finished(result)
            return false
        }
        if !abandoned { done.signal() }
        return abandoned
    }

    /// Called by the caller at the deadline. False when the waiter finished first.
    func abandon() -> Bool {
        phase.withLock { phase in
            guard case .waiting = phase else { return false }
            phase = .abandoned
            return true
        }
    }

    /// The waiter's errno, 0 for the lock. Only read after `finish` won.
    var result: Int32 {
        phase.withLock { phase in
            if case let .finished(result) = phase { return result }
            return EINVAL
        }
    }
}
