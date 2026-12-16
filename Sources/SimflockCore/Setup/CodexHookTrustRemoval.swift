import Foundation

/// What `uninstall` takes out of `~/.codex/config.toml`: the `/hooks` trust records of simflock's
/// SessionEnd hook, so a later `setup` writes a hook that Codex asks about again, as on a Mac that
/// never had simflock. Codex writes these records, not `setup`; `setup --remove` keeps them.
extension CodexHookTrust {
    /// The keys of the records that are simflock's: a SessionEnd key under `hooks.json`'s path (as
    /// written or resolved) whose `trusted_hash` is the hash of the entry `setup` writes, which
    /// finds it after the hook itself is gone; or the key of an exact simflock entry still in
    /// `hooks.json`, with that entry's hash (any hash, when simflock cannot compute it). A record
    /// with another hash is another hook's trust and stays.
    static func simflockKeys(files: AgentFiles, toml: String) -> [String] {
        let states = states(toml: toml)
        let setupHash = hash(command: SetupTexts.hookCommand, matcher: nil)
        let written = files.codexHooks.path(percentEncoded: false)
        let resolved = files.codexHooks.resolvingSymlinksInPath().path(percentEncoded: false)
        var keys = Set<String>()
        for (key, state) in states {
            guard let recorded = state.trustedHash, recorded == setupHash,
                  [written, resolved].contains(where: { isSessionEndKey(key, path: $0) })
            else { continue }
            keys.insert(key)
        }
        for entry in entries(files: files) {
            guard let recorded = states[entry.key]?.trustedHash, entry.hash == nil || entry.hash == recorded else { continue }
            keys.insert(entry.key)
        }
        return keys.sorted()
    }

    /// `<path>:session_end:<group>:<hook>`, both indexes numbers.
    static func isSessionEndKey(_ key: String, path: String) -> Bool {
        let prefix = "\(path):session_end:"
        guard key.hasPrefix(prefix) else { return false }
        let indexes = key.dropFirst(prefix.count).split(separator: ":", omittingEmptySubsequences: false)
        return indexes.count == 2 && indexes.allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isNumber) }
    }

    /// `toml` without the records at `keys`, in either shape: a `[hooks.state."<key>"]` table with
    /// its lines and the blank lines after them, or a `"<key>" = { … }` line under `[hooks.state]`.
    /// Every other line stays as it is. `lines` names each record removed, for the owner.
    static func removeRecords(_ toml: String, keys: Set<String>) -> (text: String, lines: [String]) {
        guard !keys.isEmpty else { return (toml, []) }
        var kept: [Substring] = []
        var removed: [String] = []
        var dropping = false
        var inState = false
        for line in toml.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("[") {
                let header = trimmed.drop { $0 == "[" }.trimmingCharacters(in: .whitespaces)
                inState = header.hasPrefix("hooks.state") && header.dropFirst("hooks.state".count).first == "]"
                dropping = false
                if header.hasPrefix("hooks.state."), let key = quoted(header.dropFirst("hooks.state.".count)), keys.contains(key.value) {
                    dropping = true
                    removed.append("remove [hooks.state.\(json(key.value))]")
                    continue
                }
            } else if dropping, !trimmed.hasPrefix("#") {
                continue
            } else if dropping {
                // A comment most likely heads the table after it: it stays, and so does the rest.
                dropping = false
            } else if inState, let key = quoted(Substring(trimmed)), keys.contains(key.value) {
                removed.append("remove \(json(key.value)) under [hooks.state]")
                continue
            }
            kept.append(line)
        }
        guard !removed.isEmpty else { return (toml, []) }
        var text = kept.joined(separator: "\n")
        // A record at the end takes the file's last line break with it.
        if toml.hasSuffix("\n"), !text.isEmpty, !text.hasSuffix("\n") { text += "\n" }
        return (text, removed)
    }
}
