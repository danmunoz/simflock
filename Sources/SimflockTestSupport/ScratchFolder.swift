import Foundation

/// A temporary folder for one test, created at once under its physical path (`/private/var/…`,
/// not `/var/…`) and removed when the test ends.
public final class ScratchFolder: @unchecked Sendable {
    /// The physical path, as `realpath` gives it.
    public let path: String
    public var url: URL { URL(filePath: path, directoryHint: .isDirectory) }

    public init(prefix: String = "simflock-test") {
        let logical = FileManager.default.temporaryDirectory.appending(path: "\(prefix)-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: logical, withIntermediateDirectories: true)
        let resolved = realpath(logical.path(percentEncoded: false), nil)!
        path = String(cString: resolved)
        free(resolved)
    }

    deinit { try? FileManager.default.removeItem(atPath: path) }

    /// `path` joined with a relative path.
    public func path(_ relative: String) -> String {
        relative.isEmpty ? path : path + "/" + relative
    }

    public func url(_ relative: String) -> URL { URL(filePath: path(relative)) }

    /// Creates a folder and its parents; returns its path.
    @discardableResult
    public func folder(_ relative: String) -> String {
        try! FileManager.default.createDirectory(atPath: path(relative), withIntermediateDirectories: true)
        return path(relative)
    }

    /// Writes a text file, creating its folder; returns its path.
    @discardableResult
    public func write(_ relative: String, _ text: String) -> String {
        let target = path(relative)
        folder((relative as NSString).deletingLastPathComponent)
        try! Data(text.utf8).write(to: URL(filePath: target))
        return target
    }

    /// A symbolic link at `relative` pointing to `destination`.
    public func link(_ relative: String, to destination: String) {
        try! FileManager.default.createSymbolicLink(atPath: path(relative), withDestinationPath: destination)
    }
}
