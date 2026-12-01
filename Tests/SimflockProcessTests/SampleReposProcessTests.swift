import Foundation
import SimflockCore
import SimflockTestSupport
import Testing

/// `Scripts/sample-repos.sh`: the scratch repositories the real-simulator suite runs the
/// sample app in (tier 2; real `git`, no simulator).
@Suite struct SampleReposProcessTests {
    static let script = Fixture.folder.deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Scripts/sample-repos.sh")

    static func run(_ destination: String) throws -> ProcessResult {
        try FoundationProcessRunner().run(ProcessRequest(
            executable: URL(filePath: "/bin/bash"), arguments: [script.path(percentEncoded: false), destination],
            environment: ["PATH": "/usr/bin:/bin", "HOME": destination], timeout: 60
        ))
    }

    @Test func repositoriesResolveToDistinctCheckouts() throws {
        let scratch = ScratchFolder(prefix: "simflock-samples")
        let result = try Self.run(scratch.path("repos"))
        #expect(result.status == 0, "\(result.stderrText)")
        let paths = result.stdoutText.split(separator: "\n").map(String.init)
        #expect(paths.map { URL(filePath: $0).lastPathComponent } == ["sample-a", "sample-a-second", "sample-b"])

        let checkouts = try paths.map { path throws(SimflockError) in try Checkout.find(from: URL(filePath: path, directoryHint: .isDirectory)) }
        let roots = checkouts.map(\.root)
        #expect(roots == paths)
        #expect(Set(roots).count == 3)
        #expect(checkouts.filter(\.isWorkingTree).count == 3)
        // The two worktrees are one project; the second repository is another.
        #expect(checkouts[0].gitCommonDir == checkouts[1].gitCommonDir)
        #expect(checkouts[0].gitCommonDir != checkouts[2].gitCommonDir)
        #expect(checkouts[1].mainWorktree == paths[0])

        let manifests = try checkouts.map { checkout throws(SimflockError) in try Manifest.find(for: checkout) }
        #expect(manifests[0]?.name == "sample-a")
        #expect(manifests[1]?.name == "sample-a")
        #expect(manifests[0]?.defaultSet == .base)
        #expect(manifests[2] == nil)
        #expect(checkouts[2].project == "sample-b")

        // The app is there, without anything Xcode wrote.
        for path in paths {
            #expect(FileManager.default.fileExists(atPath: "\(path)/SampleApp.xcodeproj/project.pbxproj"))
            #expect(FileManager.default.fileExists(atPath: "\(path)/SampleAppUITests/SampleAppUITests.swift"))
        }
    }

    @Test func refusesAFolderThatIsNotEmpty() throws {
        let scratch = ScratchFolder(prefix: "simflock-samples")
        scratch.write("repos/keep.txt", "mine\n")
        let result = try Self.run(scratch.path("repos"))
        #expect(result.status == 1)
        #expect(result.stdout.isEmpty)
        #expect(try String(contentsOfFile: scratch.path("repos/keep.txt"), encoding: .utf8) == "mine\n")
    }
}
