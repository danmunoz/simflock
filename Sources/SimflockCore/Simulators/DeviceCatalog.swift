import Foundation

/// A dotted version such as `27.2` or `18.5.1`, compared number by number (`27.2` = `27.2.0`).
public struct RuntimeVersion: Sendable, Comparable, CustomStringConvertible {
    public let parts: [Int]

    public init?(_ text: String) {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard !parts.isEmpty, parts.allSatisfy({ $0 != nil }) else { return nil }
        self.parts = parts.compactMap(\.self)
    }

    public var description: String { parts.map(String.init).joined(separator: ".") }

    public static func == (lhs: RuntimeVersion, rhs: RuntimeVersion) -> Bool {
        compare(lhs, rhs) == 0
    }

    public static func < (lhs: RuntimeVersion, rhs: RuntimeVersion) -> Bool {
        compare(lhs, rhs) < 0
    }

    private static func compare(_ lhs: RuntimeVersion, _ rhs: RuntimeVersion) -> Int {
        for index in 0..<max(lhs.parts.count, rhs.parts.count) {
            let left = index < lhs.parts.count ? lhs.parts[index] : 0
            let right = index < rhs.parts.count ? rhs.parts[index] : 0
            if left != right { return left < right ? -1 : 1 }
        }
        return 0
    }
}

/// A device type from `simctl list -j devicetypes`.
public struct DeviceType: Sendable, Equatable {
    /// `com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro`
    public var identifier: String
    public var name: String
    /// `iPhone`, `iPad`, `Apple TV`, …
    public var productFamily: String
    /// `iPhone19,2`
    public var modelIdentifier: String

    public init(identifier: String, name: String, productFamily: String, modelIdentifier: String) {
        self.identifier = identifier
        self.name = name
        self.productFamily = productFamily
        self.modelIdentifier = modelIdentifier
    }

    /// The two numbers of `iPhone19,2`, or nil when it has another form.
    var modelNumbers: (major: Int, minor: Int)? {
        let digits = modelIdentifier.drop { !$0.isNumber }
        let pair = digits.split(separator: ",")
        guard pair.count == 2, let major = Int(pair[0]), let minor = Int(pair[1]) else { return nil }
        return (major, minor)
    }
}

/// A runtime from `simctl list -j runtimes`.
public struct Runtime: Sendable, Equatable {
    /// `com.apple.CoreSimulator.SimRuntime.iOS-27-2`
    public var identifier: String
    /// `iOS 27.2`
    public var name: String
    /// `27.2`; two runtimes can share it (`iOS-27-2` and `iOS-27-2-iPhone19-4`).
    public var version: String
    public var platform: String
    public var isAvailable: Bool
    /// Identifiers of the device types it runs.
    public var supportedDeviceTypes: [String]

    public init(
        identifier: String, name: String, version: String, platform: String, isAvailable: Bool,
        supportedDeviceTypes: [String]
    ) {
        self.identifier = identifier
        self.name = name
        self.version = version
        self.platform = platform
        self.isAvailable = isAvailable
        self.supportedDeviceTypes = supportedDeviceTypes
    }

    public var parsedVersion: RuntimeVersion? { RuntimeVersion(version) }
}

/// Device types and runtimes, keyed by identifier. `RequestResolver` resolves a claim's device
/// and runtime; this holds the facts and rules.
public struct DeviceCatalog: Sendable, Equatable {
    /// SimSlim persists overrides from iOS 18.5 on, and slimming before the first boot needs that.
    public static let minimumRuntimeVersion = RuntimeVersion("18.5")!

    /// Whole words that keep a device type out of the automatic default.
    static let defaultDeviceExcludedWords: Set<String> = ["plus", "max", "mini", "se", "duo", "fold", "air"]

    public var deviceTypes: [DeviceType]
    public var runtimes: [Runtime]

    public init(deviceTypes: [DeviceType], runtimes: [Runtime]) {
        self.deviceTypes = deviceTypes
        self.runtimes = runtimes
    }

    public func deviceType(identifier: String) -> DeviceType? {
        deviceTypes.first { $0.identifier == identifier }
    }

    public func runtime(identifier: String) -> Runtime? {
        runtimes.first { $0.identifier == identifier }
    }

    /// Installed iOS runtimes simflock can use: available and at least 18.5.
    public var usableRuntimes: [Runtime] {
        runtimes.filter { Self.isUsable($0) }
    }

    /// Installed, available iOS runtimes below the 18.5 floor; for `setup` messages.
    public var runtimesBelowFloor: [Runtime] {
        runtimes.filter { runtime in
            guard runtime.platform == "iOS", runtime.isAvailable, let version = runtime.parsedVersion else { return false }
            return version < Self.minimumRuntimeVersion
        }
    }

    public static func isUsable(_ runtime: Runtime) -> Bool {
        guard runtime.platform == "iOS", runtime.isAvailable, let version = runtime.parsedVersion else { return false }
        return version >= minimumRuntimeVersion
    }

    /// Usable runtimes that run the device type, newest first; equal versions by the highest
    /// identifier first.
    public func runtimes(supporting deviceType: String) -> [Runtime] {
        usableRuntimes
            .filter { $0.supportedDeviceTypes.contains(deviceType) }
            .sorted { lhs, rhs in
                let left = lhs.parsedVersion ?? Self.minimumRuntimeVersion
                let right = rhs.parsedVersion ?? Self.minimumRuntimeVersion
                if left != right { return left > right }
                return lhs.identifier > rhs.identifier
            }
    }

    /// Usable runtimes whose version equals `version` (`27.2` matches `27.2.0`). More than one
    /// means the version alone does not name a runtime.
    public func runtimes(version: String) -> [Runtime] {
        guard let wanted = RuntimeVersion(version) else { return [] }
        return usableRuntimes.filter { $0.parsedVersion == wanted }
    }

    /// The automatic default device: among iPhone device types with a usable runtime whose name
    /// has no whole word Plus, Max, mini, SE, Duo, Fold or Air and does not end in `e`, the
    /// highest model identifier compared numerically, then the name.
    public func automaticDefaultDevice() -> DeviceType? {
        let supported = Set(usableRuntimes.flatMap(\.supportedDeviceTypes))
        let candidates = deviceTypes.filter { type in
            guard type.productFamily == "iPhone", type.modelIdentifier.hasPrefix("iPhone"),
                  type.modelNumbers != nil, supported.contains(type.identifier)
            else { return false }
            return Self.isPlainName(type.name)
        }
        return candidates.min { lhs, rhs in
            let left = lhs.modelNumbers!
            let right = rhs.modelNumbers!
            if left.major != right.major { return left.major > right.major }
            if left.minor != right.minor { return left.minor > right.minor }
            return lhs.name < rhs.name
        }
    }

    /// The name rule; "ends in e" reads the name before a trailing parenthetical, so
    /// `iPhone 17e (2nd generation)` is excluded too.
    static func isPlainName(_ name: String) -> Bool {
        let base = name.range(of: " (").map { String(name[..<$0.lowerBound]) } ?? name
        if base.trimmingCharacters(in: .whitespaces).hasSuffix("e") { return false }
        let words = name.split { !$0.isLetter && !$0.isNumber }.map { $0.lowercased() }
        return words.allSatisfy { !defaultDeviceExcludedWords.contains($0) }
    }

    /// Parses `simctl list -j devicetypes` and `simctl list -j runtimes`. Fields simflock does not
    /// use (bundle paths, build version, architectures, last usage, min/max runtime) are not read.
    public static func parse(deviceTypes: Data, runtimes: Data) throws(SimflockError) -> DeviceCatalog {
        do {
            let types = try JSONDecoder().decode(DeviceTypesWire.self, from: deviceTypes).devicetypes
            let runtimeList = try JSONDecoder().decode(RuntimesWire.self, from: runtimes).runtimes
            return DeviceCatalog(
                deviceTypes: types.map {
                    DeviceType(
                        identifier: $0.identifier, name: $0.name, productFamily: $0.productFamily ?? "",
                        modelIdentifier: $0.modelIdentifier ?? ""
                    )
                },
                runtimes: runtimeList.map {
                    Runtime(
                        identifier: $0.identifier, name: $0.name, version: $0.version, platform: $0.platform ?? "",
                        isAvailable: $0.isAvailable ?? true,
                        supportedDeviceTypes: ($0.supportedDeviceTypes ?? []).map(\.identifier)
                    )
                }
            )
        } catch {
            throw SimflockError(.internal, message: "Cannot read simctl's device types or runtimes: \(error).")
        }
    }

    private struct DeviceTypesWire: Decodable {
        struct Item: Decodable {
            var identifier: String
            var name: String
            var productFamily: String?
            var modelIdentifier: String?
        }

        var devicetypes: [Item]
    }

    private struct RuntimesWire: Decodable {
        struct Supported: Decodable { var identifier: String }
        struct Item: Decodable {
            var identifier: String
            var name: String
            var version: String
            var platform: String?
            var isAvailable: Bool?
            var supportedDeviceTypes: [Supported]?
        }

        var runtimes: [Item]
    }
}
