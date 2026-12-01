import Foundation
@testable import SimflockCore
import SimflockTestSupport
import Testing

/// git's layout written by hand, as `git` 2.54 writes it (tier 1; tier 2 builds the same
/// layouts with the real `git`, in `CheckoutGitTests`).
struct HandMadeGit {
    let scratch: ScratchFolder

    /// A repository's git folder: `HEAD`, `objects`, `refs`, `config`.
    func gitDir(_ relative: String, bare: Bool = false, worktree: String? = nil) {
        scratch.write("\(relative)/HEAD", "ref: refs/heads/main\n")
        scratch.folder("\(relative)/objects")
        scratch.folder("\(relative)/refs/heads")
        var config = "[core]\n\trepositoryformatversion = 0\n\tbare = \(bare)\n"
        if let worktree { config += "\tworktree = \(worktree)\n" }
        scratch.write("\(relative)/config", config)
    }

    /// A plain clone: `<relative>/.git`.
    func clone(_ relative: String) { gitDir("\(relative)/.git") }

    /// A linked worktree at `relative` of the repository whose common folder is `common`.
    func worktree(_ relative: String, common: String, name: String) {
        let gitDir = "\(common)/worktrees/\(name)"
        scratch.write("\(gitDir)/HEAD", "ref: refs/heads/\(name)\n")
        scratch.write("\(gitDir)/commondir", "../..\n")
        scratch.write("\(gitDir)/gitdir", scratch.path("\(relative)/.git") + "\n")
        scratch.write("\(relative)/.git", "gitdir: \(scratch.path(gitDir))\n")
    }
}

@Suite struct CheckoutTests {
    let scratch = ScratchFolder()
    var git: HandMadeGit { HandMadeGit(scratch: scratch) }

    func find(_ relative: String) throws -> Checkout {
        try Checkout.find(from: URL(filePath: scratch.path(relative), directoryHint: .isDirectory))
    }

    func expect(_ relative: String, root: String, project: String, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let checkout = try find(relative)
        #expect(checkout.root == scratch.path(root), sourceLocation: sourceLocation)
        #expect(checkout.project == project, sourceLocation: sourceLocation)
    }

    @Test func mainWorktree() throws {
        git.clone("main-repo")
        try expect("main-repo", root: "main-repo", project: "main-repo")
        #expect(try find("main-repo").mainWorktree == scratch.path("main-repo"))
        #expect(try find("main-repo").isWorkingTree)
    }

    @Test func subdirectoryDeepInsideTheCheckout() throws {
        git.clone("main-repo")
        scratch.folder("main-repo/Sources/App/Views")
        try expect("main-repo/Sources/App/Views", root: "main-repo", project: "main-repo")
    }

    @Test func linkedWorktreeBesideTheMainOne() throws {
        git.clone("main-repo")
        git.worktree("wt-feature", common: "main-repo/.git", name: "wt-feature")
        try expect("wt-feature", root: "wt-feature", project: "main-repo")
        #expect(try find("wt-feature").mainWorktree == scratch.path("main-repo"))
    }

    @Test func claudeAgentWorktreeInsideTheRepository() throws {
        git.clone("main-repo")
        git.worktree("main-repo/.claude/worktrees/agent-x", common: "main-repo/.git", name: "agent-x")
        try expect("main-repo/.claude/worktrees/agent-x", root: "main-repo/.claude/worktrees/agent-x", project: "main-repo")
    }

    /// A submodule's project is the superproject's.
    @Test func submodule() throws {
        git.clone("main-repo")
        git.gitDir("main-repo/.git/modules/modules/libfoo", worktree: "../../../../modules/libfoo")
        scratch.write("main-repo/modules/libfoo/.git", "gitdir: ../../.git/modules/modules/libfoo\n")
        try expect("main-repo/modules/libfoo", root: "main-repo/modules/libfoo", project: "main-repo")
        #expect(try find("main-repo/modules/libfoo").mainWorktree == scratch.path("main-repo/modules/libfoo"))
    }

    @Test func unicodeFolderNames() throws {
        git.clone("Prøjekt ünï café 日本/my repo")
        try expect("Prøjekt ünï café 日本/my repo", root: "Prøjekt ünï café 日本/my repo", project: "my repo")
    }

    /// "Non-git" is only non-git outside any repository: a plain folder under a repository is in it.
    @Test func plainFolderUnderAnotherRepository() throws {
        git.clone("parent")
        scratch.folder("parent/scratch/plain")
        try expect("parent/scratch/plain", root: "parent", project: "parent")
    }

    @Test func folderOutsideAnyRepository() throws {
        scratch.folder("plain/folder")
        let checkout = try find("plain/folder")
        #expect(checkout == Checkout(
            root: scratch.path("plain/folder"), project: "folder", mainWorktree: nil, gitCommonDir: nil, isWorkingTree: false
        ))
    }

    /// `$PWD` and `getcwd()` differ through a symlink; the physical path is the checkout.
    @Test func plainFolderReachedThroughASymlink() throws {
        scratch.folder("real/plain")
        scratch.link("alias", to: scratch.path("real"))
        try expect("alias/plain", root: "real/plain", project: "plain")
    }

    @Test func repositoryReachedThroughASymlink() throws {
        git.clone("repos/app")
        scratch.folder("repos/app/Sources")
        scratch.link("shortcut", to: scratch.path("repos/app"))
        try expect("shortcut/Sources", root: "repos/app", project: "app")
    }

    /// The project is `bare-proj`, not the folder holding `bare-proj.git`.
    @Test func bareRepositoryWithAWorktreeBesideIt() throws {
        git.gitDir("bare-proj.git", bare: true)
        git.worktree("bwt", common: "bare-proj.git", name: "bwt")
        try expect("bwt", root: "bwt", project: "bare-proj")
        #expect(try find("bwt").mainWorktree == nil)
    }

    @Test func bareLayoutWorktree() throws {
        git.gitDir("bare-layout/.bare", bare: true)
        scratch.write("bare-layout/.git", "gitdir: ./.bare\n")
        git.worktree("bare-layout/wt-a", common: "bare-layout/.bare", name: "wt-a")
        try expect("bare-layout/wt-a", root: "bare-layout/wt-a", project: "bare-layout")
    }

    /// The layout's root and a bare repository itself have no top level, so the working folder is
    /// the checkout; the project still comes from the repository.
    @Test func bareLayoutRootAndBareRepositoryItself() throws {
        git.gitDir("bare-layout/.bare", bare: true)
        scratch.write("bare-layout/.git", "gitdir: ./.bare\n")
        try expect("bare-layout", root: "bare-layout", project: "bare-layout")
        #expect(try !find("bare-layout").isWorkingTree)
        git.gitDir("bare-proj.git", bare: true)
        try expect("bare-proj.git", root: "bare-proj.git", project: "bare-proj")
        #expect(try !find("bare-proj.git").isWorkingTree)
    }

    @Test func twoClonesWithTheSameFolderNameAreOneProject() throws {
        git.clone("a/app")
        git.clone("b/app")
        #expect(try find("a/app").project == "app")
        #expect(try find("b/app").project == "app")
        #expect(try find("a/app").root != find("b/app").root)
    }

    @Test func gitFileThatLeadsNowhereIsOutsideGit() throws {
        scratch.write("broken/.git", "gitdir: ../missing\n")
        try expect("broken", root: "broken", project: "broken")
        #expect(try find("broken").gitCommonDir == nil)
    }

    @Test func missingWorkingFolderIsUsage() {
        #expect(throws: Thrown(.usage)) {
            try catchID { try Checkout.find(from: URL(filePath: scratch.path("gone"))) }
        }
    }

    @Test(arguments: [
        ("/r/main-repo/.git", nil, "main-repo"),
        ("/r/main-repo/.git/modules/modules/libfoo", "/r/main-repo/modules/libfoo", "main-repo"),
        ("/r/main-repo/.git/modules/a/modules/b", nil, "main-repo"),
        ("/r/main-repo/.git/worktrees/wt/modules/libfoo", nil, "main-repo"),
        ("/r/proj/.bare/modules/libfoo", nil, "proj"),
        ("/r/bare-proj.git/modules/libfoo", nil, "bare-proj"),
        ("/r/modules/app/.git", nil, "app"),
        ("/r/bare-proj.git", nil, "bare-proj"),
        ("/r/proj/.bare", nil, "proj"),
        ("/r/plainbare", nil, "plainbare"),
        ("/gitdirs/app.git", "/work/myapp", "myapp"),
        ("/r/.git", nil, "r"),
    ] as [(String, String?, String)])
    func projectName(commonDir: String, mainWorktree: String?, project: String) {
        #expect(Checkout.projectName(commonDir: commonDir, mainWorktree: mainWorktree) == project)
    }

    @Test func gitConfigReading() {
        scratch.write("g/config", "[core]\n\tBare = true\n[remote \"origin\"]\n\tbare = false\n[core]\n\tworktree = \"../x\" # note\n")
        #expect(GitFiles.coreFlag("bare", in: scratch.path("g")))
        #expect(GitFiles.coreValue("worktree", in: scratch.path("g")) == "../x")
        scratch.write("h/config", "[core]\n\tbare\n")
        #expect(GitFiles.coreFlag("bare", in: scratch.path("h")))
    }
}
