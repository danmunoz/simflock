import Foundation

/// `simflock init`: no lock, no state, no simulator. The CLI decides between the form and headless;
/// both end in the same plan and write.
public enum InitCommand {
    public struct Request: Sendable, Equatable {
        public var device: String?
        public var runtime: String?
        public var defaultSet: String?
        public var name: String?
        public var unset: [String] = []
        public var here = false
        public var main = false
        public var dryRun = false

        public init(
            device: String? = nil, runtime: String? = nil, defaultSet: String? = nil, name: String? = nil,
            unset: [String] = [], here: Bool = false, main: Bool = false, dryRun: Bool = false
        ) {
            self.device = device
            self.runtime = runtime
            self.defaultSet = defaultSet
            self.name = name
            self.unset = unset
            self.here = here
            self.main = main
            self.dryRun = dryRun
        }

        /// Any value flag makes `init` headless, even in a terminal.
        public var hasValueFlag: Bool {
            device != nil || runtime != nil || defaultSet != nil || name != nil || !unset.isEmpty
        }
    }

    /// The values the flags give, over the manifest that applies now. Each flag is checked with
    /// the resolver, so a bad one is `usage` naming the flag, and nothing is written.
    public static func values(_ request: Request, planner: InitPlanner) throws(SimflockError) -> InitValues {
        let flags: [(String, String?)] = [
            ("name", request.name), ("device", request.device), ("runtime", request.runtime), ("default", request.defaultSet),
        ]
        for key in request.unset {
            guard Manifest.keys.contains(key) else {
                throw SimflockError(
                    .usage,
                    message: "--unset \(key): the manifest's keys are \(Manifest.keys.joined(separator: ", ")).",
                    next: "simflock init --help"
                )
            }
            if flags.first(where: { $0.0 == key })?.1 != nil {
                throw SimflockError(
                    .usage, message: "--\(key) and --unset \(key) contradict each other; give one of them.", next: "simflock init --help"
                )
            }
        }
        for (key, value) in flags where value?.isEmpty == true {
            throw SimflockError(.usage, message: "--\(key) is empty. Leave it out, or use --unset \(key).", next: "simflock init --help")
        }
        var values = InitValues(planner.current)
        if request.unset.contains("name") { values.name = nil }
        if request.unset.contains("device") { values.device = nil }
        if request.unset.contains("runtime") { values.runtime = nil }
        if request.unset.contains("default") { values.defaultSet = nil }
        if let name = request.name { values.name = name }
        if let set = request.defaultSet { values.defaultSet = try ServiceSet.named(set) }
        if request.device != nil || request.runtime != nil {
            // The flags as a claim's, so a bad one is `usage` naming the flag.
            var base = values
            base.device = request.device == nil ? values.device : nil
            base.runtime = request.runtime == nil ? values.runtime : nil
            do {
                _ = try planner.resolver.resolve(
                    RequestArguments(command: "claim", device: request.device, runtime: request.runtime),
                    checkout: planner.checkout, manifest: base.manifest(file: planner.current?.file ?? planner.file(.here))
                )
            } catch {
                guard error.id == .usage, error.next == nil else { throw error }
                throw SimflockError(.usage, message: error.message, next: "simflock init --help", extras: error.extras)
            }
            if let device = request.device { values.device = device }
            if let runtime = request.runtime { values.runtime = runtime }
        }
        return values
    }

    /// Headless: plans the values the flags give and writes unless `--dry-run`. With no value
    /// flag it writes nothing, as `--dry-run`.
    public static func headless(_ request: Request, planner: InitPlanner) throws(SimflockError) -> InitPlan {
        let location = try planner.location(here: request.here, main: request.main)
        let plan = try planner.plan(try values(request, planner: planner), at: location)
        return request.dryRun || !request.hasValueFlag ? plan : try planner.apply(plan)
    }

    /// What is left for the user after `plan`.
    public static func next(_ plan: InitPlan, request: Request? = nil) -> [String] {
        if let request, !request.hasValueFlag {
            return ["`simflock init --device '<model>' --runtime <version>` writes the device and OS the project names; "
                + "`simflock init --help` lists the flags."]
        }
        guard plan.result != .unchanged else { return [] }
        let path = plan.file.path(percentEncoded: false)
        var lines = ["Show the owner \(path), then commit it or ignore it there."]
        if let replaces = plan.replaces {
            lines.append("It replaces \(replaces.path(percentEncoded: false)) for this checkout only; the other worktrees still read that one.")
        }
        if let own = plan.shadowedBy {
            lines.append("This checkout has its own \(own.path(percentEncoded: false)), which still applies here.")
        }
        return lines
    }

    /// The headless JSON.
    public static func json(_ plan: InitPlan, request: Request) -> JSONValue {
        var pairs: [(String, JSONValue)] = [
            ("file", .string(plan.file.path(percentEncoded: false))), ("location", .string(plan.location.rawValue)),
            ("result", .string(plan.result.rawValue)), ("manifest", plan.object),
            ("resolved", .object([
                ("project", .string(plan.resolved.project)), ("set", .string(plan.resolved.set.rawValue)),
                ("deviceType", .string(plan.resolved.deviceType.identifier)), ("runtime", .string(plan.resolved.runtime.identifier)),
            ])),
        ]
        if let replaces = plan.replaces { pairs.append(("replaces", .string(replaces.path(percentEncoded: false)))) }
        pairs.append(("next", .array(next(plan, request: request).map { .string($0) })))
        return .object(pairs)
    }

    /// The header before the first question: the checkout, the project and the manifest that
    /// applies now.
    public static func header(planner: InitPlanner) -> [String] {
        var lines = [
            "simflock init sets up this project's .simflock.json: the device, runtime and default set a plain "
                + "`simflock claim` takes here.",
            "",
            "Checkout: \(planner.checkout.root)",
            "Project:  \(planner.current?.name ?? planner.checkout.project) (from \(planner.projectSource))",
        ]
        if let current = planner.current {
            lines.append("Manifest: \(current.file.path(percentEncoded: false))")
            let values = InitValues(current)
            for key in Manifest.keys {
                if let value = values.value(key) { lines.append("  \(key): \(value)") }
            }
        } else {
            lines.append("Manifest: none, so claims here take each Mac's defaults.")
        }
        return lines
    }

    /// The two dim lines above the form: the checkout and the manifest that applies now, `~` paths.
    public static func context(planner: InitPlanner, home: String, style: TerminalStyle = .plain) -> [String] {
        let manifest = planner.current.map { TerminalText.abbreviate($0.file.path(percentEncoded: false), home: home) } ?? "none yet"
        return [
            style.dim("Checkout: " + TerminalText.abbreviate(planner.checkout.root, home: home)),
            style.dim("Manifest: " + manifest),
        ]
    }

    /// The old and the new content of the file, its path shortened against `home` when given.
    public static func changes(_ plan: InitPlan, home: String = "") -> [String] {
        let path = TerminalText.abbreviate(plan.file.path(percentEncoded: false), home: home)
        guard plan.result != .unchanged else {
            // No file and every value at its default: a file would change nothing.
            guard plan.old != nil else {
                return ["Nothing to write: every value is at its default, which claims here already get without a "
                    + ".simflock.json. Choose a device, runtime or default set to write one."]
            }
            return ["\(path) already holds this; nothing to write."]
        }
        var lines: [String] = []
        if let old = plan.old {
            lines.append("\(path) now:")
            lines += old.split(separator: "\n", omittingEmptySubsequences: false).dropLast().map { "  \($0)" }
            lines.append("")
            lines.append("It becomes:")
        } else {
            lines.append("New file \(path):")
        }
        lines += plan.new.split(separator: "\n", omittingEmptySubsequences: false).dropLast().map { "  \($0)" }
        return lines
    }

    /// What a plain `claim` here gets, and what is left.
    public static func summary(_ plan: InitPlan, home: String = "") -> String {
        let resolved = plan.resolved
        var lines = [
            "A plain `simflock claim` here now gets: \(resolved.set.rawValue), \(resolved.deviceType.name), "
                + "\(resolved.runtime.name) (project \(resolved.project)).",
        ]
        var paths = [plan.file, plan.replaces, plan.shadowedBy].compactMap { $0?.path(percentEncoded: false) }
        paths.sort { $0.count > $1.count }
        let next = (next(plan) + ["Add project routing (another device or OS for some tasks) to AGENTS.md if it needs any."]).map { line in
            paths.reduce(line) { $0.replacingOccurrences(of: $1, with: TerminalText.abbreviate($1, home: home)) }
        }
        if plan.result != .unchanged {
            lines.append("")
            lines.append("Next:")
            lines += next.map { "- \($0)" }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// The warning when the name changes: the `account` simulator is keyed on the project.
    public static func nameWarning(from old: String, to new: String) -> String? {
        guard old != new else { return nil }
        return "The project's account simulator is kept per project name: \"\(new)\" gets a new one (signed out), and "
            + "\"\(old)\"'s stays until you delete it."
    }
}
