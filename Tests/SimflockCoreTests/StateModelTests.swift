import Foundation
import SimflockCore
import Testing

@Suite struct StateModelTests {
    static let file = URL(filePath: "/tmp/simflock-home/state.json")
    // Exact in binary and in milliseconds: the file keeps dates to the millisecond.
    static let date = Date(timeIntervalSince1970: 1_800_000_000.125)

    static let key = ClaimKey(
        checkout: "/Users/tester/Repos/app",
        set: "base",
        deviceType: "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro",
        runtime: "com.apple.CoreSimulator.SimRuntime.iOS-27-2",
        name: "ui",
        identity: "4f0c/a0000000000000001"
    )
    static let owner = ProcessRef(pid: 4242, startMicroseconds: 1_800_000_000_123_456)

    /// Every record type with every field set, plus records with every optional left out.
    static let full = State(
        simulators: [
            SimulatorRecord(
                udid: "6F1C2A9E-0B7D-4E55-9C31-2D8A4B7E1F03",
                name: "simflock base 2",
                set: "base",
                deviceType: "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro",
                runtime: "com.apple.CoreSimulator.SimRuntime.iOS-27-2",
                dedicatedProject: "/Users/tester/Repos/app",
                lastUsed: date,
                lastCheckout: "/Users/tester/Repos/app-paywall",
                lastReleased: date.addingTimeInterval(60),
                slimmed: true,
                dirty: true,
                busy: BusyMark(owner: owner, claimKey: key, step: .slim, prepare: true, started: date)
            ),
            SimulatorRecord(name: "simflock base 3", set: "base", deviceType: "d", runtime: "r"),
            SimulatorRecord(
                udid: "U3", name: "simflock base 4", set: "base", deviceType: "d", runtime: "r",
                busy: BusyMark(owner: owner, step: .reset, prepare: false, started: date)
            ),
        ],
        claims: [
            ClaimRecord(id: "c-00007f2a", key: key, udid: "6F1C2A9E-0B7D-4E55-9C31-2D8A4B7E1F03", owner: owner, leaseEnd: date),
            ClaimRecord(id: "c-00000001", key: ClaimKey(checkout: "/x", set: "base"), udid: "U3", owner: owner, leaseEnd: date),
        ]
    )

    @Test func everyRecordRoundTrips() throws {
        let data = try StateCoding.encode(Self.full)
        #expect(try StateCoding.decode(data, file: Self.file) == Self.full)
    }

    @Test(arguments: BusyStep.allCases)
    func everyBusyStepRoundTrips(_ step: BusyStep) throws {
        var state = Self.full
        state.simulators[0].busy?.step = step
        #expect(try StateCoding.decode(StateCoding.encode(state), file: Self.file) == state)
    }

    @Test func fileCarriesVersionOneAndReadableDates() throws {
        let text = String(decoding: try StateCoding.encode(Self.full), as: UTF8.self)
        #expect(text.contains("\"version\" : 1"))
        #expect(text.contains("\"leaseEnd\" : \"2027-01-15T08:00:00.125Z\""))
        #expect(text.hasSuffix("}\n"))
    }

    @Test func emptyStateRoundTrips() throws {
        #expect(try StateCoding.decode(StateCoding.encode(State()), file: Self.file) == State())
    }

    @Test func unknownVersionIsInternalWithNext() {
        let data = Data(#"{"version": 2, "simulators": [], "claims": []}"#.utf8)
        #expect {
            try StateCoding.decode(data, file: Self.file)
        } throws: { error in
            guard let error = error as? SimflockError else { return false }
            return error.id == .internal && error.next == "simflock --version"
                && error.message.contains("version 2") && error.message.contains("/tmp/simflock-home/state.json")
        }
    }

    @Test(arguments: [
        #"{"simulators": [], "claims": []}"#,
        "not json",
        #"{"version": 1, "simulators": [{"name": 3}], "claims": []}"#,
    ])
    func unreadableFileIsInternal(_ text: String) {
        #expect {
            try StateCoding.decode(Data(text.utf8), file: Self.file)
        } throws: { error in
            (error as? SimflockError)?.id == .internal
        }
    }
}
