import Foundation

/// Codex's `/hooks` trust of simflock's hook, in `~/.codex/config.toml`: part of Codex's settings
/// for `uninstall`, asked about with them. Without this, a `setup` after `uninstall` writes the
/// same hook and Codex runs it on the old trust, never asking, unlike on a new Mac.
extension UninstallFiles {
    /// `would_remove` with a line per record, `unchanged` when there is none (or no file), and
    /// `unreadable` when the file does not read.
    func hookTrust() -> UninstallItem {
        var item = UninstallItem(item: "hook_trust", harness: .codex, path: files.codexConfig, result: "unchanged")
        do {
            guard let toml = try SetupFiles.read(files.codexConfig) else { return item }
            let edited = CodexHookTrust.removeRecords(toml, keys: Set(CodexHookTrust.simflockKeys(files: files, toml: toml)))
            if !edited.lines.isEmpty {
                item.result = "would_remove"
                item.lines = edited.lines
            }
        } catch {
            item.result = "unreadable"
            item.message = error.message
        }
        return item
    }

    /// Reads the file again (Codex may have written it since) and writes it without simflock's
    /// records, `config.toml.bak` first. Call it before the hooks go from `hooks.json`: a record
    /// of an entry that is not `setup`'s own is found by that entry's place there.
    func removeHookTrust(_ item: inout UninstallItem) {
        let path = files.codexConfig
        let toml: String?
        do {
            toml = try SetupFiles.read(path)
        } catch {
            item.result = "unreadable"
            item.message = error.message
            return
        }
        guard let toml else {
            item.result = "unchanged"
            return
        }
        let edited = CodexHookTrust.removeRecords(toml, keys: Set(CodexHookTrust.simflockKeys(files: files, toml: toml)))
        guard !edited.lines.isEmpty else {
            item.result = "unchanged"
            return
        }
        do {
            try SetupFiles.write(edited.text, to: path)
            item.result = "removed"
            item.lines = edited.lines
        } catch {
            item.result = "failed"
            item.message = error.message
        }
    }
}
