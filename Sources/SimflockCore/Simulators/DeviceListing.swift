import Foundation

/// A simulator's state as `simctl list -j devices` prints it.
public enum SimulatorState: Sendable, Equatable, CustomStringConvertible {
    case creating
    case shutdown
    case booting
    case booted
    case shuttingDown
    /// A state this version does not know, kept as printed.
    case other(String)

    public init(simctl text: String) {
        switch text {
        case "Creating": self = .creating
        case "Shutdown": self = .shutdown
        case "Booting": self = .booting
        case "Booted": self = .booted
        case "Shutting Down": self = .shuttingDown
        default: self = .other(text)
        }
    }

    public var description: String {
        switch self {
        case .creating: "Creating"
        case .shutdown: "Shutdown"
        case .booting: "Booting"
        case .booted: "Booted"
        case .shuttingDown: "Shutting Down"
        case let .other(text): text
        }
    }

    /// Booted or booting: up, and warm when it has no claim.
    public var isUp: Bool {
        self == .booted || self == .booting
    }

    /// Anything but shut down: what holds memory, for the budget.
    public var isRunning: Bool {
        switch self {
        case .shutdown, .creating: false
        default: true
        }
    }
}

/// The simulator sets simflock lists: the default one and xcodebuild's test clones.
public enum DeviceSet: String, Sendable, Equatable {
    case `default`
    /// `simctl --set testing`, `~/Library/Developer/XCTestDevices`.
    case testing
}

/// One simulator of a listing. Fields simflock does not use (`dataPath`, `logPath`,
/// `logPathSize`) are not read.
public struct ListedSimulator: Sendable, Equatable {
    public var udid: String
    public var name: String
    public var state: SimulatorState
    /// `com.apple.CoreSimulator.SimDeviceType.…`; empty when the listing omits it.
    public var deviceType: String
    /// The runtime identifier the listing files it under.
    public var runtime: String
    /// False when its runtime is missing or unusable; `availabilityError` then says why.
    public var isAvailable: Bool
    public var availabilityError: String?
    public var lastUsedAt: Date?
    /// Bytes of its data folder (`dataPathSize`), for the pool's size on disk; nil when absent.
    public var dataPathSize: Int64?

    public init(
        udid: String, name: String, state: SimulatorState, deviceType: String, runtime: String,
        isAvailable: Bool = true, availabilityError: String? = nil, lastUsedAt: Date? = nil, dataPathSize: Int64? = nil
    ) {
        self.udid = udid
        self.name = name
        self.state = state
        self.deviceType = deviceType
        self.runtime = runtime
        self.isAvailable = isAvailable
        self.availabilityError = availabilityError
        self.lastUsedAt = lastUsedAt
        self.dataPathSize = dataPathSize
    }

    /// xcodebuild names a parallel-testing clone `Clone <n> of <destination name>`.
    public var cloneOf: (number: Int, destination: String)? {
        guard name.hasPrefix("Clone ") else { return nil }
        let rest = name.dropFirst("Clone ".count)
        guard let space = rest.firstIndex(of: " "), let number = Int(rest[..<space]) else { return nil }
        let tail = rest[space...]
        guard tail.hasPrefix(" of "), tail.count > 4 else { return nil }
        return (number, String(tail.dropFirst(4)))
    }
}

/// The parsed output of `simctl list -j devices`.
public struct DeviceListing: Sendable, Equatable {
    public var set: DeviceSet
    /// Sorted by runtime identifier, then by the listing's own order.
    public var simulators: [ListedSimulator]

    public init(set: DeviceSet, simulators: [ListedSimulator]) {
        self.set = set
        self.simulators = simulators
    }

    public func simulator(udid: String) -> ListedSimulator? {
        simulators.first { $0.udid == udid }
    }

    /// Every simulator with exactly this name.
    public func simulators(named name: String) -> [ListedSimulator] {
        simulators.filter { $0.name == name }
    }

    /// Parses the JSON; anything else is `internal` naming the command.
    public static func parse(_ data: Data, set: DeviceSet) throws(SimflockError) -> DeviceListing {
        let decoded: Wire
        do {
            decoded = try JSONDecoder().decode(Wire.self, from: data)
        } catch {
            throw SimflockError(.internal, message: "Cannot read the output of simctl list -j devices: \(error).")
        }
        var simulators: [ListedSimulator] = []
        for runtime in decoded.devices.keys.sorted() {
            for device in decoded.devices[runtime] ?? [] {
                simulators.append(ListedSimulator(
                    udid: device.udid,
                    name: device.name,
                    state: SimulatorState(simctl: device.state),
                    deviceType: device.deviceTypeIdentifier ?? "",
                    runtime: runtime,
                    isAvailable: device.isAvailable ?? true,
                    availabilityError: device.availabilityError,
                    lastUsedAt: device.lastUsedAt.flatMap { try? Date($0, strategy: .iso8601) },
                    dataPathSize: device.dataPathSize
                ))
            }
        }
        return DeviceListing(set: set, simulators: simulators)
    }

    private struct Wire: Decodable {
        var devices: [String: [Device]]
    }

    private struct Device: Decodable {
        var udid: String
        var name: String
        var state: String
        var deviceTypeIdentifier: String?
        var isAvailable: Bool?
        var availabilityError: String?
        var lastUsedAt: String?
        var dataPathSize: Int64?
    }
}
