import Foundation

/// The edits `setup --remove` makes: the inverse of `SetupEdits`' additions, as pure functions
/// of a file's current content. Only what `simflock hook`, the sandbox patterns and the rule
/// line identify as simflock's goes; everything else keeps its place and formatting.
extension SetupEdits {
    /// Removes each simflock hook of `events`, the group it leaves empty, and an event list or
    /// `hooks` object that the removal empties.
    public static func removeHooks(_ settings: JSONValue, _ events: [HookEvent]) throws(Malformed) -> Edited {
        var content = settings
        var lines: [String] = []
        for event in events {
            var removedHere = false
            // Explicitly optional: JSONValue takes `nil` literals, which would become `.null`.
            let groups = try groups(content, event.name).compactMap { (group: JSONValue) -> JSONValue? in
                let hooks = group["hooks"]?.arrayValue ?? []
                let kept = hooks.filter { hook in !(hook["command"]?.stringValue.map { simflockHook($0).isSimflock } ?? false) }
                if kept.count == hooks.count { return group }
                removedHere = true
                for removed in hooks where !kept.contains(removed) {
                    lines.append("remove from hooks.\(event.name): \(removed.compact)")
                }
                if kept.isEmpty { return Optional<JSONValue>.none }
                return group.setting("hooks", to: .array(kept))
            }
            guard removedHere, let hooks = content["hooks"] else { continue }
            let rest = groups.isEmpty ? hooks.removing(event.name) : hooks.setting(event.name, to: .array(groups))
            if case .object(let pairs) = rest, pairs.isEmpty {
                content = content.removing("hooks")
            } else {
                content = content.setting("hooks", to: rest)
            }
        }
        return Edited(content: content, lines: lines)
    }

    /// Removes each of `patterns` from `sandbox.excludedCommands`, and the list or `sandbox`
    /// object that the removal empties.
    public static func removeSandboxPatterns(_ settings: JSONValue, patterns: [String]) throws(Malformed) -> Edited {
        let present = try excluded(settings)
        let gone = present.filter(patterns.contains)
        guard !gone.isEmpty, let sandbox = settings["sandbox"] else { return Edited(content: settings, lines: []) }
        let kept = present.filter { !patterns.contains($0) }
        let rest = kept.isEmpty ? sandbox.removing("excludedCommands") : sandbox.setting("excludedCommands", to: .array(kept.map(JSONValue.string)))
        let content: JSONValue
        if case .object(let pairs) = rest, pairs.isEmpty {
            content = settings.removing("sandbox")
        } else {
            content = settings.setting("sandbox", to: rest)
        }
        return Edited(content: content, lines: gone.map { "remove from sandbox.excludedCommands: \(JSONValue.string($0).compact)" })
    }

    /// The rules file without its simflock rule lines.
    public static func removeRule(_ text: String) -> (text: String, lines: [String]) {
        var removed: [String] = []
        let kept = text.split(separator: "\n", omittingEmptySubsequences: false).filter { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed == SetupTexts.codexSandboxRule || isSimflockRule(trimmed) else { return true }
            removed.append("remove \(trimmed)")
            return false
        }
        return (kept.joined(separator: "\n"), removed)
    }
}
