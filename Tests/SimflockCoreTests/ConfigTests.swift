import Foundation
@testable import SimflockCore
import SimflockTestSupport
import Testing

/// `~/.config/simflock/config.json` (tier 1, real files).
@Suite struct ConfigTests {
    let scratch = ScratchFolder()

    var file: URL { scratch.url(".config/simflock/config.json") }

    func load(_ text: String) throws(SimflockError) -> Config {
        scratch.write(".config/simflock/config.json", text)
        return try Config.load(from: file)
    }

    @Test func missingFileIsAllDefaults() throws {
        let paths = Paths(environment: FakeEnvironment(homeDirectory: scratch.url))
        let config = try Config.load(paths: paths)
        #expect(config == Config(memoryBudget: .auto, maxSimulators: 8, defaultDevice: nil, file: paths.configFile))
    }

    @Test func validFile() throws {
        let config = try load(#"{"memoryBudgetGB": 12.5, "maxSimulators": 4, "defaultDevice": "iPhone 17 Pro"}"#)
        #expect(config.memoryBudget == .gigabytes(12.5))
        #expect(config.maxSimulators == 4)
        #expect(config.defaultDevice == "iPhone 17 Pro")
        #expect(try load(#"{"memoryBudgetGB": "auto"}"#).memoryBudget == .auto)
        #expect(try load(#"{"memoryBudgetGB": 20}"#).memoryBudget == .gigabytes(20))
        #expect(try load("{}") == Config(file: file))
        #expect(try load("{}").trace == false)
        #expect(try load(#"{"trace": true}"#).trace == true)
        #expect(try load(#"{"trace": false}"#).trace == false)
    }

    @Test(arguments: [
        (UInt64(32) << 30, 16.0), (UInt64(16) << 30, 8.0), (UInt64(64) << 30, 32.0), (UInt64(24) << 30, 12.0),
    ])
    func autoBudgetIsHalfTheInjectedRAM(bytes: UInt64, gigabytes: Double) {
        #expect(MemoryBudget.auto.gigabytes(physicalMemoryBytes: bytes) == gigabytes)
        #expect(MemoryBudget.gigabytes(10).gigabytes(physicalMemoryBytes: bytes) == 10)
    }

    /// Each invalid file is `setup`, naming the file and, where there is one, the key.
    @Test(arguments: [
        ("not json", "is not valid JSON"),
        ("[1, 2]", "must hold one JSON object"),
        (#"{"maxSimulator": 4}"#, "unknown key \"maxSimulator\""),
        (#"{"memoryBudgetGB": "half"}"#, "\"memoryBudgetGB\": \"half\""),
        (#"{"memoryBudgetGB": 0}"#, "\"memoryBudgetGB\": 0"),
        (#"{"memoryBudgetGB": true}"#, "\"memoryBudgetGB\": true"),
        (#"{"maxSimulators": 0}"#, "\"maxSimulators\": 0"),
        (#"{"maxSimulators": 2.5}"#, "\"maxSimulators\": 2.5"),
        (#"{"maxSimulators": "8"}"#, "\"maxSimulators\": \"8\""),
        (#"{"defaultDevice": 17}"#, "\"defaultDevice\": 17"),
        (#"{"defaultDevice": ""}"#, "\"defaultDevice\": \"\""),
        (#"{"trace": "yes"}"#, "\"trace\": \"yes\""),
        (#"{"trace": 1}"#, "\"trace\": 1"),
    ])
    func invalidFileIsSetupNamingFileAndKey(text: String, fragment: String) {
        do {
            _ = try load(text)
            Issue.record("loaded \(text)")
        } catch {
            #expect(error.id == .setup)
            #expect(error.message.contains(file.path(percentEncoded: false)))
            #expect(error.message.contains(fragment), "\(error.message)")
        }
    }

    @Test func unreadableFileIsSetup() throws {
        scratch.write(".config/simflock/config.json", "{}")
        chmod(file.path(percentEncoded: false), 0o000)
        defer { chmod(file.path(percentEncoded: false), 0o600) }
        #expect(throws: Thrown(.setup)) { try catchID { try Config.load(from: file) } }
    }
}
