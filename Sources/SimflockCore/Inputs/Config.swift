import Foundation

/// The memory budget setting: `auto` (half of RAM) or a number of GB.
public enum MemoryBudget: Sendable, Equatable {
    case auto
    case gigabytes(Double)

    /// The budget in GB on a Mac with `physicalMemoryBytes` of RAM. `auto` is half of it, in GB of
    /// 2^30 bytes, so a 32 GB Mac gets 16.
    public func gigabytes(physicalMemoryBytes: UInt64) -> Double {
        switch self {
        case .auto: Double(physicalMemoryBytes) / 1_073_741_824 / 2
        case let .gigabytes(value): value
        }
    }
}

/// The Mac's RAM, for the `auto` budget. Logic takes the number as an argument; this is the one
/// place that reads it.
public enum SystemMemory {
    /// Test-only, like `SIMFLOCK_SIMCTL`: the Mac's RAM in GB, so results do not depend on the
    /// machine the tests run on.
    public static let overrideVariable = "SIMFLOCK_PHYSICAL_MEMORY_GB"

    public static var physicalBytes: UInt64 { ProcessInfo.processInfo.physicalMemory }

    /// The RAM, or the test override when it is set to a positive number.
    public static func physicalBytes(environment: some Environment) -> UInt64 {
        if let text = environment.value(overrideVariable), let gigabytes = Double(text), gigabytes > 0 {
            return UInt64(gigabytes * 1_073_741_824)
        }
        return physicalBytes
    }
}

/// `~/.config/simflock/config.json`. Every key is optional and a missing file is all defaults.
/// A file that cannot be read, is not a JSON object, has an unknown key or a value of the wrong
/// kind is a `setup` error naming the file and the key.
public struct Config: Sendable, Equatable {
    public static let defaultMaxSimulators = 8
    public static let keys = ["memoryBudgetGB", "maxSimulators", "defaultDevice", "trace"]

    public var memoryBudget: MemoryBudget
    public var maxSimulators: Int
    /// A device type's display name or identifier as written; nil for the automatic default.
    public var defaultDevice: String?
    /// Every simflock process on this Mac writes the development trace (`TraceLog`), whoever
    /// runs it: an agent's command, a hook, a terminal. Off by default.
    public var trace: Bool
    /// The file it was read from, for messages.
    public var file: URL?

    public init(
        memoryBudget: MemoryBudget = .auto, maxSimulators: Int = Config.defaultMaxSimulators,
        defaultDevice: String? = nil, trace: Bool = false, file: URL? = nil
    ) {
        self.memoryBudget = memoryBudget
        self.maxSimulators = maxSimulators
        self.defaultDevice = defaultDevice
        self.trace = trace
        self.file = file
    }

    public static func load(paths: Paths) throws(SimflockError) -> Config {
        try load(from: paths.configFile)
    }

    public static func load(from file: URL) throws(SimflockError) -> Config {
        let path = file.path(percentEncoded: false)
        let pairs: [(String, JSONValue)]
        do {
            pairs = try JSONFile.object(at: file)
        } catch {
            switch error {
            case .missing:
                return Config(file: file)
            case let .unreadable(reason):
                throw invalid("simflock cannot read its config file \(path): \(reason).")
            case .notJSON:
                throw invalid("The config file \(path) is not valid JSON. Fix it, or remove it to use the defaults.")
            case .notAnObject:
                throw invalid("The config file \(path) must hold one JSON object with the keys \(keyList).")
            }
        }
        var config = Config(file: file)
        for (key, value) in pairs {
            switch key {
            case "memoryBudgetGB":
                switch value {
                case .string("auto"): config.memoryBudget = .auto
                case let .int(number) where number > 0: config.memoryBudget = .gigabytes(Double(number))
                case let .double(number) where number > 0 && number.isFinite: config.memoryBudget = .gigabytes(number)
                default: throw wrongValue(path, key, value, expected: "\"auto\" or a number of GB above 0")
                }
            case "maxSimulators":
                guard case let .int(number) = value, number >= 1 else {
                    throw wrongValue(path, key, value, expected: "a whole number of 1 or more")
                }
                config.maxSimulators = number
            case "defaultDevice":
                guard case let .string(text) = value, !text.isEmpty else {
                    throw wrongValue(path, key, value, expected: "a device type's name or identifier, such as \"iPhone 18 Pro\"")
                }
                config.defaultDevice = text
            case "trace":
                guard case let .bool(on) = value else { throw wrongValue(path, key, value, expected: "true or false") }
                config.trace = on
            default:
                throw invalid("The config file \(path) has an unknown key \"\(key)\". The keys are \(keyList).")
            }
        }
        return config
    }

    private static var keyList: String { keys.map { "\"\($0)\"" }.joined(separator: ", ") }

    private static func invalid(_ message: String) -> SimflockError {
        SimflockError(.setup, message: message)
    }

    private static func wrongValue(_ path: String, _ key: String, _ value: JSONValue, expected: String) -> SimflockError {
        invalid("The config file \(path) has \"\(key)\": \(JSONFile.describe(value)); it must be \(expected).")
    }
}
