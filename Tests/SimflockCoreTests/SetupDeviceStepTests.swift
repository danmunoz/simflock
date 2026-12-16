import Foundation
@testable import SimflockCore
import SimflockTestSupport
import Testing

/// Step 2 of `setup` in a terminal: the default device as a single choice.
@Suite struct SetupDeviceStepTests {
    static func phone(_ name: String) -> DeviceType {
        DeviceType(identifier: "id." + name.replacingOccurrences(of: " ", with: "-"), name: name, productFamily: "iPhone", modelIdentifier: "x")
    }

    static let pro = phone("iPhone 18 Pro")
    static let max = phone("iPhone 18 Pro Max")
    static let air = phone("iPhone Air")
    static let choices = [pro, max, air]
    static let ipad = DeviceType(identifier: "id.iPad", name: "iPad Pro", productFamily: "iPad", modelIdentifier: "y")

    static func step(
        saved: SavedDevice = .none, savedType: DeviceType? = nil, requested: DeviceType? = nil, choices: [DeviceType] = choices
    ) -> SetupDeviceStep {
        SetupDeviceStep(choices: choices, saved: saved, savedType: savedType, requested: requested)
    }

    static func text(_ step: SetupDeviceStep, rows: Int = 20) -> [String] {
        step.lines(configPath: "/Users/me/.config/simflock/config.json", home: "/Users/me", width: 78, rows: rows)
    }

    @Test func withNothingSavedTheAutomaticDeviceIsFirstAndPreselectedAndDontSaveOneIsOffered() {
        let step = Self.step()
        #expect(step.device == Self.pro)
        #expect(Self.text(step) == [
            " > (•) iPhone 18 Pro   newest iPhone (recommended)",
            "   ( ) iPhone 18 Pro Max",
            "   ( ) iPhone Air",
            "   ( ) Don't save one  always use the newest iPhone",
            "",
            "   Saved as defaultDevice in ~/.config/simflock/config.json",
        ])
        #expect(step.recap() == "✓ Default device   iPhone 18 Pro")
    }

    @Test func aSavedDeviceIsPreselectedWithSavedNowAndDontSaveOneIsAbsent() {
        let step = Self.step(saved: .text("iPhone Air"), savedType: Self.air)
        #expect(step.device == Self.air)
        let lines = Self.text(step)
        #expect(lines.contains("   ( ) iPhone 18 Pro  newest iPhone (recommended)"))
        #expect(lines.contains(" > (•) iPhone Air     saved now"))
        #expect(!lines.contains { $0.contains("Don't save one") })
        #expect(step.warning == nil)
    }

    @Test func aSavedDeviceThatIsTheAutomaticOneSaysBoth() {
        let step = Self.step(saved: .text("iPhone 18 Pro"), savedType: Self.pro)
        #expect(Self.text(step)[0] == " > (•) iPhone 18 Pro  newest iPhone (recommended) · saved now")
    }

    @Test func aSavedDeviceOutsideTheIPhoneListJoinsIt() {
        let step = Self.step(saved: .text("iPad Pro"), savedType: Self.ipad)
        #expect(step.device == Self.ipad)
        #expect(step.devices == [Self.pro, Self.ipad, Self.max, Self.air])
    }

    @Test func anUnknownSavedTextWarnsAndPreselectsTheAutomaticDevice() {
        let step = Self.step(saved: .text("iPhone 99"), savedType: nil)
        #expect(step.device == Self.pro)
        #expect(Self.text(step)[0] == "   ! config.json saves \"iPhone 99\", which is not an installed device type")
        #expect(Self.text(step)[1] == "")
        #expect(!Self.text(step).contains { $0.contains("Don't save one") }, "a saved device is never removed")
        let other = Self.step(saved: .other("5"))
        #expect(other.warning == "config.json saves defaultDevice as 5, which is not a device name")
    }

    @Test func theRequestedDeviceIsPreselectedOverTheSavedOne() {
        let step = Self.step(saved: .text("iPhone Air"), savedType: Self.air, requested: Self.max)
        #expect(step.device == Self.max)
        #expect(Self.text(step).contains("   ( ) iPhone Air     saved now"))
    }

    @Test func typingFiltersAndEscapeClearsThenGoesBack() {
        var step = Self.step(saved: .text("iPhone Air"), savedType: Self.air)
        for character in "max" { #expect(step.handle(.character(character)) == .pending) }
        #expect(step.device == Self.max)
        #expect(Self.text(step).first == " Filter: max▏")
        #expect(step.handle(.backspace) == .pending)
        #expect(step.handle(.escape) == .pending)
        #expect(step.handle(.escape) == .back)
        #expect(step.handle(.enter) == .confirmed)
        #expect(step.handle(.interrupt) == .cancelled)
    }

    @Test func dontSaveOneMeansNoDeviceAndTheRecapSaysSo() {
        var step = Self.step()
        for _ in 0..<5 { _ = step.handle(.down) }
        #expect(step.device == nil)
        #expect(step.recap() == "– Default device   not saved (the newest iPhone is used)")
        #expect(Self.text(step).last == "   Leaves defaultDevice out of ~/.config/simflock/config.json")
        for character in "zzz" { _ = step.handle(.character(character)) }
        #expect(Self.text(step).contains("       No device matches \"zzz\""))
        #expect(Self.text(step).contains { $0.contains("Don't save one") }, "pinned, it always matches")
    }

    @Test func aShortTerminalDropsTheSavedLine() {
        let lines = Self.text(Self.step(), rows: 4)
        #expect(lines.count <= 4)
        #expect(!lines.contains { $0.contains("Saved as") })
    }

    @Test func theSavedDeviceIsReadFromTheConfigFile() throws {
        let home = try SetupPlannerTests.Home()
        let planner = try home.planner()
        #expect(try planner.savedDefaultDevice() == .none)
        try home.write("{\"defaultDevice\": \"iPhone 18 Pro\"}", ".config/simflock/config.json")
        #expect(try planner.savedDefaultDevice() == .text("iPhone 18 Pro"))
        #expect(planner.deviceType(named: "iPhone 18 Pro")?.name == "iPhone 18 Pro")
        #expect(planner.deviceType(named: "iPhone 99") == nil)
        try home.write("{\"defaultDevice\": 5}", ".config/simflock/config.json")
        #expect(try planner.savedDefaultDevice() == .other("5"))
    }
}
