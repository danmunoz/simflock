import SimflockCore
import Testing

@Suite struct ChoiceListTests {
    static let names = [
        "iPhone 18 Pro", "iPhone 18 Pro Max", "iPhone 18", "iPhone Air", "iPhone 17", "iPhone 16", "iPad Pro 13", "iPad mini",
        "iPad Air", "Apple Watch", "Apple TV", "iPhone SE", "iPhone 15", "iPhone 14",
    ]

    static func list(pinned: Bool = true, selected: Int? = nil) -> ChoiceList {
        var entries = names.enumerated().map { ChoiceList.Entry(id: $0.offset, title: $0.element, note: $0.offset == 0 ? "newest iPhone" : nil) }
        if pinned { entries.append(.init(id: 99, title: "Don't save one", note: "always the newest", pinned: true)) }
        return ChoiceList(entries: entries, selected: selected)
    }

    func type(_ text: String, into list: inout ChoiceList) {
        for character in text { _ = list.handle(.character(character)) }
    }

    @Test func rendersTheCursorNotesAndMoreLine() {
        let lines = Self.list().lines(width: 78, rows: 8)
        #expect(lines == [
            " > (•) iPhone 18 Pro   newest iPhone",
            "   ( ) iPhone 18 Pro Max",
            "   ( ) iPhone 18",
            "   ( ) iPhone Air",
            "   ( ) iPhone 17",
            "       ↓ 9 more",
            "   ( ) Don't save one  always the newest",
        ])
    }

    @Test func notesAlignInAColumn() {
        let lines = Self.list().lines(width: 78, rows: 30)
        #expect(lines.first == " > (•) iPhone 18 Pro   newest iPhone")
        #expect(lines.last == "   ( ) Don't save one  always the newest")
        #expect(lines.count == 12, "ten entries, the more line, the pinned one")
    }

    @Test func filterWordsAllMatchCaseInsensitively() {
        var list = Self.list()
        type("PRO ip", into: &list)
        #expect(list.visible.map(\.title) == ["iPhone 18 Pro", "iPhone 18 Pro Max", "iPad Pro 13", "Don't save one"])
        #expect(list.lines(width: 78, rows: 20).first == " Filter: PRO ip▏")
        #expect(list.current?.id == 0, "the cursor goes to the first match, not the pinned entry")
    }

    @Test func aPinnedEntryStaysAndAnEmptyResultSaysSo() {
        var list = Self.list()
        type("zzz", into: &list)
        #expect(list.visible.map(\.title) == ["Don't save one"])
        let lines = list.lines(width: 78, rows: 20)
        #expect(lines.contains("       No device matches \"zzz\""))
        #expect(lines.last == " > (•) Don't save one  always the newest")
        #expect(list.handle(.enter) == .confirmed)

        var bare = Self.list(pinned: false)
        type("zzz", into: &bare)
        #expect(bare.handle(.enter) == .pending, "nothing to pick")
        #expect(bare.lines(width: 78, rows: 20) == [" Filter: zzz▏", "       No device matches \"zzz\""])
    }

    @Test func backspaceShortensAndEscClearsThenGoesBack() {
        var list = Self.list()
        type("air", into: &list)
        #expect(list.visible.count == 3)
        #expect(list.handle(.backspace) == .pending)
        #expect(list.filter == "ai")
        #expect(list.handle(.escape) == .pending)
        #expect(list.filter.isEmpty)
        #expect(list.visible.count == 15)
        #expect(list.handle(.backspace) == .pending)
        #expect(list.handle(.escape) == .back)
        #expect(list.handle(.interrupt) == .cancelled)
    }

    @Test func clearingTheFilterKeepsTheChosenEntry() {
        var list = Self.list()
        type("air", into: &list)
        _ = list.handle(.down)
        let id = list.current?.id
        _ = list.handle(.escape)
        #expect(list.current?.id == id)
    }

    @Test func movingStopsAtTheEndsAndLettersAreNotKeys() {
        var list = Self.list()
        _ = list.handle(.up)
        #expect(list.cursor == 0)
        for _ in 0..<40 { _ = list.handle(.down) }
        #expect(list.current?.id == 99)
        type("q", into: &list)
        #expect(list.filter == "q")
    }

    @Test func theViewportScrollsWithTheCursor() {
        var list = Self.list(pinned: false)
        for _ in 0..<7 { _ = list.handle(.down) }
        let lines = list.lines(width: 78, rows: 6)
        #expect(lines.first == "       ↑ 5 more")
        #expect(lines.last == "       ↓ 5 more")
        #expect(lines.count == 6)
        #expect(lines.contains { $0.hasPrefix(" > (•) iPad mini") })
        for _ in 0..<20 { _ = list.handle(.down) }
        let end = list.lines(width: 78, rows: 6)
        #expect(end.first?.hasSuffix("more") == true)
        #expect(end.last == " > (•) iPhone 14")
    }

    @Test func atMostTenEntriesAndRowsBoundTheHeight() {
        #expect(Self.list(pinned: false).lines(width: 78, rows: 40).count == 11)
        for rows in 1...12 {
            let count = Self.list().lines(width: 78, rows: rows).count
            #expect(count <= max(rows, 3), "rows \(rows) gave \(count)")
        }
    }

    @Test func linesAreCutToTheWidth() {
        for line in Self.list().lines(width: 20, rows: 20) { #expect(TerminalText.visibleWidth(line) <= 20) }
    }

    @Test func theCursorStartsOnTheSelectedID() {
        #expect(Self.list(selected: 4).current?.title == "iPhone 17")
        #expect(Self.list(selected: 404).current?.id == 0)
    }

    @Test func nounNamesTheEmptyResult() {
        var list = ChoiceList(entries: [.init(id: 0, title: "iOS 27.2")], noun: "runtime")
        _ = list.handle(.character("x"))
        #expect(list.lines(width: 60, rows: 5).last == "       No runtime matches \"x\"")
    }
}
