import Foundation

/// Where `init` writes the manifest: the main worktree's root, read by every worktree of the
/// repository, or this checkout's root.
public enum InitLocation: String, Sendable, CaseIterable {
    case main, here
}

/// The four manifest keys as `init` sets them; nil is "not set" (the key is not written).
public struct InitValues: Sendable, Equatable {
    public var name: String?
    public var device: String?
    public var runtime: String?
    public var defaultSet: ServiceSet?

    public init(name: String? = nil, device: String? = nil, runtime: String? = nil, defaultSet: ServiceSet? = nil) {
        self.name = name
        self.device = device
        self.runtime = runtime
        self.defaultSet = defaultSet
    }

    /// The values of `manifest`, or none.
    public init(_ manifest: Manifest?) {
        self.init(name: manifest?.name, device: manifest?.device, runtime: manifest?.runtime, defaultSet: manifest?.defaultSet)
    }

    public var isEmpty: Bool { name == nil && device == nil && runtime == nil && defaultSet == nil }

    /// The value of a manifest key, as written.
    public func value(_ key: String) -> String? {
        switch key {
        case "name": name
        case "device": device
        case "runtime": runtime
        default: defaultSet?.rawValue
        }
    }

    func manifest(file: URL) -> Manifest {
        Manifest(name: name, device: device, runtime: runtime, defaultSet: defaultSet, file: file)
    }
}

/// A runtime the form offers for a device: what it shows and what it writes.
public struct RuntimeChoice: Sendable, Equatable {
    public var runtime: Runtime
    /// The version (`27.2`), or the identifier's last part when the version names more than one
    /// runtime that runs the device.
    public var value: String
    public var label: String
}

public enum InitResult: String, Sendable {
    case written, unchanged
    case wouldWrite = "would_write"
}

/// What `init` writes, or would write, and what a plain `claim` in this folder then gets.
public struct InitPlan: Sendable {
    public var location: InitLocation
    public var file: URL
    public var values: InitValues
    /// The file's text before, nil when there is none.
    public var old: String?
    /// The text written, or that would be.
    public var new: String
    /// The object written, keys in the file's order.
    public var object: JSONValue
    public var result: InitResult
    /// What a plain `claim` in this folder resolves to after the write.
    public var resolved: ResolvedRequest
    /// The main worktree's manifest, when a new file in this checkout hides it here.
    public var replaces: URL?
    /// This checkout's own manifest, when the main worktree's is written but this one still applies here.
    public var shadowedBy: URL?
}

/// What `init` reads and writes. No lock, no state, no simulator. Pure apart from reading the
/// manifests and `apply`'s write.
public struct InitPlanner: Sendable {
    public let checkout: Checkout
    public let catalog: DeviceCatalog
    public let config: Config
    /// The manifest that applies to the checkout now (its own, else the main worktree's).
    public let current: Manifest?

    public init(checkout: Checkout, catalog: DeviceCatalog, config: Config) throws(SimflockError) {
        if !checkout.isWorkingTree, checkout.gitCommonDir != nil {
            throw SimflockError(
                .usage,
                message: "\(checkout.root) is inside a git repository but is not a working tree (a bare repository or a git "
                    + "folder), so no manifest here would be read. Run simflock init from a checkout of the project.",
                next: "simflock init --help"
            )
        }
        self.checkout = checkout
        self.catalog = catalog
        self.config = config
        current = try Manifest.find(for: checkout)
    }

    public init(_ dependencies: Dependencies) throws(SimflockError) {
        let checkout = try Checkout.find(from: dependencies.environment.currentDirectory)
        let config = try Config.load(paths: dependencies.paths)
        try self.init(checkout: checkout, catalog: try dependencies.simctl.catalog(), config: config)
    }

    // MARK: Places

    /// True in a linked worktree, where the main worktree's root is another folder.
    public var isLinkedWorktree: Bool {
        guard let main = checkout.mainWorktree else { return false }
        return main != checkout.root
    }

    /// The places offered: both in a linked worktree, else this checkout's root alone.
    public var locations: [InitLocation] { isLinkedWorktree ? [.main, .here] : [.here] }

    public func folder(_ location: InitLocation) -> String {
        location == .main && isLinkedWorktree ? checkout.mainWorktree! : checkout.root
    }

    public func file(_ location: InitLocation) -> URL {
        URL(filePath: folder(location), directoryHint: .isDirectory).appending(path: Manifest.fileName, directoryHint: .notDirectory)
    }

    /// The folder of the manifest that applies now, else the main worktree.
    public var defaultLocation: InitLocation {
        guard isLinkedWorktree else { return .here }
        return current?.file == file(.here) ? .here : .main
    }

    /// `--here` or `--main`, else the default place. `--main` outside a linked worktree is this
    /// checkout's root, the same folder.
    public func location(here: Bool, main: Bool) throws(SimflockError) -> InitLocation {
        if here, main {
            throw SimflockError(.usage, message: "--here and --main name two places; give one of them.", next: "simflock init --help")
        }
        if here { return .here }
        if main { return isLinkedWorktree ? .main : .here }
        return defaultLocation
    }

    /// Where the project name comes from, for the header.
    public var projectSource: String {
        if let current, current.name != nil { return "\"name\" in \(current.file.path(percentEncoded: false))" }
        if checkout.gitCommonDir == nil { return "the folder's name" }
        return "the repository's folder name"
    }

    // MARK: Choices

    /// iPhone and iPad device types that a usable runtime runs, newest model first.
    public var deviceChoices: [DeviceType] {
        let supported = Set(catalog.usableRuntimes.flatMap(\.supportedDeviceTypes))
        let family: [String: Int] = ["iPhone": 0, "iPad": 1]
        return catalog.deviceTypes
            .filter { family[$0.productFamily] != nil && supported.contains($0.identifier) }
            .sorted { lhs, rhs in
                if lhs.productFamily != rhs.productFamily { return family[lhs.productFamily]! < family[rhs.productFamily]! }
                let left = lhs.modelNumbers ?? (0, 0)
                let right = rhs.modelNumbers ?? (0, 0)
                if left.major != right.major { return left.major > right.major }
                if left.minor != right.minor { return left.minor > right.minor }
                return lhs.name < rhs.name
            }
    }

    /// The usable runtimes that run `device`, newest first.
    public func runtimeChoices(for device: DeviceType) -> [RuntimeChoice] {
        let supported = catalog.runtimes(supporting: device.identifier)
        return supported.map { runtime in
            let sameVersion = supported.filter { $0.parsedVersion != nil && $0.parsedVersion == runtime.parsedVersion }
            let short = runtime.identifier.hasPrefix(RequestResolver.runtimePrefix)
                ? String(runtime.identifier.dropFirst(RequestResolver.runtimePrefix.count)) : runtime.identifier
            return sameVersion.count > 1
                ? RuntimeChoice(runtime: runtime, value: short, label: "\(runtime.name) (\(short))")
                : RuntimeChoice(runtime: runtime, value: runtime.version, label: runtime.name)
        }
    }

    var resolver: RequestResolver { RequestResolver(catalog: catalog, config: config) }

    /// The device a claim takes on this Mac when the manifest names none: `defaultDevice`, else the
    /// automatic one. Nil when neither resolves.
    public var macDefaultDevice: DeviceType? {
        try? resolver.resolveDevice(RequestArguments(), set: .base, manifest: nil).0
    }

    /// The device type `text` names (identifier or display name), if installed.
    public func deviceType(_ text: String?) -> DeviceType? {
        guard let text else { return nil }
        return try? resolver.deviceType(text, origin: .flag)
    }

    /// The runtime `text` names for `device`, if it is a usable one that runs it.
    public func runtime(_ text: String?, device: DeviceType) -> Runtime? {
        guard let text else { return nil }
        let supported = catalog.runtimes(supporting: device.identifier)
        return try? resolver.runtime(text, device: device, supported: supported, origin: .flag, extras: [])
    }

    // MARK: Plan and write

    /// The plan for `values` at `location`: the file's new text, whether it changes, and what a
    /// plain `claim` here resolves to with it. Fails with the resolver's error (`manifest_invalid`
    /// naming the file) when a value does not resolve on this Mac, and with `manifest_invalid` when
    /// the file there is invalid; nothing is written either way.
    public func plan(_ values: InitValues, at location: InitLocation) throws(SimflockError) -> InitPlan {
        var values = values
        if values.name == checkout.project { values.name = nil }
        let file = file(location)
        let existing = try Manifest.load(from: file)
        let old = existing == nil ? nil : try SetupFiles.read(file)
        let planned = values.manifest(file: file)
        let resolved = try resolver.resolve(RequestArguments(command: "claim"), checkout: checkout, manifest: planned)

        var object: JSONValue = .object([])
        var indent = "  "
        if let old {
            object = (try? OrderedJSON.parse(old)) ?? .object([])
            indent = OrderedJSON.indent(of: old)
        }
        let before = object
        for key in Manifest.keys {
            if let value = values.value(key) {
                object = object.setting(key, to: .string(value))
            } else {
                object = object.removing(key)
            }
        }
        let new = OrderedJSON.pretty(object, indent: indent)
        // No file and nothing to set changes nothing, unless another manifest applies now: then
        // an empty file here hides it, which is a change.
        let unchanged = old == nil ? values.isEmpty && current == nil : object == before
        let ownFile = self.file(.here)
        let checkoutHasOwn = isLinkedWorktree && location == .main && current?.file == ownFile
        let result: InitResult = unchanged ? .unchanged : .wouldWrite
        return InitPlan(
            location: location, file: file, values: values, old: old, new: new, object: object, result: result,
            resolved: checkoutHasOwn
                ? try resolver.resolve(RequestArguments(command: "claim"), checkout: checkout, manifest: current)
                : resolved,
            replaces: isLinkedWorktree && location == .here && old == nil && current != nil ? current?.file : nil,
            shadowedBy: checkoutHasOwn ? ownFile : nil
        )
    }

    /// Writes a plan whose result is `would_write`: atomic, no `.bak`.
    public func apply(_ plan: InitPlan) throws(SimflockError) -> InitPlan {
        guard plan.result == .wouldWrite else { return plan }
        try SetupFiles.write(plan.new, to: plan.file, backup: false)
        var done = plan
        done.result = .written
        return done
    }
}

extension JSONValue {
    /// An object without `key`; anything else unchanged.
    public func removing(_ key: String) -> JSONValue {
        guard case let .object(pairs) = self else { return self }
        return .object(pairs.filter { $0.0 != key })
    }
}
