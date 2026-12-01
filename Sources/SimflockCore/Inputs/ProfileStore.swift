import Foundation

/// Writes each set's SimSlim profile as `profiles/<set>.json` in the state folder, on demand.
/// A file that already holds the built-in profile is left alone; any other content is replaced.
/// Each writer renames its own temporary file into place, so concurrent writers need no lock.
public struct ProfileStore: Sendable {
    public let folder: URL

    public init(paths: Paths) {
        folder = paths.stateFolder.appending(path: "profiles", directoryHint: .isDirectory)
    }

    public func url(for set: ServiceSet) -> URL {
        folder.appending(path: "\(set.rawValue).json", directoryHint: .notDirectory)
    }

    /// The profile file of `set`, written first when it is missing or differs from the catalog.
    @discardableResult
    public func ensure(_ set: ServiceSet) throws(SimflockError) -> URL {
        let target = url(for: set)
        let wanted = set.profile.fileContents
        if let current = try? Data(contentsOf: target), Array(current) == wanted { return target }
        try createFolder()
        let temporary = folder.appending(path: ".\(set.rawValue).json.\(UUID().uuidString).tmp").path(percentEncoded: false)
        let fd = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw SandboxErrors.stateFolder("open", path: temporary, errno: errno) }
        do throws(SimflockError) {
            defer { close(fd) }
            try StateFiles.writeAll(wanted, to: fd, path: temporary)
            guard fsync(fd) == 0 else { throw SandboxErrors.stateFolder("fsync", path: temporary, errno: errno) }
            guard rename(temporary, target.path(percentEncoded: false)) == 0 else {
                throw SandboxErrors.stateFolder("rename", path: temporary, errno: errno)
            }
        } catch {
            unlink(temporary)
            throw error
        }
        return target
    }

    private func createFolder() throws(SimflockError) {
        do {
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
        } catch {
            let code = ((error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError)
                .flatMap { $0.domain == NSPOSIXErrorDomain ? Int32($0.code) : nil } ?? EIO
            throw SandboxErrors.stateFolder("mkdir", path: folder.path(percentEncoded: false), errno: code)
        }
    }
}
