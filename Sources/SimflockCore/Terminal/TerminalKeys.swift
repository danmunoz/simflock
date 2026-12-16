import Foundation

/// A key a terminal form acts on. The parser reports raw keys; each form decides what they mean
/// (a filter list types `q`, a tick-box list cancels on it).
public enum TerminalKey: Sendable, Equatable {
    case up, down, left, right
    /// Return (CR or LF).
    case enter
    /// A lone Escape.
    case escape
    /// Ctrl-C; raw mode has `ISIG` off, so it arrives as a key.
    case interrupt
    /// 0x7F or 0x08.
    case backspace
    /// A printable character, space included.
    case character(Character)
    /// Anything else: Tab, other control keys, unknown escape sequences.
    case other
}

/// What a form says after a key: keep reading, done, one step back, or cancelled.
public enum TerminalOutcome: Sendable, Equatable {
    case pending, confirmed, back, cancelled
}

public enum TerminalKeys {
    private static let escape: UInt8 = 0x1B

    /// The keys in bytes read from a terminal in raw mode. `ESC [` or `ESC O` plus a letter is an
    /// arrow; other CSI sequences are one `.other`. A trailing ESC is `.escape`: when
    /// `endsInLoneEscape` says so, read a little more before believing it.
    public static func parse(_ bytes: [UInt8]) -> [TerminalKey] {
        var keys: [TerminalKey] = []
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            if byte == escape {
                guard index + 1 < bytes.count, bytes[index + 1] == UInt8(ascii: "[") || bytes[index + 1] == UInt8(ascii: "O") else {
                    keys.append(.escape)
                    index += 1
                    continue
                }
                // Parameters and intermediates (0x20...0x3F), then one final byte (0x40...0x7E).
                var end = index + 2
                while end < bytes.count, (0x20...0x3F).contains(bytes[end]) { end += 1 }
                guard end < bytes.count else {
                    keys.append(.other)
                    break
                }
                let isPlain = end == index + 2
                switch (isPlain, bytes[end]) {
                case (true, UInt8(ascii: "A")): keys.append(.up)
                case (true, UInt8(ascii: "B")): keys.append(.down)
                case (true, UInt8(ascii: "C")): keys.append(.right)
                case (true, UInt8(ascii: "D")): keys.append(.left)
                default: keys.append(.other)
                }
                index = end + 1
                continue
            }
            switch byte {
            case 0x03: keys.append(.interrupt)
            case 0x0D, 0x0A: keys.append(.enter)
            case 0x7F, 0x08: keys.append(.backspace)
            case 0x20...0x7E:
                keys.append(.character(Character(UnicodeScalar(byte))))
            case 0xC2...0xF4:
                let length = byte >= 0xF0 ? 4 : byte >= 0xE0 ? 3 : 2
                guard index + length <= bytes.count, let text = String(validatingUTF8Bytes: bytes[index..<index + length]),
                      let character = text.first, text.count == 1 else {
                    keys.append(.other)
                    index += 1
                    continue
                }
                keys.append(.character(character))
                index += length
                continue
            default: keys.append(.other)
            }
            index += 1
        }
        return keys
    }

    /// True when the bytes end in an ESC: Escape, or the start of an arrow whose rest has not
    /// arrived (SSH can split it). The caller reads once more, for about 50 ms, before deciding.
    public static func endsInLoneEscape(_ bytes: [UInt8]) -> Bool {
        bytes.last == escape
    }
}

extension String {
    fileprivate init?(validatingUTF8Bytes bytes: ArraySlice<UInt8>) {
        guard let text = String(validating: bytes, as: UTF8.self) else { return nil }
        self = text
    }
}
