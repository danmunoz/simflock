import Foundation

/// The process environment, home and working folder. Core reads them only through this.
public protocol Environment: Sendable {
    func value(_ name: String) -> String?
    var homeDirectory: URL { get }
    var currentDirectory: URL { get }
}

public struct SystemEnvironment: Environment {
    /// Whether the test-only variables below are read. Only debug builds read them.
    public let readsTestVariables: Bool

    public init(readsTestVariables: Bool = SystemEnvironment.isDebugBuild) {
        self.readsTestVariables = readsTestVariables
    }

    #if DEBUG
    public static let isDebugBuild = true
    #else
    public static let isDebugBuild = false
    #endif

    /// The variables tests use to replace the tools simflock runs, the skill it links, where it
    /// keeps its files and its limits, and to make a real `uninstall` from inside an agent
    /// session. A release build ignores them: `setup --sandbox` lets agents run simflock outside
    /// their sandbox, so a variable naming a program to run would let anything out with it, and
    /// one that says "the owner is calling" would let an agent uninstall.
    public static let testVariables: Set<String> = [
        Simctl.overrideVariable, SimSlim.overrideVariable, SkillFolder.overrideVariable,
        Paths.homeVariable, Paths.configVariable, Timing.overrideVariable,
        SystemMemory.overrideVariable, SystemMemoryPressure.overrideVariable, AgentDetection.applicationsVariable,
        UninstallCommand.ownerOverrideVariable,
    ]

    public func value(_ name: String) -> String? {
        if !readsTestVariables, Self.testVariables.contains(name) { return nil }
        return ProcessInfo.processInfo.environment[name]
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
