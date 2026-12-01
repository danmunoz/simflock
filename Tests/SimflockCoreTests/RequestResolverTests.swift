import Foundation
@testable import SimflockCore
import SimflockTestSupport
import Testing

/// Set, device and runtime resolution on the catalog recorded on Xcode 27.2.
@Suite struct RequestResolverTests {
    static let ios272 = "com.apple.CoreSimulator.SimRuntime.iOS-27-2"
    static let duoRuntime = "com.apple.CoreSimulator.SimRuntime.iOS-27-2-iPhone19-4"
    static let iPhone18Pro = "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro"
    static let iPhone17Pro = "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro"
    static let duo = "com.apple.CoreSimulator.SimDeviceType.iPhone-Duo"
    static let iPhone8 = "com.apple.CoreSimulator.SimDeviceType.iPhone-8"
    static let checkout = Checkout(
        root: "/Users/tester/Repos/app", project: "app", mainWorktree: "/Users/tester/Repos/app",
        gitCommonDir: "/Users/tester/Repos/app/.git", isWorkingTree: true
    )
    static let manifestFile = URL(filePath: "/Users/tester/Repos/app/.simflock.json")
    static let configFile = URL(filePath: "/Users/tester/.config/simflock/config.json")

    func resolve(
        _ arguments: RequestArguments = RequestArguments(), manifest: Manifest? = nil, config: Config = Config(file: configFile),
        catalog: DeviceCatalog? = nil
    ) throws -> ResolvedRequest {
        let resolver = RequestResolver(catalog: try catalog ?? Fixture.catalog(), config: config)
        return try resolver.resolve(arguments, checkout: Self.checkout, manifest: manifest)
    }

    func failure(
        _ arguments: RequestArguments = RequestArguments(), manifest: Manifest? = nil, config: Config = Config(file: configFile),
        catalog: DeviceCatalog? = nil
    ) throws -> SimflockError {
        let resolver = RequestResolver(catalog: try catalog ?? Fixture.catalog(), config: config)
        do {
            let resolved = try resolver.resolve(arguments, checkout: Self.checkout, manifest: manifest)
            Issue.record("resolved to \(resolved.deviceType.name) on \(resolved.runtime.identifier)")
            return SimflockError(.internal, message: "resolved")
        } catch {
            return error
        }
    }

    func runtimes(_ error: SimflockError) -> [String]? {
        guard let value = error.extras.first(where: { $0.0 == "runtimes" })?.1, case let .array(items) = value else { return nil }
        return items.compactMap { if case let .string(text) = $0 { text } else { nil } }
    }

    func manifest(name: String? = nil, device: String? = nil, runtime: String? = nil, defaultSet: ServiceSet? = nil) -> Manifest {
        Manifest(name: name, device: device, runtime: runtime, defaultSet: defaultSet, file: Self.manifestFile)
    }

    func catalog(adding runtime: Runtime) throws -> DeviceCatalog {
        var catalog = try Fixture.catalog()
        catalog.runtimes.append(runtime)
        return catalog
    }

    func extraRuntime(_ suffix: String, version: String, supports: [String] = [iPhone18Pro]) -> Runtime {
        Runtime(
            identifier: "com.apple.CoreSimulator.SimRuntime.\(suffix)", name: "iOS \(version)", version: version, platform: "iOS",
            isAvailable: true, supportedDeviceTypes: supports
        )
    }

    // MARK: Defaults

    @Test func noArgumentsNoManifestNoConfig() throws {
        let resolved = try resolve()
        #expect(resolved.set == .base && resolved.setSource == .catalog)
        #expect(resolved.deviceType.identifier == Self.iPhone18Pro && resolved.deviceSource == .automatic)
        #expect(resolved.runtime.identifier == Self.ios272 && resolved.runtimeSource == .newest)
        #expect(!resolved.deviceRequested && !resolved.runtimeRequested)
        #expect(resolved.project == "app" && resolved.checkout == Self.checkout && resolved.manifest == nil)
    }

    // MARK: Set

    @Test func setFromArgumentThenManifestThenBase() throws {
        let manifest = manifest(defaultSet: .widgets)
        #expect(try resolve(RequestArguments(set: "intelligence"), manifest: manifest).set == .intelligence)
        #expect(try resolve(manifest: manifest).set == .widgets)
        #expect(try resolve(manifest: manifest).setSource == .manifest)
        #expect(try resolve(RequestArguments(set: "account")).setSource == .argument)
    }

    @Test func unknownSetNameCarriesSets() throws {
        let error = try failure(RequestArguments(set: "app"))
        #expect(error.id == .usage)
        #expect(error.extras.map(\.0) == ["sets"])
        #expect(error.extras.first?.1 == ["base", "account", "intelligence", "widgets"])
    }

    // MARK: Device

    @Test func deviceFromFlagThenManifestThenConfigThenAutomatic() throws {
        let manifest = manifest(device: "iPhone 17 Pro")
        let config = Config(defaultDevice: "iPhone Duo", file: Self.configFile)
        let flag = try resolve(RequestArguments(device: "iPhone 16"), manifest: manifest, config: config)
        #expect(flag.deviceType.name == "iPhone 16" && flag.deviceSource == .flag && flag.deviceRequested)
        let fromManifest = try resolve(manifest: manifest, config: config)
        #expect(fromManifest.deviceType.identifier == Self.iPhone17Pro && fromManifest.deviceSource == .manifest)
        let fromConfig = try resolve(config: config)
        #expect(fromConfig.deviceType.identifier == Self.duo && fromConfig.deviceSource == .config)
        #expect(try resolve().deviceSource == .automatic)
    }

    @Test func deviceByIdentifier() throws {
        let resolved = try resolve(RequestArguments(device: Self.iPhone17Pro))
        #expect(resolved.deviceType.name == "iPhone 17 Pro")
    }

    @Test func unknownDeviceFailsByOrigin() throws {
        #expect(try failure(RequestArguments(device: "iPhone 99")).id == .usage)
        #expect(try failure(manifest: manifest(device: "iPhone 99")).id == .manifestInvalid)
        let config = try failure(config: Config(defaultDevice: "iPhone 99", file: Self.configFile))
        #expect(config.id == .setup)
        #expect(config.message.contains(Self.configFile.path(percentEncoded: false)) && config.message.contains("\"defaultDevice\""))
    }

    @Test func udidAsDeviceIsUsageWithNext() throws {
        let error = try failure(RequestArguments(set: "widgets", device: "6F1C2A9E-0B7D-4E55-9C31-2D8A4B7E1F03", runtime: "27.2"))
        #expect(error.id == .usage)
        #expect(error.next == "simflock claim widgets --runtime 27.2")
        let release = try failure(RequestArguments(command: "release", device: "6f1c2a9e-0b7d-4e55-9c31-2d8a4b7e1f03"))
        #expect(release.next == "simflock release base")
    }

    // MARK: defaultDevice

    @Test func defaultDeviceUnsetIsTheAutomaticDefault() throws {
        #expect(try resolve().deviceType.identifier == Self.iPhone18Pro)
    }

    /// An explicit choice may pick any device type, also one the automatic rule leaves out.
    @Test func defaultDeviceSet() throws {
        let resolved = try resolve(config: Config(defaultDevice: "iPhone Duo", file: Self.configFile))
        #expect(resolved.deviceType.identifier == Self.duo)
        #expect(resolved.runtime.identifier == Self.duoRuntime)
        #expect(!resolved.deviceRequested)
    }

    @Test func defaultDeviceWithNoUsableRuntimeIsSetup() throws {
        let error = try failure(config: Config(defaultDevice: "iPhone 8", file: Self.configFile))
        #expect(error.id == .setup)
        #expect(error.message.contains("\"defaultDevice\"") && error.message.contains("\"iPhone 8\""))
        #expect(runtimes(error) == [])
    }

    @Test func deviceWithNoUsableRuntimeFailsByOrigin() throws {
        #expect(try failure(RequestArguments(device: "iPhone 8")).id == .usage)
        #expect(try failure(manifest: manifest(device: Self.iPhone8)).id == .manifestInvalid)
    }

    /// Each exclusion of the automatic rule: a device type that would win on model
    /// identifier is passed over when it breaks one rule, and `iPhone 30` is picked instead.
    @Test(arguments: [
        ("iPhone 31 Plus", "iPhone", "iPhone31,1", true, "iOS", "27.2"),
        ("iPhone 31 Pro Max", "iPhone", "iPhone31,1", true, "iOS", "27.2"),
        ("iPhone 31 mini", "iPhone", "iPhone31,1", true, "iOS", "27.2"),
        ("iPhone SE (4th generation)", "iPhone", "iPhone31,1", true, "iOS", "27.2"),
        ("iPhone Duo 2", "iPhone", "iPhone31,1", true, "iOS", "27.2"),
        ("iPhone Fold", "iPhone", "iPhone31,1", true, "iOS", "27.2"),
        ("iPhone Air 2", "iPhone", "iPhone31,1", true, "iOS", "27.2"),
        ("iPhone 31e", "iPhone", "iPhone31,1", true, "iOS", "27.2"),
        ("iPhone 31e (2nd generation)", "iPhone", "iPhone31,1", true, "iOS", "27.2"),
        ("iPad 31", "iPad", "iPad31,1", true, "iOS", "27.2"),
        ("iPhone 31", "iPhone", "iPhone31,1", false, "iOS", "27.2"),
        ("iPhone 31", "iPhone", "iPhone31,1", true, "iOS", "18.4"),
        ("iPhone 31", "iPhone", "iPhone31,1", true, "watchOS", "27.2"),
    ])
    func automaticDefaultExclusion(name: String, family: String, model: String, available: Bool, platform: String, version: String) throws {
        let plain = DeviceType(identifier: "plain", name: "iPhone 30", productFamily: "iPhone", modelIdentifier: "iPhone30,1")
        let excluded = DeviceType(identifier: "excluded", name: name, productFamily: family, modelIdentifier: model)
        let catalog = DeviceCatalog(
            deviceTypes: [excluded, plain],
            runtimes: [
                Runtime(identifier: "r-plain", name: "iOS 27.2", version: "27.2", platform: "iOS", isAvailable: true,
                        supportedDeviceTypes: ["plain"]),
                Runtime(identifier: "r-excluded", name: "\(platform) \(version)", version: version, platform: platform,
                        isAvailable: available, supportedDeviceTypes: ["excluded"]),
            ]
        )
        #expect(try resolve(catalog: catalog).deviceType.identifier == "plain")
    }

    @Test func noAutomaticDefaultIsSetup() throws {
        var catalog = try Fixture.catalog()
        catalog.runtimes.removeAll()
        #expect(try failure(catalog: catalog).id == .setup)
    }

    // MARK: Runtime

    @Test func runtimeByVersion() throws {
        let resolved = try resolve(RequestArguments(runtime: "27.2"))
        #expect(resolved.runtime.identifier == Self.ios272 && resolved.runtimeRequested)
        #expect(try resolve(RequestArguments(runtime: "27.2.0")).runtime.identifier == Self.ios272)
    }

    /// Hazard: `iOS-27-2` and the Duo-only `iOS-27-2-iPhone19-4` both report 27.2. A version
    /// looks only among the runtimes that run the device type, so it is ambiguous for neither.
    @Test func versionShared27_2ResolvesThroughTheDeviceType() throws {
        #expect(try resolve(RequestArguments(device: "iPhone Duo", runtime: "27.2")).runtime.identifier == Self.duoRuntime)
        #expect(try resolve(RequestArguments(device: "iPhone 18 Pro", runtime: "27.2")).runtime.identifier == Self.ios272)
        #expect(try resolve(manifest: manifest(device: "iPhone Duo", runtime: "27.2")).runtime.identifier == Self.duoRuntime)
        #expect(try resolve(RequestArguments(device: "iPhone Duo")).runtime.identifier == Self.duoRuntime)
    }

    @Test func runtimeByIdentifier() throws {
        #expect(try resolve(RequestArguments(runtime: Self.ios272)).runtime.identifier == Self.ios272)
        #expect(try resolve(RequestArguments(runtime: "iOS-27-2")).runtime.identifier == Self.ios272)
        #expect(try resolve(manifest: manifest(runtime: Self.ios272)).runtimeSource == .manifest)
    }

    @Test func runtimeIdentifierThatDoesNotRunTheDevice() throws {
        let error = try failure(RequestArguments(device: "iPhone Duo", runtime: Self.ios272))
        #expect(error.id == .usage)
        #expect(runtimes(error) == [Self.duoRuntime])
    }

    @Test func ambiguousVersion() throws {
        let catalog = try catalog(adding: extraRuntime("iOS-27-2-b", version: "27.2"))
        let flag = try failure(RequestArguments(runtime: "27.2"), catalog: catalog)
        #expect(flag.id == .usage)
        #expect(runtimes(flag) == ["com.apple.CoreSimulator.SimRuntime.iOS-27-2-b", Self.ios272])
        #expect(flag.message.contains("matches 2 installed runtimes"))
        let fromManifest = try failure(manifest: manifest(runtime: "27.2"), catalog: catalog)
        #expect(fromManifest.id == .manifestInvalid)
        #expect(fromManifest.message.contains(Self.manifestFile.path(percentEncoded: false)) && fromManifest.message.contains("\"runtime\""))
        #expect(runtimes(fromManifest) == runtimes(flag))
        #expect(try resolve(RequestArguments(runtime: "iOS-27-2-b"), catalog: catalog).runtime.version == "27.2")
    }

    /// Equal versions: the newest is the highest identifier.
    @Test func newestTieGoesToTheHighestIdentifier() throws {
        let catalog = try catalog(adding: extraRuntime("iOS-27-2-b", version: "27.2"))
        #expect(try resolve(catalog: catalog).runtime.identifier == "com.apple.CoreSimulator.SimRuntime.iOS-27-2-b")
        let newer = try self.catalog(adding: extraRuntime("iOS-28-0", version: "28.0"))
        #expect(try resolve(catalog: newer).runtime.identifier == "com.apple.CoreSimulator.SimRuntime.iOS-28-0")
    }

    @Test(arguments: ["26.0", "28", "iOS-26-0", "com.apple.CoreSimulator.SimRuntime.iOS-26-0", "latest"])
    func missingRuntime(text: String) throws {
        let flag = try failure(RequestArguments(runtime: text))
        #expect(flag.id == .usage)
        #expect(runtimes(flag) == [Self.ios272])
        #expect(try failure(manifest: manifest(runtime: text)).id == .manifestInvalid)
    }

    @Test(arguments: ["18.4", "17.5", "iOS-17-5"])
    func runtimeBelow18_5(text: String) throws {
        let catalog = try catalog(adding: extraRuntime("iOS-17-5", version: "17.5"))
        let flag = try failure(RequestArguments(runtime: text), catalog: catalog)
        #expect(flag.id == .usage)
        #expect(flag.message.contains("below iOS 18.5, the minimum"), "\(flag.message)")
        #expect(runtimes(flag) == [Self.ios272])
        let fromManifest = try failure(manifest: manifest(runtime: text), catalog: catalog)
        #expect(fromManifest.id == .manifestInvalid && fromManifest.message.contains("18.5"))
    }

    @Test func runtimeAt18_5IsUsable() throws {
        let catalog = try catalog(adding: extraRuntime("iOS-18-5", version: "18.5"))
        #expect(try resolve(RequestArguments(runtime: "18.5"), catalog: catalog).runtime.identifier == "com.apple.CoreSimulator.SimRuntime.iOS-18-5")
    }

    // MARK: Project

    @Test func manifestNameOverridesTheProject() throws {
        #expect(try resolve(manifest: manifest(name: "MyApp")).project == "MyApp")
        #expect(try resolve(manifest: manifest()).project == "app")
    }
}

/// From a working folder to a resolved request, through the files.
@Suite struct RequestResolutionFromFilesTests {
    let scratch = ScratchFolder()

    @Test func workingFolderBelowTheRootWithAManifestAndAConfig() throws {
        let git = HandMadeGit(scratch: scratch)
        git.clone("Repos/myapp")
        git.worktree("Repos/myapp-paywall", common: "Repos/myapp/.git", name: "myapp-paywall")
        scratch.write("Repos/myapp/.simflock.json", #"{"name": "MyApp", "device": "iPhone 17 Pro", "default": "intelligence"}"#)
        scratch.write("home/.config/simflock/config.json", #"{"defaultDevice": "iPhone 16"}"#)
        scratch.folder("Repos/myapp-paywall/Sources/Paywall")

        let environment = FakeEnvironment(homeDirectory: scratch.url("home"), currentDirectory: scratch.url("Repos/myapp-paywall/Sources/Paywall"))
        let checkout = try Checkout.find(from: environment.currentDirectory)
        let manifest = try Manifest.find(for: checkout)
        let config = try Config.load(paths: Paths(environment: environment))
        let resolved = try RequestResolver(catalog: Fixture.catalog(), config: config)
            .resolve(RequestArguments(runtime: "27.2"), checkout: checkout, manifest: manifest)

        #expect(resolved.checkout.root == scratch.path("Repos/myapp-paywall"))
        #expect(resolved.project == "MyApp")
        #expect(resolved.set == .intelligence)
        #expect(resolved.deviceType.name == "iPhone 17 Pro" && resolved.deviceSource == .manifest)
        #expect(resolved.runtime.identifier == "com.apple.CoreSimulator.SimRuntime.iOS-27-2" && resolved.runtimeRequested)
    }
}
