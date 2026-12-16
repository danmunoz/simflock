import Foundation

/// Line builders the human report texts (`doctor`, `status`, `uninstall`) share. Pure: the caller
/// passes the width to wrap at and the style; nothing here reads the terminal.
public enum ReportLayout {
    /// `text` with the home folder written as `~` wherever a path starts with it (at the start of the
    /// text, or after a space, quote, `(`, `:`, `=` or backtick), for messages that embed paths.
    /// Display only.
    public static func abbreviateAll(_ text: String, home: String) -> String {
        var home = home
        while home.count > 1, home.hasSuffix("/") { home.removeLast() }
        guard !home.isEmpty, home != "/" else { return text }
        let pattern = "(^|[ \"'(:=`])" + NSRegularExpression.escapedPattern(for: home) + "/"
        return text.replacingOccurrences(of: pattern, with: "$1~/", options: .regularExpression)
    }

    /// A line starting with a mark (`!`, `✓`, `-`), the text wrapped under it with a hanging indent.
    /// `mark` may carry colour; `markWidth` is its visible width.
    public static func bullet(
        _ mark: String, _ text: String, width: Int, indent: Int = 3, markWidth: Int = 1, textStyle: (String) -> String = { $0 }
    ) -> [String] {
        let hang = indent + markWidth + 1
        var lines = TerminalText.wrap(text, width: width, indent: hang, hanging: hang)
        lines = lines.map { textStyle(String($0.dropFirst(hang))) }.enumerated().map { index, line in
            index == 0 ? String(repeating: " ", count: indent) + mark + " " + line : String(repeating: " ", count: hang) + line
        }
        return lines
    }

    /// `label`, padded to `labelWidth`, then the `value`; the continuation lines are indented to the
    /// value. A value that fits stays as it is (its inner spacing is kept); a longer one breaks
    /// before a ` · ` when it has any, else at spaces.
    public static func labelled(
        _ label: String, _ value: String, labelWidth: Int, indent: Int = 1, gap: Int = 2, width: Int, labelStyle: (String) -> String = { $0 }
    ) -> [String] {
        let column = indent + labelWidth + gap
        let head = String(repeating: " ", count: indent) + labelStyle(TerminalText.pad(label, to: labelWidth)) + String(repeating: " ", count: gap)
        guard TerminalText.visibleWidth(value) + column > width else { return [head + value] }
        let wrapped = continuation(value, labelWidth: labelWidth, indent: indent, gap: gap, width: width)
        return wrapped.enumerated().map { index, line in index == 0 ? head + line.dropFirst(column) : line }
    }

    /// The value's lines under a label: indented to the value, broken before a ` · ` when it has
    /// any (each part stays whole when it fits), else at spaces.
    public static func continuation(_ value: String, labelWidth: Int, indent: Int = 1, gap: Int = 2, width: Int) -> [String] {
        let column = indent + labelWidth + gap
        let pad = String(repeating: " ", count: column)
        let parts = value.components(separatedBy: " · ")
        guard parts.count > 1 else { return TerminalText.wrap(value, width: width, indent: column, hanging: column) }
        var lines: [String] = []
        var line = ""
        for part in parts {
            if line.isEmpty {
                line = part
            } else if column + TerminalText.visibleWidth(line) + 3 + TerminalText.visibleWidth(part) <= width {
                line += " · " + part
            } else {
                lines += wrapPart(line, column: column, width: width)
                line = part
            }
        }
        lines += wrapPart(line, column: column, width: width)
        return lines.map { pad + $0 }
    }

    /// One ` · `-separated part, as lines without the indent (words wrapped only when it is too long).
    private static func wrapPart(_ part: String, column: Int, width: Int) -> [String] {
        guard column + TerminalText.visibleWidth(part) > width else { return [part] }
        return TerminalText.wrap(part, width: width, indent: column, hanging: column).map { String($0.dropFirst(column)) }
    }

    /// A paragraph wrapped at `width`, every line indented.
    public static func paragraph(_ text: String, width: Int, indent: Int = 3, style: (String) -> String = { $0 }) -> [String] {
        TerminalText.wrap(text, width: width, indent: indent, hanging: indent).map(style)
    }

    /// The heading line with `verdict` right-aligned (when both fit), then the rule. Without room,
    /// the verdict gets a line of its own under the rule.
    public static func heading(title: String, verdict: String, columns: Int, style: TerminalStyle) -> [String] {
        let width = TerminalFrame.width(columns: columns)
        let rule = TerminalFrame.heading(title: title, columns: columns, style: style)
        let left = " " + title
        let gap = width - TerminalText.visibleWidth(left) - TerminalText.visibleWidth(verdict)
        guard gap >= 2 else { return rule + [" " + verdict] }
        return [style.bold(left) + String(repeating: " ", count: gap) + verdict, rule[1]]
            .map { TerminalText.truncate($0, to: columns) }
    }
}
