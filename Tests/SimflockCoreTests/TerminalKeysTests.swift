import SimflockCore
import Testing

@Suite struct TerminalKeysTests {
    static func bytes(_ text: String) -> [UInt8] { Array(text.utf8) }

    @Test func arrowsInBothIntroducers() {
        let bytes: [UInt8] = [0x1B, 0x5B, 0x41, 0x1B, 0x5B, 0x42, 0x1B, 0x4F, 0x43, 0x1B, 0x5B, 0x44]
        #expect(TerminalKeys.parse(bytes) == [.up, .down, .right, .left])
    }

    @Test func aLoneEscapeIsEscapeAndIsFlagged() {
        #expect(TerminalKeys.parse([0x1B]) == [.escape])
        #expect(TerminalKeys.endsInLoneEscape([0x1B]))
        #expect(TerminalKeys.endsInLoneEscape([0x1B, 0x5B, 0x41, 0x1B]))
        #expect(!TerminalKeys.endsInLoneEscape([0x1B, 0x5B, 0x41]))
        #expect(!TerminalKeys.endsInLoneEscape([]))
    }

    @Test func aSplitArrowIsReadOnceTheRestArrives() {
        let first: [UInt8] = [0x1B]
        #expect(TerminalKeys.endsInLoneEscape(first))
        #expect(TerminalKeys.parse(first + [0x5B, 0x41]) == [.up])
        #expect(TerminalKeys.parse([0x1B, 0x5B]) == [.other], "an unfinished sequence is no key")
    }

    @Test func otherSequencesAreOneKey() {
        #expect(TerminalKeys.parse([0x1B, 0x5B, 0x33, 0x7E, 0x1B, 0x5B, 0x31, 0x3B, 0x32, 0x41]) == [.other, .other])
    }

    @Test func controlKeys() {
        #expect(TerminalKeys.parse([0x03]) == [.interrupt])
        #expect(TerminalKeys.parse([0x0D, 0x0A]) == [.enter, .enter])
        #expect(TerminalKeys.parse([0x7F, 0x08]) == [.backspace, .backspace])
        #expect(TerminalKeys.parse([0x09, 0x01]) == [.other, .other])
    }

    @Test func printableCharactersIncludeSpaceAndUTF8() {
        #expect(TerminalKeys.parse(Self.bytes("q k")) == [.character("q"), .character(" "), .character("k")])
        #expect(TerminalKeys.parse(Self.bytes("é日😀")) == [.character("é"), .character("日"), .character("😀")])
        #expect(TerminalKeys.parse([0xC3]) == [.other], "half a character")
    }
}
