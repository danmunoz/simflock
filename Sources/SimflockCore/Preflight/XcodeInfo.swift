import Foundation

/// The Xcode simflock's `simctl` calls follow, for `doctor`: simflock never sets
/// `DEVELOPER_DIR`, it uses the caller's, else the one `xcode-select` chose.
public struct XcodeInfo: Sendable, Equatable {
    /// `/Applications/Xcode.app/Contents/Developer`
    public var developerDirectory: String
    /// `27.2`, or nil when the folder has no `version.plist` beside it (the Command Line Tools).
    public var version: String?
    /// True when `DEVELOPER_DIR` named it, false when `xcode-select -p` did.
    public var fromEnvironment: Bool

    public init(developerDirectory: String, version: String?, fromEnvironment: Bool) {
        self.developerDirectory = developerDirectory
        self.version = version
        self.fromEnvironment = fromEnvironment
    }

    static let selectTimeout = 10.0

    /// Nil when neither names a folder: `doctor` then shows no Xcode, and the `simctl` check
    /// says what is wrong.
    public static func read(_ dependencies: Dependencies) -> XcodeInfo? {
        let variable = dependencies.childEnvironment?["DEVELOPER_DIR"] ?? dependencies.environment.value("DEVELOPER_DIR")
        if let variable, variable.hasPrefix("/") {
            return XcodeInfo(developerDirectory: variable, version: version(developerDirectory: variable), fromEnvironment: true)
        }
        let request = ProcessRequest(
            executable: URL(filePath: "/usr/bin/xcode-select"), arguments: ["-p"], environment: dependencies.childEnvironment,
            timeout: selectTimeout
        )
        guard let result = try? dependencies.runner.run(request), result.succeeded else { return nil }
        let lines = result.stdoutText.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        guard lines.count == 1, let folder = lines.first, folder.hasPrefix("/") else { return nil }
        return XcodeInfo(developerDirectory: folder, version: version(developerDirectory: folder), fromEnvironment: false)
    }

    /// `CFBundleShortVersionString` of `<Xcode.app>/Contents/version.plist`.
    static func version(developerDirectory: String) -> String? {
        let file = URL(filePath: developerDirectory, directoryHint: .isDirectory).deletingLastPathComponent()
            .appending(path: "version.plist", directoryHint: .notDirectory)
        guard let data = try? Data(contentsOf: file),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return nil }
        return plist["CFBundleShortVersionString"] as? String
    }
}
