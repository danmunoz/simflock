import Foundation

/// A process named across PID reuse: its PID and its start time.
public struct ProcessRef: Codable, Sendable, Hashable {
    public var pid: Int32
    public var startMicroseconds: UInt64

    public init(pid: Int32, startMicroseconds: UInt64) {
        self.pid = pid
        self.startMicroseconds = startMicroseconds
    }

    public init(_ entry: ProcessEntry) {
        self.init(pid: entry.pid, startMicroseconds: entry.startMicroseconds)
    }
}

/// What a claim is for. Two calls with the same key get the same claim.
public struct ClaimKey: Codable, Sendable, Hashable {
    public var checkout: String
    public var set: String
    /// The device type identifier the caller gave, or nil for the default device.
    public var deviceType: String?
    /// The runtime identifier the caller gave, or nil for the newest.
    public var runtime: String?
    public var name: String?
    /// The agent identity (`<session>/<agent>`), or nil.
    public var identity: String?

    public init(
        checkout: String,
        set: String,
        deviceType: String? = nil,
        runtime: String? = nil,
        name: String? = nil,
        identity: String? = nil
    ) {
        self.checkout = checkout
        self.set = set
        self.deviceType = deviceType
        self.runtime = runtime
        self.name = name
        self.identity = identity
    }
}

/// The step a `busy` simulator is in, outside the lock.
public enum BusyStep: String, Codable, Sendable, CaseIterable {
    /// `evict`: an eviction's victim before `simctl delete`. `delete`: its `simctl delete` began;
    /// from then on it never returns to the pool (`evicting`).
    case create, slim, verify, boot, reset, erase, shutdown, evict, delete
}

/// Slow work running on a simulator outside the lock. Nobody else takes a busy simulator.
public struct BusyMark: Codable, Sendable, Hashable {
    public var owner: ProcessRef
    /// The claim the work is for, or nil (a reset or shutdown that reconcile decided).
    public var claimKey: ClaimKey?
    public var step: BusyStep
    /// True when the work is a prepare and takes a prepare slot.
    public var prepare: Bool
    /// When the current step began; a step change restarts it.
    public var started: Date
    /// A release's reset: the key of the claim it released. A `claim` with that key waits for
    /// this reset and takes the simulator back rather than create or evict another.
    public var releasedKey: ClaimKey?

    public init(
        owner: ProcessRef, claimKey: ClaimKey? = nil, step: BusyStep, prepare: Bool, started: Date, releasedKey: ClaimKey? = nil
    ) {
        self.owner = owner
        self.claimKey = claimKey
        self.step = step
        self.prepare = prepare
        self.started = started
        self.releasedKey = releasedKey
    }
}

/// A simulator simflock created.
public struct SimulatorRecord: Codable, Sendable, Hashable {
    /// Nil between recording the name and `simctl create` returning.
    public var udid: String?
    public var name: String
    public var set: String
    public var deviceType: String
    public var runtime: String
    /// The project a dedicated simulator belongs to, or nil for a pool simulator.
    public var dedicatedProject: String?
    public var lastUsed: Date?
    public var lastCheckout: String?
    /// The project of the claim that used it last (its manifest's `name`, else the main
    /// worktree's folder name): a new worktree of the same project still prefers it.
    public var lastProject: String?
    public var lastReleased: Date?
    /// The user apps (bundle IDs) its last finished reset found installed, sorted. A hint for
    /// `claim --app`, never a promise: an app installed after the last reset is not in it, and
    /// one listed may be logged out. Cleared on create and erase. Absent when empty.
    public var apps: [String]?
    /// When its current warm period began: booted with no claim and not busy. Set by a release,
    /// a dropped claim, a cleared busy mark, or the first reconcile that sees it so; cleared when
    /// it is seen shut down or claimed. The window ends `Reconcile.warmWindow` later.
    public var warmSince: Date?
    public var slimmed: Bool
    /// Released or its claim dropped, and not reset yet. Cleared only by a reset (or an erase)
    /// that ran to its end; a claim resets a dirty simulator before it hands it out.
    public var dirty: Bool
    public var busy: BusyMark?
    /// A name-only record whose creator died: its name stays reserved until then, and the record
    /// takes the UDID of a simulator that appears with it.
    public var reservedUntil: Date?
    /// An eviction's `simctl delete` began and did not finish here (its evictor died, or the call
    /// failed or timed out): CoreSimulator may still delete it. Never matched, handed out or
    /// booted; the next eviction picks it first and deletes it again. Absent when false.
    public var evicting: Bool?
    /// A dedicated simulator created and not yet handed to a claim: the first claim it is
    /// delivered to says `"needsSignIn": true` and clears this. Set on its name-only record,
    /// before `simctl create`, so a claim killed mid-prepare leaves it for the one that
    /// continues. Absent when false.
    public var needsSignIn: Bool?

    public var isEvicting: Bool { evicting == true }

    /// Whether `apps` has `bundleID`, ignoring case, as Apple treats bundle IDs: an agent often
    /// types one from memory. `apps` itself keeps the case the simulator reported.
    public func has(app bundleID: String) -> Bool {
        apps?.contains { $0.caseInsensitiveCompare(bundleID) == .orderedSame } == true
    }

    public mutating func record(apps found: [String]) {
        let sorted = Array(Set(found)).sorted()
        apps = sorted.isEmpty ? nil : sorted
    }

    public init(
        udid: String? = nil,
        name: String,
        set: String,
        deviceType: String,
        runtime: String,
        dedicatedProject: String? = nil,
        lastUsed: Date? = nil,
        lastCheckout: String? = nil,
        lastProject: String? = nil,
        lastReleased: Date? = nil,
        apps: [String]? = nil,
        slimmed: Bool = false,
        dirty: Bool = false,
        busy: BusyMark? = nil,
        warmSince: Date? = nil,
        reservedUntil: Date? = nil,
        evicting: Bool? = nil,
        needsSignIn: Bool? = nil
    ) {
        self.udid = udid
        self.name = name
        self.set = set
        self.deviceType = deviceType
        self.runtime = runtime
        self.dedicatedProject = dedicatedProject
        self.lastUsed = lastUsed
        self.lastCheckout = lastCheckout
        self.lastProject = lastProject
        self.lastReleased = lastReleased
        self.apps = apps
        self.warmSince = warmSince
        self.slimmed = slimmed
        self.dirty = dirty
        self.busy = busy
        self.reservedUntil = reservedUntil
        self.evicting = evicting
        self.needsSignIn = needsSignIn
    }
}

/// A live claim on a simulator.
public struct ClaimRecord: Codable, Sendable, Hashable {
    public var id: String
    public var key: ClaimKey
    public var udid: String
    /// The agent process the claim follows; nil when there is none (an agent of kind `other`)
    /// or its `CLAUDE_PID` could not be read. A claim with no owner ends only by `release`, its
    /// session's end or its lease.
    public var owner: ProcessRef?
    public var leaseEnd: Date
    /// True when the claim was made with `claim --erase` (its simulator was erased before it was
    /// handed out); absent otherwise. A resume never erases again.
    public var erase: Bool?
    /// True when the claim was the first to get a dedicated simulator just created: the owner
    /// must sign in. Every call of this claim (a resume too) says so; absent otherwise.
    public var needsSignIn: Bool?

    public init(
        id: String, key: ClaimKey, udid: String, owner: ProcessRef?, leaseEnd: Date, erase: Bool? = nil, needsSignIn: Bool? = nil
    ) {
        self.id = id
        self.key = key
        self.udid = udid
        self.owner = owner
        self.leaseEnd = leaseEnd
        self.erase = erase
        self.needsSignIn = needsSignIn
    }

    /// The `<session>` of the claim's `<session>/<agent>` identity, or nil.
    public var session: String? { Self.session(of: key.identity) }

    /// The `<session>` of a `<session>/<agent>` identity, or nil.
    public static func session(of identity: String?) -> String? {
        identity.map { identity in identity.split(separator: "/", maxSplits: 1).first.map(String.init) ?? identity }
    }
}

/// A claim that found no room: blocked on the memory budget, `maxSimulators` or memory pressure.
/// A `release` that sees one leaves its simulator for it instead of resetting it first
/// (`Waiters`). Kept while the claim, or the agent's retries of it, keep coming back.
public struct Waiter: Codable, Sendable, Hashable {
    public var key: ClaimKey
    /// The limit that held it last: `budget`, `count` or `pressure`.
    public var blocker: String
    /// Its first blocked pass.
    public var since: Date
    /// Its latest blocked pass, refreshed at most every `Waiters.refresh`.
    public var lastSeen: Date

    public init(key: ClaimKey, blocker: String, since: Date, lastSeen: Date) {
        self.key = key
        self.blocker = blocker
        self.since = since
        self.lastSeen = lastSeen
    }
}

/// A session whose `SessionEnd` hook ran: a `claim` of it that began before `ended` records no
/// claim (`EndedSessions`). Kept `EndedSessions.keepMilliseconds`.
public struct EndedSession: Codable, Sendable, Hashable {
    public var session: String
    /// Its latest end: the hook's clock when it started.
    public var ended: Date

    public init(session: String, ended: Date) {
        self.session = session
        self.ended = ended
    }
}

/// The whole of `state.json`.
public struct State: Codable, Sendable, Hashable {
    /// The only format this simflock reads and writes.
    public static let currentVersion = 1

    public var version: Int
    public var simulators: [SimulatorRecord]
    public var claims: [ClaimRecord]
    /// Claims waiting for room, oldest first; absent when none. Optional so the format stays
    /// version 1: an older simflock reads a state that has it and drops it on its next write.
    public var waiters: [Waiter]?
    /// Sessions that ended lately, by session; absent when none. Optional for the same reason as
    /// `waiters`.
    public var endedSessions: [EndedSession]?

    public init(
        simulators: [SimulatorRecord] = [], claims: [ClaimRecord] = [], waiters: [Waiter]? = nil,
        endedSessions: [EndedSession]? = nil
    ) {
        self.version = Self.currentVersion
        self.simulators = simulators
        self.claims = claims
        self.waiters = waiters
        self.endedSessions = endedSessions
    }
}

/// Reads and writes `state.json`. Dates are ISO 8601 in UTC with milliseconds.
public enum StateCoding {
    private struct Header: Decodable {
        let version: Int?
    }

    public static func encode(_ state: State) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(Milliseconds.format(date))
        }
        var data = try encoder.encode(state)
        data.append(0x0A)
        return data
    }

    /// Decodes `data` read from `file`. Every failure is `internal`: simflock never guesses at a
    /// state file it cannot read, since that would lose claims.
    public static func decode(_ data: Data, file: URL) throws(SimflockError) -> State {
        let path = file.path(percentEncoded: false)
        let header: Header
        do {
            header = try JSONDecoder().decode(Header.self, from: data)
        } catch {
            throw SimflockError(.internal, message: "\(path) is not valid JSON: \(error.localizedDescription)")
        }
        guard let version = header.version else {
            throw SimflockError(.internal, message: "\(path) has no \"version\".")
        }
        guard version == State.currentVersion else {
            throw SimflockError(
                .internal,
                message: "\(path) has version \(version); this simflock reads version \(State.currentVersion). "
                    + "A newer simflock wrote it: update simflock, or ask the owner to.",
                next: "simflock --version"
            )
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let text = try container.decode(String.self)
            guard let date = Milliseconds.parse(text) else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Not an ISO 8601 date: \(text)")
            }
            return date
        }
        do {
            return try decoder.decode(State.self, from: data)
        } catch {
            throw SimflockError(.internal, message: "\(path) does not match version \(version): \(error)")
        }
    }
}
