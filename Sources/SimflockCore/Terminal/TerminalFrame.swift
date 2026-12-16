import Foundation

/// A terminal's size in character cells.
public struct TerminalSize: Sendable, Equatable {
    public var columns: Int
    public var rows: Int

    public init(columns: Int, rows: Int) {
        self.columns = columns
        self.rows = rows
    }

    /// What to assume when the terminal reports no size.
    public static let fallback = TerminalSize(columns: 80, rows: 24)
}

/// The frame of every interactive screen: title and step label, an instruction, a rule, the content,
/// a rule and a line of key hints. Every line is cut to the terminal's columns so one logical line is
/// one physical line, which is what makes a redraw correct in a narrow window.
public struct TerminalFrame: Sendable, Equatable {
    /// The widest a frame gets.
    public static let maxWidth = 78
    /// Lines around the content: header 2, rule, blank, blank, rule, hints.
    public static let chromeLines = 7

    public var title: String
    public var step: String?
    public var instruction: String?
    public var hints: String

    public init(title: String, step: String? = nil, instruction: String? = nil, hints: String) {
        self.title = title
        self.step = step
        self.instruction = instruction
        self.hints = hints
    }

    public static func width(columns: Int) -> Int { max(1, min(columns, maxWidth)) }

    /// How many content lines fit: one line stays free so the last newline never scrolls the screen.
    public static func contentRows(terminalRows: Int) -> Int { max(1, terminalRows - chromeLines - 1) }

    /// The frame around `content` (lines that carry their own indent), none wider than `size.columns`.
    public func render(_ content: [String], size: TerminalSize, style: TerminalStyle = .plain) -> [String] {
        let width = Self.width(columns: size.columns)
        let rule = style.dim(String(repeating: "─", count: width))
        var lines = [Self.headline(title: title, step: step, width: width, style: style)]
        if let instruction { lines.append(" " + style.dim(instruction)) }
        lines.append(rule)
        lines.append("")
        lines += content
        lines.append("")
        lines.append(rule)
        lines.append(" " + style.dim(hints))
        return lines.map { TerminalText.truncate($0, to: size.columns) }
    }

    /// The non-interactive variant for reviews and reports: a heading line and one rule.
    public static func heading(title: String, step: String? = nil, columns: Int, style: TerminalStyle = .plain) -> [String] {
        let width = Self.width(columns: columns)
        return [
            headline(title: title, step: step, width: width, style: style),
            style.dim(String(repeating: "─", count: width)),
        ].map { TerminalText.truncate($0, to: columns) }
    }

    /// ` title`, then the step label right-aligned to `width` (dropped when they do not both fit).
    private static func headline(title: String, step: String?, width: Int, style: TerminalStyle) -> String {
        let left = " " + title
        guard let step else { return style.bold(left) }
        let gap = width - TerminalText.visibleWidth(left) - TerminalText.visibleWidth(step)
        guard gap >= 2 else { return style.bold(left) }
        return style.bold(left) + String(repeating: " ", count: gap) + style.dim(step)
    }
}
