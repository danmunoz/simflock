import Foundation
import SimflockCore
import SimflockTestSupport
import Testing

/// Scratch repositories built with the real `git` in a temporary folder, read by `Checkout`,
/// which does not run `git`. Where git has a top level, `Checkout` must agree with
/// `git rev-parse --show-toplevel` and `--git-common-dir`.
@Suite(.serialized) struct CheckoutGitTests {
    let scratch = ScratchFolder(prefix: "simflock-git")

    /// Runs git with no user or system config, so hooks, signing and templates of this Mac do not
    /// apply. Fails the test on a non-zero exit unless `allowFailure`.
    @discardableResult
    func git(_ arguments: [String], in relative: String = "", allowFailure: Bool = false) throws -> (status: Int32, out: String) {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/git")
        process.arguments = ["-c", "protocol.file.allow=always", "-c", "init.defaultBranch=main"] + arguments
        process.currentDirectoryURL = URL(filePath: scratch.path(relative), directoryHint: .isDirectory)
        process.environment = [
            "PATH": "/usr/bin:/bin", "HOME": scratch.path, "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.invalid",
            "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.invalid",
        ]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        if !allowFailure {
            #expect(process.terminationStatus == 0, "git \(arguments.joined(separator: " ")) in \(relative)")
        }
        return (process.terminationStatus, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    func repository(_ relative: String) throws {
        scratch.folder(relative)
        try git(["init", "-q"], in: relative)
        try git(["commit", "-q", "--allow-empty", "-m", "init"], in: relative)
    }

    func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// `Checkout` from `relative` (or an absolute path), checked against the expected root and
    /// project, and against git itself.
    func expect(
        _ relative: String, root: String, project: String, sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        let given = relative.hasPrefix("/") ? relative : scratch.path(relative)
        let checkout = try Checkout.find(from: URL(filePath: given, directoryHint: .isDirectory))
        #expect(checkout.root == scratch.path(root), sourceLocation: sourceLocation)
        #expect(checkout.project == project, sourceLocation: sourceLocation)
        let top = try git(["-C", given, "rev-parse", "--show-toplevel"], allowFailure: true)
        if top.status == 0 {
            #expect(checkout.isWorkingTree, sourceLocation: sourceLocation)
            #expect(realPath(top.out) == checkout.root, "git's top level", sourceLocation: sourceLocation)
        } else {
            #expect(!checkout.isWorkingTree, sourceLocation: sourceLocation)
            #expect(checkout.root == realPath(given), sourceLocation: sourceLocation)
        }
        let common = try git(["-C", given, "rev-parse", "--path-format=absolute", "--git-common-dir"], allowFailure: true)
        #expect(
            checkout.gitCommonDir == (common.status == 0 ? realPath(common.out) : nil), "git's common dir",
            sourceLocation: sourceLocation
        )
    }

    @Test func plainCloneAndADeepSubfolder() throws {
        try repository("src")
        try git(["clone", "-q", scratch.path("src"), "app"])
        scratch.folder("app/Sources/App/Views")
        try expect("app", root: "app", project: "app")
        try expect("app/Sources/App/Views", root: "app", project: "app")
    }

    @Test func linkedWorktrees() throws {
        try repository("main-repo")
        try git(["worktree", "add", "-q", "-b", "feature", "../wt-feature"], in: "main-repo")
        try git(["worktree", "add", "-q", "-b", "agent", ".claude/worktrees/agent-x"], in: "main-repo")
        try expect("wt-feature", root: "wt-feature", project: "main-repo")
        try expect("main-repo/.claude/worktrees/agent-x", root: "main-repo/.claude/worktrees/agent-x", project: "main-repo")
        let worktree = try Checkout.find(from: scratch.url("wt-feature"))
        #expect(worktree.mainWorktree == scratch.path("main-repo"))
    }

    @Test func submodulesInTheMainAndALinkedWorktree() throws {
        try repository("libfoo")
        try repository("main-repo")
        try git(["submodule", "add", "-q", scratch.path("libfoo"), "modules/libfoo"], in: "main-repo")
        try git(["commit", "-q", "-m", "submodule"], in: "main-repo")
        try expect("main-repo/modules/libfoo", root: "main-repo/modules/libfoo", project: "main-repo")
        try git(["worktree", "add", "-q", "-b", "feature", "../wt"], in: "main-repo")
        try git(["submodule", "update", "--init", "-q"], in: "wt")
        try expect("wt/modules/libfoo", root: "wt/modules/libfoo", project: "main-repo")
    }

    @Test func bareRepositoryWithAWorktreeBesideIt() throws {
        try repository("src")
        try git(["clone", "-q", "--bare", scratch.path("src"), "bare-proj.git"])
        try git(["worktree", "add", "-q", "../bwt", "main"], in: "bare-proj.git")
        try expect("bwt", root: "bwt", project: "bare-proj")
        try expect("bare-proj.git", root: "bare-proj.git", project: "bare-proj")
    }

    @Test func bareLayoutWithWorktrees() throws {
        try repository("src")
        scratch.folder("bare-layout")
        try git(["clone", "-q", "--bare", scratch.path("src"), ".bare"], in: "bare-layout")
        scratch.write("bare-layout/.git", "gitdir: ./.bare\n")
        try git(["worktree", "add", "-q", "wt-a", "main"], in: "bare-layout")
        try git(["worktree", "add", "-q", "-b", "b", "wt-b"], in: "bare-layout")
        try expect("bare-layout/wt-a", root: "bare-layout/wt-a", project: "bare-layout")
        try expect("bare-layout/wt-b", root: "bare-layout/wt-b", project: "bare-layout")
        try expect("bare-layout", root: "bare-layout", project: "bare-layout")
    }

    @Test func pathsThroughASymlink() throws {
        try repository("repos/app")
        scratch.folder("repos/app/Sources")
        scratch.link("shortcut", to: scratch.path("repos"))
        try expect("shortcut/app/Sources", root: "repos/app", project: "app")
        scratch.folder("plain/inner")
        scratch.link("alias", to: scratch.path("plain"))
        try expect("alias/inner", root: "plain/inner", project: "inner")
        // `/tmp` and `/private/tmp` are one folder.
        let logical = scratch.path("repos/app").replacingOccurrences(of: "/private/var/", with: "/var/")
        try expect(logical, root: "repos/app", project: "app")
    }

    @Test func folderThatIsNotARepository() throws {
        scratch.folder("plain/folder")
        try expect("plain/folder", root: "plain/folder", project: "folder")
    }

    /// Created as NFC, entered as NFD: the checkout is the stored name, as git reports it.
    @Test func unicodeFolderEnteredInAnotherNormalization() throws {
        try repository("Prøjekt ünï café 日本/my repo")
        let decomposed = scratch.path("Prøjekt ünï café 日本/my repo").decomposedStringWithCanonicalMapping
        try expect(decomposed, root: "Prøjekt ünï café 日本/my repo", project: "my repo")
        // Swift compares strings by canonical equivalence; the bytes must match too.
        let checkout = try Checkout.find(from: URL(filePath: decomposed, directoryHint: .isDirectory))
        let top = try git(["-C", decomposed, "rev-parse", "--show-toplevel"]).out
        #expect(Array(checkout.root.utf8) == Array(realPath(top).utf8))
        #expect(Array(checkout.project.utf8) == Array("my repo".utf8))
    }
}
