import Foundation
@testable import SimflockCore
import Testing

/// Tier 1: `uninstall` in a terminal as text at width 78 with colour off, from reports built field by field.
@Suite struct UninstallTextTests {
    static let home = "/Users/tester"


    static func text(_ report: UninstallReport, width: Int = 78, style: TerminalStyle = .plain) -> String {
        report.text(home: home, width: width, style: style)
    }

    static func simulator(_ group: UninstallSimulator.Group, _ udid: String?, _ name: String, state: String = "Shutdown", result: String = "would_delete", message: String? = nil) -> UninstallSimulator {
        UninstallSimulator(
            group: group, udid: udid, name: name, set: "base", project: group == .pool ? nil : "app", state: state, result: result,
            message: message, up: false
        )
    }

    static func file(_ item: String, _ harness: Harness?, _ path: String, result: String = "would_remove", lines: [String] = [], kept: [String] = [], found: String? = nil, message: String? = nil) -> UninstallItem {
        UninstallItem(item: item, harness: harness, path: URL(filePath: path), result: result, found: found, kept: kept, message: message, lines: lines)
    }

    /// Everything `uninstall` can list: a claim, simulators of the three groups, files and what is kept.
    static func populated(_ result: UninstallReport.Result) -> UninstallReport {
        let done = result == .done
        let rows = done ? ("released", "deleted", "dropped", "removed") : ("would_release", "would_delete", "would_drop", "would_remove")
        return UninstallReport(
            result: result,
            claims: [.init(claimID: "c-00000001", udid: "UDID-1", set: "base", checkout: "/Users/tester/Repos/app", identity: "s1/main", leaseMinutes: 112, result: rows.0)],
            simulators: [
                simulator(.dedicated, "UDID-2", "simflock app account", result: rows.1),
                simulator(.pool, "UDID-3", "simflock base 1", state: "Booted", result: rows.1),
                simulator(.pool, nil, "simflock base 2", state: "reserved", result: rows.2),
                simulator(.stray, "UDID-4", "simflock other account", result: rows.1),
            ],
            files: [
                file("skill", .claude, "/Users/tester/.claude/skills/simflock", result: rows.3, lines: ["remove the link /Users/tester/.claude/skills/simflock (a link to /opt/simflock/skills/simflock)"]),
                file("hooks", .claude, "/Users/tester/.claude/settings.json", result: rows.3, lines: [#"remove from hooks.PreToolUse: {"type":"command","command":"simflock hook"}"#]),
                file("config", nil, "/Users/tester/.config/simflock/config.json", result: rows.3, lines: ["delete /Users/tester/.config/simflock/config.json"]),
                file("config_folder", nil, "/Users/tester/.config/simflock", result: "left", kept: ["notes.txt"], found: "1 other file", message: "Other files are in it."),
                file("state_folder", nil, "/Users/tester/.local/state/a/very/long/folder/name/that/will/not/fit/on/one/line/with/its/label/simflock", result: rows.3),
                file("sandbox", .codex, "/Users/tester/.codex/rules/default.rules", result: "unchanged"),
            ],
            manifests: ["/Users/tester/Repos/app/.simflock.json"],
            projectSettings: [.init(path: "/Users/tester/Repos/app/.claude/settings.json", entries: [#"sandbox.excludedCommands: "simflock *""#])]
        )
    }

    @Test func aDryRunListsEverySectionWithCountsAndItsParagraphsUnderTheirHeadings() {
        #expect(Self.text(Self.populated(.wouldDelete)) == """
         simflock uninstall                                               would delete
        ──────────────────────────────────────────────────────────────────────────────

         Claims released first (1)
           --force: this ends those agents' work.
           - c-00000001: base in ~/Repos/app, 112 min left

         Dedicated simulators (1)
           Dedicated simulators may hold a signed-in Apple Account; deleting one loses
           the sign-in.
           - simflock app account (UDID-2, Shutdown)

         Pool simulators (2)
           - simflock base 1 (UDID-3, Booted)
           - simflock base 2 (a reserved name, no simulator yet)

         Named like simflock's, not recorded (1)
           Named like simflock's, not recorded: simflock has no record of creating
           these. One may be a project's signed-in simulator whose record was lost
           (for example, the state folder was removed); deleting it loses the sign-in.
           To keep one, rename it, or record it with `simflock doctor --adopt
           "<name>"` and leave simflock installed.
           - simflock other account (UDID-4, Shutdown)

         Files (5)
           An agent settings file is copied to <file>.bak first.
           - Claude Code skill link, ~/.claude/skills/simflock: remove
               remove the link ~/.claude/skills/simflock (a link to /opt/simflock/skills/simflock)
           - Claude Code hooks, ~/.claude/settings.json: remove
               remove from hooks.PreToolUse: {"type":"command","command":"simflock hook"}
           - config file, ~/.config/simflock/config.json: remove
               delete ~/.config/simflock/config.json
           - config folder: kept (1 other file). Other files are in it.
               ~/.config/simflock
               kept: notes.txt
           - state folder: remove
               ~/.local/state/a/very/long/folder/name/that/will/not/fit/on/one/line/with/its/label/simflock

         Kept
           Manifests kept:
           - ~/Repos/app/.simflock.json
           The .simflock.json manifests in the checkouts simflock recorded (state.json
           and the event log) and their main worktrees are kept: they belong to the
           projects. A checkout simflock never recorded is not listed.
           Project agent settings with simflock entries, not edited:
           - ~/Repos/app/.claude/settings.json
               sandbox.excludedCommands: "simflock *"
           simflock never edits a project's agent settings: remove its entries from
           these files by hand.

        """)
    }

    @Test func afterTheRunTheSameSectionsSayWhatHappenedAndNextIsNumbered() {
        #expect(Self.text(Self.populated(.done)) == """
         simflock uninstall                                                       done
        ──────────────────────────────────────────────────────────────────────────────

         Claims released (1)
           - c-00000001: base in ~/Repos/app

         Dedicated simulators (1)
           Dedicated simulators may hold a signed-in Apple Account; deleting one loses
           the sign-in.
           - simflock app account (UDID-2, Shutdown): deleted

         Pool simulators (2)
           - simflock base 1 (UDID-3, Booted): deleted
           - simflock base 2 (a reserved name, no simulator yet): dropped

         Named like simflock's, not recorded (1)
           Named like simflock's, not recorded: simflock has no record of creating
           these. One may be a project's signed-in simulator whose record was lost
           (for example, the state folder was removed); deleting it loses the sign-in.
           To keep one, rename it, or record it with `simflock doctor --adopt
           "<name>"` and leave simflock installed.
           - simflock other account (UDID-4, Shutdown): deleted

         Files (5)
           An agent settings file is copied to <file>.bak first.
           - Claude Code skill link, ~/.claude/skills/simflock: removed
           - Claude Code hooks, ~/.claude/settings.json: removed
           - config file, ~/.config/simflock/config.json: removed
           - config folder: kept (1 other file). Other files are in it.
               ~/.config/simflock
               kept: notes.txt
           - state folder: removed
               ~/.local/state/a/very/long/folder/name/that/will/not/fit/on/one/line/with/its/label/simflock

         Kept
           Manifests kept:
           - ~/Repos/app/.simflock.json
           The .simflock.json manifests in the checkouts simflock recorded (state.json
           and the event log) and their main worktrees are kept: they belong to the
           projects. A checkout simflock never recorded is not listed.
           Project agent settings with simflock entries, not edited:
           - ~/Repos/app/.claude/settings.json
               sandbox.excludedCommands: "simflock *"
           simflock never edits a project's agent settings: remove its entries from
           these files by hand.

         Next
           1. Restart running agent sessions: they keep the skill, hooks and rules
              they started with.
           2. Remove simflock itself the way it was installed (brew uninstall
              simflock).

        """)
    }

    @Test func aFailedRunSaysIncompleteAndWhatToDoNext() {
        var report = Self.populated(.incomplete)
        report.simulators[1].result = "failed"
        report.simulators[1].message = "simctl delete failed."
        let text = Self.text(report)
        #expect(text.hasPrefix(" simflock uninstall") && text.split(separator: "\n").first?.hasSuffix("incomplete") == true)
        #expect(text.contains("   - simflock base 1 (UDID-3, Booted): failed. simctl delete failed."))
        #expect(text.contains(" Next\n   1. Fix what failed above, then run simflock uninstall again: it deletes\n      what is left.\n"))
    }

    @Test func nothingToDeleteSaysSoAndNamesNoManifest() {
        let report = UninstallReport(
            result: .wouldDelete, claims: [], simulators: [],
            files: [Self.file("config", nil, "/Users/tester/.config/simflock/config.json", result: "unchanged")]
        )
        #expect(Self.text(report) == """
         simflock uninstall                                               would delete
        ──────────────────────────────────────────────────────────────────────────────

         Nothing of simflock's to delete.

         Kept
           Manifests kept: none found.

        """)
    }

    /// The manifest paragraph prints only when manifests were found; the settings paragraph likewise.
    @Test func theManifestAndSettingsParagraphsPrintOnlyWhenThereIsSomethingToSay() {
        var report = Self.populated(.wouldDelete)
        #expect(Self.text(report).contains("The .simflock.json manifests in the checkouts"))
        #expect(Self.text(report).contains("simflock never edits a project's agent settings"))
        report.manifests = []
        report.projectSettings = []
        let text = Self.text(report)
        #expect(text.contains("   Manifests kept: none found.\n"))
        #expect(!text.contains("The .simflock.json manifests") && !text.contains("never edits"))
    }

    /// Every note the JSON carries is printed.
    @Test func everyNoteOfTheJSONIsInTheText() {
        let report = Self.populated(.wouldDelete)
        let flat = Self.text(report).split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
        for note in report.notes { #expect(flat.contains(note), "\(note)") }
        let done = Self.populated(.done)
        let doneFlat = Self.text(done).split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
        for step in done.next { #expect(doneFlat.contains(step), "\(step)") }
    }

    @Test func colourOnlyAddsEscapeCodes() {
        let report = Self.populated(.wouldDelete)
        let coloured = Self.text(report, style: .coloured)
        #expect(coloured.contains(" \u{1B}[1mFiles (5)\u{1B}[0m"))
        #expect(TerminalText.stripped(coloured) == Self.text(report))
        #expect(!Self.text(report).contains("\u{1B}"))
    }
}
