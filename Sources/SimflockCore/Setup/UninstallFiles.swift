import Foundation

/// One file, link or folder `uninstall` removes, or lists and keeps.
public struct UninstallItem: Sendable, Equatable {
    /// `skill`, `hooks`, `hook_trust` (Codex's `/hooks` trust of simflock's hook), `sandbox`,
    /// `config`, `config_folder`, `state_folder`.
    public var item: String
    public var harness: Harness?
    public var path: URL
    /// `would_remove`, `removed`, `unchanged` (nothing of simflock's there), `left` (not
    /// simflock's, or other files in the folder: `found`, `kept`), `unreadable` and `failed`
    /// (`message`), `declined` (the owner said no in a terminal).
    public var result: String
    public var found: String?
    /// Files in a folder that are not simflock's: listed and kept, so the folder stays.
    public var kept: [String] = []
    public var message: String?
    /// The exact change, one line each, for the terminal.
    public var lines: [String] = []

    var pathText: String { path.path(percentEncoded: false).trimmingSuffix("/") }
}

/// The files `uninstall` removes and the ones it lists and keeps. It edits agent settings only
/// through `SetupRemover` (`.bak`, atomic write), and deletes only what simflock writes.
struct UninstallFiles {
    let files: AgentFiles
    let configFile: URL
    let stateFolder: URL
    /// The skill folder this simflock links (`SkillFolder.target`), or nil.
    let skillTarget: URL?
    let remover: SetupRemover

    init(_ dependencies: Dependencies) {
        let environment = dependencies.environment
        files = AgentFiles(home: environment.homeDirectory)
        configFile = dependencies.paths.configFile
        stateFolder = dependencies.paths.stateFolder
        skillTarget = SkillFolder.target(environment: environment, executableURL: dependencies.executableURL)
        remover = SetupRemover(dependencies)
    }

    // MARK: Skill links

    /// A link at an agent's skill path is simflock's when it points at this simflock's skill
    /// folder, or when its destination is gone and was a simflock skill folder by its path
    /// (`…/skills/simflock`: Homebrew's `share/simflock/skills/simflock`, a local install's, a
    /// clone's `skills/simflock`), as `brew uninstall` or a moved clone leaves it. Anything else is
    /// listed and kept.
    func skill(_ harness: Harness) -> UninstallItem {
        let url = files.skillLink(harness)
        var item = UninstallItem(item: "skill", harness: harness, path: url, result: "unchanged")
        switch SetupFiles.entry(at: url) {
        case .none:
            break
        case let .link(destination):
            if let reason = Self.isSimflocks(destination, from: url, target: skillTarget) {
                item.result = "would_remove"
                item.lines = ["remove the link \(url.path(percentEncoded: false)) (\(reason))"]
            } else {
                item.result = "left"
                item.found = "a link to \(destination), not simflock's skill folder"
            }
        case .folder:
            item.result = "left"
            item.found = "a folder, not a link"
        case .file:
            item.result = "left"
            item.found = "a file, not a link"
        }
        return item
    }

    /// Why a link with `destination` is simflock's, or nil when it is not.
    static func isSimflocks(_ destination: String, from link: URL, target: URL?) -> String? {
        if let target, SetupFiles.points(destination, from: link, at: target) { return "a link to \(destination)" }
        let resolved = URL(filePath: destination, relativeTo: link.deletingLastPathComponent()).standardizedFileURL
        let path = resolved.path(percentEncoded: false).trimmingSuffix("/")
        guard !FileManager.default.fileExists(atPath: path), path.hasSuffix("/skills/simflock") else { return nil }
        return "a link to \(destination), which does not exist"
    }

    func removeSkill(_ item: inout UninstallItem) {
        let path = item.pathText
        guard case let .link(destination) = SetupFiles.entry(at: item.path), Self.isSimflocks(destination, from: item.path, target: skillTarget) != nil
        else {
            item.result = "unchanged"
            return
        }
        if unlink(path) == 0 || errno == ENOENT {
            item.result = "removed"
        } else {
            item.result = "failed"
            item.message = "unlink \(path): \(String(cString: strerror(errno)))"
        }
    }

    // MARK: Agent settings

    /// The settings files `setup` writes, with the items in each.
    var settingsGroups: [(harness: Harness, items: [SetupItemID])] {
        [
            (.claude, [SetupItemID(.hooks, .claude), SetupItemID(.sandbox, .claude)]),
            (.codex, [SetupItemID(.hooks, .codex)]),
            (.codex, [SetupItemID(.sandbox, .codex)]),
        ]
    }

    /// What removing simflock's entries from one settings file would change. A file that does
    /// not read as `setup` expects is `unreadable`: setup refuses to edit it, and so does this.
    func settings(_ items: [SetupItemID]) -> [UninstallItem] {
        do {
            let plan = try remover.plan(items)
            return plan.entries.map { entry in
                UninstallItem(
                    item: entry.item.kind.rawValue, harness: entry.item.harness, path: entry.path,
                    result: entry.result == .wouldRemove ? "would_remove" : "unchanged", lines: entry.lines
                )
            }
        } catch {
            return items.map { item in
                UninstallItem(
                    item: item.kind.rawValue, harness: item.harness, path: remover.path(item), result: "unreadable",
                    message: error.message
                )
            }
        }
    }

    /// Plans the file again (it may have changed since) and writes it.
    func removeSettings(_ items: [SetupItemID]) -> [UninstallItem] {
        do {
            let done = try remover.apply(try remover.plan(items))
            return done.entries.map { entry in
                UninstallItem(
                    item: entry.item.kind.rawValue, harness: entry.item.harness, path: entry.path,
                    result: entry.result == .removed ? "removed" : "unchanged", lines: entry.lines
                )
            }
        } catch {
            let unreadable = error.extras.contains { $0.0 == "path" }
            return items.map { item in
                UninstallItem(
                    item: item.kind.rawValue, harness: item.harness, path: remover.path(item), result: unreadable ? "unreadable" : "failed",
                    message: error.message
                )
            }
        }
    }

    // MARK: Config file

    /// The config file and the `.bak` copy `setup` made of it (both simflock's alone), and their
    /// folder when it is `simflock` (`~/.config/simflock/`) and nothing else is in it. A config
    /// file moved elsewhere (`SIMFLOCK_CONFIG`) leaves its folder alone.
    func config() -> [UninstallItem] {
        let backup = URL(filePath: configFile.path(percentEncoded: false) + ".bak")
        var items: [UninstallItem] = []
        for url in [configFile, backup] {
            var file = UninstallItem(item: "config", harness: nil, path: url, result: "unchanged")
            if SetupFiles.entry(at: url) != .none {
                file.result = "would_remove"
                file.lines = ["delete \(file.pathText)"]
            } else if url == backup {
                continue
            }
            items.append(file)
        }
        guard let folder = configFolder else { return items }
        let ours = Set([configFile.lastPathComponent, backup.lastPathComponent])
        let others = Self.entries(folder).filter { !ours.contains($0) }
        var item = UninstallItem(item: "config_folder", harness: nil, path: folder, result: "would_remove")
        if !others.isEmpty {
            item.result = "left"
            item.kept = others.map { folder.appending(path: $0).path(percentEncoded: false) }
        }
        return items + [item]
    }

    var configFolder: URL? {
        let folder = configFile.deletingLastPathComponent()
        guard folder.lastPathComponent == "simflock", SetupFiles.entry(at: folder) == .folder else { return nil }
        return folder
    }

    /// The files first, then the folder.
    func removeConfig(_ item: inout UninstallItem) {
        guard item.result == "would_remove" else { return }
        let path = item.pathText
        if item.item == "config" {
            if unlink(path) == 0 || errno == ENOENT {
                item.result = "removed"
            } else {
                item.result = "failed"
                item.message = "unlink \(path): \(String(cString: strerror(errno)))"
            }
        } else if rmdir(path) == 0 || errno == ENOENT {
            item.result = "removed"
        } else {
            let code = errno
            let entries = Self.entries(item.path)
            if code == ENOTEMPTY, !entries.isEmpty {
                // Something was added since the listing: it stays, and the folder with it.
                item.result = "left"
                item.kept = entries.map { item.path.appending(path: $0).path(percentEncoded: false) }
            } else {
                item.result = "failed"
                item.message = "rmdir \(path): \(String(cString: strerror(code)))"
            }
        }
    }

    // MARK: State folder

    /// The files simflock writes in its state folder. Anything else there is listed and kept,
    /// and the folder with it: `SIMFLOCK_HOME` may name a folder that holds more.
    static let stateFiles: Set<String> = [
        StateStore.stateFileName, StateStore.lockFileName, StateStore.temporaryFileName, EventLog.fileName, EventLog.rotatedFileName,
        TraceLog.fileName, TraceLog.rotatedFileName,
    ]
    static let profilesFolder = "profiles"

    /// A profile, or a profile writer's temporary file.
    static func isProfile(_ name: String) -> Bool {
        ServiceSet.allCases.contains { set in
            name == "\(set.rawValue).json" || (name.hasPrefix(".\(set.rawValue).json.") && name.hasSuffix(".tmp"))
        }
    }

    /// The paths in the state folder that are not simflock's.
    func strangers() -> [String] {
        var found: [String] = []
        for name in Self.entries(stateFolder) where !Self.stateFiles.contains(name) {
            let url = stateFolder.appending(path: name)
            if name == Self.profilesFolder, SetupFiles.entry(at: url) == .folder {
                found += Self.entries(url).filter { !Self.isProfile($0) }.map { url.appending(path: $0).path(percentEncoded: false) }
            } else {
                found.append(url.path(percentEncoded: false))
            }
        }
        return found
    }

    /// Whether the state folder holds a file of simflock's.
    var hasStateFiles: Bool {
        Self.entries(stateFolder).contains { name in
            if Self.stateFiles.contains(name) { return true }
            let url = stateFolder.appending(path: name)
            return name == Self.profilesFolder && SetupFiles.entry(at: url) == .folder && Self.entries(url).contains(where: Self.isProfile)
        }
    }

    /// `would_remove` when there is anything of simflock's to delete in it, the empty folder
    /// included; with `kept`, simflock's files go and the folder stays with those. `left` when it
    /// holds only what is not simflock's.
    func stateFolderItem() -> UninstallItem {
        var item = UninstallItem(item: "state_folder", harness: nil, path: stateFolder, result: "unchanged")
        guard SetupFiles.entry(at: stateFolder) == .folder else { return item }
        item.kept = strangers()
        if item.kept.isEmpty {
            item.result = "would_remove"
        } else if hasStateFiles {
            item.result = "would_remove"
            item.lines = ["delete simflock's files in it; the folder stays, with what is kept"]
        } else {
            item.result = "left"
        }
        return item
    }

    /// Deletes simflock's files in the state folder, then the folder when that empties it:
    /// `removed`, with `kept` when the folder stays for what is not simflock's. Call it with the
    /// state lock held: the lock file goes too, and the lock with the process.
    func removeStateFolder(_ item: inout UninstallItem) {
        var failures: [String] = []
        func remove(_ url: URL) {
            let path = url.path(percentEncoded: false)
            if unlink(path) != 0, errno != ENOENT { failures.append("unlink \(path): \(String(cString: strerror(errno)))") }
        }
        for name in Self.entries(stateFolder) {
            let url = stateFolder.appending(path: name)
            if Self.stateFiles.contains(name) {
                remove(url)
            } else if name == Self.profilesFolder, SetupFiles.entry(at: url) == .folder {
                for profile in Self.entries(url) where Self.isProfile(profile) { remove(url.appending(path: profile)) }
                if Self.entries(url).isEmpty { rmdir(url.path(percentEncoded: false)) }
            }
        }
        item.kept = strangers()
        item.lines = []
        let path = stateFolder.path(percentEncoded: false)
        if !failures.isEmpty {
            item.result = "failed"
            item.message = failures.joined(separator: "; ")
        } else if !item.kept.isEmpty || rmdir(path) == 0 || errno == ENOENT {
            item.result = "removed"
        } else {
            // Another simflock wrote to it meanwhile (a new lock file, a trace line), or the
            // folder cannot be removed: not done.
            let code = errno
            let now = Self.entries(stateFolder)
            item.result = "failed"
            item.message = "rmdir \(path): \(String(cString: strerror(code)))"
                + (now.isEmpty ? "" : " (it now holds \(now.joined(separator: ", ")))")
        }
    }

    static func entries(_ folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []).sorted()
    }
}
