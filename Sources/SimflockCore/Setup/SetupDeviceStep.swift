import Foundation

/// What the config file saves as `defaultDevice`.
public enum SavedDevice: Sendable, Equatable {
    /// No `defaultDevice` key.
    case none
    /// A string: a device type's name or identifier, or something that is neither.
    case text(String)
    /// A value that is not a string, as compact JSON.
    case other(String)
}

extension SetupPlanner {
    /// The `defaultDevice` the config file saves now (nothing when the file is missing).
    public func savedDefaultDevice() throws(SimflockError) -> SavedDevice {
        try Self.edit(configFile) { (config) throws(SetupEdits.Malformed) -> SavedDevice in
            guard config.isObject else { throw SetupEdits.Malformed(reason: "it is not a JSON object") }
            guard let value = config["defaultDevice"] else { return .none }
            return value.stringValue.map(SavedDevice.text) ?? .other(value.compact)
        }
    }

    /// The installed device type a text names, by identifier or name.
    public func deviceType(named text: String) -> DeviceType? {
        catalog.deviceType(identifier: text) ?? catalog.deviceTypes.first { $0.name == text }
    }
}

/// Step 2 of `setup` in a terminal: the default device as a single-choice list. Pure: keys in,
/// content lines out.
public struct SetupDeviceStep: Sendable, Equatable {
    public static let title = "simflock setup"
    public static let stepLabel = "step 2 of 3 · Default device"
    public static let instruction = "The device a claim gets when a project names none."
    public static let hints = "↑/↓ move · type to filter · Return next · Esc back"

    /// The device types listed, the automatic one first; entry ids are indexes into it.
    public let devices: [DeviceType]
    public let saved: SavedDevice
    /// The saved text names no installed device type.
    public let savedIsUnknown: Bool
    public private(set) var list: ChoiceList
    /// The id of `Don't save one`, when it is offered.
    private let noneID: Int?

    /// `choices` is `planner.deviceChoices` (the automatic device first). The saved device type (when
    /// the text names one) and `requested` (`--default-device`) join the list when it lacks them.
    /// The cursor starts on `requested`, else the saved device, else the automatic one.
    public init(choices: [DeviceType], saved: SavedDevice, savedType: DeviceType?, requested: DeviceType?) {
        var devices = choices
        for extra in [savedType, requested].compactMap({ $0 }) where !devices.contains(extra) {
            devices.insert(extra, at: min(1, devices.count))
        }
        self.devices = devices
        self.saved = saved
        switch saved {
        case .none: savedIsUnknown = false
        case .text, .other: savedIsUnknown = savedType == nil
        }
        let automatic = choices.first
        var entries = devices.enumerated().map { index, device -> ChoiceList.Entry in
            var notes: [String] = []
            if device == automatic { notes.append("newest iPhone (recommended)") }
            if device == savedType { notes.append("saved now") }
            return ChoiceList.Entry(id: index, title: device.name, note: notes.isEmpty ? nil : notes.joined(separator: " · "))
        }
        if saved == .none {
            noneID = devices.count
            entries.append(ChoiceList.Entry(id: devices.count, title: "Don't save one", note: "always use the newest iPhone", pinned: true))
        } else {
            noneID = nil
        }
        let wanted = requested ?? savedType ?? automatic
        list = ChoiceList(entries: entries, selected: wanted.flatMap { devices.firstIndex(of: $0) }, noun: "device")
    }

    public mutating func handle(_ key: TerminalKey) -> TerminalOutcome { list.handle(key) }

    /// The device type under the cursor; nil on `Don't save one`.
    public var device: DeviceType? {
        guard let id = list.current?.id, id < devices.count else { return nil }
        return devices[id]
    }

    /// The message above the list when the saved text is no device type.
    public var warning: String? {
        switch saved {
        case .none: nil
        case let .text(text): savedIsUnknown ? "config.json saves \"\(text)\", which is not an installed device type" : nil
        case let .other(value): savedIsUnknown ? "config.json saves defaultDevice as \(value), which is not a device name" : nil
        }
    }

    /// The content for `rows` lines: the warning, the list, and the line saying where it is saved
    /// (dropped on a short terminal).
    public func lines(configPath: String, home: String, width: Int, rows: Int, style: TerminalStyle = .plain) -> [String] {
        var head: [String] = []
        if let warning { head = ["   " + style.yellow("!") + " " + warning, ""] }
        let path = TerminalText.abbreviate(configPath, home: home)
        let footer = device == nil
            ? "Leaves defaultDevice out of \(path)" : "Saved as defaultDevice in \(path)"
        var budget = rows - head.count
        let showFooter = budget - 2 >= 5
        if showFooter { budget -= 2 }
        var lines = head + list.lines(width: width, rows: max(1, budget), style: style)
        if showFooter { lines += ["", "   " + style.dim(footer)] }
        return lines.map { TerminalText.truncate($0, to: width) }
    }

    /// `✓ Default device   iPhone 18 Pro`, or `– Default device   not saved (the newest iPhone is used)`.
    public func recap(style: TerminalStyle = .plain) -> String {
        guard let device else { return "– Default device   not saved (the newest iPhone is used)" }
        return style.green("✓") + " Default device   " + device.name
    }
}
