import Foundation

/// What `setup --remove` would do and does: the inverse of what `SetupPlanner` writes. It reads
/// no simulator and needs no agent to be installed: a file or link that is not there is unchanged.
/// The config file and the state folder stay.
public struct SetupRemover: Sendable {
    public let files: AgentFiles
    public let configFile: URL
    public let stateFolder: URL
    /// Every sandbox pattern `setup` writes, for every known wrapper, installed or not.
    public let sandboxPatterns: [String]

    public init(files: AgentFiles, configFile: URL, stateFolder: URL, sandboxPatterns: [String]) {
        self.files = files
        self.configFile = configFile
        self.stateFolder = stateFolder
        self.sandboxPatterns = sandboxPatterns
    }

    public init(_ dependencies: Dependencies) {
        self.init(
            files: AgentFiles(home: dependencies.environment.homeDirectory), configFile: dependencies.paths.configFile,
            stateFolder: dependencies.paths.stateFolder,
            sandboxPatterns: SetupTexts.claudeSandboxPatterns(wrappers: AgentRewrite.wrappers)
        )
    }

    public func path(_ item: SetupItemID) -> URL {
        files.path(item, config: configFile)
    }

    /// The plan for `items`: what each one removes, and nothing written yet.
    public func plan(_ items: [SetupItemID]) throws(SimflockError) -> SetupRemoval {
        var plan = SetupRemoval(entries: [], kept: [
            "\(configFile.path(percentEncoded: false)) (config file)",
            "\(stateFolder.path(percentEncoded: false)) (state folder)",
        ])
        let sorted = items.sorted()
        for item in sorted where item.kind == .skill {
            let url = path(item)
            switch SetupFiles.entry(at: url) {
            case .none:
                plan.entries.append(.init(item: item, path: url, result: .unchanged))
            case .link:
                plan.unlinks.append(url)
                plan.entries.append(.init(item: item, path: url, result: .wouldRemove, lines: ["remove the link \(url.path(percentEncoded: false))"]))
            case .folder:
                plan.entries.append(.init(item: item, path: url, result: .left, found: "a folder, not a link"))
            case .file:
                plan.entries.append(.init(item: item, path: url, result: .left, found: "a file, not a link"))
            }
        }
        let others = sorted.filter { $0.kind != .skill }
        for url in Set(others.map(path)).sorted(by: { $0.path < $1.path }) {
            let items = others.filter { path($0) == url }
            let before = try SetupFiles.read(url)
            var after = before
            var changes: [SetupItemID: [String]] = [:]
            if items == [SetupItemID(.sandbox, .codex)] {
                let edited = SetupEdits.removeRule(before ?? "")
                after = edited.text
                changes[items[0]] = edited.lines
            } else if before != nil {
                var value = try SetupPlanner.edit(url) { $0 }
                for item in items {
                    do {
                        let edited = try remove(item, value)
                        value = edited.content
                        changes[item] = edited.lines
                    } catch {
                        throw SetupPlanner.malformed(url, error.reason)
                    }
                }
                if !changes.values.allSatisfy(\.isEmpty) {
                    after = OrderedJSON.pretty(value, indent: before.map(OrderedJSON.indent) ?? "  ")
                }
            }
            for item in items {
                let lines = changes[item] ?? []
                plan.entries.append(.init(item: item, path: url, result: lines.isEmpty ? .unchanged : .wouldRemove, lines: lines))
            }
            if let after, after != before { plan.files.append(SetupPlan.File(url: url, before: before, after: after)) }
        }
        plan.entries.sort { $0.item < $1.item }
        return plan
    }

    private func remove(_ item: SetupItemID, _ value: JSONValue) throws(SetupEdits.Malformed) -> SetupEdits.Edited {
        switch (item.kind, item.harness) {
        case (.hooks, let harness?):
            try SetupEdits.removeHooks(value, harness == .claude ? SetupEdits.claudeEvents : SetupEdits.codexEvents)
        default:
            try SetupEdits.removeSandboxPatterns(value, patterns: sandboxPatterns)
        }
    }

    /// Writes the plan's files and removes its links; every entry that was to remove becomes `removed`.
    public func apply(_ plan: SetupRemoval) throws(SimflockError) -> SetupRemoval {
        for file in plan.files { try SetupFiles.write(file.after, to: file.url) }
        for url in plan.unlinks {
            let path = url.path(percentEncoded: false)
            guard unlink(path) == 0 || errno == ENOENT else { throw SetupFiles.writeError("unlink", path: path, errno: errno) }
        }
        var done = plan
        for index in done.entries.indices where done.entries[index].result == .wouldRemove {
            done.entries[index].result = .removed
        }
        return done
    }
}

/// What `setup --remove` will do, item by item, and the file contents and links that do it.
public struct SetupRemoval: Sendable, Equatable {
    public enum Result: String, Sendable {
        case removed
        case unchanged
        /// A folder or file where the skill link was: not simflock's to delete.
        case left
        case wouldRemove = "would_remove"
    }

    public struct Entry: Sendable, Equatable {
        public var item: SetupItemID
        public var path: URL
        public var result: Result
        /// The exact change, one line each, for the user.
        public var lines: [String] = []
        public var found: String?
    }

    public var entries: [Entry]
    public var files: [SetupPlan.File] = []
    public var unlinks: [URL] = []
    /// What `--remove` never touches, for the user to delete by hand.
    public var kept: [String]

    /// One JSON object: `items` (each with `item`, `harness`, `path`, `result`, and for a `left`
    /// one what is there), `kept`, and `next`.
    public func json() -> JSONValue {
        let items: [JSONValue] = entries.map { entry in
            var pairs: [(String, JSONValue)] = [
                ("item", .string(entry.item.kind.rawValue)),
                ("harness", entry.item.harness.map { .string($0.rawValue) } ?? .null),
                ("path", .string(entry.path.path(percentEncoded: false))),
                ("result", .string(entry.result.rawValue)),
            ]
            if let found = entry.found { pairs.append(("found", .string(found))) }
            return .object(pairs)
        }
        return .object([
            ("items", .array(items)), ("kept", .array(kept.map(JSONValue.string))), ("next", .array(next.map(JSONValue.string))),
        ])
    }

    public var next: [String] {
        entries.contains { $0.result == .removed || $0.result == .wouldRemove }
            ? ["Restart running agent sessions: they keep the hooks and rules they started with."] : []
    }

    /// The exact change of each item that removes, and what is left for each one that cannot.
    public var changes: [String] {
        var lines: [String] = []
        for entry in entries {
            let who = entry.item.harness.map { "\($0.displayName) " } ?? ""
            let path = entry.path.path(percentEncoded: false)
            switch entry.result {
            case .removed, .wouldRemove:
                lines.append("\(who)\(entry.item.title.lowercased()), \(path):")
                lines += entry.lines.map { "  \($0)" }
            case .left:
                lines.append("\(who)\(entry.item.title.lowercased()), \(path): left as it is (\(entry.found ?? "not simflock's"))")
            case .unchanged:
                lines.append("\(who)\(entry.item.title.lowercased()), \(path): nothing to remove")
            }
        }
        return lines
    }
}
