import Foundation
import SimflockCore
import Testing

/// Every error id with its action and exit code.
private let designTable: [String: (action: String, exit: Int32)] = [
    "pool_busy": ("retry", 10),
    "budget_full": ("retry", 10),
    "memory_pressure": ("retry", 10),
    "preparing": ("retry", 10),
    "lock_timeout": ("retry", 10),
    "simctl_timeout": ("retry", 10),
    "setup": ("tell_owner", 12),
    "sandboxed": ("tell_owner", 12),
    "manifest_invalid": ("tell_owner", 12),
    "prepare_failed": ("tell_owner", 12),
    "erase_dedicated": ("tell_owner", 12),
    "dedicated_runtime_missing": ("tell_owner", 12),
    "usage": ("fix_command", 64),
    "internal": ("report_bug", 1),
]

/// Parses a stderr line: exactly one line, one JSON object.
func parseErrorLine(_ line: String) throws -> [String: Any] {
    #expect(line.hasSuffix("\n"))
    #expect(line.dropLast().contains("\n") == false)
    let object = try JSONSerialization.jsonObject(with: Data(line.utf8))
    return try #require(object as? [String: Any])
}

@Suite struct ErrorContractTests {
    @Test func everyErrorIDIsInTheDesignTable() {
        #expect(Set(ErrorID.allCases.map(\.rawValue)) == Set(designTable.keys))
    }

    @Test(arguments: ErrorID.allCases)
    func errorMatchesDesignTable(_ id: ErrorID) throws {
        let row = try #require(designTable[id.rawValue])
        let error = SimflockError(id, message: "Something \"quoted\"\non two lines.")
        #expect(error.action.rawValue == row.action)
        #expect(error.exitCode == row.exit)

        let object = try parseErrorLine(Output.errorLine(error))
        #expect(object["error"] as? String == id.rawValue)
        #expect(object["action"] as? String == row.action)
        #expect(object["message"] as? String == "Something \"quoted\"\non two lines.")
        #expect(object["next"] == nil)
        #expect(object.count == 3)
    }

    @Test func actionsHaveTheirExitCodes() {
        #expect(ErrorAction.retry.exitCode == 10)
        #expect(ErrorAction.tellOwner.exitCode == 12)
        #expect(ErrorAction.fixCommand.exitCode == 64)
        #expect(ErrorAction.reportBug.exitCode == 1)
    }

    @Test func nextAndExtrasFollowTheFixedKeysInOrder() throws {
        let error = SimflockError(
            .poolBusy,
            message: "No free base simulator.",
            next: "simflock claim base",
            extras: [("holders", [.object([("claimId", "c-00007f2a"), ("leaseMinutes", 112)])])]
        )
        let line = Output.errorLine(error)
        #expect(line == """
            {"error":"pool_busy","action":"retry","message":"No free base simulator.",\
            "next":"simflock claim base","holders":[{"claimId":"c-00007f2a","leaseMinutes":112}]}

            """)
        let object = try parseErrorLine(line)
        #expect(object["next"] as? String == "simflock claim base")
        let holders = try #require(object["holders"] as? [[String: Any]])
        #expect(holders.first?["claimId"] as? String == "c-00007f2a")
    }

    @Test func notBuiltYetIsInternal() {
        let error = SimflockError.notBuiltYet(command: "claim")
        #expect(error.id == .internal)
        #expect(error.exitCode == 1)
        #expect(error.message == "simflock claim is not built yet.")
    }

    @Test func errorsSimflockDidNotChooseBecomeInternal() {
        struct Unexpected: Error {}
        #expect(Output.simflockError(for: Unexpected()).id == .internal)
        let chosen = SimflockError(.setup, message: "Xcode is missing.")
        #expect(Output.simflockError(for: chosen) == chosen)
    }
}
