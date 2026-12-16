import Darwin
import Foundation
import SimflockCore

/// The terminal forms of `setup` and `init`: raw mode with `ISIG` off, so Ctrl-C and Escape
/// arrive as keys, and the terminal is restored before anything else is printed. No
/// signal handler.
enum Terminal {
    /// True when stdin and stdout are both terminals.
    static var isInteractive: Bool { isatty(STDIN_FILENO) != 0 && isatty(STDOUT_FILENO) != 0 }

    /// The terminal's size from `ioctl(TIOCGWINSZ)` on stdout, else 80 by 24. Read it again on every draw.
    static var size: TerminalSize {
        var window = winsize()
        guard ioctl(STDOUT_FILENO, TIOCGWINSZ, &window) == 0, window.ws_col > 0, window.ws_row > 0 else { return .fallback }
        return TerminalSize(columns: Int(window.ws_col), rows: Int(window.ws_row))
    }

    /// The width a report text wraps at: the terminal's columns capped at 78; 78 when stdout is not a terminal.
    static var reportWidth: Int { TerminalFrame.width(columns: size.columns) }

    /// Colour when stdout is a terminal, `NO_COLOR` is unset or empty and `TERM` is not `dumb`.
    static var style: TerminalStyle {
        let environment = ProcessInfo.processInfo.environment
        return TerminalStyle(colour: TerminalStyle.colourEnabled(
            isTerminal: isatty(STDOUT_FILENO) != 0, noColor: environment["NO_COLOR"], term: environment["TERM"]
        ))
    }

    /// Draws `lines(size)` (the size read again each time) and passes each key to `handle` until it
    /// returns something but `.pending`. The cursor is hidden meanwhile; on every path, a thrown error
    /// included, the drawn lines are erased (so the caller can print a recap in their place), the
    /// cursor is shown and the terminal is restored. A failed read cancels. An ESC that ends a read
    /// waits 50 ms for the rest of an arrow sequence before it counts as Escape.
    static func form(lines: (TerminalSize) -> [String], handle: (TerminalKey) throws -> TerminalOutcome) throws -> TerminalOutcome {
        var saved = termios()
        guard tcgetattr(STDIN_FILENO, &saved) == 0 else { return .cancelled }
        var raw = saved
        raw.c_lflag &= ~tcflag_t(ICANON | ECHO | ISIG | IEXTEN)
        raw.c_iflag &= ~tcflag_t(IXON | ICRNL)
        withUnsafeMutablePointer(to: &raw.c_cc) { pointer in
            pointer.withMemoryRebound(to: cc_t.self, capacity: Int(NCCS)) { cc in
                cc[Int(VMIN)] = 1
                cc[Int(VTIME)] = 0
            }
        }
        tcsetattr(STDIN_FILENO, TCSAFLUSH, &raw)
        Output.writeStdout("\u{1B}[?25l")
        var drawn = 0
        defer {
            Output.writeStdout((drawn > 0 ? "\u{1B}[\(drawn)A\r\u{1B}[J" : "") + "\u{1B}[?25h")
            tcsetattr(STDIN_FILENO, TCSAFLUSH, &saved)
        }

        func draw() {
            let size = size
            var text = lines(size).flatMap { $0.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) }
                .map { TerminalText.truncate($0, to: size.columns) }
            // Never more than the screen holds, less one line so the last newline cannot scroll it:
            // a short terminal loses content from the bottom, not the closing rule and the hints.
            let limit = max(1, size.rows - 1)
            if text.count > limit {
                text = limit > 2 ? Array(text.prefix(limit - 2) + text.suffix(2)) : Array(text.prefix(limit))
            }
            let up = drawn > 0 ? "\u{1B}[\(drawn)A\r\u{1B}[J" : ""
            Output.writeStdout(up + text.joined(separator: "\n") + "\n")
            drawn = text.count
        }
        draw()
        while true {
            var bytes = readBytes()
            guard !bytes.isEmpty else { return .cancelled }
            while TerminalKeys.endsInLoneEscape(bytes) {
                let more = readBytes(waitingMilliseconds: 50)
                if more.isEmpty { break }
                bytes += more
            }
            for key in TerminalKeys.parse(bytes) {
                let outcome = try handle(key)
                if outcome != .pending { return outcome }
            }
            draw()
        }
    }

    /// What one read of stdin returns; with `waitingMilliseconds`, nothing when none arrives in time.
    /// Empty also means the read failed or stdin closed.
    private static func readBytes(waitingMilliseconds: Int32? = nil) -> [UInt8] {
        if let waitingMilliseconds {
            var descriptor = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
            guard poll(&descriptor, 1, waitingMilliseconds) > 0 else { return [] }
        }
        var buffer = [UInt8](repeating: 0, count: 64)
        let count = read(STDIN_FILENO, &buffer, buffer.count)
        return count > 0 ? Array(buffer[0..<count]) : []
    }

    /// Erases the last `count` printed lines (a recap line the user stepped back over).
    static func eraseLines(_ count: Int) {
        guard count > 0 else { return }
        Output.writeStdout("\u{1B}[\(count)A\r\u{1B}[J")
    }

    /// A yes-or-no question in cooked mode; Return gives `defaultYes`.
    static func ask(_ question: String, defaultYes: Bool = false) -> Bool {
        Output.writeStdout("\(question) \(defaultYes ? "[Y/n]" : "[y/N]") ")
        guard let answer = readLine()?.trimmingCharacters(in: .whitespaces).lowercased() else { return false }
        if answer.isEmpty { return defaultYes }
        return answer == "y" || answer == "yes"
    }

    /// A line of text in cooked mode; Return gives `default`.
    static func prompt(_ question: String, default value: String) -> String {
        Output.writeStdout("\(question) [\(value)]: ")
        guard let answer = readLine()?.trimmingCharacters(in: .whitespaces), !answer.isEmpty else { return value }
        return answer
    }
}
