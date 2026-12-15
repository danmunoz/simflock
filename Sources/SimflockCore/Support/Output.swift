import Foundation

/// The output contract: exactly one compact JSON object, ending in a newline, per stream.
public enum Output {
    public static func successLine(_ value: JSONValue) -> String {
        value.compact + "\n"
    }

    public static func errorLine(_ error: SimflockError) -> String {
        error.json.compact + "\n"
    }

    /// Any error that reached the top without simflock choosing it becomes `internal`.
    public static func simflockError(for error: any Error) -> SimflockError {
        if let error = error as? SimflockError { return error }
        return SimflockError(.internal, message: "Unexpected error: \(String(describing: error))")
    }

    public static func writeStdout(_ text: String) {
        FileHandle.standardOutput.write(Data(text.utf8))
    }

    public static func writeStderr(_ text: String) {
        FileHandle.standardError.write(Data(text.utf8))
    }
}

public enum SimflockVersion {
    public static let current = "0.1.0-rc.2"

    /// The Mach-O section a build stamp is linked into (`-sectcreate __TEXT __stamp <file>`) by
    /// `Scripts/install-local.sh`: one line such as `build 88, 66d095e, 2026-11-27 14:45 UTC`.
    public static let stampSegment = "__TEXT"
    public static let stampSection = "__stamp"

    /// What `--version` prints: `current`, then ` (<stamp>)` when there is a stamp.
    public static func display(stamp: String?) -> String {
        let line = stamp?.split(whereSeparator: \.isNewline).first.map(String.init)?
            .trimmingCharacters(in: .whitespaces) ?? ""
        return line.isEmpty ? current : "\(current) (\(line))"
    }
}
