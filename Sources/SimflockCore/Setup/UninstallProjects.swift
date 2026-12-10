import Foundation

/// A project's agent settings file holding simflock entries, which `uninstall` lists and never
/// edits (a project's settings are the project's; the owner added them by hand).
public struct UninstallProjectSettings: Sendable, Equatable {
    public var path: String
    /// Each entry as `setup --remove` would name it: `hooks.PreToolUse: {…}`,
    /// `sandbox.excludedCommands: "simflock *"`, a rules line.
    public var entries: [String]
}

/// The checkouts simflock recorded, and what `uninstall` lists in them: the `.simflock.json`
/// manifests it keeps and project agent settings that name simflock. A checkout it never recorded
/// is not looked at.
enum UninstallProjects {
    /// Every checkout `state.json` names (claims, records' last checkout) and the event log
    /// (any line with a `checkout`, the rotated file included).
    static func checkouts(state: State, stateFolder: URL) -> Set<String> {
        var found = Set(state.claims.map(\.key.checkout))
        found.formUnion(state.simulators.compactMap(\.lastCheckout))
        for name in [EventLog.rotatedFileName, EventLog.fileName] {
            let file = stateFolder.appending(path: name, directoryHint: .notDirectory)
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
            for line in text.split(separator: "\n") {
                guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      let checkout = object["checkout"] as? String
                else { continue }
                found.insert(checkout)
            }
        }
        return found
    }

    /// Each checkout that still exists, and its main worktree.
    static func roots(_ checkouts: Set<String>) -> [String] {
        var roots = Set<String>()
        for checkout in checkouts {
            guard let found = try? Checkout.find(from: URL(filePath: checkout, directoryHint: .isDirectory)) else { continue }
            roots.insert(found.root)
            if let main = found.mainWorktree { roots.insert(main) }
        }
        return roots.sorted()
    }

    static func manifests(in roots: [String]) -> [String] {
        roots.map { URL(filePath: $0, directoryHint: .isDirectory).appending(path: Manifest.fileName).path(percentEncoded: false) }
            .filter { FileManager.default.fileExists(atPath: $0) }.sorted()
    }

    /// The project settings files in `roots` with a simflock hook, sandbox pattern or rule line.
    /// A file that does not read is not looked into.
    static func settings(in roots: [String], sandboxPatterns: [String]) -> [UninstallProjectSettings] {
        var found: [UninstallProjectSettings] = []
        for root in roots {
            let folder = URL(filePath: root, directoryHint: .isDirectory)
            for name in [".claude/settings.json", ".claude/settings.local.json", ".codex/hooks.json"] {
                let url = folder.appending(path: name)
                guard let text = try? SetupFiles.read(url), let value = try? OrderedJSON.parse(text) else { continue }
                var lines: [String] = []
                let events = name.hasPrefix(".codex") ? SetupEdits.codexEvents : SetupEdits.claudeEvents
                lines += (try? SetupEdits.removeHooks(value, events).lines) ?? []
                if !name.hasPrefix(".codex") {
                    lines += (try? SetupEdits.removeSandboxPatterns(value, patterns: sandboxPatterns).lines) ?? []
                }
                if !lines.isEmpty { found.append(.init(path: url.path(percentEncoded: false), entries: lines.map(entry))) }
            }
            let rules = folder.appending(path: ".codex/rules", directoryHint: .isDirectory)
            for name in UninstallFiles.entries(rules) where name.hasSuffix(".rules") {
                let url = rules.appending(path: name)
                guard let text = try? SetupFiles.read(url) else { continue }
                let lines = SetupEdits.removeRule(text).lines
                if !lines.isEmpty { found.append(.init(path: url.path(percentEncoded: false), entries: lines.map(entry))) }
            }
        }
        return found
    }

    /// `remove from hooks.SessionEnd: {…}` as `hooks.SessionEnd: {…}`.
    static func entry(_ line: String) -> String {
        for prefix in ["remove from ", "remove "] where line.hasPrefix(prefix) { return String(line.dropFirst(prefix.count)) }
        return line
    }
}
