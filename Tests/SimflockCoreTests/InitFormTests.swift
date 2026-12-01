import Foundation
@testable import SimflockCore
import SimflockTestSupport
import Testing

/// `init`'s form: rows, value cycling, the runtime list re-chosen when the device changes, cancel keys;
/// and the claim's `manifestDiffers`.
@Suite struct InitFormTests {
    let scratch = ScratchFolder()
    var git: HandMadeGit { HandMadeGit(scratch: scratch) }

    func planner(_ relative: String = "wt", older: Bool = true) throws -> InitPlanner {
        let checkout = try Checkout.find(from: URL(filePath: scratch.path(relative), directoryHint: .isDirectory))
        return try InitPlanner(checkout: checkout, catalog: InitPlannerTests.catalog(older: older), config: Config())
    }

    func repository() {
        git.clone("app")
        git.worktree("wt", common: "app/.git", name: "wt")
    }

    func form(_ values: InitValues = InitValues(), location: InitLocation = .main) throws -> InitForm {
        let planner = try planner()
        return InitForm(planner: planner, values: values, location: location)
    }

    func choose(_ name: String, in form: inout InitForm) {
        for _ in 0...form.devices.count where form.label(.device) != name { _ = form.handle(.right) }
    }

    @Test func rowsInALinkedWorktreeIncludeTheLocation() throws {
        repository()
        #expect(try form().rows == [.device, .runtime, .defaultSet, .location])
        #expect(try InitForm(planner: planner("app"), values: InitValues(), location: .here).rows == [.device, .runtime, .defaultSet])
    }

    @Test func everythingStartsNotSetWithoutAManifest() throws {
        repository()
        let form = try form()
        #expect(form.values == InitValues())
        #expect(form.label(.device) == "not set: this Mac's default, now iPhone 18 Pro")
        #expect(form.label(.runtime) == "not set: the newest that runs it, now iOS 27.2")
        #expect(form.label(.defaultSet) == "not set: base")
        #expect(form.location == .main)
    }

    @Test func theFormStartsOnTheManifestsValuesAndKeepsTheirText() throws {
        repository()
        let values = InitValues(name: "jaja", device: InitPlannerTests.proMax, runtime: "iOS-27-2", defaultSet: .widgets)
        let form = try form(values)
        #expect(form.label(.device) == "iPhone 18 Pro Max")
        #expect(form.label(.runtime) == "iOS 27.2")
        #expect(form.label(.defaultSet) == "widgets")
        #expect(form.values == values, "an unchanged choice keeps the identifier as written")
    }

    @Test func upAndDownStopAtTheEnds() throws {
        repository()
        var form = try form()
        #expect(form.handle(.up) == .pending)
        #expect(form.cursor == 0)
        for _ in 0..<10 { _ = form.handle(.down) }
        #expect(form.rows[form.cursor] == .location)
    }

    @Test func leftAndRightCycleAndWrap() throws {
        repository()
        var form = try form()
        _ = form.handle(.left)
        #expect(form.deviceIndex == form.devices.count, "left from not set wraps to the last device")
        _ = form.handle(.right)
        #expect(form.deviceIndex == 0)
        _ = form.handle(.right)
        #expect(form.values.device == form.devices[0].name, "a new choice is written as the display name")
        _ = form.handle(.down)
        _ = form.handle(.down)
        _ = form.handle(.right)
        #expect(form.values.defaultSet == .base)
        _ = form.handle(.down)
        _ = form.handle(.right)
        #expect(form.location == .here)
        _ = form.handle(.right)
        #expect(form.location == .main)
    }

    @Test func changingTheDeviceListsItsRuntimesAgain() throws {
        repository()
        var form = try form()
        choose("iPhone 18 Pro Max", in: &form)
        #expect(form.runtimes.map(\.value) == ["27.2", "26.0"])
        _ = form.handle(.down)
        _ = form.handle(.left)
        #expect(form.values.runtime == "26.0")
        _ = form.handle(.up)
        choose("iPhone 18 Pro", in: &form)
        #expect(form.runtimes.map(\.value) == ["27.2"], "26.0 does not run the iPhone 18 Pro")
        #expect(form.runtimeIndex == 0, "a runtime the new device does not run falls back to not set")
        #expect(form.values.runtime == nil)
    }

    @Test func aRuntimeTheNewDeviceRunsIsKept() throws {
        repository()
        var form = try form(InitValues(device: "iPhone 18 Pro", runtime: "27.2"))
        choose("iPhone 18 Pro Max", in: &form)
        #expect(form.values.runtime == "27.2")
    }

    @Test(arguments: [TerminalKey.cancel])
    func cancelKeysCancelAndReturnConfirms(_ key: TerminalKey) throws {
        repository()
        var form = try form()
        #expect(form.handle(.toggle) == .pending)
        #expect(form.handle(.other) == .pending)
        #expect(form.handle(key) == .cancelled)
        #expect(form.handle(.confirm) == .confirmed)
        #expect(TerminalKeys.parse([0x03]) == [.cancel])
        #expect(TerminalKeys.parse([0x1B]) == [.cancel])
        #expect(TerminalKeys.parse([UInt8(ascii: "q")]) == [.cancel])
        #expect(TerminalKeys.parse([0x1B, UInt8(ascii: "["), UInt8(ascii: "C")]) == [.right])
    }

    @Test func linesMarkTheCursorAndNameTheFile() throws {
        repository()
        let lines = try form().lines()
        #expect(lines.contains { $0.hasPrefix("> Device") })
        #expect(lines.contains { $0.hasPrefix("  Runtime") })
        #expect(lines.last == "  Writes \(scratch.path("app/.simflock.json"))")
    }

    func resolved(_ arguments: RequestArguments, manifest: Manifest?) throws -> (RequestResolver, ResolvedRequest) {
        let checkout = try Checkout.find(from: URL(filePath: scratch.path("app"), directoryHint: .isDirectory))
        let resolver = RequestResolver(catalog: try InitPlannerTests.catalog(older: true), config: Config())
        return (resolver, try resolver.resolve(arguments, checkout: checkout, manifest: manifest))
    }

    @Test func manifestDiffersOnlyOnARealDifference() throws {
        git.clone("app")
        let file = URL(filePath: scratch.path("app/.simflock.json"))
        let manifest = Manifest(device: "iPhone 18 Pro Max", runtime: "27.2", file: file)

        let same = RequestArguments(device: InitPlannerTests.proMax, runtime: "iOS-27-2")
        let (resolver, sameResolved) = try resolved(same, manifest: manifest)
        #expect(resolver.manifestDiffers(sameResolved, arguments: same) == nil, "another spelling of the same kind")

        let plain = RequestArguments()
        let (_, plainResolved) = try resolved(plain, manifest: manifest)
        #expect(resolver.manifestDiffers(plainResolved, arguments: plain) == nil)

        let older = RequestArguments(runtime: "26.0")
        let (_, olderResolved) = try resolved(older, manifest: manifest)
        #expect(resolver.manifestDiffers(olderResolved, arguments: older) == .object([
            ("file", .string(file.path(percentEncoded: false))),
            ("runtime", .object([("manifest", .string(InitPlannerTests.ios272)), ("flag", .string(InitPlannerTests.ios26))])),
        ]))

        let other = RequestArguments(device: "iPhone 18 Pro")
        let (_, otherResolved) = try resolved(other, manifest: manifest)
        #expect(resolver.manifestDiffers(otherResolved, arguments: other)?["device"]?["flag"]
            == "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro")

        let (_, noManifest) = try resolved(other, manifest: nil)
        #expect(resolver.manifestDiffers(noManifest, arguments: other) == nil)
        let deviceOnly = Manifest(runtime: "27.2", file: file)
        let (_, deviceOnlyResolved) = try resolved(other, manifest: deviceOnly)
        #expect(resolver.manifestDiffers(deviceOnlyResolved, arguments: other) == nil, "the manifest names no device")
    }

    @Test func aStaleManifestValueIsReportedAsWritten() throws {
        git.clone("app")
        let file = URL(filePath: scratch.path("app/.simflock.json"))
        let manifest = Manifest(device: "iPhone 18 Pro Max", runtime: "25.0", file: file)
        let arguments = RequestArguments(runtime: "27.2")
        let (resolver, resolved) = try resolved(arguments, manifest: manifest)
        #expect(resolver.manifestDiffers(resolved, arguments: arguments)?["runtime"]?["manifest"] == "25.0")
    }
}
