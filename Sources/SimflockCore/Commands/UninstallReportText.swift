import Foundation

/// What `uninstall` shows in a terminal: before the question, for `--dry-run` and after the run.
/// Sections with counts, each warning paragraph under the heading it is about. Pure: the caller
/// passes the home folder (written as `~`), the width to wrap at and the style.
extension UninstallReport {
    private var stepLabel: String {
        switch result {
        case .wouldDelete: "would delete"
        case .done: "done"
        case .incomplete: "incomplete"
        case .cancelled: "cancelled"
        }
    }

    public func text(home: String, width: Int, style: TerminalStyle = .plain) -> String {
        lines(home: home, width: width, style: style).joined(separator: "\n") + "\n"
    }

    public func lines(home: String, width: Int, style: TerminalStyle = .plain) -> [String] {
        var lines = TerminalFrame.heading(title: "simflock uninstall", step: stepLabel, columns: width, style: style)
        let done = result != .wouldDelete && result != .cancelled
        func section(_ title: String, count: Int? = nil) {
            lines += ["", " " + style.bold(title + (count.map { " (\($0))" } ?? ""))]
        }
        func shown(_ text: String) -> String { ReportLayout.abbreviateAll(text, home: home) }
        func item(_ text: String, indent: Int = 3) {
            lines += ReportLayout.bullet("-", text, width: width, indent: indent)
        }

        if !claims.isEmpty {
            section(done ? "Claims released" : "Claims released first", count: claims.count)
            if !done { lines += ReportLayout.paragraph("--force: this ends those agents' work.", width: width, style: { style.dim($0) }) }
            for claim in claims {
                item("\(claim.claimID): \(claim.set) in \(shown(claim.checkout))\(done ? "" : ", \(claim.leaseMinutes) min left")")
            }
        }
        let groups: [(UninstallSimulator.Group, String, String)] = [
            (.dedicated, "Dedicated simulators", Self.dedicatedText),
            (.pool, "Pool simulators", ""),
            (.stray, "Named like simflock's, not recorded", Self.strayText),
        ]
        for (group, title, paragraph) in groups {
            let rows = simulators.filter { $0.group == group }
            guard !rows.isEmpty else { continue }
            section(title, count: rows.count)
            if !paragraph.isEmpty { lines += ReportLayout.paragraph(paragraph, width: width, style: { style.dim($0) }) }
            for row in rows {
                let place = row.udid.map { "\($0), \(row.state)" } ?? "a reserved name, no simulator yet"
                item("\(row.name) (\(place))" + (done ? ": \(Self.label(row.result))" : "") + (row.message.map { ". \($0)" } ?? ""))
            }
        }
        let changing = files.filter { $0.result != "unchanged" }
        if !changing.isEmpty {
            section("Files", count: changing.count)
            lines += ReportLayout.paragraph("An agent settings file is copied to <file>.bak first.", width: width, style: { style.dim($0) })
            for entry in changing {
                let who = entry.harness.map { "\($0.displayName) " } ?? ""
                let head = who + Self.title(entry.item)
                var tail = ": \(Self.label(entry.result))"
                if let found = entry.found { tail += " (\(shown(found)))" }
                if let message = entry.message { tail += ". \(shown(message))" }
                let path = TerminalText.abbreviate(entry.pathText, home: home)
                // The path stays on the line when it fits, else it gets one of its own: never broken.
                if head.count + path.count + tail.count + 7 <= width {
                    item("\(head), \(path)\(tail)")
                } else {
                    item(head + tail)
                    lines.append("       " + style.dim(path))
                }
                // The exact changes are shown as they are written, never wrapped: the owner may copy them.
                if !done { lines += entry.lines.map { "       " + shown($0) } }
                lines += entry.kept.map { "       kept: " + shown($0) }
            }
        }
        if !hasWork && !done { lines += ["", " Nothing of simflock's to delete."] }

        section("Kept")
        if manifests.isEmpty {
            lines.append("   Manifests kept: none found.")
        } else {
            lines.append("   Manifests kept:")
            for manifest in manifests { item(TerminalText.abbreviate(manifest, home: home)) }
            lines += ReportLayout.paragraph(Self.manifestText, width: width, style: { style.dim($0) })
        }
        if !projectSettings.isEmpty {
            lines.append("   Project agent settings with simflock entries, not edited:")
            for file in projectSettings {
                item(TerminalText.abbreviate(file.path, home: home))
                lines += file.entries.map { "       " + shown($0) }
            }
            lines += ReportLayout.paragraph(Self.projectSettingsText, width: width, style: { style.dim($0) })
        }
        if !next.isEmpty {
            section("Next")
            for (index, step) in next.enumerated() {
                lines += TerminalText.wrap("\(index + 1). \(step)", width: width, indent: 3, hanging: 6)
            }
        }
        return lines
    }
}
