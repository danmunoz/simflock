import Foundation

/// A single-choice list with a type-to-filter line, for the screens that pick one of many (a device,
/// a runtime). Pure: keys in, lines out; the caller frames the lines and maps `id` back to its own
/// values. `(•)` marks the entry under the cursor: cursor and choice are one thing here.
public struct ChoiceList: Sendable, Equatable {
    public struct Entry: Sendable, Equatable {
        public var id: Int
        public var title: String
        /// Shown dim after the title.
        public var note: String?
        /// A pinned entry always matches the filter and is listed after the others (and kept out of the
        /// scrolling part), such as "Don't save one".
        public var pinned: Bool

        public init(id: Int, title: String, note: String? = nil, pinned: Bool = false) {
            self.id = id
            self.title = title
            self.note = note
            self.pinned = pinned
        }
    }

    /// The most entries shown at once.
    public static let maxEntries = 10

    public let entries: [Entry]
    public private(set) var filter = ""
    /// Index into `visible`.
    public private(set) var cursor = 0
    /// What the filter matches, named in the empty-result line: `No device matches "…"`.
    public let noun: String

    /// `selected` is the id the cursor starts on (else the first entry).
    public init(entries: [Entry], selected: Int? = nil, noun: String = "device") {
        self.entries = entries
        self.noun = noun
        cursor = selected.flatMap { id in visible.firstIndex { $0.id == id } } ?? 0
    }

    private var scrolling: [Entry] { entries.filter { !$0.pinned && matches($0) } }
    private var footer: [Entry] { entries.filter(\.pinned) }

    /// The entries the filter lets through, pinned ones last.
    public var visible: [Entry] { scrolling + footer }

    /// The entry under the cursor, if any.
    public var current: Entry? { visible.indices.contains(cursor) ? visible[cursor] : nil }

    private func matches(_ entry: Entry) -> Bool {
        let title = entry.title.lowercased()
        return filter.lowercased().split(whereSeparator: \.isWhitespace).allSatisfy { title.contains($0) }
    }

    /// Applies one key: ↑/↓ move, characters (space too) extend the filter, Backspace shortens it,
    /// Return picks, Esc clears a filter and else goes back, Ctrl-C cancels.
    public mutating func handle(_ key: TerminalKey) -> TerminalOutcome {
        switch key {
        case .up: cursor = max(0, cursor - 1)
        case .down: cursor = max(0, min(visible.count - 1, cursor + 1))
        case let .character(character):
            filter.append(character)
            refilter(keeping: nil)
        case .backspace:
            guard !filter.isEmpty else { break }
            let id = current?.id
            filter.removeLast()
            refilter(keeping: id)
        case .enter: return current == nil ? .pending : .confirmed
        case .escape:
            guard !filter.isEmpty else { return .back }
            let id = current?.id
            filter = ""
            refilter(keeping: id)
        case .interrupt: return .cancelled
        case .left, .right, .other: break
        }
        return .pending
    }

    /// Puts the cursor back on `id` when it still shows, else on the first match (not a pinned entry
    /// while something else matches).
    private mutating func refilter(keeping id: Int?) {
        let visible = visible
        if let id, let index = visible.firstIndex(where: { $0.id == id }) {
            cursor = index
        } else {
            cursor = 0
        }
    }

    /// The content lines for a screen `width` columns wide that gives the list `rows` lines: the
    /// filter line once it is non-empty, a viewport of at most `maxEntries` entries scrolling with
    /// the cursor between `↑ N more` and `↓ N more` lines, then the pinned entries.
    public func lines(width: Int, rows: Int, style: TerminalStyle = .plain) -> [String] {
        let scrolling = scrolling
        let footer = footer
        var lines: [String] = []
        if !filter.isEmpty { lines.append(" Filter: \(filter)▏") }

        let budget = max(1, rows - lines.count - footer.count)
        var window = min(Self.maxEntries, budget)
        var offset = 0
        if scrolling.count > window {
            window = max(1, min(Self.maxEntries, budget - 2))
            offset = max(0, min(scrolling.count - window, min(cursor, scrolling.count - 1) - window / 2))
        }
        let shown = Array(scrolling[offset..<min(scrolling.count, offset + window)])
        let titleWidth = (shown + footer).filter { $0.note != nil }.map { TerminalText.visibleWidth($0.title) }.max() ?? 0

        func row(_ entry: Entry) -> String {
            let isCurrent = current?.id == entry.id
            var line = isCurrent ? " > (•) " : "   ( ) "
            if let note = entry.note {
                line += TerminalText.pad(entry.title, to: titleWidth) + "  " + style.dim(note)
            } else {
                line += entry.title
            }
            return line
        }

        if offset > 0 { lines.append("       " + style.dim("↑ \(offset) more")) }
        lines += shown.map(row)
        let below = scrolling.count - offset - shown.count
        if below > 0 { lines.append("       " + style.dim("↓ \(below) more")) }
        if scrolling.isEmpty, !filter.isEmpty { lines.append("       " + style.dim("No \(noun) matches \"\(filter)\"")) }
        lines += footer.map(row)
        return lines.map { TerminalText.truncate($0, to: width) }
    }
}
