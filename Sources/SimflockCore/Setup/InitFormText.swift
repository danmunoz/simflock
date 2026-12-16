import Foundation

/// What the `init` form shows: row labels, the framed screen and the recap line. Pure, so the
/// tests render it with colour off.
extension InitForm {
    public static let title = "simflock init"
    public static let instruction = "What a plain `simflock claim` gets in this project."
    /// The width of a row's title column.
    static let titleWidth = 14

    /// The text each value row shows for its value; automatic says what it comes to now.
    public func label(_ row: Row) -> String {
        switch row {
        case .device: deviceIndex > 0 ? devices[deviceIndex - 1].name : automaticLabel(.device)
        case .runtime: runtimeIndex > 0 ? runtimes[runtimeIndex - 1].label : automaticLabel(.runtime)
        case .defaultSet: setIndex > 0 ? sets[setIndex - 1].rawValue : automaticLabel(.defaultSet)
        case .name: name
        case .location: location == .main ? "main worktree (every worktree reads it)" : "this checkout (commit it with the branch)"
        }
    }

    /// What a row's first choice says, with what it comes to now: `Automatic (base)`.
    func automaticLabel(_ row: Row) -> String {
        switch row {
        case .device:
            "Automatic (" + (planner.macDefaultDevice.map { "\($0.name) on this Mac" } ?? "this Mac's default") + ")"
        case .runtime:
            "Automatic (" + (runtimes.first.map { "newest that runs it, now \($0.label)" } ?? "the newest that runs it") + ")"
        default:
            "Automatic (\(ServiceSet.default.rawValue))"
        }
    }

    private func title(_ row: Row) -> String {
        switch row {
        case .device: "Device"
        case .runtime: "Runtime"
        case .defaultSet: "Default set"
        case .name: "Name"
        case .location: "Location"
        }
    }

    /// The dim text an empty Name row shows.
    public var placeholder: String {
        planner.current?.name != nil
            ? "\(derivedName) (the name in .simflock.json)" : "\(derivedName) (from \(planner.projectSource))"
    }

    /// The key hints for the form, the open list or the row under the cursor.
    public var hints: String {
        if list != nil { return "↑/↓ move · type to filter · Return pick · Esc back" }
        switch rows[cursor] {
        case .device, .runtime: return "↑/↓ row · ←/→ change · Space list all · Return review · Esc cancel"
        case .name: return "↑/↓ row · type to edit · Return review · Esc cancel"
        case .defaultSet, .location: return "↑/↓ row · ←/→ change · Return review · Esc cancel"
        }
    }

    /// One form row: the pointer, the title, then `◂ value ▸`, or the typed name.
    private func rowLine(_ index: Int, style: TerminalStyle) -> String {
        let row = rows[index]
        let isCurrent = index == cursor
        let head = (isCurrent ? " > " : "   ") + TerminalText.pad(title(row), to: Self.titleWidth)
        guard row == .name else { return head + "◂ \(label(row)) ▸" }
        let caret = isCurrent ? "▏" : ""
        return head + (name.isEmpty ? caret + style.dim(placeholder) : name + caret)
    }

    /// The content for a screen `width` wide that gives it `rows` lines. A short terminal loses the
    /// blank line and then the `Writes` line, so the cut below never takes a row.
    public func contentLines(home: String, width: Int, rows available: Int, style: TerminalStyle = .plain) -> [String] {
        if let list, let listRow {
            var lines = list.lines(width: width, rows: available, style: style)
            let device = effectiveDevice?.name
            let note = listRow == .runtime ? device.map { "Runtimes that run \($0)" } : nil
            if let note, available - lines.count >= 2 { lines += ["", "   " + style.dim(note)] }
            return lines.map { TerminalText.truncate($0, to: width) }
        }
        let body = rows.indices.map { rowLine($0, style: style) }
        let writes = "   " + style.dim("Writes " + TerminalText.abbreviate(planner.file(location).path(percentEncoded: false), home: home))
        var lines = body + ["", writes]
        if lines.count > available { lines = body + [writes] }
        if lines.count > available { lines = body }
        return lines.map { TerminalText.truncate($0, to: width) }
    }

    /// The framed screen: the title with the project name (or the list's row) on the right.
    public func screen(size: TerminalSize, home: String, style: TerminalStyle = .plain) -> [String] {
        let frame = TerminalFrame(
            title: Self.title,
            step: listRow.map(title) ?? effectiveName,
            instruction: Self.instruction,
            hints: hints
        )
        let content = contentLines(
            home: home, width: TerminalFrame.width(columns: size.columns),
            rows: TerminalFrame.contentRows(terminalRows: size.rows), style: style
        )
        return frame.render(content, size: size, style: style)
    }

    /// `✓ .simflock.json: device …, runtime …, default set …` (and the name when it is not the
    /// derived one, and the location in a linked worktree).
    public func recap(style: TerminalStyle = .plain) -> String {
        func value(_ index: Int, _ text: String) -> String { index > 0 ? text : "automatic" }
        var parts = [
            "device " + value(deviceIndex, label(.device)),
            "runtime " + value(runtimeIndex, label(.runtime)),
            "default set " + value(setIndex, label(.defaultSet)),
        ]
        if effectiveName != derivedName { parts.append("name \(effectiveName)") }
        if rows.contains(.location) { parts.append("in the " + (location == .main ? "main worktree" : "this checkout")) }
        return style.green("✓") + " \(Manifest.fileName): " + parts.joined(separator: ", ")
    }
}
