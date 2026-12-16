import Foundation

/// `doctor --human`: the verdict on the heading line, what is wrong, the facts as aligned lines, then
/// the setup per agent. Pure: the caller passes the home folder (written as `~`), the width to wrap
/// at and the style. The JSON is the other view of the same report.
extension DoctorReport {
    private static let factLabelWidth = 8
    private static let factGap = 4
    private static let setupLabelWidth = 14

    private func plural(_ count: Int, _ noun: String) -> String { "\(count) \(noun)\(count == 1 ? "" : "s")" }

    /// `✓ no problems · 1 warning`, or `✗ 2 problems · 1 warning` in red.
    func verdict(style: TerminalStyle) -> String {
        let warning = warnings.isEmpty ? "" : style.yellow(" · " + plural(warnings.count, "warning"))
        if problems.isEmpty { return style.green("✓ no problems") + warning }
        return style.red("✗ " + plural(problems.count, "problem")) + warning
    }

    public func text(home: String, width: Int, style: TerminalStyle = .plain) -> String {
        lines(home: home, width: width, style: style).joined(separator: "\n") + "\n"
    }

    public func lines(home: String, width: Int, style: TerminalStyle = .plain) -> [String] {
        var lines = ReportLayout.heading(title: "simflock doctor", verdict: verdict(style: style), columns: width, style: style)
        func section(_ title: String) { lines += ["", " " + style.bold(title)] }
        func message(_ text: String) -> String { ReportLayout.abbreviateAll(text, home: home) }

        if !problems.isEmpty {
            section("Problems")
            for problem in problems {
                lines += ReportLayout.bullet(style.red("!"), message(problem.message), width: width)
                if let fix = problem.fix ?? problem.error?.next {
                    lines.append("     Run: " + fix)
                }
            }
        }
        if !warnings.isEmpty {
            section("Warnings")
            for warning in warnings {
                lines += ReportLayout.bullet(style.yellow("!"), message(warning.message), width: width)
                if let command = warning.command { lines.append("     Run: " + command) }
            }
            // The entries by hand, for an agent whose sandbox has no rule and an owner who would rather not run `setup`.
            if warnings.contains(where: { $0.check == "sandbox" }), !sandboxText.isEmpty {
                lines.append("")
                lines += sandboxLines(width: width)
            }
        }
        if let fixed {
            section("Repaired")
            if fixed.isEmpty { lines.append("   Nothing to repair.") }
            for entry in fixed {
                let ok = ["deleted", "relinked", "adopted"].contains(entry.result)
                let text = message("\(entry.fix) \(entry.subject): \(entry.result)" + (entry.message.map { " (\($0))" } ?? ""))
                lines += ReportLayout.bullet(ok ? style.green("✓") : style.yellow("!"), text, width: width)
            }
        }

        section("This Mac")
        lines += macFacts(home: home, width: width, style: style)
        section("This project")
        lines += projectFacts(home: home, width: width, style: style)
        section("Setup")
        lines += setupLines(home: home, width: width, style: style)
        return lines
    }

    private func fact(_ label: String, _ value: String, width: Int, style: TerminalStyle) -> [String] {
        ReportLayout.labelled(label, value, labelWidth: Self.factLabelWidth, indent: 3, gap: Self.factGap, width: width)
    }

    private func macFacts(home: String, width: Int, style: TerminalStyle) -> [String] {
        func fact(_ label: String, _ value: String) -> [String] { self.fact(label, value, width: width, style: style) }
        var lines = fact("simflock", "\(host.version) (\(host.architecture), macOS \(host.macOS))")
        if let xcode {
            let source = xcode.fromEnvironment ? "DEVELOPER_DIR" : "xcode-select"
            let folder = style.dim(TerminalText.abbreviate(xcode.developerDirectory, home: home))
            lines += fact("Xcode", "\(xcode.version ?? "version unknown")  \(folder) (\(source))")
        } else {
            lines += fact("Xcode", "not found")
        }
        if let simslimPath {
            lines += fact("SimSlim", "\(simslimVersion ?? "version unknown")  " + style.dim(TerminalText.abbreviate(simslimPath, home: home)))
        } else {
            lines += fact("SimSlim", "not found")
        }
        if let runtimes {
            // Two runtimes can share a version (`iOS-27-2` and `iOS-27-2-iPhone19-4`): one mention each.
            func unique(_ names: [String]) -> [String] { names.reduce(into: []) { if !$0.contains($1) { $0.append($1) } } }
            let usable = unique(runtimes.filter(\.usable).map { "iOS \($0.version)" })
            let other = unique(runtimes.filter { !$0.usable }.map { "iOS \($0.version)" + ($0.available ? "" : ", unavailable") })
            lines += fact("Runtimes", usable.isEmpty ? "none usable" : usable.joined(separator: ", "))
            if !other.isEmpty {
                let text = "not usable (below \(DeviceCatalog.minimumRuntimeVersion) or unavailable): \(other.joined(separator: "; "))"
                lines += ReportLayout.continuation(text, labelWidth: Self.factLabelWidth, indent: 3, gap: Self.factGap, width: width)
            }
        }
        lines += fact(
            "Memory",
            "budget \(budgetGB.map(Self.gb) ?? "?") of \(Self.gb(physicalGB)) GB · ceiling \(ceilingGB.map(Self.gb) ?? "?") GB · "
                + "pressure \(pressure?.name ?? "unknown")"
        )
        let free = freeDiskGB.map { "\(Self.gb($0)) GB free" } ?? "free space unknown"
        if let status {
            lines += fact("Disk", "\(free) · the pool takes \(Self.gb(status.poolDiskGB)) GB")
            lines += fact("Pool", "\(status.poolSize) of \(status.maxSimulators) simulators · \(status.dedicatedCount) dedicated")
        } else {
            lines += fact("Disk", free)
            lines += fact("Pool", "not read")
        }
        return lines
    }

    private func projectFacts(home: String, width: Int, style: TerminalStyle) -> [String] {
        func fact(_ label: String, _ value: String) -> [String] { self.fact(label, value, width: width, style: style) }
        var lines: [String] = []
        if let project {
            let manifest = project.manifest.map { "manifest " + style.dim(TerminalText.abbreviate($0, home: home)) } ?? "no manifest"
            lines += fact("Project", "\(project.project)  " + style.dim(TerminalText.abbreviate(project.checkout, home: home)) + " · " + manifest)
            if let set = project.set, let device = project.device, let runtime = project.runtime {
                lines += fact("A claim", "\(set) on \(device), iOS \(runtime)")
            }
        }
        let device = config?.defaultDevice.map { "defaultDevice \"\($0)\"" } ?? "no defaultDevice"
        lines += fact("Config", style.dim(TerminalText.abbreviate(configPath, home: home)) + " (\(config == nil ? "does not read" : device))")
        return lines
    }

    // MARK: Setup

    private func rule(_ agent: AgentFound) -> (state: String, row: SetupRow?) {
        let row = setup.first { $0.item == SetupItemID(.sandbox, agent.harness) }
        switch row?.state {
        case "set_up": return ("set up", row)
        case "not_set_up", nil: return (agent.sandboxOn == false ? "not needed" : "not set up", row)
        case "different": return ("differs", row)
        case let other?: return (other.replacingOccurrences(of: "_", with: " "), row)
        }
    }

    private func setupLines(home: String, width: Int, style: TerminalStyle) -> [String] {
        var lines: [String] = []
        let indent = "       "
        func dimmed(_ text: String) -> [String] {
            ReportLayout.paragraph(text, width: width, indent: 7).map { style.dim($0) }
        }
        func mark(_ glyph: String, _ name: String, _ summary: String) -> String {
            "   " + glyph + " " + TerminalText.pad(name, to: Self.setupLabelWidth) + "   " + summary
        }
        if let row = setup.first(where: { $0.item == .config }) {
            let name = "Default device"
            switch row.state {
            case "set_up":
                lines.append(mark(style.green("✓"), name, config?.defaultDevice ?? row.detail ?? "saved"))
            case "not_set_up":
                lines.append(mark("–", name, "not saved (the newest iPhone is used)"))
                if let command = row.command { lines.append(indent + style.dim(command)) }
            default:
                lines.append(mark(style.yellow("!"), name, row.state.replacingOccurrences(of: "_", with: " ") + (row.detail.map { ": \($0)" } ?? "")))
                if let command = row.command { lines.append(indent + style.dim(command)) }
            }
        }
        for agent in agents {
            let rows = [SetupItemID.Kind.skill, .hooks].compactMap { kind in setup.first { $0.item == SetupItemID(kind, agent.harness) } }
            let done = rows.filter { $0.state == "set_up" }.map { $0.item.title.lowercased() }
            let (rulePhrase, ruleRow) = rule(agent)
            let summary = (done.isEmpty ? "nothing set up" : done.joined(separator: ", "))
                + " · sandbox \(Self.sandbox(agent)), rule \(rulePhrase)"
            var notes: [String] = []
            var attention = false
            for row in rows where row.state != "set_up" {
                attention = true
                let phrase: String = switch row.state {
                case "not_set_up": "not set up"
                case "different": "differs"
                default: row.state.replacingOccurrences(of: "_", with: " ")
                }
                let what = row.item.title.lowercased() + " " + phrase + (row.detail.map { " (" + ReportLayout.abbreviateAll($0, home: home) + ")" } ?? "")
                // A command is never broken across lines: the owner may copy it.
                if let command = row.command, what.count + command.count + 9 > width {
                    notes += [what + ":", command]
                } else {
                    notes.append(what + (row.command.map { ": " + $0 } ?? ""))
                }
            }
            for row in rows where row.state == "set_up" {
                guard let detail = row.detail else { continue }
                notes.append(row.item.title.lowercased() + ": " + detail)
                if warnings.contains(where: { $0.check == "codex_hook_trust" }), row.item.harness == .codex { attention = true }
            }
            if let ruleRow, !["set_up"].contains(ruleRow.state), !(ruleRow.state == "not_set_up" && agent.sandboxOn == false) {
                attention = true
                if let detail = ruleRow.detail { notes.append("sandbox rule: " + ReportLayout.abbreviateAll(detail, home: home)) }
                if let command = ruleRow.command {
                    notes.append((ruleRow.state == "not_set_up" ? "sandbox rule not set up: " : "") + command)
                }
            }
            lines.append(mark(attention ? style.yellow("!") : style.green("✓"), agent.harness.displayName, summary))
            lines += notes.flatMap { note in
                note.count + 7 <= width ? [style.dim("       " + note)] : dimmed(note)
            }
            var paths: [String] = []
            for row in setup where row.item.harness == agent.harness {
                let shown = TerminalText.abbreviate(row.path, home: home)
                if !paths.contains(shown) { paths.append(shown) }
            }
            if !paths.isEmpty { lines += dimmed(paths.joined(separator: " · ")) }
        }
        if agents.isEmpty { lines.append("   " + style.dim("No coding agent found.")) }
        lines += ["", "   " + style.dim(SetupResult.deviceHubStep)]
        return lines
    }

    /// The by-hand sandbox entries, wrapped; a `- ` item hangs under its text.
    private func sandboxLines(width: Int) -> [String] {
        sandboxText.split(separator: "\n", omittingEmptySubsequences: false).flatMap { raw -> [String] in
            let line = String(raw)
            if line.hasPrefix("- ") { return TerminalText.wrap(String(line.dropFirst(2)), width: width, indent: 5, hanging: 5).enumerated().map { index, text in
                index == 0 ? "   - " + text.dropFirst(5) : text
            } }
            return TerminalText.wrap(line, width: width, indent: 3, hanging: 3)
        }
    }
}
