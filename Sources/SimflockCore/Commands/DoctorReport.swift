import Foundation

/// What `doctor` prints, computed once; `json` and `text` are two views of it.
public struct DoctorReport: Sendable {
    /// Something that stops a claim, loses a place in the pool or leaves an agent without its
    /// skill. `error` is the error a `claim` would print for it, when there is one.
    public struct Problem: Sendable {
        public var check: String
        public var error: SimflockError?
        public var message: String
        /// A command that repairs it, or nil when only the owner can.
        public var fix: String?

        public init(check: String, error: SimflockError) {
            self.check = check
            self.error = error
            self.message = error.message
            self.fix = nil
        }

        public init(check: String, message: String, fix: String? = nil) {
            self.check = check
            self.error = nil
            self.message = message
            self.fix = fix
        }
    }

    /// Worth knowing, and nothing is broken.
    public struct Warning: Sendable, Equatable {
        public var check: String
        public var message: String
        public var command: String?

        public init(check: String, message: String, command: String? = nil) {
            self.check = check
            self.message = message
            self.command = command
        }
    }

    /// One repair `--fix` or `--adopt` tried: `delete` (`deleted`, `failed`, `skipped`),
    /// `relink` (`relinked`, `failed`) or `adopt` (`adopted`).
    public struct Fixed: Sendable, Equatable {
        public var fix: String
        public var subject: String
        public var result: String
        public var message: String?
    }

    /// A `setup` item: `set_up`, `not_set_up`, `different`, `unavailable`, `broken` (a skill
    /// link whose destination is gone) or `unreadable`.
    public struct SetupRow: Sendable, Equatable {
        public var item: SetupItemID
        public var path: String
        public var state: String
        public var detail: String?
        /// The command that sets it up, replaces it or repairs it.
        public var command: String?

        public init(item: SetupItemID, path: String, state: String, detail: String? = nil, command: String? = nil) {
            self.item = item
            self.path = path
            self.state = state
            self.detail = detail
            self.command = command
        }
    }

    public struct Project: Sendable, Equatable {
        public var checkout: String
        public var project: String
        public var mainWorktree: String?
        /// The manifest that applies here, or nil.
        public var manifest: String?
        /// What a plain `claim` here resolves to; nil when it does not resolve.
        public var set: String?
        public var device: String?
        public var runtime: String?
    }

    public struct RuntimeRow: Sendable, Equatable {
        public var identifier: String
        public var version: String
        /// Available and at least iOS 18.5.
        public var usable: Bool
        public var available: Bool
    }

    public var host: DoctorCommand.Host
    public var physicalGB: Double
    public var problems: [Problem] = []
    public var warnings: [Warning] = []
    /// Nil without `--fix` and `--adopt`.
    public var fixed: [Fixed]?
    public var xcode: XcodeInfo?
    public var simslimPath: String?
    public var simslimVersion: String?
    /// For display names; nil when `simctl` did not list.
    public var catalog: DeviceCatalog?
    public var runtimes: [RuntimeRow]?
    public var project: Project?
    public var config: Config?
    public var configPath = ""
    public var budgetGB: Double?
    public var ceilingGB: Double?
    public var pressure: MemoryPressure?
    public var freeDiskGB: Double?
    /// The pool as `status` sees it; nil when it was not read.
    public var status: StatusReport?
    public var runtimeMissing: [RuntimeMissingRow] = []
    public var strays: [StrayRow] = []
    public var agents: [AgentFound] = []
    public var setup: [SetupRow] = []
    public var drift: [ManifestDrift] = []
    /// The sandbox instructions with a pattern per installed wrapper, for the text view.
    public var sandboxText = ""

    public init(host: DoctorCommand.Host, physicalGB: Double) {
        self.host = host
        self.physicalGB = physicalGB
    }

    public var isOK: Bool { problems.isEmpty }

    static func gb(_ value: Double) -> String { String(format: "%.1f", value) }

    private static func optional(_ text: String?) -> JSONValue { text.map(JSONValue.string) ?? .null }
    private static func tenths(_ value: Double?) -> JSONValue { value.map { .double(StatusReport.tenths($0)) } ?? .null }

    // MARK: JSON

    /// One compact JSON object.
    public var json: JSONValue {
        var pairs: [(String, JSONValue)] = [
            ("ok", .bool(isOK)),
            ("problems", .array(problems.map(\.json))),
            ("warnings", .array(warnings.map(\.json))),
        ]
        if let fixed { pairs.append(("fixed", .array(fixed.map(\.json)))) }
        pairs += [
            ("simflock", .object([
                ("version", .string(host.version)), ("architecture", .string(host.architecture)), ("macOS", .string(host.macOS)),
            ])),
            ("xcode", xcode.map { xcode in
                .object([
                    ("developerDir", .string(xcode.developerDirectory)), ("version", Self.optional(xcode.version)),
                    ("from", .string(xcode.fromEnvironment ? "DEVELOPER_DIR" : "xcode-select")),
                ])
            } ?? .null),
            ("simslim", simslimPath.map { .object([("path", .string($0)), ("version", Self.optional(simslimVersion))]) } ?? .null),
            ("runtimes", runtimes.map { rows in
                .array(rows.map { row in
                    .object([
                        ("version", .string(row.version)), ("identifier", .string(row.identifier)),
                        ("usable", .bool(row.usable)), ("available", .bool(row.available)),
                    ])
                })
            } ?? .null),
            ("project", project.map { project in
                .object([
                    ("name", .string(project.project)), ("checkout", .string(project.checkout)),
                    ("mainWorktree", Self.optional(project.mainWorktree)), ("manifest", Self.optional(project.manifest)),
                    ("set", Self.optional(project.set)), ("device", Self.optional(project.device)),
                    ("runtime", Self.optional(project.runtime)),
                ])
            } ?? .null),
            ("config", .object([
                ("path", .string(configPath)),
                ("defaultDevice", Self.optional(config?.defaultDevice)),
                ("maxSimulators", config.map { .int($0.maxSimulators) } ?? .null),
            ])),
            ("memory", .object([
                ("physicalGB", Self.tenths(physicalGB)), ("budgetGB", Self.tenths(budgetGB)), ("ceilingGB", Self.tenths(ceilingGB)),
                ("usedGB", Self.tenths(status?.memory.usedGB)), ("pressure", Self.optional(pressure?.name)),
            ])),
            ("disk", .object([("freeGB", Self.tenths(freeDiskGB)), ("poolGB", Self.tenths(status?.poolDiskGB))])),
            ("pool", status.map { status in
                .object([
                    ("size", .int(status.poolSize)), ("maxSimulators", .int(status.maxSimulators)),
                    ("dedicated", .int(status.dedicatedCount)),
                    ("runtimeMissing", .array(runtimeMissing.map(\.json))),
                    ("olderRuntime", .array(status.olderRuntime.map(\.json))),
                    ("strays", .array(strays.map(\.json))),
                ] + (status.slow.map { [("slow", $0.json)] } ?? []))
            } ?? .null),
            ("setup", .object([
                ("items", .array(setup.map(\.json))),
                ("agents", .array(agents.map { agent in
                    .object([
                        ("harness", .string(agent.harness.rawValue)),
                        ("sandbox", .string(Self.sandbox(agent))),
                    ])
                })),
            ])),
            ("manifestDiffers", .array(drift.map { $0.json(catalog: catalog) })),
            ("byHand", .string(SetupTexts.byHand)),
        ]
        return .object(pairs)
    }

    static func sandbox(_ agent: AgentFound) -> String {
        agent.sandboxOn.map { $0 ? "on" : "off" } ?? "unknown"
    }

    // MARK: Text

    /// `doctor --human`: the facts, the setup items, then what is wrong and what was repaired.
    public var text: String {
        var lines = ["simflock \(host.version), \(host.architecture), macOS \(host.macOS)"]
        if let xcode {
            let source = xcode.fromEnvironment ? "DEVELOPER_DIR" : "xcode-select"
            lines.append("Xcode: \(xcode.version ?? "version unknown") (\(xcode.developerDirectory), from \(source))")
        } else {
            lines.append("Xcode: not found")
        }
        lines.append("SimSlim: " + (simslimPath.map { "\(simslimVersion ?? "version unknown") (\($0))" } ?? "not found"))
        if let runtimes {
            // Two runtimes can share a version (`iOS-27-2` and `iOS-27-2-iPhone19-4`): one mention each.
            func unique(_ names: [String]) -> [String] { names.reduce(into: []) { if !$0.contains($1) { $0.append($1) } } }
            let usable = unique(runtimes.filter(\.usable).map { "iOS \($0.version)" })
            let other = unique(runtimes.filter { !$0.usable }.map { "iOS \($0.version)" + ($0.available ? "" : ", unavailable") })
            lines.append(
                "Runtimes: " + (usable.isEmpty ? "none usable" : usable.joined(separator: ", "))
                    + (other.isEmpty ? "" : "; not usable (below \(DeviceCatalog.minimumRuntimeVersion) or unavailable): \(other.joined(separator: "; "))")
            )
        }
        if let project {
            lines.append("Project: \(project.project) (\(project.checkout)); " + (project.manifest.map { "manifest \($0)" } ?? "no manifest"))
            if let set = project.set, let device = project.device, let runtime = project.runtime {
                lines.append("A plain claim here: \(set) on \(device), iOS \(runtime)")
            }
        }
        let device = config?.defaultDevice.map { "defaultDevice \"\($0)\"" } ?? "no defaultDevice"
        lines.append("Config: \(configPath) (\(config == nil ? "does not read" : device))")
        lines.append(
            "Memory: budget \(budgetGB.map(Self.gb) ?? "?") GB of \(Self.gb(physicalGB)) GB, ceiling \(ceilingGB.map(Self.gb) ?? "?") GB; "
                + "pressure \(pressure?.name ?? "unknown")"
        )
        let free = freeDiskGB.map { "\(Self.gb($0)) GB free" } ?? "free space unknown"
        if let status {
            lines.append("Disk: \(free); the pool takes \(Self.gb(status.poolDiskGB)) GB")
            lines.append("Pool: \(status.poolSize) of \(status.maxSimulators) simulators, plus \(status.dedicatedCount) dedicated")
        } else {
            lines.append("Disk: \(free)")
            lines.append("Pool: not read")
        }

        lines += ["", "Setup:"]
        for row in setup {
            let who = row.item.harness.map { "\($0.displayName) " } ?? ""
            var line = "- \(who)\(row.item.title.lowercased()): \(row.state.replacingOccurrences(of: "_", with: " ")) (\(row.path))"
            if let detail = row.detail { line += "; \(detail)" }
            if let command = row.command { line += "; `\(command)`" }
            lines.append(line)
        }
        for agent in agents { lines.append("- \(agent.harness.displayName) sandbox: \(Self.sandbox(agent))") }

        lines += ["", problems.isEmpty ? "No problems." : "Problems (\(problems.count)):"]
        for problem in problems {
            lines.append("- [\(problem.check)] \(problem.message)")
            if let fix = problem.fix ?? problem.error?.next { lines.append("  Run: \(fix)") }
        }
        if !warnings.isEmpty {
            lines += ["", "Warnings (\(warnings.count)):"]
            for warning in warnings {
                lines.append("- [\(warning.check)] \(warning.message)")
                if let command = warning.command { lines.append("  Run: \(command)") }
            }
        }
        if let fixed {
            lines += ["", fixed.isEmpty ? "Nothing to repair." : "Repaired:"]
            for entry in fixed {
                lines.append("- \(entry.fix) \(entry.subject): \(entry.result)" + (entry.message.map { " (\($0))" } ?? ""))
            }
        }
        // The entries by hand, for an agent whose sandbox has no rule and an owner who would rather not run `setup`.
        if warnings.contains(where: { $0.check == "sandbox" }), !sandboxText.isEmpty { lines += ["", sandboxText] }
        return lines.joined(separator: "\n") + "\n\n" + SetupTexts.byHand + "\n"
    }
}

extension DoctorReport.Problem {
    var json: JSONValue {
        var pairs: [(String, JSONValue)] = [
            ("check", .string(check)),
            ("error", error.map { .string($0.id.rawValue) } ?? .null),
            ("action", error.map { .string($0.action.rawValue) } ?? .null),
            ("message", .string(message)),
        ]
        if let next = error?.next { pairs.append(("next", .string(next))) }
        if let fix { pairs.append(("fix", .string(fix))) }
        return .object(pairs)
    }
}

extension DoctorReport.Warning {
    var json: JSONValue {
        .object([("check", .string(check)), ("message", .string(message))] + (command.map { [("command", .string($0))] } ?? []))
    }
}

extension DoctorReport.Fixed {
    var json: JSONValue {
        .object(
            [("fix", .string(fix)), ("subject", .string(subject)), ("result", .string(result))]
                + (message.map { [("message", .string($0))] } ?? [])
        )
    }
}

extension DoctorReport.SetupRow {
    var json: JSONValue {
        var pairs: [(String, JSONValue)] = [
            ("item", .string(item.kind.rawValue)),
            ("harness", item.harness.map { .string($0.rawValue) } ?? .null),
            ("path", .string(path)),
            ("state", .string(state)),
        ]
        if let detail { pairs.append(("detail", .string(detail))) }
        if let command { pairs.append(("command", .string(command))) }
        return .object(pairs)
    }
}

extension RuntimeMissingRow {
    var json: JSONValue {
        .object([
            ("udid", .string(udid)), ("name", .string(name)), ("set", .string(set)), ("runtime", .string(runtime)),
            ("runtimeMissing", .bool(runtimeMissing)), ("deviceTypeMissing", .bool(deviceTypeMissing)),
            ("held", held.map(JSONValue.string) ?? .null),
        ])
    }
}

extension StrayRow {
    var json: JSONValue {
        .object([
            ("udid", .string(udid)), ("name", .string(name)), ("project", .string(project)), ("set", .string(set)),
            ("state", .string(state)), ("adopt", .string(adopt)),
        ])
    }
}
