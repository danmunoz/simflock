import CryptoKit
import Foundation

/// Whether Codex's `/hooks` trusted simflock's SessionEnd hook. Codex runs a hook only once the
/// owner trusts it there, and records that in `~/.codex/config.toml` as a table
/// `[hooks.state."<key>"]`, the key `<hooks.json path>:<event>:<group>:<hook>` (for example
/// `/Users/me/.codex/hooks.json:session_end:0:0`), with a `trusted_hash` of the entry. Codex runs
/// the hook when that hash is the entry's current one and `enabled` is not `false`.
///
/// The hash (Codex's `hook_hash` and `version_for_toml`, 0.171.0) is `sha256:` and the hex SHA-256
/// of the compact JSON, keys sorted, of `{"event_name": "session_end", "matcher": <the group's,
/// left out when it has none>, "hooks": [<the entry with "async": false and "timeout" filled>]}`;
/// a SessionEnd timeout defaults to 1 s. simflock computes it only for the entry `setup` writes
/// (`type` and `command`); for any other entry a recorded hash reads as trusted.
public enum CodexHookTrust: Sendable, Equatable {
    case trusted
    /// A trust record at the key whose hash is not this entry's: it changed since, or another
    /// hook was trusted at that place. Codex asks again.
    case modified
    case untrusted
    /// Trusted, then turned off in `/hooks`.
    case disabled
    /// `config.toml` is there but does not read.
    case unknown(String)

    struct Entry: Equatable {
        var key: String
        /// Nil when simflock cannot compute it.
        var hash: String?
    }

    struct State: Equatable {
        var trustedHash: String?
        var enabled = true
    }

    /// Nil when `hooks.json` holds no simflock SessionEnd hook to look up. `hooks` stands for the
    /// file's text when given: what `setup` is about to write.
    public static func read(files: AgentFiles, hooks: String? = nil) -> CodexHookTrust? {
        let entries = entries(files: files, text: hooks)
        guard !entries.isEmpty else { return nil }
        guard FileManager.default.fileExists(atPath: files.codexConfig.path(percentEncoded: false)) else { return .untrusted }
        let text: String
        do {
            text = try String(contentsOf: files.codexConfig, encoding: .utf8)
        } catch {
            return .unknown(error.localizedDescription)
        }
        return status(entries, states: states(toml: text))
    }

    /// The best of the entries' states: one trusted entry runs.
    static func status(_ entries: [Entry], states: [String: State]) -> CodexHookTrust {
        var found: [CodexHookTrust] = []
        for entry in entries {
            guard let state = states[entry.key], let recorded = state.trustedHash else { continue }
            if let hash = entry.hash, hash != recorded {
                found.append(.modified)
            } else {
                found.append(state.enabled ? .trusted : .disabled)
            }
        }
        for status in [CodexHookTrust.trusted, .disabled, .modified] where found.contains(status) { return status }
        return .untrusted
    }

    /// Each exact `simflock hook` entry of SessionEnd: its key, under the path as written and as
    /// resolved, and its hash.
    static func entries(files: AgentFiles, text: String? = nil) -> [Entry] {
        guard let text = text ?? (try? String(contentsOf: files.codexHooks, encoding: .utf8)),
              let settings = try? OrderedJSON.parse(text),
              let event = SetupEdits.codexEvents.first,
              let groups = try? SetupEdits.groups(settings, event.name)
        else { return [] }
        let written = files.codexHooks.path(percentEncoded: false)
        let resolved = files.codexHooks.resolvingSymlinksInPath().path(percentEncoded: false)
        let paths = written == resolved ? [written] : [written, resolved]
        var entries: [Entry] = []
        for (g, group) in groups.enumerated() where SetupEdits.matches(group, event) {
            for (h, hook) in (group["hooks"]?.arrayValue ?? []).enumerated() {
                guard hook["type"]?.stringValue == "command", let command = hook["command"]?.stringValue,
                      SetupEdits.simflockHook(command).isExact
                else { continue }
                let plain = if case let .object(pairs) = hook { pairs.allSatisfy { ["type", "command"].contains($0.0) } } else { false }
                let hash = plain ? hash(command: command, matcher: group["matcher"]?.stringValue) : nil
                entries += paths.map { Entry(key: "\($0):session_end:\(g):\(h)", hash: hash) }
            }
        }
        return entries
    }

    /// Codex's hash of a SessionEnd entry with only `type` and `command`.
    static func hash(command: String, matcher: String?) -> String {
        let hook = #"{"async":false,"command":\#(json(command)),"timeout":1,"type":"command"}"#
        let matcherPart = matcher.map { #","matcher":\#(json($0))"# } ?? ""
        let identity = #"{"event_name":"session_end","hooks":[\#(hook)]\#(matcherPart)}"#
        return "sha256:" + SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// A string as serde_json writes it: `"` and `\` escaped, control characters as `\n`-style
    /// or `\u00XX`, everything else as is.
    static func json(_ string: String) -> String {
        var out = "\""
        for scalar in string.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            case _ where scalar.value < 0x20: out += String(format: "\\u%04x", scalar.value)
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }

    /// Each `hooks.state` key's `trusted_hash` and `enabled`, from either shape: a table
    /// `[hooks.state."<key>"]`, or `"<key>" = { trusted_hash = "…" }` under `[hooks.state]`.
    static func states(toml: String) -> [String: State] {
        var bodies: [String: String] = [:]
        var current: String?
        var inState = false
        for line in toml.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("[") {
                let header = trimmed.drop { $0 == "[" }.trimmingCharacters(in: .whitespaces)
                inState = header.hasPrefix("hooks.state") && header.dropFirst("hooks.state".count).first == "]"
                current = nil
                if header.hasPrefix("hooks.state."), let key = quoted(header.dropFirst("hooks.state.".count)) {
                    current = key.value
                    bodies[key.value, default: ""] += ""
                }
                continue
            }
            if let current {
                bodies[current, default: ""] += trimmed + "\n"
            } else if inState, let key = quoted(Substring(trimmed)) {
                bodies[key.value, default: ""] += key.rest.trimmingCharacters(in: CharacterSet(charactersIn: " ={}"))
                    .replacingOccurrences(of: ",", with: "\n") + "\n"
            }
        }
        return bodies.mapValues(state)
    }

    /// `trusted_hash = "…"` and `enabled = false` lines of one key's body.
    private static func state(_ body: String) -> State {
        var state = State()
        for line in body.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2 else { continue }
            switch parts[0] {
            case "trusted_hash": state.trustedHash = quoted(Substring(parts[1]))?.value
            case "enabled": state.enabled = parts[1] != "false"
            default: break
            }
        }
        return state
    }

    /// A TOML basic or literal string at the start of `text`, and what follows it.
    static func quoted(_ text: Substring) -> (value: String, rest: String)? {
        guard let quote = text.first, quote == "\"" || quote == "'" else { return nil }
        var value = ""
        var index = text.index(after: text.startIndex)
        while index < text.endIndex {
            let character = text[index]
            if character == quote {
                return (value, String(text[text.index(after: index)...]))
            }
            if quote == "\"", character == "\\" {
                index = text.index(after: index)
                guard index < text.endIndex else { return nil }
                value.append(text[index])
            } else {
                value.append(character)
            }
            index = text.index(after: index)
        }
        return nil
    }
}
