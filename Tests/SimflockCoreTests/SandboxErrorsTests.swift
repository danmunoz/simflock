import Darwin
import SimflockCore
import SimflockTestSupport
import Testing

/// The one mapping to `sandboxed`.
@Suite struct SandboxErrorsTests {
    @Test(arguments: ["simctl/sandbox-claude.stderr.txt", "simctl/sandbox-device-set.stderr.txt"])
    func recordedTextsAreSandboxText(fixture: String) {
        #expect(SandboxErrors.isSandboxText(Fixture.text(fixture)))
    }

    @Test func otherTextsAreNot() {
        #expect(!SandboxErrors.isSandboxText("Invalid device: A0000000-0000-4000-8000-000000000001"))
        // A missing device set alone (a wrong --set path) is not the sandbox.
        #expect(!SandboxErrors.isSandboxText("Unable to locate device set: /nowhere"))
        #expect(!SandboxErrors.isSandboxText(""))
    }

    @Test func simulatorAccessIsSandboxed() {
        let error = SandboxErrors.simulatorAccess(tool: "simctl")
        #expect(error.id == .sandboxed)
        #expect(error.exitCode == 12)
        #expect(error.next == nil)
    }

    @Test(arguments: [EACCES, EPERM, EROFS])
    func deniedStateFolderIsSandboxed(code: Int32) {
        #expect(SandboxErrors.stateFolder("open", path: "/state/state.lock", errno: code).id == .sandboxed)
    }

    @Test func otherStateFolderErrorsAreInternal() {
        #expect(SandboxErrors.stateFolder("write", path: "/state/state.json", errno: ENOSPC).id == .internal)
    }
}
