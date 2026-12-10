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
    }

    /// It lets an agent session make a real `uninstall`, so no installed build may read it.
    @Test func theVariableThatSaysTheOwnerIsCallingIsTestOnly() {
        #expect(SystemEnvironment.testVariables.contains(UninstallCommand.ownerOverrideVariable))
        #expect(SystemEnvironment(readsTestVariables: false).value(UninstallCommand.ownerOverrideVariable) == nil)
    }

    @Test func testsRunADebugBuild() {
        #expect(SystemEnvironment.isDebugBuild)
        #expect(SystemEnvironment().readsTestVariables)
    }
}
