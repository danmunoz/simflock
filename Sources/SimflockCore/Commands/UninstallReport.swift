import Foundation

/// What `uninstall` would delete or did, as one JSON object (headless) or text (a terminal, `text(home:width:style:)`).
public struct UninstallReport: Sendable, Equatable {
    public enum Result: String, Sendable {
        /// `--dry-run`: nothing changed.
        case wouldDelete = "would_delete"
        case done
        /// Something failed or appeared meanwhile; a second `uninstall` finishes it.
        case incomplete
        /// The owner said no in a terminal; nothing changed.
        case cancelled
    }

    public var result: Result
    public var claims: [UninstallClaim]
    public var simulators: [UninstallSimulator]
    public var files: [UninstallItem]
    /// The `.simflock.json` files left in the recorded checkouts and their main worktrees.
    public var manifests: [String] = []
    public var projectSettings: [UninstallProjectSettings] = []

    /// Anything to delete, release or edit.
    public var hasWork: Bool {
        !claims.isEmpty || !simulators.isEmpty || files.contains { $0.result == "would_remove" }
    }

    static let strayText = "Named like simflock's, not recorded: simflock has no record of creating these. One may be a "
        + "project's signed-in simulator whose record was lost (for example, the state folder was removed); deleting it "
        + "loses the sign-in. To keep one, rename it, or record it with `simflock doctor --adopt \"<name>\"` and leave "
        + "simflock installed."
    static let dedicatedText = "Dedicated simulators may hold a signed-in Apple Account; deleting one loses the sign-in."
    static let manifestText = "The .simflock.json manifests in the checkouts simflock recorded (state.json and the event log) "
        + "and their main worktrees are kept: they belong to the projects. A checkout simflock never recorded is not listed."
    static let projectSettingsText = "simflock never edits a project's agent settings: remove its entries from these files by "
        + "hand."

    public var notes: [String] {
        var notes: [String] = []
        if simulators.contains(where: { $0.group == .dedicated }) { notes.append(Self.dedicatedText) }
        if simulators.contains(where: { $0.group == .stray }) { notes.append(Self.strayText) }
        notes.append(Self.manifestText)
        if !projectSettings.isEmpty { notes.append(Self.projectSettingsText) }
        return notes
    }

    public var next: [String] {
        switch result {
        case .wouldDelete, .cancelled:
            return []
        case .incomplete:
            return ["Fix what failed above, then run simflock uninstall again: it deletes what is left."]
        case .done:
            var steps: [String] = []
            if files.contains(where: { Self.agentItems.contains($0.item) && $0.result == "removed" }) {
                steps.append("Restart running agent sessions: they keep the skill, hooks and rules they started with.")
            }
            steps.append("Remove simflock itself the way it was installed (brew uninstall simflock).")
            return steps
        }
    }

    /// Whether anything failed, could not be read, or was left for a second run.
    var isIncomplete: Bool {
        simulators.contains { ["failed", "skipped"].contains($0.result) }
            || files.contains { ["failed", "unreadable"].contains($0.result) || ($0.result == "left" && $0.message != nil) }
    }

    // MARK: JSON

    /// Keys in this order: `result`, `claims`, `simulators`, `files`, `manifests`,
    /// `projectSettings`, `notes`, `next`.
    public var json: JSONValue {
        let claims: [JSONValue] = claims.map { claim in
            .object([
                ("claimId", .string(claim.claimID)), ("udid", .string(claim.udid)), ("set", .string(claim.set)),
                ("checkout", .string(claim.checkout)), ("identity", claim.identity.map(JSONValue.string) ?? .null),
                ("result", .string(claim.result)),
            ])
        }
        let simulators: [JSONValue] = simulators.map { row in
            var pairs: [(String, JSONValue)] = [
                ("group", .string(row.group.rawValue)), ("udid", row.udid.map(JSONValue.string) ?? .null), ("name", .string(row.name)),
                ("set", .string(row.set)), ("project", row.project.map(JSONValue.string) ?? .null), ("state", .string(row.state)),
                ("result", .string(row.result)),
            ]
            if let message = row.message { pairs.append(("message", .string(message))) }
            return .object(pairs)
        }
        let files: [JSONValue] = files.map { item in
            var pairs: [(String, JSONValue)] = [
                ("item", .string(item.item)), ("harness", item.harness.map { .string($0.rawValue) } ?? .null),
                ("path", .string(item.pathText)), ("result", .string(item.result)),
            ]
            if let found = item.found { pairs.append(("found", .string(found))) }
            if !item.kept.isEmpty { pairs.append(("kept", .array(item.kept.map(JSONValue.string)))) }
            if let message = item.message { pairs.append(("message", .string(message))) }
            return .object(pairs)
        }
        let settings: [JSONValue] = projectSettings.map { file in
            .object([("path", .string(file.path)), ("entries", .array(file.entries.map(JSONValue.string)))])
        }
        return .object([
            ("result", .string(result.rawValue)), ("claims", .array(claims)), ("simulators", .array(simulators)),
            ("files", .array(files)), ("manifests", .array(manifests.map(JSONValue.string))), ("projectSettings", .array(settings)),
            ("notes", .array(notes.map(JSONValue.string))), ("next", .array(next.map(JSONValue.string))),
        ])
    }

    /// The items in agents' own files: the skill link, and what the owner is asked about per agent.
    public static let agentItems: Set<String> = settingsItems.union(["skill"])
    /// What the owner is asked about per agent: its settings, and Codex's trust of its hook.
    public static let settingsItems: Set<String> = ["hooks", "sandbox", "hook_trust"]

    static func title(_ item: String) -> String {
        switch item {
        case "skill": "skill link"
        case "hooks": "hooks"
        case "sandbox": "sandbox rule"
        case "hook_trust": "hook trust in /hooks"
        case "config": "config file"
        case "config_folder": "config folder"
        case "state_folder": "state folder"
        default: item
        }
    }

    static func label(_ result: String) -> String {
        switch result {
        case "would_delete": "delete"
        case "would_drop": "forget the name"
        case "would_remove": "remove"
        case "not_found": "already gone"
        case "left": "kept"
        default: result.replacingOccurrences(of: "_", with: " ")
        }
    }
}
