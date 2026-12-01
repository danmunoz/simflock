import Foundation
import SimflockCore
import Testing

@Suite(.serialized) struct EnvironmentTests {
    @Test func releaseBuildIgnoresTestVariables() {
        let name = AgentDetection.applicationsVariable
        setenv(name, "/tmp/simflock-environment-test", 1)
        defer { unsetenv(name) }
        #expect(SystemEnvironment(readsTestVariables: true).value(name) == "/tmp/simflock-environment-test")
        #expect(SystemEnvironment(readsTestVariables: false).value(name) == nil)
        #expect(SystemEnvironment(readsTestVariables: false).value("HOME") != nil)
    }

    @Test func everyVariableThatRunsOrLinksAPathIsTestOnly() {
        for name in [Simctl.overrideVariable, SimSlim.overrideVariable, SkillFolder.overrideVariable,
                     Paths.homeVariable, Paths.configVariable, Timing.overrideVariable] {
            #expect(SystemEnvironment.testVariables.contains(name), "\(name)")
        }
        #expect(!SystemEnvironment.testVariables.contains(TraceLog.switchVariable))
    }

    @Test func testsRunADebugBuild() {
        #expect(SystemEnvironment.isDebugBuild)
        #expect(SystemEnvironment().readsTestVariables)
    }
}
