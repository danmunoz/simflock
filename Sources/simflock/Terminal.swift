import Darwin
import Foundation
import SimflockCore

/// The terminal forms of `setup` and `init`: raw mode with `ISIG` off, so Ctrl-C and Escape
/// arrive as keys that cancel, and the terminal is restored before anything else is printed. No
/// signal handler.
enum Terminal {
    /// True when stdin and stdout are both terminals.
    static var isInteractive: Bool { isatty(STDIN_FILENO) != 0 && isatty(STDOUT_FILENO) != 0 }

    /// Draws `lines()` and passes each key to `handle` until it confirms or cancels; the terminal
    /// is restored on every path. A failed read cancels.
    static func form(lines: () -> [String], handle: (TerminalKey) throws -> TerminalOutcome) throws -> TerminalOutcome {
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
        defer { tcsetattr(STDIN_FILENO, TCSAFLUSH, &saved) }

        var drawn = 0
        func draw() {
            let text = lines().joined(separator: "\n")
            let up = drawn > 0 ? "\u{1B}[\(drawn)A\r\u{1B}[J" : ""
            Output.writeStdout(up + text + "\n")
            drawn = text.split(separator: "\n", omittingEmptySubsequences: false).count
        }
        draw()
        var buffer = [UInt8](repeating: 0, count: 16)
        while true {
            let count = read(STDIN_FILENO, &buffer, buffer.count)
            guard count > 0 else { return .cancelled }
            for key in TerminalKeys.parse(Array(buffer[0..<count])) {
                let outcome = try handle(key)
                if outcome != .pending { return outcome }
            }
            draw()
        }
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
