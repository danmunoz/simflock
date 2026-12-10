import Foundation
@testable import SimflockCore
import SimflockTestSupport
import Testing

/// Tier 1: which Xcode `doctor` says simflock's `simctl` calls follow.
@Suite struct XcodeInfoTests {
    static func dependencies(
        variables: [String: String] = [:], handler: @escaping FakeProcessRunner.Handler = { _ in ProcessResult() }
    ) -> (Dependencies, FakeProcessRunner) {
        let runner = FakeProcessRunner(handler: handler)
        let dependencies = Dependencies(
            environment: FakeEnvironment(variables: variables), processTable: FakeProcessTable(), runner: runner,
            clock: FakeClock(), physicalMemoryBytes: 32 << 30, freeDiskBytes: { nil }
        )
        return (dependencies, runner)
    }

    static func select(_ text: String, status: Int32 = 0) -> FakeProcessRunner.Handler {
        { _ in ProcessResult(status: status, stdout: Data(text.utf8)) }
    }

    @Test func developerDirWinsAndNothingIsRun() {
        let (dependencies, runner) = Self.dependencies(variables: ["DEVELOPER_DIR": "/nonexistent/Xcode.app/Contents/Developer"])
        let info = XcodeInfo.read(dependencies)
        #expect(info == XcodeInfo(developerDirectory: "/nonexistent/Xcode.app/Contents/Developer", version: nil, fromEnvironment: true))
        #expect(runner.requests.isEmpty)
    }

    @Test func theChildEnvironmentsDeveloperDirIsTheOneSimctlFollows() {
        var (dependencies, runner) = Self.dependencies(variables: ["DEVELOPER_DIR": "/parent/Developer"])
        dependencies.childEnvironment = ["DEVELOPER_DIR": "/child/Developer"]
        #expect(XcodeInfo.read(dependencies)?.developerDirectory == "/child/Developer")
        #expect(runner.requests.isEmpty)
    }

    @Test func aRelativeDeveloperDirIsIgnoredForXcodeSelect() {
        let (dependencies, runner) = Self.dependencies(
            variables: ["DEVELOPER_DIR": "Xcode"], handler: Self.select("/Applications/Xcode.app/Contents/Developer\n")
        )
        let info = XcodeInfo.read(dependencies)
        #expect(info?.developerDirectory == "/Applications/Xcode.app/Contents/Developer" && info?.fromEnvironment == false)
        #expect(runner.requests.count == 1)
    }

    @Test func otherwiseItIsWhatXcodeSelectPrints() {
        let (dependencies, runner) = Self.dependencies(handler: Self.select("/Applications/Xcode.app/Contents/Developer\n"))
        let info = XcodeInfo.read(dependencies)
        #expect(info?.developerDirectory == "/Applications/Xcode.app/Contents/Developer")
        #expect(info?.fromEnvironment == false)
        let request = runner.requests.first
        #expect(request?.executable.path(percentEncoded: false) == "/usr/bin/xcode-select" && request?.arguments == ["-p"])
    }

    @Test func aFailingCallOrOutputThatIsNotAPathIsNil() {
        #expect(XcodeInfo.read(Self.dependencies(handler: Self.select("", status: 1)).0) == nil)
        #expect(XcodeInfo.read(Self.dependencies(handler: Self.select("/a/Developer\n", status: 2)).0) == nil)
        #expect(XcodeInfo.read(Self.dependencies(handler: Self.select("xcode-select: error: no developer tools\n")).0) == nil)
        #expect(XcodeInfo.read(Self.dependencies(handler: Self.select("")).0) == nil)
        #expect(XcodeInfo.read(Self.dependencies(handler: Self.select("/a/Developer\n/b/Developer\n")).0) == nil)
        #expect(XcodeInfo.read(Self.dependencies(handler: { _ in throw SimflockError(.setup, message: "no") }).0) == nil)
    }

    @Test func theVersionComesFromTheVersionPlistBesideTheDeveloperFolder() throws {
        let scratch = ScratchFolder()
        scratch.folder("Xcode.app/Contents/Developer")
        let plist = ["CFBundleShortVersionString": "27.2", "CFBundleVersion": "99"]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: scratch.url("Xcode.app/Contents/version.plist"))
        let developer = scratch.path("Xcode.app/Contents/Developer")
        #expect(XcodeInfo.version(developerDirectory: developer) == "27.2")
        let (dependencies, _) = Self.dependencies(variables: ["DEVELOPER_DIR": developer])
        #expect(XcodeInfo.read(dependencies)?.version == "27.2")
    }

    @Test func noVersionPlistOrAnUnreadableOneIsNil() throws {
        let scratch = ScratchFolder()
        scratch.folder("Tools/Developer")
        #expect(XcodeInfo.version(developerDirectory: scratch.path("Tools/Developer")) == nil)
        scratch.write("Tools/version.plist", "not a plist")
        #expect(XcodeInfo.version(developerDirectory: scratch.path("Tools/Developer")) == nil)
    }
}
