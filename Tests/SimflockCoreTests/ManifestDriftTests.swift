import Foundation
@testable import SimflockCore
import SimflockTestSupport
import Testing

/// Tier 1: the claims whose flags differed from the manifest, grouped for `doctor`.
@Suite struct ManifestDriftTests {
    static let file = "/Users/tester/Repos/app/.simflock.json"
    static let phone = "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro"
    static let max = "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro-Max"
    static let new = "com.apple.CoreSimulator.SimRuntime.iOS-27-2"
    static let old = "com.apple.CoreSimulator.SimRuntime.iOS-26-0"

    /// One events line. `device` and `runtime` are (manifest, flag).
    static func line(
        _ time: String, event: String = "claim", file: String = file, device: (String, String)? = nil,
        runtime: (String, String)? = nil
    ) -> String {
        var differs: [String: Any] = ["file": file]
        if let device { differs["device"] = ["manifest": device.0, "flag": device.1] }
        if let runtime { differs["runtime"] = ["manifest": runtime.0, "flag": runtime.1] }
        let object: [String: Any] = ["time": time, "event": event, "manifestDiffers": differs]
        return String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }

    static func time(_ hour: Int) -> String { String(format: "2026-12-01T%02d:00:00.000Z", hour) }

    // MARK: Grouping

    @Test func equalDifferencesAreCountedAndTheLatestTimeKeptMostRecentFirst() {
        let lines = [
            Self.line(Self.time(12), device: (Self.max, Self.phone)),
            Self.line(Self.time(9), device: (Self.max, Self.phone), runtime: (Self.old, Self.new)),
            Self.line(Self.time(10), device: (Self.max, Self.phone)),
            Self.line(Self.time(11), event: "resume", runtime: (Self.old, Self.new)),
            Self.line(Self.time(8), device: (Self.max, Self.phone)),
        ]
        let groups = ManifestDrift.evaluate(lines: lines, manifestFile: Self.file, since: nil)
        #expect(groups.map(\.count) == [3, 1, 1])
        #expect(groups.map(\.last) == [Self.time(12), Self.time(11), Self.time(9)])
        #expect(groups[0].device == .init(manifest: Self.max, flag: Self.phone) && groups[0].runtime == nil)
        #expect(groups[1].device == nil && groups[1].runtime == .init(manifest: Self.old, flag: Self.new))
        #expect(groups[2].device != nil && groups[2].runtime != nil)
    }

    @Test func otherFilesEarlierEventsJunkAndOtherKindsAreIgnored() throws {
        let since = try #require(Milliseconds.parse(Self.time(10)))
        let kept = Self.line(Self.time(11), device: (Self.max, Self.phone))
        let lines = [
            kept,
            Self.line(Self.time(13), file: "/Users/tester/Repos/other/.simflock.json", device: (Self.max, Self.phone)),
            Self.line(Self.time(9), device: (Self.max, Self.phone)),
            Self.line(Self.time(14), event: "release", device: (Self.max, Self.phone)),
            Self.line(Self.time(15), event: "create", device: (Self.max, Self.phone)),
            #"{"manifestDiffers" this is not json"#,
            "",
            #"{"time":"2026-12-01T16:00:00.000Z","event":"claim","manifestDiffers":{"file":"\#(Self.file)"}}"#,
            #"{"time":"yesterday","event":"claim","manifestDiffers":{"file":"\#(Self.file)","device":{"manifest":"a","flag":"b"}}}"#,
            #"{"time":"2026-12-01T17:00:00.000Z","event":"claim"}"#,
        ]
        let groups = ManifestDrift.evaluate(lines: lines, manifestFile: Self.file, since: since)
        #expect(groups.count == 1)
        #expect(groups.first?.count == 1 && groups.first?.last == Self.time(11))
    }

    @Test func anEventAtTheManifestsChangeTimeCounts() throws {
        let since = try #require(Milliseconds.parse(Self.time(10)))
        let groups = ManifestDrift.evaluate(
            lines: [Self.line(Self.time(10), device: (Self.max, Self.phone))], manifestFile: Self.file, since: since
        )
        #expect(groups.count == 1)
    }

    // MARK: The fix

    @Test func theFixNamesTheFlagsValuesShellQuoted() throws {
        let catalog = try Fixture.catalog()
        let drift = ManifestDrift(
            device: .init(manifest: Self.phone, flag: Self.max), runtime: .init(manifest: Self.old, flag: Self.new), count: 2,
            last: Self.time(12)
        )
        #expect(drift.fix(catalog: catalog) == "simflock init --device 'iPhone 18 Pro Max' --runtime 27.2")
        let deviceOnly = ManifestDrift(device: .init(manifest: Self.max, flag: Self.phone), runtime: nil, count: 1, last: Self.time(9))
        #expect(deviceOnly.fix(catalog: catalog) == "simflock init --device 'iPhone 18 Pro'")
    }

    @Test func withoutACatalogTheFixFallsBackToIdentifiers() {
        let drift = ManifestDrift(
            device: .init(manifest: Self.phone, flag: Self.max), runtime: .init(manifest: Self.old, flag: Self.new), count: 1,
            last: Self.time(12)
        )
        #expect(drift.fix(catalog: nil) == "simflock init --device \(Self.max) --runtime \(Self.new)")
    }

    @Test func theJSONCarriesTheCountTheTimeBothValuesAndTheFix() throws {
        let drift = ManifestDrift(device: .init(manifest: Self.phone, flag: Self.max), runtime: nil, count: 2, last: Self.time(12))
        let object = try #require(try JSONSerialization.jsonObject(with: Data(drift.json(catalog: try Fixture.catalog()).compact.utf8)) as? [String: Any])
        #expect(object["count"] as? Int == 2 && object["last"] as? String == Self.time(12))
        #expect((object["device"] as? [String: String])?["flag"] == Self.max)
        #expect(object["runtime"] == nil)
        #expect(object["fix"] as? String == "simflock init --device 'iPhone 18 Pro Max'")
    }

    // MARK: Through the command

    @Test func aManifestAndAMatchingEventGiveAManifestDiffersWarning() throws {
        let bench = ClaimBench()
        bench.scratch.write("checkout/\(Manifest.fileName)", #"{"device": "iPhone 18 Pro Max"}"#)
        let file = bench.scratch.path("checkout/\(Manifest.fileName)")
        let events = [
            Self.line("2099-01-01T00:00:00.000Z", file: file, device: (Self.max, Self.phone)),
            Self.line("2099-01-02T00:00:00.000Z", file: file, device: (Self.max, Self.phone)),
            Self.line("2099-01-03T00:00:00.000Z", file: "/elsewhere/.simflock.json", device: (Self.max, Self.phone)),
        ]
        bench.scratch.write("home/events.jsonl", events.joined(separator: "\n") + "\n")
        let report = try Doc.run(bench)
        let warning = try #require(report.warnings.first { $0.check == "manifest_differs" })
        #expect(warning.command == "simflock init --device 'iPhone 18 Pro'")
        #expect(warning.message.hasPrefix("2 claims of this project passed --device \"iPhone 18 Pro\""))
        #expect(report.isOK)
        let object = try Doc.object(report)
        let drift = try #require((object["manifestDiffers"] as? [[String: Any]])?.first)
        #expect(drift["count"] as? Int == 2 && drift["fix"] as? String == warning.command)
        #expect((object["project"] as? [String: Any])?["manifest"] as? String == file)
    }

    @Test func eventsBeforeTheManifestWasLastChangedAreLeftOut() throws {
        let bench = ClaimBench()
        bench.scratch.write("checkout/\(Manifest.fileName)", #"{"device": "iPhone 18 Pro Max"}"#)
        let file = bench.scratch.path("checkout/\(Manifest.fileName)")
        bench.scratch.write("home/events.jsonl", Self.line("2000-01-01T00:00:00.000Z", file: file, device: (Self.max, Self.phone)) + "\n")
        let report = try Doc.run(bench)
        #expect(report.warnings.filter { $0.check == "manifest_differs" }.isEmpty)
        #expect(report.drift.isEmpty)
    }

    @Test func withoutAManifestThereIsNothingToCompare() throws {
        let bench = ClaimBench()
        bench.scratch.write("home/events.jsonl", Self.line("2099-01-01T00:00:00.000Z", device: (Self.max, Self.phone)) + "\n")
        let report = try Doc.run(bench)
        #expect(report.drift.isEmpty && report.warnings.isEmpty)
    }
}
