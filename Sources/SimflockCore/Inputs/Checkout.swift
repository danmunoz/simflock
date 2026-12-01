import Foundation

/// The checkout a caller works in and its project.
///
/// Reads git's files itself and never runs `git`, since an agent's sandbox may refuse to spawn
/// it. Finds what `git rev-parse --show-toplevel` and `--git-common-dir` would print. Does not
/// read `GIT_DIR`, `GIT_WORK_TREE` or `GIT_CEILING_DIRECTORIES`.
public struct Checkout: Sendable, Equatable {
    /// The physical path of the checkout: a working tree's top level, else the working folder.
    public var root: String
    /// The project derived from the layout, before a manifest's `name`.
    public var project: String
    /// The main worktree of the repository, where a checkout without its own manifest looks for
    /// one. Nil outside git and for a bare repository, which has none.
    public var mainWorktree: String?
    /// The physical path of the repository's common git folder; nil outside git.
    public var gitCommonDir: String?
    /// True when `root` is a working tree's top level, false when it is the working folder.
    public var isWorkingTree: Bool

    public init(root: String, project: String, mainWorktree: String?, gitCommonDir: String?, isWorkingTree: Bool) {
        self.root = root
        self.project = project
        self.mainWorktree = mainWorktree
        self.gitCommonDir = gitCommonDir
        self.isWorkingTree = isWorkingTree
    }

    /// The checkout of `directory`, usually the caller's working folder.
    public static func find(from directory: URL) throws(SimflockError) -> Checkout {
        let given = directory.path(percentEncoded: false)
        guard let start = GitFiles.realPath(given) else {
            throw SimflockError(.usage, message: "The working folder \(given) does not exist. Run simflock from inside the checkout.")
        }
        guard let found = GitFiles.discover(from: start) else {
            return Checkout(
                root: start, project: GitFiles.lastComponent(start), mainWorktree: nil, gitCommonDir: nil, isWorkingTree: false
            )
        }
        let common = GitFiles.commonDir(of: found.gitDir)
        let bare = GitFiles.coreFlag("bare", in: common)
        // A gitdir with `commondir` is a linked worktree's, so it is a working tree even in a bare
        // repository. A bare repository reached through a `.git` file (`<proj>/.bare` layout) is not.
        let isWorkingTree = found.top != nil && (found.gitDir != common || !bare)
        var main: String?
        if let worktree = GitFiles.coreValue("worktree", in: common) {
            main = GitFiles.realPath(GitFiles.resolve(worktree, against: common))
        } else if !bare, GitFiles.lastComponent(common) == ".git" {
            main = GitFiles.parent(common)
        }
        return Checkout(
            root: isWorkingTree ? found.top! : start,
            project: projectName(commonDir: common, mainWorktree: main),
            mainWorktree: main,
            gitCommonDir: common,
            isWorkingTree: isWorkingTree
        )
    }

    /// The project of a repository from its common git folder:
    /// - a submodule's common folder is inside `<x>/.git/modules/` (or a bare superproject's
    ///   `modules/`, or a linked worktree's `worktrees/<wt>/modules/`): the superproject's
    ///   project, from the outermost one;
    /// - `<main>/.git`: the main worktree's folder name;
    /// - `<proj>/.bare`: the name of the folder that holds it;
    /// - a separate git folder with `core.worktree`: that worktree's folder name;
    /// - a bare repository `proj.git`: its name without `.git`; without the suffix, its name.
    public static func projectName(commonDir: String, mainWorktree: String?) -> String {
        if let owner = superprojectGitDir(of: commonDir) {
            return projectName(commonDir: owner, mainWorktree: nil)
        }
        let last = GitFiles.lastComponent(commonDir)
        if last == ".git" || last == ".bare" { return GitFiles.lastComponent(GitFiles.parent(commonDir)) }
        if let mainWorktree { return GitFiles.lastComponent(mainWorktree) }
        if last.hasSuffix(".git"), last.count > 4 { return String(last.dropLast(4)) }
        return last
    }

    /// The superproject's git folder when `commonDir` is a submodule's: the path before the first
    /// `modules` component that follows a git folder (`.git`, `.bare`, `*.git`), with a trailing
    /// `worktrees/<wt>` removed.
    static func superprojectGitDir(of commonDir: String) -> String? {
        let parts = commonDir.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        for index in parts.indices where parts[index] == "modules" && index > 0 {
            var ownerEnd = index - 1
            if ownerEnd >= 2, parts[ownerEnd - 1] == "worktrees" { ownerEnd -= 2 }
            let owner = parts[ownerEnd]
            guard owner == ".git" || owner == ".bare" || (owner.hasSuffix(".git") && owner.count > 4) else { continue }
            let path = parts[...ownerEnd].joined(separator: "/")
            return path.isEmpty ? nil : path
        }
        return nil
    }
}

/// Reading git's layout on disk.
enum GitFiles {
    struct Found {
        /// The physical git folder.
        var gitDir: String
        /// The folder holding the `.git` that led to it; nil when the walk started inside a git
        /// folder (a bare repository or `.git` itself), which has no top level.
        var top: String?
    }

    /// Walks up from `start` as git does: the first folder with a `.git` folder or `.git` file,
    /// or that is itself a git folder. A `.git` file that does not lead to a git folder ends the
    /// walk with nothing, as git fails there too.
    static func discover(from start: String) -> Found? {
        var folder = start
        while true {
            let dotGit = join(folder, ".git")
            switch kind(dotGit) {
            case .directory where isGitDir(dotGit):
                return Found(gitDir: realPath(dotGit) ?? dotGit, top: folder)
            case .file:
                guard let target = gitFileTarget(dotGit), let real = realPath(resolve(target, against: folder)),
                      isGitDir(real)
                else { return nil }
                return Found(gitDir: real, top: folder)
            default:
                break
            }
            if isGitDir(folder) { return Found(gitDir: folder, top: nil) }
            if folder == "/" { return nil }
            folder = parent(folder)
        }
    }

    /// What `commondir` names, else the git folder itself.
    static func commonDir(of gitDir: String) -> String {
        guard let text = try? String(contentsOfFile: join(gitDir, "commondir"), encoding: .utf8) else { return gitDir }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return gitDir }
        return realPath(resolve(value, against: gitDir)) ?? gitDir
    }

    /// A folder git would take as a git folder: a `HEAD` file and either `commondir` (a linked
    /// worktree's) or `objects` and `refs`.
    static func isGitDir(_ path: String) -> Bool {
        guard kind(join(path, "HEAD")) == .file else { return false }
        if kind(join(path, "commondir")) == .file { return true }
        return kind(join(path, "objects")) == .directory && kind(join(path, "refs")) == .directory
    }

    /// The path in a `.git` file (`gitdir: <path>`).
    static func gitFileTarget(_ file: String) -> String? {
        guard let text = try? String(contentsOfFile: file, encoding: .utf8) else { return nil }
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        guard line.hasPrefix("gitdir:") else { return nil }
        let value = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
        return value.isEmpty ? nil : value
    }

    /// A `[core]` value from the git folder's `config`; the last one wins, as in git. Includes
    /// are not followed.
    static func coreValue(_ key: String, in gitDir: String) -> String? {
        guard let text = try? String(contentsOfFile: join(gitDir, "config"), encoding: .utf8) else { return nil }
        var section = ""
        var found: String?
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                let inside = line.dropFirst().prefix { $0 != "]" }
                section = inside.split(separator: " ").first.map { $0.lowercased() } ?? ""
                continue
            }
            guard section == "core", !line.hasPrefix("#"), !line.hasPrefix(";") else { continue }
            let pieces = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard let name = pieces.first, name.lowercased() == key.lowercased() else { continue }
            found = pieces.count == 2 ? unquote(pieces[1]) : "true"
        }
        return found
    }

    static func coreFlag(_ key: String, in gitDir: String) -> Bool {
        guard let value = coreValue(key, in: gitDir)?.lowercased() else { return false }
        return ["true", "yes", "on", "1"].contains(value)
    }

    private static func unquote(_ value: String) -> String {
        var out = ""
        var quoted = false
        for character in value {
            if character == "\"" { quoted.toggle(); continue }
            if !quoted, character == "#" || character == ";" { break }
            out.append(character)
        }
        return out.trimmingCharacters(in: .whitespaces)
    }

    enum Kind { case missing, file, directory, other }

    static func kind(_ path: String) -> Kind {
        var info = stat()
        guard stat(path, &info) == 0 else { return .missing }
        switch info.st_mode & S_IFMT {
        case S_IFREG: return .file
        case S_IFDIR: return .directory
        default: return .other
        }
    }

    /// `realpath(3)`: symlinks resolved, `/tmp` read as `/private/tmp`. Nil when it does not exist.
    static func realPath(_ path: String) -> String? {
        guard let resolved = Darwin.realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    static func resolve(_ path: String, against folder: String) -> String {
        path.hasPrefix("/") ? path : join(folder, path)
    }

    static func join(_ folder: String, _ name: String) -> String {
        folder.hasSuffix("/") ? folder + name : folder + "/" + name
    }

    static func parent(_ path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return path }
        let head = String(path[..<slash])
        return head.isEmpty ? "/" : head
    }

    static func lastComponent(_ path: String) -> String {
        guard path != "/" else { return "/" }
        return path.split(separator: "/").last.map(String.init) ?? path
    }
}
