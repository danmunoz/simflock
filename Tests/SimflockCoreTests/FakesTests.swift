import Foundation
import SimflockCore
import SimflockTestSupport
import Testing

@Suite struct FakesTests {
    @Test func fakeClockAdvancesOnSleep() {
        let clock = FakeClock(now: Date(timeIntervalSince1970: 0))
        clock.sleep(seconds: 1)
        clock.advance(seconds: 2)
        #expect(clock.now() == Date(timeIntervalSince1970: 3))
        #expect(clock.sleptSeconds == [1])
    }

    @Test func fakeRunnerRecordsAndAnswers() throws {
        let runner = FakeProcessRunner { request in
            ProcessResult(status: request.arguments.first == "fail" ? 1 : 0, stdout: Data("ok".utf8))
        }
        let request = ProcessRequest(executable: URL(filePath: "/usr/bin/xcrun"), arguments: ["simctl", "list"])
        #expect(try runner.run(request).stdoutText == "ok")
        #expect(try runner.run(ProcessRequest(executable: request.executable, arguments: ["fail"])).status == 1)
        #expect(runner.requests.first == request)
        #expect(runner.requests.count == 2)
    }

    @Test func fakeProcessTableAddsAndRemoves() {
        let table = FakeProcessTable(currentPID: 42)
        table.add(ProcessEntry(pid: 7, parentPID: 1, startMicroseconds: 5, name: "claude"))
        #expect(table.currentPID == 42)
        #expect(table.lookup(pid: 7) == .alive(ProcessEntry(pid: 7, parentPID: 1, startMicroseconds: 5, name: "claude")))
        table.remove(pid: 7)
        #expect(table.lookup(pid: 7) == .gone)
        #expect(table.lookup(pid: 1) == .unknown(errno: EPERM))
        table.markUnreadable(pid: 9)
        #expect(table.lookup(pid: 9) == .unknown(errno: EPERM))
    }

    @Test func fakeEnvironmentReadsOnlyItsVariables() {
        let environment = FakeEnvironment(variables: ["A": "1"])
        #expect(environment.value("A") == "1")
        #expect(environment.value("HOME") == nil)
    }
}
