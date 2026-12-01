import Foundation

/// A key the terminal forms of `setup` and `init` act on.
public enum TerminalKey: Sendable, Equatable {
    case up, down, left, right, toggle, confirm, cancel, other
}

/// What a form says after a key: keep reading, or done.
public enum TerminalOutcome: Sendable, Equatable {
    case pending, confirmed, cancelled
}

public enum TerminalKeys {
    /// The keys in bytes read from a terminal in raw mode. An escape followed by `[` (or `O`) and
    /// a letter is an arrow; an escape alone cancels, as do Ctrl-C and `q`. `hjkl` move too.
    public static func parse(_ bytes: [UInt8]) -> [TerminalKey] {
        var keys: [TerminalKey] = []
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            if byte == 0x1B, index + 2 < bytes.count, bytes[index + 1] == UInt8(ascii: "[") || bytes[index + 1] == UInt8(ascii: "O") {
                switch bytes[index + 2] {
                case UInt8(ascii: "A"): keys.append(.up)
                case UInt8(ascii: "B"): keys.append(.down)
                case UInt8(ascii: "C"): keys.append(.right)
                case UInt8(ascii: "D"): keys.append(.left)
                default: keys.append(.other)
                }
                index += 3
                continue
            }
            switch byte {
            case 0x03, 0x1B, UInt8(ascii: "q"): keys.append(.cancel)
            case UInt8(ascii: " "): keys.append(.toggle)
            case 0x0D, 0x0A: keys.append(.confirm)
            case UInt8(ascii: "k"): keys.append(.up)
            case UInt8(ascii: "j"): keys.append(.down)
            case UInt8(ascii: "h"): keys.append(.left)
            case UInt8(ascii: "l"): keys.append(.right)
            default: keys.append(.other)
            }
            index += 1
        }
        return keys
    }
}
