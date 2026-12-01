import Foundation

/// Reads and writes the files and links `setup` changes: a file is copied to `<file>.bak`, written
/// to a temporary file in its folder and renamed into place, so an agent reading it never sees
/// half of it.
public enum SetupFiles {
    /// The text of `url`, or nil when it does not exist.
    public static func read(_ url: URL) throws(SimflockError) -> String? {
        let path = url.path(percentEncoded: false)
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        guard let data = FileManager.default.contents(atPath: path) else {
            throw writeError("read", path: path, errno: access(path, R_OK) == 0 ? EIO : errno)
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw SimflockError(.setup, message: "\(path) is not UTF-8 text. simflock setup changed nothing; fix the file and run it again.")
        }
        return text
    }

    /// Writes `text` to `url`: the old file to `<file>.bak` first (unless `backup` is false), then
    /// a temporary file renamed into place. A new file gets mode 0644 and its folder is created.
    /// A symbolic link stays one: the file it points at is written, so a settings file kept in a
    /// dotfiles folder is not cut off from it. The `.bak` stays beside the link.
    public static func write(_ text: String, to url: URL, backup: Bool = true) throws(SimflockError) {
        let linkPath = url.path(percentEncoded: false)
        let path = try target(of: linkPath)
        let folder = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        try makeFolder(folder)
        var mode: mode_t = 0o644
        var info = stat()
        if lstat(path, &info) == 0 {
            mode = info.st_mode & 0o7777
            if backup {
                let copy = linkPath + ".bak"
                unlink(copy)
                guard copyfile(path, copy, nil, copyfile_flags_t(COPYFILE_ALL)) == 0 else {
                    throw writeError("copy to .bak", path: path, errno: errno)
                }
            }
        }
        let temporary = "\(folder)/.\(name).simflock-\(UUID().uuidString).tmp"
        let fd = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode)
        guard fd >= 0 else { throw writeError("open", path: temporary, errno: errno) }
        do throws(SimflockError) {
            defer { close(fd) }
            fchmod(fd, mode)
            try StateFiles.writeAll(Array(text.utf8), to: fd, path: temporary)
            guard fsync(fd) == 0 else { throw writeError("fsync", path: temporary, errno: errno) }
            guard rename(temporary, path) == 0 else { throw writeError("rename", path: temporary, errno: errno) }
        } catch {
            unlink(temporary)
            throw error
        }
    }

    /// The file a write to `path` lands in: what a symbolic link at `path` points at, followed to
    /// the end, else `path` itself.
    static func target(of path: String) throws(SimflockError) -> String {
        var current = path
        for _ in 0..<32 {
            var info = stat()
            guard lstat(current, &info) == 0, info.st_mode & S_IFMT == S_IFLNK else { return current }
            guard let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: current) else {
                throw writeError("read the link", path: current, errno: errno)
            }
            current = destination.hasPrefix("/")
                ? destination : ((current as NSString).deletingLastPathComponent as NSString).appendingPathComponent(destination)
        }
        throw writeError("follow the link", path: path, errno: ELOOP)
    }

    /// What is at a skill link's path.
    public enum Entry: Sendable, Equatable {
        case none
        case link(String)
        case folder
        case file
    }

    public static func entry(at url: URL) -> Entry {
        let path = url.path(percentEncoded: false)
        var info = stat()
        guard lstat(path, &info) == 0 else { return .none }
        switch info.st_mode & S_IFMT {
        case S_IFLNK:
            return .link((try? FileManager.default.destinationOfSymbolicLink(atPath: path)) ?? "")
        case S_IFDIR:
            return .folder
        default:
            return .file
        }
    }

    /// Does a link's destination (absolute, or relative to its folder) name `target`?
    public static func points(_ destination: String, from link: URL, at target: URL) -> Bool {
        let resolved = URL(filePath: destination, relativeTo: link.deletingLastPathComponent()).standardizedFileURL
        return resolved.path(percentEncoded: false).trimmingSuffix("/") == target.standardizedFileURL.path(percentEncoded: false).trimmingSuffix("/")
    }

    /// Links `url` to `target`. Another link there is replaced; a folder or file is moved to
    /// `<path>.bak` first, never deleted.
    public static func link(_ url: URL, to target: URL) throws(SimflockError) {
        let path = url.path(percentEncoded: false)
        try makeFolder(url.deletingLastPathComponent().path(percentEncoded: false))
        switch entry(at: url) {
        case .none:
            break
        case .link:
            guard unlink(path) == 0 else { throw writeError("unlink", path: path, errno: errno) }
        case .folder, .file:
            let backup = path + ".bak"
            guard entry(at: URL(filePath: backup)) == .none else {
                throw SimflockError(
                    .setup,
                    message: "\(path) is in the way and \(backup) exists, so simflock setup cannot move it aside. "
                        + "Move one of them, then run it again."
                )
            }
            guard rename(path, backup) == 0 else { throw writeError("rename", path: path, errno: errno) }
        }
        guard symlink(target.path(percentEncoded: false).trimmingSuffix("/"), path) == 0 else { throw writeError("symlink", path: path, errno: errno) }
    }

    static func makeFolder(_ path: String) throws(SimflockError) {
        do {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        } catch {
            let code = ((error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError)
                .flatMap { $0.domain == NSPOSIXErrorDomain ? Int32($0.code) : nil } ?? EIO
            throw writeError("mkdir", path: path, errno: code)
        }
    }

    /// `sandboxed` when the sandbox refused it (setup writes outside the workspace), else `internal`.
    static func writeError(_ operation: String, path: String, errno code: Int32) -> SimflockError {
        let reason = String(cString: strerror(code))
        switch code {
        case EACCES, EPERM, EROFS:
            return SimflockError(
                .sandboxed,
                message: "simflock setup cannot write \(path) (\(operation): \(reason)). It writes outside the workspace: "
                    + "run the same command outside the sandbox, with the owner's approval."
            )
        default:
            return SimflockError(.internal, message: "\(operation) \(path) failed: \(reason).")
        }
    }
}

extension String {
    func trimmingSuffix(_ suffix: String) -> String {
        hasSuffix(suffix) && count > suffix.count ? String(dropLast(suffix.count)) : self
    }
}
