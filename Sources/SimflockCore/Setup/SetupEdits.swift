import Foundation

/// The edits `setup` makes, as pure functions of a file's current content. Each reads an item's
/// state and returns the new content with a line per change, for the user. A file whose shape it
/// cannot edit safely is `Malformed`; nothing is written then.
public enum SetupEdits {
    public struct Malformed: Error, Equatable {
        public var reason: String
    }

    public struct Edited: Equatable {
        public var content: JSONValue
        public var lines: [String]
    }

    /// A hook event `setup` adds, with the matcher its entry needs (nil: none).
    public struct HookEvent: Sendable, Equatable {
        public var name: String
        public var matcher: String?
    }

    public static let claudeEvents = [HookEvent(name: "PreToolUse", matcher: "Bash"), HookEvent(name: "SessionEnd", matcher: nil)]
    public static let codexEvents = [HookEvent(name: "SessionEnd", matcher: nil)]

    /// Is this a command that runs `simflock hook`, and exactly that (`simflock hook`, or the
    /// binary's absolute path and `hook`)?
    static func simflockHook(_ command: String) -> (isSimflock: Bool, isExact: Bool) {
        let words = command.split(whereSeparator: \.isWhitespace).map(String.init)
        guard words.count >= 2, (words[0] as NSString).lastPathComponent == "simflock", words[1] == "hook" else {
            return (false, false)
        }
        let program = words[0] == "simflock" || (words[0].hasPrefix("/") && words[0].hasSuffix("/simflock"))
        return (true, program && words.count == 2)
    }

    static func groups(_ settings: JSONValue, _ event: String) throws(Malformed) -> [JSONValue] {
        guard settings.isObject else { throw Malformed(reason: "it is not a JSON object") }
        // An empty list reads as no hooks; adding one writes the object shape in its place.
        guard let hooks = settings["hooks"], hooks != .array([]) else { return [] }
        guard hooks.isObject else { throw Malformed(reason: "\"hooks\" is not an object") }
        guard let list = hooks[event] else { return [] }
        guard let groups = list.arrayValue, groups.allSatisfy(\.isObject) else {
            throw Malformed(reason: "\"hooks\".\"\(event)\" is not a list of objects")
        }
        return groups
    }

    static func matches(_ group: JSONValue, _ event: HookEvent) -> Bool {
        let matcher = group["matcher"]?.stringValue
        if let wanted = event.matcher { return matcher == wanted }
        return matcher == nil || matcher == "" || matcher == "*"
    }

    /// Per event: set up, a simflock entry that differs (its text), or missing.
    static func hookStates(_ settings: JSONValue, _ events: [HookEvent]) throws(Malformed) -> [(HookEvent, SetupState)] {
        var states: [(HookEvent, SetupState)] = []
        for event in events {
            var exact = false
            var other: String?
            for group in try groups(settings, event.name) {
                for hook in group["hooks"]?.arrayValue ?? [] {
                    guard let command = hook["command"]?.stringValue else { continue }
                    let kind = simflockHook(command)
                    guard kind.isSimflock else { continue }
                    if kind.isExact, hook["type"]?.stringValue == "command", matches(group, event) {
                        exact = true
                    } else {
                        let matcher = group["matcher"]?.stringValue.map { " with matcher \"\($0)\"" } ?? ""
                        other = other ?? "\(event.name) runs \"\(command)\"\(matcher)"
                    }
                }
            }
            states.append((event, exact ? .setUp : other.map(SetupState.different) ?? .notSetUp))
        }
        return states
    }

    public static func hookState(_ settings: JSONValue, _ events: [HookEvent]) throws(Malformed) -> SetupState {
        combined(try hookStates(settings, events).map(\.1))
    }

    /// Adds the entry of each event that is not set up. With `replace`, a simflock entry that
    /// differs is removed first (and a group it leaves empty); without it, such an event is left.
    public static func addHooks(_ settings: JSONValue, _ events: [HookEvent], replace: Bool) throws(Malformed) -> Edited {
        var content = settings
        var lines: [String] = []
        for (event, state) in try hookStates(settings, events) {
            if state == .setUp { continue }
            if case .different = state, !replace { continue }
            var groups = try groups(content, event.name)
            if replace {
                // Explicitly optional: JSONValue takes `nil` literals, which would become `.null`.
                groups = groups.compactMap { (group: JSONValue) -> JSONValue? in
                    let hooks = group["hooks"]?.arrayValue ?? []
                    let kept = hooks.filter { hook in !(hook["command"]?.stringValue.map { simflockHook($0).isSimflock } ?? false) }
                    if kept.count == hooks.count { return group }
                    for removed in hooks where !kept.contains(removed) {
                        lines.append("remove from hooks.\(event.name): \(removed.compact)")
                    }
                    if kept.isEmpty { return Optional<JSONValue>.none }
                    return group.setting("hooks", to: .array(kept))
                }
            }
            let entry = hookEntry(event)
            groups.append(entry)
            lines.append("add to hooks.\(event.name): \(entry.compact)")
            content = content.setting("hooks", to: (content["hooks"] ?? .object([])).setting(event.name, to: .array(groups)))
        }
        return Edited(content: content, lines: lines)
    }

    /// The group `setup` writes for an event, as `SetupTexts` prints it.
    static func hookEntry(_ event: HookEvent) -> JSONValue {
        let hook: JSONValue = .object([("type", "command"), ("command", .string(SetupTexts.hookCommand))])
        var pairs: [(String, JSONValue)] = []
        if let matcher = event.matcher { pairs.append(("matcher", .string(matcher))) }
        pairs.append(("hooks", [hook]))
        return .object(pairs)
    }

    static func excluded(_ settings: JSONValue) throws(Malformed) -> [String] {
        guard settings.isObject else { throw Malformed(reason: "it is not a JSON object") }
        guard let sandbox = settings["sandbox"] else { return [] }
        guard sandbox.isObject else { throw Malformed(reason: "\"sandbox\" is not an object") }
        guard let list = sandbox["excludedCommands"] else { return [] }
        guard let items = list.arrayValue, items.allSatisfy({ $0.stringValue != nil }) else {
            throw Malformed(reason: "\"sandbox\".\"excludedCommands\" is not a list of strings")
        }
        return items.compactMap(\.stringValue)
    }

    public static func sandboxState(_ settings: JSONValue, patterns: [String]) throws(Malformed) -> SetupState {
        let present = try excluded(settings)
        return patterns.allSatisfy(present.contains) ? .setUp : .notSetUp
    }

    /// Appends each missing pattern to `sandbox.excludedCommands`.
    public static func addSandboxPatterns(_ settings: JSONValue, patterns: [String]) throws(Malformed) -> Edited {
        let present = try excluded(settings)
        let missing = patterns.filter { !present.contains($0) }
        guard !missing.isEmpty else { return Edited(content: settings, lines: []) }
        let list: JSONValue = .array((present + missing).map(JSONValue.string))
        let sandbox = (settings["sandbox"] ?? .object([])).setting("excludedCommands", to: list)
        return Edited(
            content: settings.setting("sandbox", to: sandbox),
            lines: missing.map { "add to sandbox.excludedCommands: \(JSONValue.string($0).compact)" }
        )
    }

    static func isSimflockRule(_ line: String) -> Bool {
        let compact = line.filter { !$0.isWhitespace }
        return compact.hasPrefix("prefix_rule(") && compact.contains(#"pattern=["simflock"]"#)
    }

    public static func ruleState(_ text: String) -> SetupState {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        if lines.contains(SetupTexts.codexSandboxRule) { return .setUp }
        if let other = lines.first(where: isSimflockRule) { return .different(other) }
        return .notSetUp
    }

    /// The rules file with the line appended, or with `replace` a differing simflock rule replaced.
    public static func addRule(_ text: String, replace: Bool) -> (text: String, lines: [String]) {
        switch ruleState(text) {
        case .setUp, .unavailable:
            return (text, [])
        case .different where !replace:
            return (text, [])
        case let .different(old):
            let replaced = text.split(separator: "\n", omittingEmptySubsequences: false).map { line in
                isSimflockRule(String(line)) ? SetupTexts.codexSandboxRule : String(line)
            }
            return (replaced.joined(separator: "\n"), ["replace \(old) with \(SetupTexts.codexSandboxRule)"])
        case .notSetUp:
            let separator = text.isEmpty || text.hasSuffix("\n") ? "" : "\n"
            return (text + separator + SetupTexts.codexSandboxRule + "\n", ["append \(SetupTexts.codexSandboxRule)"])
        }
    }

    /// `isWanted` tells whether the file's `defaultDevice` names the wanted device type.
    public static func configState(_ config: JSONValue, isWanted: (String) -> Bool) throws(Malformed) -> SetupState {
        guard config.isObject else { throw Malformed(reason: "it is not a JSON object") }
        guard let value = config["defaultDevice"] else { return .notSetUp }
        guard let text = value.stringValue else { return .different("defaultDevice is \(value.compact)") }
        return isWanted(text) ? .setUp : .different("defaultDevice is \(JSONValue.string(text).compact)")
    }

    public static func setDefaultDevice(_ config: JSONValue, to name: String) -> Edited {
        let line = config["defaultDevice"] == nil ? "add" : "set"
        return Edited(
            content: config.setting("defaultDevice", to: .string(name)),
            lines: ["\(line) defaultDevice: \(JSONValue.string(name).compact)"]
        )
    }

    /// One state for several parts: set up when all are, different when one is, else not set up.
    static func combined(_ states: [SetupState]) -> SetupState {
        if states.allSatisfy({ $0 == .setUp }) { return .setUp }
        if let different = states.first(where: { if case .different = $0 { true } else { false } }) { return different }
        return .notSetUp
    }
}
