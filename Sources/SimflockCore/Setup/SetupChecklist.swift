import Foundation

/// The checklist `setup` shows in a terminal: Config first, then each agent found with its items
/// and their states. Only the config file starts selected. Pure: keys in, rows out; the CLI target
/// reads the keys in raw mode and draws.
public struct SetupChecklist: Sendable, Equatable {
    public enum Row: Sendable, Equatable {
        case config
        case agent(AgentFound)
        case item(SetupItemID)
    }

    public typealias Key = TerminalKey
    public typealias Outcome = TerminalOutcome

    public private(set) var rows: [Row]
    /// The row the cursor is on; always a selectable one.
    public private(set) var cursor: Int
    public private(set) var selected: Set<SetupItemID>
    public let devices: [DeviceType]
    public private(set) var deviceIndex: Int
    /// Each item's state; the caller updates the config file's when the device changes.
    public var states: [SetupItemID: SetupState]
    public var paths: [SetupItemID: String]

    public init(
        agents: [AgentFound], devices: [DeviceType], device: DeviceType, states: [SetupItemID: SetupState],
        paths: [SetupItemID: String]
    ) {
        var rows: [Row] = [.config]
        for agent in agents {
            rows.append(.agent(agent))
            rows += [.skill, .hooks, .sandbox].map { Row.item(SetupItemID($0, agent.harness)) }
        }
        self.rows = rows
        cursor = 0
        selected = [.config]
        self.devices = devices.contains(device) ? devices : [device] + devices
        deviceIndex = self.devices.firstIndex(of: device) ?? 0
        self.states = states
        self.paths = paths
    }

    public var device: DeviceType { devices[deviceIndex] }

    func item(at index: Int) -> SetupItemID? {
        switch rows[index] {
        case .config: .config
        case let .item(item): item
        case .agent: nil
        }
    }

    func isSelectable(_ index: Int) -> Bool {
        guard let item = item(at: index) else { return false }
        if case .unavailable = states[item] { return false }
        return true
    }

    /// Applies one key. Up and down skip agent headers and unavailable items; space toggles;
    /// left and right change the default device on the config row; Return confirms; Ctrl-C,
    /// Escape and q cancel.
    public mutating func handle(_ key: Key) -> Outcome {
        switch key {
        case .up, .down:
            let step = key == .up ? -1 : 1
            var index = cursor + step
            while rows.indices.contains(index), !isSelectable(index) { index += step }
            if rows.indices.contains(index) { cursor = index }
        case .left, .right:
            guard rows[cursor] == .config, !devices.isEmpty else { break }
            deviceIndex = (deviceIndex + (key == .left ? devices.count - 1 : 1)) % devices.count
        case .toggle:
            guard let item = item(at: cursor), isSelectable(cursor) else { break }
            if selected.contains(item) { selected.remove(item) } else { selected.insert(item) }
        case .confirm:
            return .confirmed
        case .cancel:
            return .cancelled
        case .other:
            break
        }
        return .pending
    }

    /// The keys in bytes read from a terminal in raw mode (`TerminalKeys.parse`).
    public static func keys(_ bytes: [UInt8]) -> [Key] {
        TerminalKeys.parse(bytes)
    }

    /// The checklist as lines, the cursor's row marked with `>`.
    public func lines() -> [String] {
        var lines = ["simflock setup: Space toggles, ←/→ change the default device, Return continues, Esc cancels.", ""]
        for (index, row) in rows.enumerated() {
            let pointer = index == cursor ? ">" : " "
            switch row {
            case let .agent(agent):
                let sandbox = agent.sandboxOn.map { $0 ? "on" : "off" } ?? "unknown"
                lines.append("")
                lines.append("  \(agent.harness.displayName) (sandbox \(sandbox))")
            case .config, .item:
                guard let item = item(at: index) else { continue }
                let box: String
                if case .unavailable = states[item] { box = "[-]" } else { box = selected.contains(item) ? "[x]" : "[ ]" }
                var text = "\(pointer) \(box) \(item.title)"
                if item == .config { text += ": defaultDevice \"\(device.name)\" ◂ ▸" }
                text += "  (\(states[item]?.label ?? "?"))"
                if let path = paths[item] { text += "\n        \(path)" }
                lines.append(text)
            }
        }
        return lines
    }
}
