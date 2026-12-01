import Foundation
@testable import SimflockCore
import SimflockTestSupport
import Testing

/// `.simflock.json`: reading and lookup, against real files.
@Suite struct ManifestTests {
    let scratch = ScratchFolder()
    var git: HandMadeGit { HandMadeGit(scratch: scratch) }

    func load(_ text: String) throws(SimflockError) -> Manifest? {
        try Manifest.load(from: URL(filePath: scratch.write("app/.simflock.json", text)))
    }

    func checkout(_ relative: String) throws -> Checkout {
        try Checkout.find(from: URL(filePath: scratch.path(relative), directoryHint: .isDirectory))
    }

    @Test func allKeys() throws {
        let manifest = try #require(try load(#"{"name": "MyApp", "device": "iPhone 18 Pro", "runtime": "27.2", "default": "widgets"}"#))
        #expect(manifest == Manifest(
            name: "MyApp", device: "iPhone 18 Pro", runtime: "27.2", defaultSet: .widgets,
            file: URL(filePath: scratch.path("app/.simflock.json"))
        ))
        #expect(try load("{}")?.name == nil)
    }

    @Test func noManifest() throws {
        #expect(try Manifest.load(from: scratch.url("app/.simflock.json")) == nil)
        git.clone("app")
        #expect(try Manifest.find(for: checkout("app")) == nil)
    }

    @Test func unknownKeyIsManifestInvalidNamingIt() {
        #expect(throws: SimflockError(
            .manifestInvalid,
            message: "The manifest \(scratch.path("app/.simflock.json")) has an unknown key \"devices\". "
                + "The keys are \"name\", \"device\", \"runtime\", \"default\"."
        )) {
            try load(#"{"name": "MyApp", "devices": "iPhone 18 Pro"}"#)
        }
    }

    @Test(arguments: [
        (#"{"runtime": 27.2}"#, #""runtime": 27.2"#),
        (#"{"device": null}"#, #""device": null"#),
        (#"{"name": ["a"]}"#, #""name": ["a"]"#),
        (#"{"default": true}"#, #""default": true"#),
        (#"{"name": ""}"#, #""name": """#),
    ])
    func wrongTypedValueIsManifestInvalidNamingTheKey(text: String, fragment: String) {
        do {
            _ = try load(text)
            Issue.record("loaded \(text)")
        } catch {
            #expect(error.id == .manifestInvalid)
            #expect(error.message.contains(fragment), "\(error.message)")
        }
    }

    @Test func unknownDefaultSetCarriesSets() {
        do {
            _ = try load(#"{"default": "app"}"#)
            Issue.record("loaded")
        } catch {
            #expect(error.id == .manifestInvalid)
            #expect(error.extras.first?.0 == "sets")
            #expect(error.extras.first?.1 == ["base", "account", "intelligence", "widgets"])
        }
    }

    @Test(arguments: ["{", "[]", "\"base\""])
    func notAnObjectIsManifestInvalid(text: String) {
        #expect(throws: Thrown(.manifestInvalid)) { try catchID { try load(text) } }
    }

    /// The working folder is a subfolder; the manifest at the checkout's root applies, one in a
    /// subfolder does not.
    @Test func manifestInAParentOfTheWorkingFolderInsideTheCheckout() throws {
        git.clone("app")
        scratch.write("app/.simflock.json", #"{"name": "Root"}"#)
        scratch.write("app/Sources/.simflock.json", #"{"name": "Nested"}"#)
        scratch.folder("app/Sources/Deep/er")
        #expect(try Manifest.find(for: checkout("app/Sources/Deep/er"))?.name == "Root")
    }

    /// An untracked manifest in the main checkout applies to its worktrees; a worktree's own wins.
    @Test func worktreeFallsBackToTheMainWorktreesManifest() throws {
        git.clone("main-repo")
        scratch.write("main-repo/.simflock.json", #"{"name": "Shared"}"#)
        git.worktree("wt-a", common: "main-repo/.git", name: "wt-a")
        git.worktree("wt-b", common: "main-repo/.git", name: "wt-b")
        scratch.write("wt-b/.simflock.json", #"{"name": "Own"}"#)
        let fallback = try #require(try Manifest.find(for: checkout("wt-a")))
        #expect(fallback.name == "Shared")
        #expect(fallback.file.path(percentEncoded: false) == scratch.path("main-repo/.simflock.json"))
        #expect(try Manifest.find(for: checkout("wt-b"))?.name == "Own")
    }

    @Test func invalidManifestInTheMainWorktreeStillFails() throws {
        git.clone("main-repo")
        scratch.write("main-repo/.simflock.json", #"{"nmae": "x"}"#)
        git.worktree("wt-a", common: "main-repo/.git", name: "wt-a")
        let checkout = try checkout("wt-a")
        #expect(throws: Thrown(.manifestInvalid)) { try catchID { try Manifest.find(for: checkout) } }
    }
}
