import Foundation
@testable import SimflockCore
import SimflockTestSupport
import Testing

/// `init`'s form: rows, value cycling, the runtime list re-chosen when the device changes, the Name row,
/// the lists, the screen text; and the claim's `manifestDiffers`.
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

    func type(_ text: String, into form: inout InitForm) {
        for character in text { _ = form.handle(.character(character)) }
    }

    @Test func rowsInALinkedWorktreeIncludeTheLocationAfterTheName() throws {
        repository()
        #expect(try form().rows == [.device, .runtime, .defaultSet, .name, .location])
        #expect(try InitForm(planner: planner("app"), values: InitValues(), location: .here).rows == [.device, .runtime, .defaultSet, .name])
    }

    @Test func everythingStartsAutomaticWithoutAManifest() throws {
        repository()
        let form = try form()
        #expect(form.values == InitValues(name: "app"))
        #expect(form.label(.device) == "Automatic (iPhone 18 Pro on this Mac)")
        #expect(form.label(.runtime) == "Automatic (newest that runs it, now iOS 27.2)")
        #expect(form.label(.defaultSet) == "Automatic (base)")
        #expect(form.location == .main)
        #expect(form.placeholder == "app (from the repository's folder name)")
    }

    @Test func theFormStartsOnTheManifestsValuesAndKeepsTheirText() throws {
        repository()
        let values = InitValues(name: "jaja", device: InitPlannerTests.proMax, runtime: "iOS-27-2", defaultSet: .widgets)
        let form = try form(values)
        #expect(form.label(.device) == "iPhone 18 Pro Max")
        #expect(form.label(.runtime) == "iOS 27.2")
        #expect(form.label(.defaultSet) == "widgets")
        #expect(form.name == "jaja")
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
        #expect(form.deviceIndex == form.devices.count, "left from automatic wraps to the last device")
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
        #expect(form.name.isEmpty, "left and right do nothing on the Name row")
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
        #expect(form.runtimeIndex == 0, "a runtime the new device does not run falls back to automatic")
        #expect(form.values.runtime == nil)
    }

    @Test func aRuntimeTheNewDeviceRunsIsKept() throws {
        repository()
        var form = try form(InitValues(device: "iPhone 18 Pro", runtime: "27.2"))
        choose("iPhone 18 Pro Max", in: &form)
        #expect(form.values.runtime == "27.2")
    }

    @Test func escapeAndCtrlCCancelAndReturnConfirms() throws {
        repository()
        var form = try form()
        #expect(form.handle(.other) == .pending)
        #expect(form.handle(.character("q")) == .pending, "q does not cancel here")
        #expect(form.handle(.escape) == .cancelled)
        #expect(form.handle(.interrupt) == .cancelled)
        #expect(form.handle(.enter) == .confirmed)
    }

    @Test func kjhlMoveAndChangeOutsideTheNameRow() throws {
        repository()
        var form = try form()
        _ = form.handle(.character("j"))
        #expect(form.cursor == 1)
        _ = form.handle(.character("k"))
        #expect(form.cursor == 0)
        _ = form.handle(.character("l"))
        #expect(form.deviceIndex == 1)
        _ = form.handle(.character("h"))
        #expect(form.deviceIndex == 0)
    }

    // MARK: Name

    func onName() throws -> InitForm {
        repository()
        var form = try form()
        for _ in 0..<3 { _ = form.handle(.down) }
        #expect(form.rows[form.cursor] == .name)
        return form
    }

    @Test func theNameRowTypesBacksUpAndTreatsLettersAsText() throws {
        var form = try onName()
        type("quahjkl x", into: &form)
        #expect(form.name == "quahjkl x")
        #expect(form.cursor == 3, "j and k did not move")
        #expect(form.values.name == "quahjkl x")
        _ = form.handle(.backspace)
        #expect(form.name == "quahjkl ")
        #expect(form.effectiveName == "quahjkl", "trailing blanks do not count")
        for _ in 0..<20 { _ = form.handle(.backspace) }
        #expect(form.name.isEmpty)
        #expect(form.handle(.character("q")) == .pending, "q is a character, not cancel")
    }

    @Test func anEmptyNameMeansTheDerivedOne() throws {
        var form = try onName()
        #expect(form.values.name == "app")
        type("x", into: &form)
        _ = form.handle(.backspace)
        #expect(form.values.name == "app")
    }

    @Test func spaceOnOtherRowsDoesNotTypeIntoTheName() throws {
        repository()
        var form = try form()
        _ = form.handle(.down)
        _ = form.handle(.down)
        _ = form.handle(.character(" "))
        #expect(form.name.isEmpty)
        #expect(form.list == nil)
    }

    // MARK: Lists

    @Test func spaceOnDeviceOpensTheListAndReturnPicks() throws {
        repository()
        var form = try form()
        _ = form.handle(.character(" "))
        let list = try #require(form.list)
        #expect(list.entries.first?.title == "Automatic (iPhone 18 Pro on this Mac)")
        #expect(list.current?.id == 0, "the current value is preselected")
        #expect(list.entries.count == form.devices.count + 1)
        type("max", into: &form)
        #expect(form.list?.current?.title == "iPhone 18 Pro Max")
        #expect(form.handle(.enter) == .pending, "Return picks and goes back to the form")
        #expect(form.list == nil)
        #expect(form.label(.device) == "iPhone 18 Pro Max")
        #expect(form.runtimes.map(\.value) == ["27.2", "26.0"])
    }

    @Test func escInTheListGoesBackUnchangedAndCtrlCCancels() throws {
        repository()
        var form = try form(InitValues(device: "iPhone 18 Pro Max"))
        _ = form.handle(.character(" "))
        #expect(form.list?.current?.title == "iPhone 18 Pro Max", "the current device is preselected")
        _ = form.handle(.down)
        #expect(form.handle(.escape) == .pending)
        #expect(form.list == nil)
        #expect(form.label(.device) == "iPhone 18 Pro Max")
        _ = form.handle(.character(" "))
        #expect(form.handle(.interrupt) == .cancelled)
    }

    @Test func theRuntimeListPicksAnOlderRuntimeOrAutomatic() throws {
        repository()
        var form = try form(InitValues(device: InitPlannerTests.proMax))
        _ = form.handle(.down)
        _ = form.handle(.character(" "))
        #expect(form.list?.entries.map(\.title) == ["Automatic (newest that runs it, now iOS 27.2)", "iOS 27.2", "iOS 26.0"])
        _ = form.handle(.down)
        _ = form.handle(.down)
        _ = form.handle(.enter)
        #expect(form.values.runtime == "26.0")
        _ = form.handle(.character(" "))
        #expect(form.list?.current?.title == "iOS 26.0")
        _ = form.handle(.up)
        _ = form.handle(.up)
        _ = form.handle(.enter)
        #expect(form.values.runtime == nil)
    }

    @Test func spaceOnTheDefaultSetOpensNoList() throws {
        repository()
        var form = try form()
        _ = form.handle(.down)
        _ = form.handle(.down)
        _ = form.handle(.character(" "))
        #expect(form.list == nil)
        #expect(form.setIndex == 0)
    }

    // MARK: Text

    static let home = "/Users/me"

    func screen(_ form: InitForm, columns: Int = 78, rows: Int = 24) -> [String] {
        form.screen(size: TerminalSize(columns: columns, rows: rows), home: scratch.path(""))
    }

    @Test func theScreenAtWidth78() throws {
        repository()
        let lines = screen(try form())
        #expect(lines == [
            " simflock init" + String(repeating: " ", count: 61) + "app",
            " What a plain `simflock claim` gets in this project.",
            String(repeating: "─", count: 78),
            "",
            " > Device        ◂ Automatic (iPhone 18 Pro on this Mac) ▸",
            "   Runtime       ◂ Automatic (newest that runs it, now iOS 27.2) ▸",
            "   Default set   ◂ Automatic (base) ▸",
            "   Name          app (from the repository's folder name)",
            "   Location      ◂ main worktree (every worktree reads it) ▸",
            "",
            "   Writes ~/app/.simflock.json",
            "",
            String(repeating: "─", count: 78),
            " ↑/↓ row · ←/→ change · Space list all · Return review · Esc cancel",
        ])
    }

    @Test func theNameRowShowsTheCaretAndItsOwnHints() throws {
        var form = try onName()
        #expect(screen(form).contains(" > Name          ▏app (from the repository's folder name)"))
        type("my app", into: &form)
        #expect(screen(form).contains(" > Name          my app▏"))
        #expect(screen(form).last == " ↑/↓ row · type to edit · Return review · Esc cancel")
        #expect(screen(form)[0].hasSuffix("my app"), "the header names the project as typed")
    }

    @Test func theListScreenNamesTheRowAndDropsTheCounterAndKeepsTheFilter() throws {
        repository()
        var form = try form()
        _ = form.handle(.character(" "))
        type("pro max", into: &form)
        let lines = screen(form)
        #expect(lines[0].hasSuffix("Device"))
        #expect(lines.contains(" Filter: pro max▏"))
        #expect(lines.contains(" > (•) iPhone 18 Pro Max"))
        #expect(lines.last == " ↑/↓ move · type to filter · Return pick · Esc back")
        #expect(!lines.joined().contains(" of "))
    }

    @Test func noLineIsWiderThanAFortyColumnTerminal() throws {
        repository()
        var form = try form()
        for line in screen(form, columns: 40) { #expect(TerminalText.visibleWidth(line) <= 40, "\(line)") }
        _ = form.handle(.character(" "))
        for line in screen(form, columns: 40) { #expect(TerminalText.visibleWidth(line) <= 40, "\(line)") }
    }

    @Test func aShortTerminalDropsTheBlankLineAndTheWritesLineBeforeARow() throws {
        repository()
        let form = try form()
        let tall = form.contentLines(home: Self.home, width: 78, rows: 7)
        #expect(tall.count == 7 && tall[5] == "" && tall[6].contains("Writes"))
        let short = form.contentLines(home: Self.home, width: 78, rows: 6)
        #expect(short.count == 6 && short[5].contains("Writes"))
        let shorter = form.contentLines(home: Self.home, width: 78, rows: 5)
        #expect(shorter.count == 5 && !shorter.joined().contains("Writes"))
    }

    @Test func theRecapNamesEachChoice() throws {
        repository()
        var form = try form()
        #expect(form.recap() == "✓ .simflock.json: device automatic, runtime automatic, default set automatic, in the main worktree")
        choose("iPhone 18 Pro Max", in: &form)
        _ = form.handle(.down)
        _ = form.handle(.right)
        _ = form.handle(.down)
        _ = form.handle(.right)
        _ = form.handle(.down)
        type("jaja", into: &form)
        #expect(form.recap() == "✓ .simflock.json: device iPhone 18 Pro Max, runtime iOS 27.2, default set base, name jaja, in the main worktree")
        #expect(try InitForm(planner: planner("app"), values: InitValues(), location: .here).recap().hasSuffix("default set automatic"))
    }

    @Test func theChangesAndTheSummaryUseTildePaths() throws {
        repository()
        let planner = try planner("app")
        let plan = try planner.plan(InitValues(device: "iPhone 18 Pro Max"), at: .here)
        let home = scratch.path("")
        #expect(InitCommand.changes(plan, home: home)[0] == "New file ~/app/.simflock.json:")
        #expect(InitCommand.summary(plan, home: home).contains("- Show the owner ~/app/.simflock.json, then"))
        #expect(InitCommand.summary(plan).contains(scratch.path("app/.simflock.json")), "no home, no tilde")
    }

    @Test func theContextLinesUseTildePaths() throws {
        repository()
        let planner = try planner()
        let lines = InitCommand.context(planner: planner, home: scratch.path(""))
        #expect(lines.count == 2)
        #expect(lines[1] == "Manifest: none yet")
        #expect(lines[0].hasPrefix("Checkout: ~/"), "\(lines[0])")
        scratch.write("app/.simflock.json", "{\"device\": \"iPhone 18 Pro\"}\n")
        #expect(try InitCommand.context(planner: self.planner(), home: scratch.path(""))[1].hasPrefix("Manifest: ~/app/.simflock.json"))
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
