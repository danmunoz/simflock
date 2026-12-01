import Foundation

/// The form `init` shows in a terminal: Device, Runtime, Default set and, in a linked worktree,
/// Location. Index 0 of each value row is "not set". Pure: keys in, rows out; the CLI target reads
/// the keys in raw mode and draws.
public struct InitForm: Sendable {
    public enum Row: Sendable, Equatable {
        case device, runtime, defaultSet, location
    }

    public let planner: InitPlanner
    public private(set) var rows: [Row]
    public private(set) var cursor = 0
    public let devices: [DeviceType]
    /// 0 is "not set", else `devices[deviceIndex - 1]`.
    public private(set) var deviceIndex = 0
    public private(set) var runtimes: [RuntimeChoice] = []
    /// 0 is "not set", else `runtimes[runtimeIndex - 1]`.
    public private(set) var runtimeIndex = 0
    /// The runtime last chosen, chosen again whenever the device runs it, so passing over a device
    /// that does not run it does not lose it.
    private var wantedRuntime: Runtime?
    public let sets: [ServiceSet] = ServiceSet.allCases
    /// 0 is "not set", else `sets[setIndex - 1]`.
    public private(set) var setIndex = 0
    public private(set) var locationIndex = 0
    /// The values the form started from: kept as written while their choice is unchanged.
    public let initial: InitValues

    public init(planner: InitPlanner, values: InitValues, location: InitLocation) {
        self.planner = planner
        initial = values
        rows = [.device, .runtime, .defaultSet] + (planner.locations.count > 1 ? [.location] : [])
        devices = planner.deviceChoices
        if let type = planner.deviceType(values.device), let index = devices.firstIndex(of: type) {
            deviceIndex = index + 1
        }
        runtimes = runtimeChoices()
        if let device = effectiveDevice, let runtime = planner.runtime(values.runtime, device: device),
           let index = runtimes.firstIndex(where: { $0.runtime == runtime }) {
            runtimeIndex = index + 1
            wantedRuntime = runtime
        }
        if let set = values.defaultSet, let index = sets.firstIndex(of: set) { setIndex = index + 1 }
        locationIndex = planner.locations.firstIndex(of: location) ?? 0
    }

    /// The device chosen, else this Mac's default.
    public var effectiveDevice: DeviceType? {
        deviceIndex > 0 ? devices[deviceIndex - 1] : planner.macDefaultDevice
    }

    public var location: InitLocation { planner.locations[locationIndex] }

    /// The values chosen. A choice that names what the form started from keeps its text as written
    /// (an identifier stays an identifier); a new one is a display name or a version.
    public var values: InitValues {
        var values = InitValues(name: initial.name)
        if deviceIndex > 0 {
            let device = devices[deviceIndex - 1]
            values.device = planner.deviceType(initial.device) == device ? initial.device : device.name
        }
        if runtimeIndex > 0, let device = effectiveDevice {
            let choice = runtimes[runtimeIndex - 1]
            values.runtime = planner.runtime(initial.runtime, device: device) == choice.runtime ? initial.runtime : choice.value
        }
        if setIndex > 0 { values.defaultSet = sets[setIndex - 1] }
        return values
    }

    private func runtimeChoices() -> [RuntimeChoice] {
        effectiveDevice.map { planner.runtimeChoices(for: $0) } ?? []
    }

    /// Applies one key: ↑/↓ move between rows, ←/→ change the row's value (wrapping), Return
    /// confirms, Ctrl-C, Escape and `q` cancel. Changing the device lists its runtimes again and
    /// shows the runtime last chosen when the new device runs it, else "not set".
    public mutating func handle(_ key: TerminalKey) -> TerminalOutcome {
        switch key {
        case .up: cursor = max(0, cursor - 1)
        case .down: cursor = min(rows.count - 1, cursor + 1)
        case .left, .right:
            let step = key == .left ? -1 : 1
            switch rows[cursor] {
            case .device:
                deviceIndex = Self.cycle(deviceIndex, by: step, count: devices.count + 1)
                runtimes = runtimeChoices()
                runtimeIndex = wantedRuntime.flatMap { runtime in runtimes.firstIndex { $0.runtime == runtime } }.map { $0 + 1 } ?? 0
            case .runtime:
                runtimeIndex = Self.cycle(runtimeIndex, by: step, count: runtimes.count + 1)
                wantedRuntime = runtimeIndex > 0 ? runtimes[runtimeIndex - 1].runtime : nil
            case .defaultSet: setIndex = Self.cycle(setIndex, by: step, count: sets.count + 1)
            case .location: locationIndex = Self.cycle(locationIndex, by: step, count: planner.locations.count)
            }
        case .confirm: return .confirmed
        case .cancel: return .cancelled
        case .toggle, .other: break
        }
        return .pending
    }

    static func cycle(_ index: Int, by step: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        return ((index + step) % count + count) % count
    }

    /// The text each row shows for its value.
    public func label(_ row: Row) -> String {
        switch row {
        case .device:
            if deviceIndex > 0 { return devices[deviceIndex - 1].name }
            return "not set: this Mac's default" + (planner.macDefaultDevice.map { ", now \($0.name)" } ?? "")
        case .runtime:
            if runtimeIndex > 0 { return runtimes[runtimeIndex - 1].label }
            return "not set: the newest that runs it" + (runtimes.first.map { ", now \($0.label)" } ?? "")
        case .defaultSet:
            return setIndex > 0 ? sets[setIndex - 1].rawValue : "not set: \(ServiceSet.default.rawValue)"
        case .location:
            return location == .main ? "main worktree (every worktree reads it)" : "this checkout (commit it with the branch)"
        }
    }

    /// The form as lines, the cursor's row marked with `>`.
    public func lines() -> [String] {
        var lines = ["simflock init: ↑/↓ choose a row, ←/→ change it, Return continues, Esc cancels.", ""]
        for (index, row) in rows.enumerated() {
            let pointer = index == cursor ? ">" : " "
            let title: String = switch row {
            case .device: "Device"
            case .runtime: "Runtime"
            case .defaultSet: "Default set"
            case .location: "Location"
            }
            let position: String = switch row {
            case .device: "  (\(deviceIndex + 1) of \(devices.count + 1))"
            case .runtime: "  (\(runtimeIndex + 1) of \(runtimes.count + 1))"
            default: ""
            }
            lines.append("\(pointer) \(title.padding(toLength: 12, withPad: " ", startingAt: 0)) ◂ \(label(row)) ▸\(position)")
        }
        lines.append("")
        lines.append("  Writes \(planner.file(location).path(percentEncoded: false))")
        return lines
    }
}
