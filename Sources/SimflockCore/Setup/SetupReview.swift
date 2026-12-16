import Foundation

/// Step 3 of `setup` and the review of `setup --remove` in a terminal: the changes grouped by file.
/// Plain output (the user may scroll back and copy it), so lines are never cut. The JSON-facing
/// `SetupPlan.Entry.lines` stay as they are; this turns them into `+` and `-` lines for display.
public enum SetupReview {
    public static let stepLabel = "step 3 of 3 · Review"

    /// One file (or link) and its changes.
    struct Group: Equatable {
        var path: URL
        /// ` new`, ` new link`, … after the path; empty when the file exists.
        var tag: String
        var lines: [String]
    }

    /// A plan's entry line as display lines: `add to X: Y` and `add X: Y` become `+ X: Y`,
    /// `append L` `+ L`, `link A to B` `+ link to B`, `remove from X: Y` `- X: Y`, `replace A with B`
    /// a `-` line and a `+` line. Anything else is shown as it is.
    static func display(_ line: String, home: String) -> [String] {
        func after(_ prefix: String) -> String? { line.hasPrefix(prefix) ? String(line.dropFirst(prefix.count)) : nil }
        if let rest = after("add to") ?? after("add ") ?? after("set ") ?? after("append ") {
            return ["+ " + rest.trimmingCharacters(in: .whitespaces)]
        }
        if let rest = after("link "), let range = rest.range(of: " to ") {
            return ["+ link to " + TerminalText.abbreviate(String(rest[range.upperBound...]), home: home)]
        }
        if after("remove the link ") != nil { return ["- link"] }
        if let rest = after("remove from ") ?? after("remove ") { return ["- " + rest] }
        if let rest = after("replace "), let range = rest.range(of: " with ") {
            return ["- " + rest[..<range.lowerBound], "+ " + rest[range.upperBound...]]
        }
        return [line]
    }

    private static func groups(_ pairs: [(URL, [String], String)], home: String) -> [Group] {
        var groups: [Group] = []
        for (url, lines, tag) in pairs {
            let shown = lines.flatMap { display($0, home: home) }
            guard !shown.isEmpty else { continue }
            if let index = groups.firstIndex(where: { $0.path == url }) {
                groups[index].lines += shown
            } else {
                groups.append(Group(path: url, tag: tag, lines: shown))
            }
        }
        return groups
    }

    static func groups(_ plan: SetupPlan, home: String) -> [Group] {
        groups(plan.entries.filter { $0.result == .wouldWrite || $0.result == .written }.map { entry in
            var tag = ""
            if let link = plan.links.first(where: { $0.url == entry.path }) {
                switch link.existing {
                case .none: tag = "new link"
                case .link: tag = "replaces a link"
                case .folder: tag = "replaces a folder (kept as .bak)"
                case .file: tag = "replaces a file (kept as .bak)"
                }
            } else if let file = plan.files.first(where: { $0.url == entry.path }), file.before == nil {
                tag = "new"
            }
            return (entry.path, entry.lines, tag)
        }, home: home)
    }

    /// The number of display lines in the plan's groups: what the review counts as changes.
    public static func changeCount(_ plan: SetupPlan, home: String) -> Int {
        groups(plan, home: home).reduce(0) { $0 + $1.lines.count }
    }

    public static func fileCount(_ plan: SetupPlan, home: String) -> Int { groups(plan, home: home).count }

    public static func heading(columns: Int, style: TerminalStyle = .plain) -> [String] {
        TerminalFrame.heading(title: "simflock setup", step: stepLabel, columns: columns, style: style)
    }

    private static func countText(_ number: Int, singular: String, plural: String) -> String {
        "\(number) " + (number == 1 ? singular : plural)
    }

    private static func render(_ groups: [Group], home: String, style: TerminalStyle) -> [String] {
        var lines: [String] = []
        for group in groups {
            let path = TerminalText.abbreviate(group.path.path(percentEncoded: false), home: home)
            lines.append("   " + path + (group.tag.isEmpty ? "" : "   " + style.dim(group.tag)))
            lines += group.lines.map { "     " + $0 }
        }
        return lines
    }

    private static func left(_ items: [String], style: TerminalStyle) -> [String] {
        switch items.count {
        case 0: []
        case 1: ["", "   " + style.yellow("!") + " Left as it is: " + items[0]]
        default: ["", "   " + style.yellow("!") + " Left as it is:"] + items.map { "     " + $0 }
        }
    }

    /// The review under the heading: a blank line, the count, the files with their changes, what is
    /// left as it is, and a closing blank line. With nothing to write, `Nothing to change: …` stands
    /// in place of the count (and the caller asks no question).
    public static func lines(_ plan: SetupPlan, home: String, style: TerminalStyle = .plain, nothingChosen: Bool = false) -> [String] {
        let groups = groups(plan, home: home)
        let changes = groups.reduce(0) { $0 + $1.lines.count }
        let kept = plan.entries.filter { $0.result == .conflict }.compactMap { entry -> String? in
            guard case let .different(what) = entry.state else { return nil }
            let who = entry.item.harness.map { "\($0.displayName) " } ?? ""
            return "\(who)\(entry.item.title.lowercased()), \(TerminalText.abbreviate(entry.path.path(percentEncoded: false), home: home)) (\(what))"
        }
        var lines = [""]
        guard changes > 0 else {
            lines.append(" " + (nothingChosen
                ? "Nothing to change: nothing was chosen." : "Nothing to change: everything chosen is already set up."))
            return lines + left(kept, style: style) + [""]
        }
        let backup = plan.files.contains { $0.before != nil } ? " Each file changed is copied to <file>.bak first." : ""
        lines.append(" \(countText(changes, singular: "change", plural: "changes")) in \(countText(groups.count, singular: "file", plural: "files")).\(backup)")
        lines.append("")
        lines += render(groups, home: home, style: style)
        return lines + left(kept, style: style) + [""]
    }

    // MARK: Removal

    static func groups(_ removal: SetupRemoval, home: String) -> [Group] {
        groups(removal.entries.filter { $0.result == .removed || $0.result == .wouldRemove }.map { ($0.path, $0.lines, "") }, home: home)
    }

    public static func entryCount(_ removal: SetupRemoval, home: String) -> Int {
        groups(removal, home: home).reduce(0) { $0 + $1.lines.count }
    }

    public static func fileCount(_ removal: SetupRemoval, home: String) -> Int { groups(removal, home: home).count }

    public static func removalHeading(columns: Int, style: TerminalStyle = .plain) -> [String] {
        TerminalFrame.heading(title: "simflock setup --remove", step: "Review", columns: columns, style: style)
    }

    /// The review of a removal: the entries to remove grouped by file with `-` lines, and what is
    /// left as it is (a folder or file where the link was). Nothing to remove says so.
    public static func lines(_ removal: SetupRemoval, home: String, style: TerminalStyle = .plain) -> [String] {
        let groups = groups(removal, home: home)
        let kept = removal.entries.filter { $0.result == .left }.map { entry -> String in
            let who = entry.item.harness.map { "\($0.displayName) " } ?? ""
            return "\(who)\(entry.item.title.lowercased()), \(TerminalText.abbreviate(entry.path.path(percentEncoded: false), home: home)) (\(entry.found ?? "not simflock's"))"
        }
        var lines = [""]
        guard !groups.isEmpty else {
            lines.append(" Nothing to remove: simflock set nothing up here.")
            return lines + left(kept, style: style) + [""]
        }
        let entries = groups.reduce(0) { $0 + $1.lines.count }
        lines.append(" \(countText(entries, singular: "entry", plural: "entries")) in \(countText(groups.count, singular: "file", plural: "files")). Each file changed is copied to <file>.bak first.")
        lines.append("")
        lines += render(groups, home: home, style: style)
        return lines + left(kept, style: style) + [""]
    }
}
