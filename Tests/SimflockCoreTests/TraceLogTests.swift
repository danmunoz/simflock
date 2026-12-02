import Foundation
import SimflockCore
import SimflockTestSupport
import Testing

@Suite struct TraceLogTests {
    static func lines(_ url: URL) -> [[String: Any]] {
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        return text.split(separator: "\n").compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
    }

    func trace(_ home: TemporaryStateFolder, clock: FakeClock = FakeClock(), limit: Int = TraceLog.defaultRotateAtBytes) throws -> TraceLog {
        try FileManager.default.createDirectory(at: home.folder, withIntermediateDirectories: true)
        return TraceLog(folder: home.folder, clock: clock, pid: 4242, rotateAtBytes: limit)
    }

    @Test func lineShape() throws {
        let home = TemporaryStateFolder()
        defer { withExtendedLifetime(home) {} }
        let trace = try trace(home)
        #expect(trace.line("run", [("tool", "xcrun"), ("seconds", .double(1.25))])
            == #"{"time":"2027-01-15T08:00:00.000Z","event":"run","pid":4242,"tool":"xcrun","seconds":1.25}"# + "\n")
    }

    @Test func writesNothingAndCreatesNoFolderWhenTheStateFolderIsMissing() {
        let home = TemporaryStateFolder()
        defer { withExtendedLifetime(home) {} }
        let trace = TraceLog(folder: home.folder, clock: FakeClock(), pid: 4242)
        trace.write("start", [])
        #expect(!FileManager.default.fileExists(atPath: home.folder.path(percentEncoded: false)))
    }

    @Test func appendsAndRotates() throws {
        let home = TemporaryStateFolder()
        defer { withExtendedLifetime(home) {} }
        let trace = try trace(home, limit: 200)
        let size = trace.line("run", [("n", 0)]).utf8.count
        #expect(size < 100)
        trace.write("run", [("n", 1)])
        trace.write("run", [("n", 2)])
        #expect(Self.lines(trace.file).count == 2)
        #expect(!FileManager.default.fileExists(atPath: trace.rotatedFile.path(percentEncoded: false)))
        trace.write("run", [("n", 3)])
        #expect(Self.lines(trace.rotatedFile).map { $0["n"] as? Int } == [1, 2])
        #expect(Self.lines(trace.file).map { $0["n"] as? Int } == [3])
    }

    /// Off by default: its lines hold arguments, folders and process names. The config file's
    /// `trace` is the only switch: no environment variable turns it on or off. A config file that
    /// does not read is off: the command reports it, not the trace.
    @Test func onlyTheConfigFileTurnsItOn() {
        let scratch = ScratchFolder()
        func trace(_ config: String?, variables: [String: String] = [:]) -> TraceLog? {
            if let config { scratch.write(".config/simflock/config.json", config) }
            let environment = FakeEnvironment(
                variables: variables.merging([Paths.homeVariable: "/tmp/x"]) { $1 }, homeDirectory: scratch.url
            )
            return TraceLog.from(environment: environment, clock: FakeClock(), pid: 1)
        }
        #expect(trace(nil) == nil)
        #expect(trace(nil, variables: ["SIMFLOCK_TRACE": "1"]) == nil)
        #expect(trace(#"{"trace": true}"#)?.file.path(percentEncoded: false) == "/tmp/x/trace.jsonl")
        #expect(trace(#"{"trace": true}"#, variables: ["SIMFLOCK_TRACE": "0"]) != nil)
        #expect(trace(#"{"trace": false}"#) == nil)
        #expect(trace(#"{"trace": false}"#, variables: ["SIMFLOCK_TRACE": "1"]) == nil)
        #expect(trace(#"{"defaultDevice": "iPhone 18 Pro"}"#) == nil)
        #expect(trace("not json") == nil)
        #expect(trace(#"{"trace": "yes"}"#) == nil)
    }

    @Test func tailKeepsTheEnd() {
        #expect(TraceLog.tail("  \n") == nil)
        #expect(TraceLog.tail(" done\n") == "done")
        let long = String(repeating: "a", count: 5000) + "END"
        let tail = TraceLog.tail(long)
        #expect(tail?.hasPrefix("…") == true)
        #expect(tail?.hasSuffix("END") == true)
        #expect(tail?.count == TraceLog.outputTailCharacters + 1)
    }

    @Test func runnerTracesASuccessfulCall() throws {
        let home = TemporaryStateFolder()
        defer { withExtendedLifetime(home) {} }
        let clock = FakeClock()
        let trace = try trace(home, clock: clock)
        let base = FakeProcessRunner { _ in
            clock.advance(seconds: 2.5)
            return ProcessResult(stdout: Data("{}".utf8), stderr: Data("note\n".utf8))
        }
        let runner = TracingProcessRunner(base: base, trace: trace)
        _ = try runner.run(ProcessRequest(executable: URL(filePath: "/usr/bin/xcrun"), arguments: ["simctl", "list"], timeout: 30))
        let line = try #require(Self.lines(trace.file).first)
        #expect(line["event"] as? String == "run")
        #expect(line["tool"] as? String == "xcrun")
        #expect(line["args"] as? [String] == ["simctl", "list"])
        #expect(line["timeout"] as? Double == 30)
        #expect(line["seconds"] as? Double == 2.5)
        #expect(line["status"] as? Int == 0)
        #expect(line["stderr"] as? String == "note")
        #expect(line["stdout"] == nil)
    }

    @Test func runnerKeepsStdoutOfAFailedOrSlowCall() throws {
        let home = TemporaryStateFolder()
        defer { withExtendedLifetime(home) {} }
        let clock = FakeClock()
        let trace = try trace(home, clock: clock)
        let base = FakeProcessRunner { request in
            if request.arguments == ["slow"] {
                clock.advance(seconds: TracingProcessRunner.slowSeconds)
                return ProcessResult(stdout: Data("slow output".utf8))
            }
            return ProcessResult(status: 3, timedOut: true, stdout: Data("partial".utf8))
        }
        let runner = TracingProcessRunner(base: base, trace: trace)
        _ = try runner.run(ProcessRequest(executable: URL(filePath: "/x/simslim"), arguments: ["fail"]))
        _ = try runner.run(ProcessRequest(executable: URL(filePath: "/x/simslim"), arguments: ["slow"]))
        let lines = Self.lines(trace.file)
        #expect(lines.map { $0["stdout"] as? String } == ["partial", "slow output"])
        #expect(lines.first?["status"] as? Int == 3)
        #expect(lines.first?["timedOut"] as? Bool == true)
    }

    @Test func runnerTracesALaunchFailureAndRethrows() throws {
        struct LaunchFailed: Error {}
        let home = TemporaryStateFolder()
        defer { withExtendedLifetime(home) {} }
        let trace = try trace(home)
        let runner = TracingProcessRunner(base: FakeProcessRunner { _ in throw LaunchFailed() }, trace: trace)
        #expect(throws: LaunchFailed.self) {
            _ = try runner.run(ProcessRequest(executable: URL(filePath: "/x/simslim")))
        }
        let line = try #require(Self.lines(trace.file).first)
        #expect(line["error"] as? String == "LaunchFailed()")
        #expect(line["status"] == nil)
    }

    @Test func stateStoreTracesEachLock() throws {
        let home = TemporaryStateFolder()
        defer { withExtendedLifetime(home) {} }
        let clock = FakeClock()
        let trace = TraceLog(folder: home.folder, clock: clock, pid: 4242)
        let store = StateStore(paths: home.paths, processTable: FakeProcessTable(), clock: clock, trace: trace)
        try store.withLock { _ in clock.advance(seconds: 0.25) }
        let line = try #require(Self.lines(trace.file).first)
        #expect(line["event"] as? String == "lock")
        #expect(line["waitSeconds"] as? Double == 0)
        #expect(line["heldSeconds"] as? Double == 0.25)

        // A brief lock, as a busy mark takes, writes no line.
        try store.withLock { _ in clock.advance(seconds: 0.01) }
        #expect(Self.lines(trace.file).count == 1)
    }

    @Test func tailDropsTheTestingSetNoiseLine() {
        #expect(TraceLog.tail("Using Parallel Testing Device Clones Device Set: '/x/XCTestDevices'\n") == nil)
        #expect(TraceLog.tail("Using Parallel Testing Device Clones Device Set: '/x'\nreal error\n") == "real error")
    }
}
