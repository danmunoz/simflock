import Foundation
import SimflockCore
import Testing

/// The checklist's key handling: move, toggle, change the device, confirm, and Ctrl-C and
/// Escape cancel.
@Suite struct SetupChecklistTests {
    static let phone18 = DeviceType(identifier: "p18", name: "iPhone 18 Pro", productFamily: "iPhone", modelIdentifier: "iPhone19,2")
    static let phone17 = DeviceType(identifier: "p17", name: "iPhone 17", productFamily: "iPhone", modelIdentifier: "iPhone18,3")

    static func checklist(skillUnavailable: Bool = false) -> SetupChecklist {
        var states: [SetupItemID: SetupState] = [.config: .notSetUp]
        for harness in Harness.allCases {
            states[SetupItemID(.skill, harness)] = skillUnavailable ? .unavailable("no folder") : .notSetUp
            states[SetupItemID(.hooks, harness)] = .setUp
            states[SetupItemID(.sandbox, harness)] = .different("x")
        }
        return SetupChecklist(
            agents: [AgentFound(harness: .claude, sandboxOn: true), AgentFound(harness: .codex, sandboxOn: nil)],
            devices: [phone18, phone17], device: phone18, states: states, paths: [:]
        )
    }

    @Test func onlyTheConfigFileStartsSelected() {
        #expect(Self.checklist().selected == [.config])
    }

    @Test func movingSkipsAgentHeadersAndStopsAtTheEnds() {
        var list = Self.checklist()
        #expect(list.handle(.up) == .pending)
        #expect(list.cursor == 0)
        _ = list.handle(.down)
        #expect(list.rows[list.cursor] == .item(SetupItemID(.skill, .claude)))
        for _ in 0..<3 { _ = list.handle(.down) }
        #expect(list.rows[list.cursor] == .item(SetupItemID(.skill, .codex)), "the Codex header is skipped")
        for _ in 0..<10 { _ = list.handle(.down) }
        #expect(list.rows[list.cursor] == .item(SetupItemID(.sandbox, .codex)))
    }

    @Test func unavailableItemsAreSkippedAndCannotBeToggled() {
        var list = Self.checklist(skillUnavailable: true)
        _ = list.handle(.down)
        #expect(list.rows[list.cursor] == .item(SetupItemID(.hooks, .claude)))
        _ = list.handle(.toggle)
        #expect(list.selected == [.config, SetupItemID(.hooks, .claude)])
        #expect(list.lines().contains { $0.contains("[-] Skill") })
    }

    @Test func spaceTogglesTheItemUnderTheCursor() {
        var list = Self.checklist()
        _ = list.handle(.toggle)
        #expect(list.selected.isEmpty)
        _ = list.handle(.toggle)
        _ = list.handle(.down)
        _ = list.handle(.toggle)
        #expect(list.selected == [.config, SetupItemID(.skill, .claude)])
        #expect(list.lines().contains { $0.hasPrefix("> [x] Skill") })
    }

    @Test func leftAndRightChangeTheDeviceOnlyOnTheConfigRow() {
        var list = Self.checklist()
        _ = list.handle(.right)
        #expect(list.device == Self.phone17)
        _ = list.handle(.right)
        #expect(list.device == Self.phone18)
        _ = list.handle(.left)
        #expect(list.device == Self.phone17)
        _ = list.handle(.down)
        _ = list.handle(.left)
        #expect(list.device == Self.phone17)
    }

    @Test func returnConfirmsAndCtrlCEscapeAndQCancel() {
        var list = Self.checklist()
        #expect(list.handle(.confirm) == .confirmed)
        for bytes: [UInt8] in [[0x03], [0x1B], [UInt8(ascii: "q")]] {
            #expect(SetupChecklist.keys(bytes) == [.cancel])
        }
        #expect(SetupChecklist.keys([0x0D]) == [.confirm])
        #expect(list.handle(.cancel) == .cancelled)
    }

    @Test func arrowSequencesAreReadAsOneKeyEach() {
        let bytes: [UInt8] = [0x1B, 0x5B, 0x41, 0x1B, 0x5B, 0x42, 0x1B, 0x4F, 0x43, 0x1B, 0x5B, 0x44, 0x20, 0x6A, 0x6B, 0x78]
        #expect(SetupChecklist.keys(bytes) == [.up, .down, .right, .left, .toggle, .down, .up, .other])
    }

    @Test func eachAgentShowsWhetherItsSandboxIsOn() {
        let lines = Self.checklist().lines()
        #expect(lines.contains("  Claude Code (sandbox on)"))
        #expect(lines.contains("  Codex (sandbox unknown)"))
    }
}
