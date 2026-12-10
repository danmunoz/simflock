import Foundation
@testable import SimflockCore
import SimflockTestSupport
import Testing

/// What the `doctor` tests share: one run of the command on a `ClaimBench`, its JSON read back,
/// and a snapshot of every file under the bench's folder.
enum Doc {
    static let host = DoctorCommand.Host(version: "0.1.0", architecture: "arm64", macOS: "27.2")
    /// A runtime the recorded catalog does not have.
    static let gone = "com.apple.CoreSimulator.SimRuntime.iOS-26-0"
    static let project = "app"
    static let strayName = "simflock app account"

    static func run(
        _ bench: ClaimBench, _ request: DoctorCommand.Request = DoctorCommand.Request(), dependencies: Dependencies? = nil
    ) throws -> DoctorReport {
        try DoctorCommand.run(dependencies ?? bench.dependencies, host: host, request: request)
    }

    static func object(_ report: DoctorReport) throws -> [String: Any] {
        let line = report.json.compact
        return try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
    }

    /// The bench's dependencies with `handler` answering a call first; it returns nil to let the
    /// bench's fake backend answer.
    static func dependencies(
        _ bench: ClaimBench, _ handler: @escaping @Sendable (ProcessRequest) -> ProcessResult?
    ) -> Dependencies {
        var dependencies = bench.dependencies
        let sims = bench.sims
        dependencies.runner = FakeProcessRunner { request in try handler(request) ?? sims.handle(request) }
        return dependencies
    }

    /// A pool simulator on `runtime`, listed and recorded.
    static func poolSimulator(
        _ number: Int, runtime: String = gone, state: SimulatorState = .shutdown
    ) -> (device: SimWorld.Device, record: SimulatorRecord) {
        var device = ClaimBench.device(number, state)
        device.runtime = runtime
        var record = ClaimBench.record(device)
        record.runtime = runtime
        return (device, record)
    }

    /// A stray: listed as `simflock app account`, with no record.
    static func stray(_ number: Int, state: SimulatorState = .shutdown) -> SimWorld.Device {
        SimWorld.Device(udid: Pool.udid(number), name: strayName, state: state, services: .slim)
    }

    /// The setup row of one item, from the report.
    static func row(_ report: DoctorReport, _ kind: SetupItemID.Kind, _ harness: Harness? = nil) -> DoctorReport.SetupRow? {
        report.setup.first { $0.item == SetupItemID(kind, harness) }
    }

    /// Every file and link under the bench's folder except simflock's own state folder, with its
    /// bytes or link destination.
    static func snapshot(_ bench: ClaimBench) -> [String: String] {
        var result: [String: String] = [:]
        let manager = FileManager.default
        for case let relative as String in manager.enumerator(atPath: bench.scratch.path) ?? NSEnumerator() {
            guard relative != "home", !relative.hasPrefix("home/") else { continue }
            let full = bench.scratch.path(relative)
            if let destination = try? manager.destinationOfSymbolicLink(atPath: full) {
                result[relative] = "link:" + destination
            } else if let data = try? Data(contentsOf: URL(filePath: full)) {
                result[relative] = data.base64EncodedString()
            }
        }
        return result
    }
}
