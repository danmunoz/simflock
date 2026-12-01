import Foundation
import SimflockCore
import SimflockTestSupport
import Testing

/// `simflock-testhelper measure-inputs`, which `Scripts/measure-*.sh` read so they measure the
/// catalog as built, never a copy of it. Against the fake `simctl` (tier 2).
@Suite struct MeasureInputsProcessTests {
    @Test func printsTheDefaultsAndWritesEveryCatalogProfile() throws {
        let backend = try FakeBackend()
        let folder = FileManager.default.temporaryDirectory.appending(path: "measure-inputs-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let process = try BackgroundProcess(
            executable: BuiltProduct.url(named: "simflock-testhelper"),
            ["measure-inputs", folder.path(percentEncoded: false)], environment: backend.environment
        )
        #expect(process.waitForExit(timeout: 60))
        #expect(process.process.terminationStatus == 0, "\(process.stderrText)")

        let lines = process.stdoutText.split(separator: "\n").map { $0.split(separator: "\t").map(String.init) }
        let catalog = try backend.simctl().catalog()
        let device = try #require(catalog.automaticDefaultDevice())
        let runtime = try #require(catalog.runtimes(supporting: device.identifier).first)
        #expect(lines.first { $0.first == "device" } == ["device", device.identifier, device.name])
        #expect(lines.first { $0.first == "runtime" } == ["runtime", runtime.identifier, runtime.name])
        #expect(lines.first { $0.first == "prepareLimit" } == ["prepareLimit", "\(PoolLimits.prepareLimit)"])

        let sets = lines.filter { $0.first == "set" }
        #expect(sets.map { $0[1] } == ServiceSet.names)
        for row in sets {
            let set = try #require(ServiceSet(rawValue: row[1]))
            #expect(Double(row[2]) == set.costGB)
            #expect(Array(try Data(contentsOf: URL(filePath: row[3]))) == set.profile.fileContents)
        }
    }
}
