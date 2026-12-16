import Foundation

/// The form `init` shows in a terminal: Device, Runtime, Default set, Name and, in a linked worktree,
/// Location. Index 0 of each value row is automatic ("not set"). Pure: keys in, rows out; the text it
/// shows is in `InitFormText.swift`, and the CLI target reads the keys in raw mode and draws.
public struct InitForm: Sendable {
    public enum Row: Sendable, Equatable {
        case device, runtime, defaultSet, name, location
    }

    public let planner: InitPlanner
    public private(set) var rows: [Row]
    public private(set) var cursor = 0
    public let devices: [DeviceType]
    /// 0 is automatic, else `devices[deviceIndex - 1]`.
    public private(set) var deviceIndex = 0
    public private(set) var runtimes: [RuntimeChoice] = []
    /// 0 is automatic, else `runtimes[runtimeIndex - 1]`.
    public private(set) var runtimeIndex = 0
    /// The runtime last chosen, chosen again whenever the device runs it, so passing over a device
    /// that does not run it does not lose it.
    private var wantedRuntime: Runtime?
    public let sets: [ServiceSet] = ServiceSet.allCases
    /// 0 is automatic, else `sets[setIndex - 1]`.
    public private(set) var setIndex = 0
    public private(set) var locationIndex = 0
    /// The project name as typed; empty means `derivedName`.
    public private(set) var name: String
    /// The name an empty field gives: the manifest's, else the one derived from the folders.
    public let derivedName: String
    /// The values the form started from: kept as written while their choice is unchanged.
    public let initial: InitValues
    /// The list opened with Space on Device or Runtime, and the row it picks for. Ids: 0 is automatic,
    /// else the index into `devices` or `runtimes` plus one.
    public private(set) var list: ChoiceList?
    public private(set) var listRow: Row?

    public init(planner: InitPlanner, values: InitValues, location: InitLocation) {
        self.planner = planner
        initial = values
        rows = [.device, .runtime, .defaultSet, .name] + (planner.locations.count > 1 ? [.location] : [])
        devices = planner.deviceChoices
        name = values.name ?? ""
        derivedName = planner.current?.name ?? planner.checkout.project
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

    /// The name the form writes: what was typed, else the derived one.
    public var effectiveName: String {
        let typed = name.trimmingCharacters(in: .whitespaces)
        return typed.isEmpty ? derivedName : typed
    }

    /// The values chosen. A choice that names what the form started from keeps its text as written
    /// (an identifier stays an identifier); a new one is a display name or a version.
    public var values: InitValues {
        var values = InitValues(name: effectiveName)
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

    // MARK: Keys

    /// Applies one key. In the form: ↑/↓ (or k/j) move between rows, ←/→ (or h/l) change the row's
    /// value (wrapping), Space lists every device or runtime, Return confirms, Esc and Ctrl-C cancel.
    /// On the Name row characters are typed (`q`, `h`, `j`, `k`, `l` and Space too) and Backspace
    /// deletes. With a list open the keys go to it: Return picks, Esc closes it unchanged.
    public mutating func handle(_ key: TerminalKey) -> TerminalOutcome {
        if list != nil { return handleList(key) }
        let onName = rows[cursor] == .name
        switch key {
        case .interrupt, .escape: return .cancelled
        case .enter: return .confirmed
        case .up: move(-1)
        case .down: move(1)
        case .left: change(by: -1)
        case .right: change(by: 1)
        case .backspace:
            if onName, !name.isEmpty { name.removeLast() }
        case let .character(character):
            if onName {
                name.append(character)
            } else {
                switch character {
                case "k": move(-1)
                case "j": move(1)
                case "h": change(by: -1)
                case "l": change(by: 1)
                case " ": openList()
                default: break
                }
            }
        case .other: break
        }
        return .pending
    }

    private mutating func move(_ step: Int) {
        cursor = max(0, min(rows.count - 1, cursor + step))
    }

    /// Changing the device lists its runtimes again and shows the runtime last chosen when the new
    /// device runs it, else automatic.
    private mutating func change(by step: Int) {
        switch rows[cursor] {
        case .device: setDevice(Self.cycle(deviceIndex, by: step, count: devices.count + 1))
        case .runtime: setRuntime(Self.cycle(runtimeIndex, by: step, count: runtimes.count + 1))
        case .defaultSet: setIndex = Self.cycle(setIndex, by: step, count: sets.count + 1)
        case .location: locationIndex = Self.cycle(locationIndex, by: step, count: planner.locations.count)
        case .name: break
        }
    }

    private mutating func setDevice(_ index: Int) {
        deviceIndex = index
        runtimes = runtimeChoices()
        runtimeIndex = wantedRuntime.flatMap { runtime in runtimes.firstIndex { $0.runtime == runtime } }.map { $0 + 1 } ?? 0
    }

    private mutating func setRuntime(_ index: Int) {
        runtimeIndex = index
        wantedRuntime = index > 0 ? runtimes[index - 1].runtime : nil
    }

    private mutating func openList() {
        let row = rows[cursor]
        switch row {
        case .device:
            let entries = [ChoiceList.Entry(id: 0, title: automaticLabel(.device))]
                + devices.enumerated().map { ChoiceList.Entry(id: $0.offset + 1, title: $0.element.name) }
            list = ChoiceList(entries: entries, selected: deviceIndex, noun: "device")
        case .runtime:
            let entries = [ChoiceList.Entry(id: 0, title: automaticLabel(.runtime))]
                + runtimes.enumerated().map { ChoiceList.Entry(id: $0.offset + 1, title: $0.element.label) }
            list = ChoiceList(entries: entries, selected: runtimeIndex, noun: "runtime")
        default: return
        }
        listRow = row
    }

    private mutating func handleList(_ key: TerminalKey) -> TerminalOutcome {
        guard var open = list else { return .pending }
        switch open.handle(key) {
        case .cancelled: return .cancelled
        case .back: closeList()
        case .confirmed:
            if let id = open.current?.id {
                if listRow == .device { setDevice(id) } else { setRuntime(id) }
            }
            closeList()
        case .pending: list = open
        }
        return .pending
    }

    private mutating func closeList() {
        list = nil
        listRow = nil
    }

    static func cycle(_ index: Int, by step: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        return ((index + step) % count + count) % count
    }
}
