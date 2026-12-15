import Foundation
@testable import SimflockCore
import SimflockTestSupport
import Testing

/// `init`'s places, values, edits and writes, on hand-made git layouts and the recorded catalog.
@Suite struct InitPlannerTests {
    static let proMax = "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro-Max"
    static let ios272 = "com.apple.CoreSimulator.SimRuntime.iOS-27-2"
    static let ios26 = "com.apple.CoreSimulator.SimRuntime.iOS-26-0"

    let scratch = ScratchFolder()
    var git: HandMadeGit { HandMadeGit(scratch: scratch) }

    /// The recorded catalog, plus an iOS 26.0 runtime that runs the iPhone 18 Pro Max when asked.
    static func catalog(older: Bool = false) throws -> DeviceCatalog {
        var catalog = try Fixture.catalog()
        if older {
            catalog.runtimes.append(Runtime(
                identifier: ios26, name: "iOS 26.0", version: "26.0", platform: "iOS", isAvailable: true,
                supportedDeviceTypes: [proMax]
            ))
        }
        return catalog
    }

    func planner(_ relative: String, older: Bool = false, config: Config = Config()) throws -> InitPlanner {
        let checkout = try Checkout.find(from: URL(filePath: scratch.path(relative), directoryHint: .isDirectory))
        return try InitPlanner(checkout: checkout, catalog: Self.catalog(older: older), config: config)
    }

    func read(_ relative: String) -> String? {
        try? String(contentsOfFile: scratch.path(relative), encoding: .utf8)
    }

    func repository() {
        git.clone("app")
        git.worktree("wt", common: "app/.git", name: "wt")
    }

    // MARK: Places

    @Test func aLinkedWorktreeDefaultsToTheMainWorktree() throws {
        repository()
        let planner = try planner("wt")
        #expect(planner.isLinkedWorktree)
        #expect(planner.locations == [.main, .here])
        #expect(planner.defaultLocation == .main)
        #expect(planner.file(.main).path(percentEncoded: false) == scratch.path("app/.simflock.json"))
        #expect(planner.file(.here).path(percentEncoded: false) == scratch.path("wt/.simflock.json"))
    }

    @Test func aLinkedWorktreeWithItsOwnManifestDefaultsToIt() throws {
        repository()
        scratch.write("wt/.simflock.json", "{\"device\": \"iPhone 18 Pro\"}\n")
        #expect(try planner("wt").defaultLocation == .here)
    }

    @Test func theMainWorktreeAndAFolderOutsideGitHaveOnePlace() throws {
        repository()
        scratch.folder("loose")
        for relative in ["app", "loose"] {
            let planner = try planner(relative)
            #expect(!planner.isLinkedWorktree)
            #expect(planner.locations == [.here])
            #expect(try planner.location(here: false, main: true) == .here, "--main is the same folder")
        }
    }

    @Test func aSubfolderWritesAtTheRoot() throws {
        repository()
        scratch.folder("wt/Sources/App")
        let planner = try planner("wt/Sources/App")
        #expect(planner.file(.here).path(percentEncoded: false) == scratch.path("wt/.simflock.json"))
    }

    @Test func aBareRepositoryIsUsage() throws {
        git.gitDir("proj.git", bare: true)
        #expect(throws: Thrown(.usage)) { try catchID { _ = try planner("proj.git") } }
    }

    @Test func hereAndMainTogetherAreUsage() throws {
        repository()
        let planner = try planner("wt")
        #expect(throws: Thrown(.usage)) { try catchID { _ = try planner.location(here: true, main: true) } }
    }

    // MARK: Plans and writes

    @Test func aNewFileHasTheKeysInManifestOrder() throws {
        repository()
        let planner = try planner("wt")
        let plan = try planner.plan(InitValues(device: "iPhone 18 Pro Max", runtime: "27.2", defaultSet: .widgets), at: .main)
        #expect(plan.result == .wouldWrite)
        #expect(plan.old == nil)
        #expect(plan.new == "{\n  \"device\": \"iPhone 18 Pro Max\",\n  \"runtime\": \"27.2\",\n  \"default\": \"widgets\"\n}\n")
        #expect(plan.resolved.deviceType.identifier == Self.proMax)
        #expect(plan.resolved.runtime.identifier == Self.ios272)
        #expect(plan.resolved.set == .widgets)
        #expect(read("app/.simflock.json") == nil, "a plan writes nothing")
        let done = try planner.apply(plan)
        #expect(done.result == .written)
        #expect(read("app/.simflock.json") == plan.new)
        #expect(read("app/.simflock.json.bak") == nil)
        #expect(read("wt/.simflock.json") == nil)
    }

    @Test func anUpdateKeepsKeyOrderAndIndentAndMovesOnlyWhatChanges() throws {
        repository()
        scratch.write("app/.simflock.json", "{\n    \"default\": \"base\",\n    \"device\": \"iPhone 18 Pro\"\n}\n")
        let planner = try planner("wt")
        var values = InitValues(planner.current)
        values.device = "iPhone 18 Pro Max"
        values.runtime = "27.2"
        let done = try planner.apply(try planner.plan(values, at: .main))
        #expect(done.result == .written)
        #expect(read("app/.simflock.json")
            == "{\n    \"default\": \"base\",\n    \"device\": \"iPhone 18 Pro Max\",\n    \"runtime\": \"27.2\"\n}\n")
        #expect(read("app/.simflock.json.bak") == nil)
    }

    @Test func theSameValuesAreUnchangedAndWriteNothing() throws {
        repository()
        let text = "{\"device\":\"iPhone 18 Pro Max\"}"
        scratch.write("app/.simflock.json", text)
        let planner = try planner("wt")
        let plan = try planner.plan(InitValues(planner.current), at: .main)
        #expect(plan.result == .unchanged)
        _ = try planner.apply(plan)
        #expect(read("app/.simflock.json") == text, "the file's own formatting is kept")
    }

    @Test func noFileAndNoValuesIsUnchanged() throws {
        repository()
        let plan = try planner("wt").plan(InitValues(), at: .main)
        #expect(plan.result == .unchanged)
        // It names no file that is not there (the 2026-12-15 run said the missing file
        // "already holds this").
        let said = InitCommand.changes(plan).joined()
        #expect(said.hasPrefix("Nothing to write: every value is at its default") && !said.contains("already holds"), "\(said)")
    }

    @Test func aNameEqualToTheDerivedProjectIsNotWritten() throws {
        repository()
        let plan = try planner("wt").plan(InitValues(name: "app", device: "iPhone 18 Pro"), at: .main)
        #expect(plan.values.name == nil)
        #expect(plan.object == .object([("device", "iPhone 18 Pro")]))
        let renamed = try planner("wt").plan(InitValues(name: "jaja", device: "iPhone 18 Pro"), at: .main)
        #expect(renamed.object == .object([("name", "jaja"), ("device", "iPhone 18 Pro")]))
        #expect(renamed.resolved.project == "jaja")
    }

    @Test func anInvalidManifestIsRefusedAndUntouched() throws {
        repository()
        let text = "{\"device\": \"iPhone 18 Pro\", \"locale\": \"fr_FR\"}\n"
        scratch.write("app/.simflock.json", text)
        #expect(throws: Thrown(.manifestInvalid)) { try catchID { _ = try planner("wt") } }
        #expect(read("app/.simflock.json") == text)
    }

    @Test func anInvalidFileAtTheOtherPlaceIsRefused() throws {
        repository()
        scratch.write("wt/.simflock.json", "{\"device\": \"iPhone 18 Pro\"}\n")
        scratch.write("app/.simflock.json", "not json")
        let planner = try planner("wt")
        #expect(throws: Thrown(.manifestInvalid)) {
            try catchID { _ = try planner.plan(InitValues(device: "iPhone 18 Pro Max"), at: .main) }
        }
        #expect(read("app/.simflock.json") == "not json")
    }

    @Test func aValueThatDoesNotResolveIsRefused() throws {
        repository()
        let planner = try planner("wt")
        #expect(throws: Thrown(.manifestInvalid)) {
            try catchID { _ = try planner.plan(InitValues(device: "iPhone 99"), at: .main) }
        }
        #expect(read("app/.simflock.json") == nil)
    }

    @Test func aNewCheckoutFileReplacesTheMainWorktreesHere() throws {
        repository()
        scratch.write("app/.simflock.json", "{\"device\": \"iPhone 18 Pro Max\"}\n")
        let planner = try planner("wt")
        let plan = try planner.plan(InitValues(planner.current), at: .here)
        #expect(plan.result == .wouldWrite, "the copy is a new file that hides the main worktree's")
        #expect(plan.replaces?.path(percentEncoded: false) == scratch.path("app/.simflock.json"))
        #expect(plan.object == .object([("device", "iPhone 18 Pro Max")]))
        let empty = try planner.plan(InitValues(), at: .here)
        #expect(empty.result == .wouldWrite, "an empty file here still hides the main worktree's")
        #expect(empty.new == "{}\n")
    }

    @Test func writingTheMainWorktreesFileWhileTheCheckoutHasItsOwn() throws {
        repository()
        scratch.write("wt/.simflock.json", "{\"device\": \"iPhone 18 Pro\"}\n")
        let planner = try planner("wt")
        let plan = try planner.plan(InitValues(device: "iPhone 18 Pro Max"), at: .main)
        #expect(plan.shadowedBy?.path(percentEncoded: false) == scratch.path("wt/.simflock.json"))
        #expect(plan.resolved.deviceType.name == "iPhone 18 Pro", "this checkout still reads its own")
        #expect(InitCommand.next(plan).count == 2)
    }

    // MARK: Choices

    @Test func deviceChoicesAreIPhonesThenIPadsNewestFirst() throws {
        repository()
        let devices = try planner("wt").deviceChoices
        let families = devices.map(\.productFamily)
        #expect(families.first == "iPhone")
        #expect(families.contains("iPad"))
        #expect(families.firstIndex(of: "iPad")! > families.lastIndex(of: "iPhone")!)
        #expect(devices.contains { $0.name == "iPhone 18 Pro Max" })
        #expect(!devices.contains { $0.name == "iPhone 8" }, "no usable runtime runs it")
    }

    @Test func runtimeChoicesAreVersionsUnlessAmbiguous() throws {
        repository()
        let planner = try planner("wt", older: true)
        let proMax = try #require(planner.deviceType("iPhone 18 Pro Max"))
        #expect(planner.runtimeChoices(for: proMax).map(\.value) == ["27.2", "26.0"])
        var catalog = try Self.catalog()
        catalog.runtimes.append(Runtime(
            identifier: Self.ios272 + "-b", name: "iOS 27.2", version: "27.2", platform: "iOS", isAvailable: true,
            supportedDeviceTypes: [Self.proMax]
        ))
        let twin = try InitPlanner(checkout: planner.checkout, catalog: catalog, config: Config())
        #expect(twin.runtimeChoices(for: proMax).map(\.value) == ["iOS-27-2-b", "iOS-27-2"])
    }

    @Test func theMacDefaultDeviceFollowsTheConfig() throws {
        repository()
        #expect(try planner("wt").macDefaultDevice?.name == "iPhone 18 Pro")
        #expect(try planner("wt", config: Config(defaultDevice: "iPhone 18 Pro Max")).macDefaultDevice?.name == "iPhone 18 Pro Max")
    }

    // MARK: Command

    @Test func flagsSetKeysOverTheManifestThatApplies() throws {
        repository()
        scratch.write("app/.simflock.json", "{\"device\": \"iPhone 18 Pro\", \"default\": \"widgets\"}\n")
        let planner = try planner("wt")
        let values = try InitCommand.values(.init(runtime: "27.2", unset: ["default"]), planner: planner)
        #expect(values == InitValues(device: "iPhone 18 Pro", runtime: "27.2"))
    }

    @Test(arguments: [
        InitCommand.Request(device: "iPhone 99"),
        InitCommand.Request(runtime: "17.0"),
        InitCommand.Request(device: "iPhone 18 Pro", runtime: "26.0"),
        InitCommand.Request(defaultSet: "nope"),
        InitCommand.Request(name: ""),
        InitCommand.Request(unset: ["locale"]),
        InitCommand.Request(device: "iPhone 18 Pro", unset: ["device"]),
    ])
    func aBadFlagIsUsageAndWritesNothing(_ request: InitCommand.Request) throws {
        repository()
        let planner = try planner("wt")
        #expect(throws: Thrown(.usage)) { try catchID { _ = try InitCommand.headless(request, planner: planner) } }
        #expect(read("app/.simflock.json") == nil)
        #expect(read("wt/.simflock.json") == nil)
    }

    @Test func aBadDeviceFlagNamesTheHelp() throws {
        repository()
        let planner = try planner("wt")
        do {
            _ = try InitCommand.values(.init(device: "iPhone 99"), planner: planner)
            Issue.record("expected usage")
        } catch {
            #expect(error.next == "simflock init --help")
            #expect(error.message.contains("--device"))
        }
    }

    @Test func headlessWritesThenIsUnchanged() throws {
        repository()
        let planner = try planner("wt")
        let request = InitCommand.Request(device: "iPhone 18 Pro Max", runtime: "27.2")
        let first = try InitCommand.headless(request, planner: planner)
        #expect(first.result == .written)
        let again = try InitCommand.headless(request, planner: try self.planner("wt"))
        #expect(again.result == .unchanged)
        #expect(InitCommand.next(again, request: request).isEmpty)
        let json = InitCommand.json(first, request: request)
        #expect(json["location"] == "main")
        #expect(json["result"] == "written")
        #expect(json["resolved"]?["deviceType"] == .string(Self.proMax))
        #expect(json["replaces"] == nil)
    }

    @Test func dryRunAndNoValueFlagWriteNothing() throws {
        repository()
        let planner = try planner("wt")
        let dry = try InitCommand.headless(.init(device: "iPhone 18 Pro Max", dryRun: true), planner: planner)
        #expect(dry.result == .wouldWrite)
        let none = try InitCommand.headless(.init(), planner: planner)
        #expect(none.result == .unchanged)
        #expect(InitCommand.next(none, request: .init()).first?.contains("simflock init --device") == true)
        #expect(read("app/.simflock.json") == nil)
    }

    @Test func theHeaderNamesTheManifestThatApplies() throws {
        repository()
        #expect(try InitCommand.header(planner: planner("wt")).contains("Manifest: none, so claims here take each Mac's defaults."))
        scratch.write("app/.simflock.json", "{\"device\": \"iPhone 18 Pro Max\"}\n")
        let lines = try InitCommand.header(planner: planner("wt"))
        #expect(lines.contains("Manifest: \(scratch.path("app/.simflock.json"))"))
        #expect(lines.contains("  device: iPhone 18 Pro Max"))
        #expect(lines.contains("Project:  app (from the repository's folder name)"))
    }

    @Test func aNewNameWarnsAboutTheAccountSimulator() {
        #expect(InitCommand.nameWarning(from: "app", to: "app") == nil)
        #expect(InitCommand.nameWarning(from: "app", to: "jaja")?.contains("account simulator") == true)
    }
}
