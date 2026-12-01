import Foundation

/// The process environment, home and working folder. Core reads them only through this.
public protocol Environment: Sendable {
    func value(_ name: String) -> String?
    var homeDirectory: URL { get }
    var currentDirectory: URL { get }
}

public struct SystemEnvironment: Environment {
    public init() {}

    public func value(_ name: String) -> String? {
        ProcessInfo.processInfo.environment[name]
    }

    /// `$HOME` when it is an absolute path, as Node-based agents read it (`os.homedir()`), so
    /// `setup` writes where they look; else the account's home folder.
    public var homeDirectory: URL {
        if let home = value("HOME"), home.hasPrefix("/") {
            return URL(filePath: home, directoryHint: .isDirectory)
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    public var currentDirectory: URL {
        URL(filePath: FileManager.default.currentDirectoryPath, directoryHint: .isDirectory)
    }
}
