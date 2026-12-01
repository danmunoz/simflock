import Foundation
@testable import SimflockCore
import SimflockTestSupport
import Testing

/// A temporary state folder for one test, removed when the test ends. The folder itself is not
/// created, so the store's first use has to.
final class TemporaryStateFolder {
    let root: URL
    let folder: URL

    init() {
        root = FileManager.default.temporaryDirectory.appending(path: "simflock-test-\(UUID().uuidString)")
        folder = root.appending(path: "nested/home", directoryHint: .isDirectory)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    var paths: Paths {
        Paths(environment: FakeEnvironment(variables: ["SIMFLOCK_HOME": folder.path(percentEncoded: false)]))
    }

    func file(_ name: String) -> URL { folder.appending(path: name, directoryHint: .notDirectory) }

    func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: file(name).path(percentEncoded: false)) }

    func store(clock: FakeClock = FakeClock(), deadline: Double = 30) -> StateStore {
        StateStore(
            paths: paths,
            processTable: FakeProcessTable(
                currentPID: 4242,
                entries: [ProcessEntry(pid: 4242, parentPID: 1, startMicroseconds: 1_800_000_000_000_001, name: "simflock")]
            ),
            clock: clock,
            lockDeadline: deadline
        )
    }
}

struct InjectedFault: Error {}

@Suite struct StateStoreTests {
    static func simulator(_ name: String) -> SimulatorRecord {
        SimulatorRecord(name: name, set: "base", deviceType: "d", runtime: "r")
    }

    @Test func missingFileReadsAsEmptyAndFolderIsCreated() throws {
        let home = TemporaryStateFolder()
        defer { withExtendedLifetime(home) {} }
        let state = try home.store().withLock { $0 }
        #expect(state == State())
        #expect(home.exists(StateStore.lockFileName))
        #expect(!home.exists(StateStore.stateFileName))
    }

    @Test func changeIsWrittenAndReadBack() throws {
        let home = TemporaryStateFolder()
        defer { withExtendedLifetime(home) {} }
        let store = home.store()
        try store.withLock { $0.simulators.append(Self.simulator("a")) }
        let names = try store.withLock { $0.simulators.map(\.name) }
        #expect(names == ["a"])
        #expect(!home.exists(StateStore.temporaryFileName))
        let attributes = try FileManager.default.attributesOfItem(atPath: home.folder.path(percentEncoded: false))
        #expect(attributes[.posixPermissions] as? Int == 0o700)
    }

    @Test func throwingBodyWritesNothingAndLogsNothing() throws {
        let home = TemporaryStateFolder()
        defer { withExtendedLifetime(home) {} }
        let store = home.store()
        try store.withLock { $0.simulators.append(Self.simulator("a")) }
        #expect(throws: InjectedFault.self) {
            try store.withLock { state, events in
                state.simulators.append(Self.simulator("b"))
                events.append(Event(.create))
                throw InjectedFault()
            }
        }
        #expect(try store.withLock { $0.simulators.map(\.name) } == ["a"])
        #expect(!home.exists(EventLog.fileName))
        // The lock was released: a short deadline does not time out.
        #expect(try home.store(deadline: 0.2).withLock { $0.simulators.count } == 1)
    }

    @Test func eventsAreAppendedAfterTheWrite() throws {
        let home = TemporaryStateFolder()
        defer { withExtendedLifetime(home) {} }
        try home.store().withLock { state, events in
            state.simulators.append(Self.simulator("a"))
            events.append(Event(.create, fields: [("name", "a")]))
        }
        let log = try String(contentsOf: home.file(EventLog.fileName), encoding: .utf8)
        #expect(log == #"{"time":"2027-01-15T08:00:00.000Z","event":"create","pid":4242,"name":"a"}"# + "\n")
    }

    /// A write that fails after the temporary file is written, before `rename`, leaves the old
    /// state file whole, removes the temporary file, and the next write works.
    @Test func failureBeforeRenameLeavesTheOldFileWhole() throws {
        let home = TemporaryStateFolder()
        defer { withExtendedLifetime(home) {} }
        try home.store().withLock { $0.simulators.append(Self.simulator("a")) }
        let before = try Data(contentsOf: home.file(StateStore.stateFileName))

        var failing = home.store()
        failing.beforeRename = { throw InjectedFault() }
        #expect(throws: InjectedFault.self) {
            try failing.withLock { $0.simulators.append(Self.simulator("b")) }
        }
        #expect(try Data(contentsOf: home.file(StateStore.stateFileName)) == before)
        #expect(!home.exists(StateStore.temporaryFileName))

        try home.store().withLock { $0.simulators.append(Self.simulator("c")) }
        #expect(try home.store().withLock { $0.simulators.map(\.name) } == ["a", "c"])
    }

    /// A writer killed before `rename` leaves its temporary file; it is not in the way.
    @Test func temporaryFileLeftByAKilledWriterIsOverwritten() throws {
        let home = TemporaryStateFolder()
        defer { withExtendedLifetime(home) {} }
        try home.store().withLock { $0.simulators.append(Self.simulator("a")) }
        try Data("{\"version\": 1, \"simul".utf8).write(to: home.file(StateStore.temporaryFileName))

        #expect(try home.store().withLock { $0.simulators.map(\.name) } == ["a"])
        try home.store().withLock { $0.simulators.append(Self.simulator("b")) }
        #expect(try home.store().withLock { $0.simulators.map(\.name) } == ["a", "b"])
        #expect(!home.exists(StateStore.temporaryFileName))
    }

    @Test func unknownVersionOnDiskIsInternal() throws {
        let home = TemporaryStateFolder()
        defer { withExtendedLifetime(home) {} }
        try FileManager.default.createDirectory(at: home.folder, withIntermediateDirectories: true)
        try Data(#"{"version": 7}"#.utf8).write(to: home.file(StateStore.stateFileName))
        #expect {
            try home.store().withLock { _ in }
        } throws: { error in
            (error as? SimflockError)?.id == .internal && (error as? SimflockError)?.next == "simflock --version"
        }
    }

    @Test func folderThatCannotBeCreatedIsSandboxed() throws {
        let home = TemporaryStateFolder()
        defer { withExtendedLifetime(home) {} }
        try FileManager.default.createDirectory(at: home.root, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: home.root.path(percentEncoded: false))
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: home.root.path(percentEncoded: false))
        }
        #expect {
            try home.store().withLock { _ in }
        } throws: { error in
            (error as? SimflockError)?.id == .sandboxed
        }
    }
}
