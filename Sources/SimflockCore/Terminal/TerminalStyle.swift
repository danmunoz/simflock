import Foundation

/// Colour for human screens, never for JSON. Off, every helper returns its text unchanged.
public struct TerminalStyle: Sendable, Equatable {
    public let colour: Bool

    public init(colour: Bool) { self.colour = colour }

    public static let plain = TerminalStyle(colour: false)
    public static let coloured = TerminalStyle(colour: true)

    /// Colour only on a terminal, with `NO_COLOR` unset or empty and `TERM` not `dumb`.
    public static func colourEnabled(isTerminal: Bool, noColor: String?, term: String?) -> Bool {
        isTerminal && (noColor ?? "").isEmpty && term != "dumb"
    }

    private func wrap(_ text: String, _ code: String) -> String {
        colour && !text.isEmpty ? "\u{1B}[\(code)m\(text)\u{1B}[0m" : text
    }

    public func bold(_ text: String) -> String { wrap(text, "1") }
    public func dim(_ text: String) -> String { wrap(text, "2") }
    public func green(_ text: String) -> String { wrap(text, "32") }
    public func yellow(_ text: String) -> String { wrap(text, "33") }
    public func red(_ text: String) -> String { wrap(text, "31") }
}
