import Darwin

/// The one place that decides an error is `sandboxed`: `simctl` or SimSlim cannot reach
/// CoreSimulator, or the state folder cannot be written.
public enum SandboxErrors {
    /// What `simctl` prints when an agent's sandbox blocks the mach lookup to CoreSimulator.
    public static let connectionInvalid = "CoreSimulatorService connection became invalid"
    /// The other sandbox text. Only together with `connectionRefused`: a device set can be
    /// missing for other reasons.
    public static let deviceSetMissing = "Unable to locate device set"
    public static let connectionRefused = "Connection refused"

    /// The guidance every `sandboxed` message ends with (`SetupTexts`).
    static var allowText: String { SetupTexts.sandboxAllow }

    /// True when a tool's stderr says CoreSimulator was out of reach.
    public static func isSandboxText(_ stderr: String) -> Bool {
        if stderr.contains(connectionInvalid) { return true }
        return stderr.contains(deviceSetMissing) && stderr.contains(connectionRefused)
    }

    /// `sandboxed` for a tool that could not reach CoreSimulator.
    public static func simulatorAccess(tool: String) -> SimflockError {
        SimflockError(
            .sandboxed,
            message: "\(tool) cannot reach CoreSimulator: simflock is running inside an agent's sandbox. " + allowText
        )
    }

    /// File errors on the state folder. One the system denies is `sandboxed`; any other is
    /// `internal`.
    public static func stateFolder(_ operation: String, path: String, errno code: Int32) -> SimflockError {
        let reason = String(cString: strerror(code))
        switch code {
        case EACCES, EPERM, EROFS:
            return SimflockError(
                .sandboxed,
                message: "simflock cannot write its state folder (\(operation) \(path): \(reason)). "
                    + SetupTexts.sandboxAllow
            )
        default:
            return SimflockError(.internal, message: "\(operation) \(path) failed: \(reason).")
        }
    }
}
