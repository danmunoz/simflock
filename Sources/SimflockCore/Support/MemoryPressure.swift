import Darwin
import Foundation

/// macOS's own memory-pressure level (`kern.memorystatus_vm_pressure_level`): what the claim's
/// pressure gate checks before it boots a simulator.
public enum MemoryPressure: Int, Sendable, Equatable, CaseIterable {
    case normal = 1
    case warn = 2
    case critical = 4

    public var name: String {
        switch self {
        case .normal: "normal"
        case .warn: "warn"
        case .critical: "critical"
        }
    }
}

/// Reads the pressure level. Logic takes the value as an argument; this is the one place that
/// reads it.
public enum SystemMemoryPressure {
    /// Test-only, like `SIMFLOCK_SIMCTL`: a file holding `1`, `2` or `4`, read on every call so a
    /// test can change the level while a claim waits.
    public static let overrideVariable = "SIMFLOCK_MEMORY_PRESSURE"

    /// The level, or nil when it cannot be read or is unknown: the gate then lets the claim
    /// through (fail open).
    public static func current(environment: some Environment) -> MemoryPressure? {
        if let path = environment.value(overrideVariable), !path.isEmpty {
            guard let text = try? String(contentsOfFile: path, encoding: .utf8),
                  let level = Int(text.trimmingCharacters(in: .whitespacesAndNewlines))
            else { return nil }
            return MemoryPressure(rawValue: level)
        }
        var level: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 else { return nil }
        return MemoryPressure(rawValue: Int(level))
    }
}
