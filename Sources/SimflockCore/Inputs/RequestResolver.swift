import Foundation

/// What the caller typed that shapes a request: the set argument and the `--device` and
/// `--runtime` flags, as given.
public struct RequestArguments: Sendable, Equatable {
    /// The command, for `next`: `claim` or `release`.
    public var command: String
    public var set: String?
    /// `--name`, only for the `next` of an error.
    public var name: String?
    public var device: String?
    public var runtime: String?

    public init(
        command: String = "claim", set: String? = nil, name: String? = nil, device: String? = nil, runtime: String? = nil
    ) {
        self.command = command
        self.set = set
        self.name = name
        self.device = device
        self.runtime = runtime
    }
}

/// A request resolved to identifiers: what `claim` and `release` work on.
public struct ResolvedRequest: Sendable, Equatable {
    public enum SetSource: String, Sendable { case argument, manifest, catalog }
    public enum DeviceSource: String, Sendable { case flag, manifest, config, automatic }
    public enum RuntimeSource: String, Sendable { case flag, manifest, newest }

    public var set: ServiceSet
    public var setSource: SetSource
    /// `com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro`
    public var deviceType: DeviceType
    public var deviceSource: DeviceSource
    /// `com.apple.CoreSimulator.SimRuntime.iOS-27-2`
    public var runtime: Runtime
    public var runtimeSource: RuntimeSource
    public var checkout: Checkout
    /// The manifest's `name`, else the project derived from the checkout.
    public var project: String
    /// The manifest that applied, if any.
    public var manifest: Manifest?

    /// True when the caller passed `--device`; a claim key holds the device type only then.
    public var deviceRequested: Bool { deviceSource == .flag }
    /// True when the caller passed `--runtime`; a claim key holds the runtime only then.
    public var runtimeRequested: Bool { runtimeSource == .flag }
}

/// Turns arguments, the checkout's manifest, the config and the installed device types and
/// runtimes into one `ResolvedRequest`. Pure: it reads nothing itself.
///
/// - Set: the argument, else the manifest's `default`, else `base`.
/// - Device: `--device`, else the manifest's `device`, else `defaultDevice`, else the automatic
///   default. A name or an identifier.
/// - Runtime: `--runtime`, else the manifest's `runtime`, else the newest usable runtime that runs
///   the device type (highest version, then highest identifier).
///
/// A failure names where the bad value came from: a flag is `usage`, the manifest is
/// `manifest_invalid`, the config is `setup`. Runtime failures carry `runtimes`, the usable
/// runtimes for the device type, as identifiers.
public struct RequestResolver: Sendable {
    public var catalog: DeviceCatalog
    public var config: Config

    public init(catalog: DeviceCatalog, config: Config) {
        self.catalog = catalog
        self.config = config
    }

    public func resolve(_ arguments: RequestArguments, checkout: Checkout, manifest: Manifest?) throws(SimflockError) -> ResolvedRequest {
        let (set, setSource) = try resolveSet(arguments, manifest: manifest)
        let (device, deviceSource) = try resolveDevice(arguments, set: set, manifest: manifest)
        let origin: Origin = switch deviceSource {
        case .flag: .flag
        case .manifest: .manifest(manifest?.file)
        case .config: .config(config.file)
        case .automatic: .automatic
        }
        let (runtime, runtimeSource) = try resolveRuntime(arguments, device: device, deviceOrigin: origin, manifest: manifest)
        return ResolvedRequest(
            set: set, setSource: setSource, deviceType: device, deviceSource: deviceSource, runtime: runtime,
            runtimeSource: runtimeSource, checkout: checkout, project: manifest?.name ?? checkout.project, manifest: manifest
        )
    }

    // MARK: Set

    func resolveSet(_ arguments: RequestArguments, manifest: Manifest?) throws(SimflockError) -> (ServiceSet, ResolvedRequest.SetSource) {
        if let name = arguments.set { return (try ServiceSet.named(name), .argument) }
        if let set = manifest?.defaultSet { return (set, .manifest) }
        return (ServiceSet.default, .catalog)
    }

    // MARK: Device

    func resolveDevice(
        _ arguments: RequestArguments, set: ServiceSet, manifest: Manifest?
    ) throws(SimflockError) -> (DeviceType, ResolvedRequest.DeviceSource) {
        if let text = arguments.device {
            if Self.looksLikeUDID(text) {
                var next = "simflock \(arguments.command) \(set.rawValue)"
                if let name = arguments.name { next += " --name \(CommandSkeleton.shellQuoted(name))" }
                if let runtime = arguments.runtime { next += " --runtime \(CommandSkeleton.shellQuoted(runtime))" }
                throw SimflockError(
                    .usage,
                    message: "--device takes a device type such as \"iPhone 18 Pro\", not a simulator's UDID: "
                        + "simflock picks the simulator. Leave --device out for the default device type.",
                    next: next
                )
            }
            return (try deviceType(text, origin: .flag), .flag)
        }
        if let manifest, let text = manifest.device {
            return (try deviceType(text, origin: .manifest(manifest.file)), .manifest)
        }
        if let text = config.defaultDevice {
            return (try deviceType(text, origin: .config(config.file)), .config)
        }
        guard let automatic = catalog.automaticDefaultDevice() else {
            throw SimflockError(
                .setup,
                message: "No iPhone device type has a usable runtime (iOS \(DeviceCatalog.minimumRuntimeVersion) or later, "
                    + "available). Install an iOS runtime in Xcode, Settings, Components."
            )
        }
        return (automatic, .automatic)
    }

    /// A device type by identifier, else by display name.
    func deviceType(_ text: String, origin: Origin) throws(SimflockError) -> DeviceType {
        if let type = catalog.deviceType(identifier: text) ?? catalog.deviceTypes.first(where: { $0.name == text }) {
            return type
        }
        throw origin.error(
            .device,
            "\(Self.shown(text)) is not an installed device type. Use a name from `xcrun simctl list devicetypes`, such as \"iPhone 18 Pro\"",
            extras: []
        )
    }

    // MARK: Runtime

    func resolveRuntime(
        _ arguments: RequestArguments, device: DeviceType, deviceOrigin: Origin, manifest: Manifest?
    ) throws(SimflockError) -> (Runtime, ResolvedRequest.RuntimeSource) {
        let supported = catalog.runtimes(supporting: device.identifier)
        let listed: [(String, JSONValue)] = [("runtimes", .array(supported.map { .string($0.identifier) }))]
        if let text = arguments.runtime {
            return (try runtime(text, device: device, supported: supported, origin: .flag, extras: listed), .flag)
        }
        if let manifest, let text = manifest.runtime {
            return (try runtime(text, device: device, supported: supported, origin: .manifest(manifest.file), extras: listed), .manifest)
        }
        guard let newest = supported.first else {
            throw deviceOrigin.error(
                .device,
                "\(Self.shown(device.name)) has no installed runtime of iOS \(DeviceCatalog.minimumRuntimeVersion) or later that runs it. "
                    + "Choose another device type, or install a runtime that supports it",
                extras: listed
            )
        }
        return (newest, .newest)
    }

    /// A runtime by identifier (`com.apple.CoreSimulator.SimRuntime.iOS-27-2` or `iOS-27-2`) or by
    /// version. A version matches only usable runtimes that run the device type, so the two 27.2
    /// runtimes (`iOS-27-2` and the Duo-only `iOS-27-2-iPhone19-4`) do not collide.
    func runtime(
        _ text: String, device: DeviceType, supported: [Runtime], origin: Origin, extras: [(String, JSONValue)]
    ) throws(SimflockError) -> Runtime {
        let subject = Self.shown(text)
        let floor = DeviceCatalog.minimumRuntimeVersion
        let belowFloor = "is below iOS \(floor), the minimum: SimSlim cannot slim it before its first boot"
        let choose = "Use one of the runtimes listed for \(device.name)"
        if let version = RuntimeVersion(text) {
            if version < floor { throw origin.error(.runtime, "\(subject) \(belowFloor)", extras: extras) }
            let matches = supported.filter { $0.parsedVersion == version }
            if matches.count == 1 { return matches[0] }
            if matches.isEmpty {
                throw origin.error(
                    .runtime,
                    "\(subject) matches no installed runtime that runs \(device.name). \(choose), or install iOS \(text)",
                    extras: extras
                )
            }
            throw origin.error(
                .runtime,
                "\(subject) matches \(matches.count) installed runtimes that run \(device.name) ("
                    + matches.map(\.identifier).joined(separator: ", ") + "). Name one by its identifier",
                extras: extras
            )
        }
        let identifier = text.contains(".") ? text : Self.runtimePrefix + text
        guard let runtime = catalog.runtime(identifier: identifier) else {
            throw origin.error(
                .runtime, "\(subject) is not a version or an installed runtime's identifier. \(choose)", extras: extras
            )
        }
        if runtime.platform == "iOS", runtime.isAvailable, let version = runtime.parsedVersion, version < floor {
            throw origin.error(.runtime, "\(subject) \(belowFloor)", extras: extras)
        }
        guard supported.contains(runtime) else {
            throw origin.error(
                .runtime,
                "\(subject) is not a usable runtime that runs \(device.name) (iOS \(floor) or later, available). \(choose)",
                extras: extras
            )
        }
        return runtime
    }

    // MARK: Helpers

    static let runtimePrefix = "com.apple.CoreSimulator.SimRuntime."

    enum Field: String { case device, runtime }

    /// Where a value came from, which decides the error a bad one gives: a flag is `usage`, the
    /// manifest `manifest_invalid`, the config `setup`.
    enum Origin {
        case flag
        case manifest(URL?)
        case config(URL?)
        case automatic

        func error(_ field: Field, _ problem: String, extras: [(String, JSONValue)] = []) -> SimflockError {
            switch self {
            case .flag:
                return SimflockError(.usage, message: "--\(field.rawValue) \(problem).", extras: extras)
            case let .manifest(file):
                let path = file?.path(percentEncoded: false) ?? Manifest.fileName
                return SimflockError(.manifestInvalid, message: "The manifest \(path) has \"\(field.rawValue)\": \(problem).", extras: extras)
            case let .config(file):
                let path = file?.path(percentEncoded: false) ?? "~/.config/simflock/config.json"
                return SimflockError(.setup, message: "The config file \(path) has \"defaultDevice\": \(problem).", extras: extras)
            case .automatic:
                return SimflockError(.setup, message: "The automatic default device: \(problem).", extras: extras)
            }
        }
    }

    /// A UDID: 8-4-4-4-12 hexadecimal digits.
    static func looksLikeUDID(_ text: String) -> Bool {
        let groups = text.split(separator: "-", omittingEmptySubsequences: false)
        guard groups.map(\.count) == [8, 4, 4, 4, 12] else { return false }
        return groups.allSatisfy { $0.allSatisfy(\.isHexDigit) }
    }

    /// A value as a message shows it.
    static func shown(_ text: String) -> String { "\"\(text)\"" }
}

extension RequestResolver {
    /// The claim event's `manifestDiffers`: for each of `--device` and `--runtime` the caller
    /// passed while the manifest sets that key, the two identifiers when they differ. The
    /// manifest's side is what a plain claim resolves to, or the value as written when it no
    /// longer resolves. Nil when nothing differs.
    public func manifestDiffers(_ resolved: ResolvedRequest, arguments: RequestArguments) -> JSONValue? {
        guard let manifest = resolved.manifest else { return nil }
        let plain = try? resolve(RequestArguments(command: arguments.command, set: arguments.set), checkout: resolved.checkout, manifest: manifest)
        var pairs: [(String, JSONValue)] = []
        if resolved.deviceRequested, let written = manifest.device {
            let theirs = plain?.deviceType.identifier ?? written
            if theirs != resolved.deviceType.identifier {
                pairs.append(("device", .object([("manifest", .string(theirs)), ("flag", .string(resolved.deviceType.identifier))])))
            }
        }
        if resolved.runtimeRequested, let written = manifest.runtime {
            let theirs = plain?.runtime.identifier ?? written
            if theirs != resolved.runtime.identifier {
                pairs.append(("runtime", .object([("manifest", .string(theirs)), ("flag", .string(resolved.runtime.identifier))])))
            }
        }
        guard !pairs.isEmpty else { return nil }
        return .object([("file", .string(manifest.file.path(percentEncoded: false)))] + pairs)
    }
}
