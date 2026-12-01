import Foundation

/// Where simflock keeps its files.
public struct Paths: Sendable, Equatable {
    /// Moves the state folder; meant for tests.
    public static let homeVariable = "SIMFLOCK_HOME"
    /// Replaces the config file's path. Test-only, like `SIMFLOCK_SIMCTL`, so a real config never
    /// reaches a test. Not documented for users.
    public static let configVariable = "SIMFLOCK_CONFIG"

    /// `~/Library/Application Support/simflock/`, or `$SIMFLOCK_HOME` when set and not empty.
    public let stateFolder: URL
    /// `~/.config/simflock/config.json`, or `$SIMFLOCK_CONFIG` when set and not empty.
    /// `SIMFLOCK_HOME` does not move it.
    public let configFile: URL

    public init(environment: some Environment) {
        let home = environment.homeDirectory
        if let override = environment.value(Self.homeVariable), !override.isEmpty {
            let expanded = (override as NSString).expandingTildeInPath
            stateFolder = URL(filePath: expanded, directoryHint: .isDirectory, relativeTo: environment.currentDirectory)
                .standardizedFileURL
        } else {
            stateFolder = home.appending(path: "Library/Application Support/simflock", directoryHint: .isDirectory)
        }
        if let override = environment.value(Self.configVariable), !override.isEmpty {
            let expanded = (override as NSString).expandingTildeInPath
            configFile = URL(filePath: expanded, directoryHint: .notDirectory, relativeTo: environment.currentDirectory)
                .standardizedFileURL
        } else {
            configFile = home.appending(path: ".config/simflock/config.json", directoryHint: .notDirectory)
        }
    }
}
