import Foundation
import SimflockCore
import SimflockTestSupport
import Testing

@Suite struct PathsTests {
    @Test func defaultsUnderHome() {
        let paths = Paths(environment: FakeEnvironment())
        #expect(paths.stateFolder.path(percentEncoded: false) == "/Users/tester/Library/Application Support/simflock/")
        #expect(paths.configFile.path(percentEncoded: false) == "/Users/tester/.config/simflock/config.json")
    }

    @Test func simflockHomeMovesOnlyTheStateFolder() {
        let paths = Paths(environment: FakeEnvironment(variables: ["SIMFLOCK_HOME": "/tmp/simflock-test"]))
        #expect(paths.stateFolder.path(percentEncoded: false) == "/tmp/simflock-test/")
        #expect(paths.configFile.path(percentEncoded: false) == "/Users/tester/.config/simflock/config.json")
    }

    @Test func relativeSimflockHomeIsResolvedAgainstTheWorkingFolder() {
        let paths = Paths(environment: FakeEnvironment(variables: ["SIMFLOCK_HOME": "state"]))
        #expect(paths.stateFolder.path(percentEncoded: false) == "/Users/tester/Repos/app/state/")
    }

    @Test func simflockConfigMovesOnlyTheConfigFile() {
        let paths = Paths(environment: FakeEnvironment(variables: ["SIMFLOCK_CONFIG": "/tmp/simflock-test/config.json"]))
        #expect(paths.configFile.path(percentEncoded: false) == "/tmp/simflock-test/config.json")
        #expect(paths.stateFolder.path(percentEncoded: false) == "/Users/tester/Library/Application Support/simflock/")
        let empty = Paths(environment: FakeEnvironment(variables: ["SIMFLOCK_CONFIG": ""]))
        #expect(empty.configFile.path(percentEncoded: false) == "/Users/tester/.config/simflock/config.json")
    }

    @Test func emptySimflockHomeIsIgnored() {
        let paths = Paths(environment: FakeEnvironment(variables: ["SIMFLOCK_HOME": ""]))
        #expect(paths.stateFolder.path(percentEncoded: false) == "/Users/tester/Library/Application Support/simflock/")
    }
}
