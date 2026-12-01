import Foundation
import SimflockCore
import SimflockTestSupport
import Testing

@Suite struct SetupFilesTests {
    let scratch = ScratchFolder()

    func text(_ path: String) -> String? {
        FileManager.default.contents(atPath: path).flatMap { String(data: $0, encoding: .utf8) }
    }

    @Test func writeReplacesAPlainFileAndKeepsABackup() throws {
        let file = scratch.write("home/.claude/settings.json", "{}")
        try SetupFiles.write("{\"a\":1}", to: URL(filePath: file))
        #expect(text(file) == "{\"a\":1}")
        #expect(text(file + ".bak") == "{}")
    }

    /// A settings file kept in a dotfiles folder stays linked to it.
    @Test func writeThroughASymbolicLinkKeepsTheLink() throws {
        let real = scratch.write("dotfiles/claude/settings.json", "{}")
        scratch.folder("home/.claude")
        let link = scratch.path("home/.claude/settings.json")
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "../../dotfiles/claude/settings.json")

        try SetupFiles.write("{\"a\":1}", to: URL(filePath: link))

        #expect(SetupFiles.entry(at: URL(filePath: link)) == .link("../../dotfiles/claude/settings.json"))
        #expect(text(real) == "{\"a\":1}")
        #expect(text(link + ".bak") == "{}")
        #expect(!FileManager.default.fileExists(atPath: real + ".bak"))
    }

    @Test func writeThroughADanglingLinkCreatesItsTarget() throws {
        scratch.folder("home/.codex")
        let link = scratch.path("home/.codex/hooks.json")
        let real = scratch.path("dotfiles/codex/hooks.json")
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: real)

        try SetupFiles.write("{}", to: URL(filePath: link))

        #expect(SetupFiles.entry(at: URL(filePath: link)) == .link(real))
        #expect(text(real) == "{}")
    }

    @Test func aLinkLoopIsAnError() throws {
        scratch.folder("home")
        let a = scratch.path("home/a"), b = scratch.path("home/b")
        try FileManager.default.createSymbolicLink(atPath: a, withDestinationPath: b)
        try FileManager.default.createSymbolicLink(atPath: b, withDestinationPath: a)
        #expect(throws: SimflockError.self) { try SetupFiles.write("{}", to: URL(filePath: a)) }
    }
}
