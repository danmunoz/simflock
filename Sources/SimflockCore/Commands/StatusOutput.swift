import Foundation

extension StatusReport {
    /// Everything counted, pending claims included, is over the (soft) budget.
    public var overBudget: Bool { Budget.centi(memory.usedGB + pendingGB) > Budget.centi(memory.budgetGB) }

    /// One compact JSON object.
    public var json: JSONValue {
        .object([
            ("simulators", .array(simulators.map(\.json))),
            ("claims", .array(claims.map(\.json))),
            ("memory", .object([
                ("budgetGB", .double(Self.tenths(memory.budgetGB))),
                ("ceilingGB", .double(Self.tenths(ceilingGB))),
                ("overBudget", .bool(overBudget)),
                ("pressure", pressure.map { .string($0.name) } ?? .null),
                ("usedGB", .double(Self.tenths(memory.usedGB))),
                ("poolGB", .double(Self.tenths(memory.poolGB))),
                ("testingClonesGB", .double(Self.tenths(memory.testingClonesGB))),
                ("otherGB", .double(Self.tenths(memory.otherGB))),
                ("pendingGB", .double(Self.tenths(pendingGB))),
                ("others", .array(memory.others.map { other in
                    .object([
                        ("udid", .string(other.udid)), ("name", .string(other.name)),
                        ("set", .string(other.set.rawValue)), ("state", .string(other.state.description)),
                        ("costGB", .double(Budget.stockCostGB)),
                    ])
                })),
            ])),
            ("disk", .object([
                ("freeGB", freeDiskGB.map { .double(Self.tenths($0)) } ?? .null),
                ("poolGB", .double(Self.tenths(poolDiskGB))),
            ])),
            ("pool", .object([
                ("size", .int(poolSize)), ("maxSimulators", .int(maxSimulators)), ("dedicated", .int(dedicatedCount)),
                ("preparing", .int(preparing)), ("prepareLimit", .int(PoolLimits.prepareLimit)),
            ])),
            ("olderRuntime", .array(olderRuntime.map(\.json))),
        ] + (slow.map { [("slow", $0.json)] } ?? []))
    }

    /// `status --human`: a table of simulators, a table of claims, then memory, disk and pool.
    public var table: String {
        var lines: [String] = []
        if simulators.isEmpty {
            lines.append("No simulators in the pool.")
        } else {
            let rows = simulators.map { row -> [String] in
                let detail: String = if let busy = row.busy {
                    "\(busy.step.rawValue) by pid \(busy.owner.pid)"
                } else if let minutes = row.warmMinutesLeft {
                    "shuts down in \(minutes) min"
                } else {
                    ""
                }
                var flags: [String] = []
                if let project = row.dedicatedProject { flags.append("dedicated to \(project)") }
                if row.dirty { flags.append("dirty") }
                if !row.slimmed { flags.append("not slimmed") }
                return [
                    row.name, row.state, row.set, row.device, row.runtime, row.claimID ?? "-",
                    ([detail] + flags).filter { !$0.isEmpty }.joined(separator: ", "), row.udid ?? "-",
                ]
            }
            lines += Self.columns(["SIMULATOR", "STATE", "SET", "DEVICE", "RUNTIME", "CLAIM", "NOTE", "UDID"], rows)
        }
        lines.append("")
        if claims.isEmpty {
            lines.append("No claims.")
        } else {
            let rows = claims.map { claim -> [String] in
                [
                    claim.id, claim.simulator ?? claim.udid, claim.key.checkout, claim.key.identity ?? "-",
                    claim.key.name ?? "-", claim.owner.map { "\($0.pid) (\(claim.ownerState))" } ?? "-", "\(claim.leaseMinutes) min",
                ]
            }
            lines += Self.columns(["CLAIM", "SIMULATOR", "CHECKOUT", "IDENTITY", "NAME", "OWNER", "LEASE"], rows)
        }
        lines.append("")
        lines.append(
            "Memory: \(Self.gb(memory.usedGB)) of \(Self.gb(memory.budgetGB)) GB ("
                + (overBudget ? "over budget by \(Self.gb(memory.usedGB + pendingGB - memory.budgetGB)); " : "")
                + "ceiling \(Self.gb(ceilingGB)); pressure \(pressure?.name ?? "unknown"); pool \(Self.gb(memory.poolGB)), "
                + "test clones \(Self.gb(memory.testingClonesGB)), other simulators \(Self.gb(memory.otherGB)))"
                + (pendingGB > 0 ? ", \(Self.gb(pendingGB)) GB more for claims in progress" : "")
        )
        for other in memory.others {
            lines.append("  \(other.name) (\(other.set.rawValue) set, \(other.state)): \(Self.gb(Budget.stockCostGB)) GB")
        }
        let free = freeDiskGB.map { "\(Self.gb($0)) GB free" } ?? "free space unknown"
        lines.append("Disk: \(free); the pool takes \(Self.gb(poolDiskGB)) GB")
        lines.append(
            "Pool: \(poolSize) of \(maxSimulators) simulators, plus \(dedicatedCount) dedicated; "
                + "\(preparing) of \(PoolLimits.prepareLimit) prepares running"
        )
        for row in olderRuntime {
            let what = row.runtimeMissing
                ? "its runtime \(row.runtime) is not installed"
                : "runtime \(row.runtime), newest \(row.newest ?? "-")"
            lines.append("Dedicated on an older runtime: \(row.name) (\(row.project)): \(what)")
        }
        if let slow {
            lines.append("Slow: \(SlowReport.hint)")
            if let median = slow.medianSlimSeconds { lines.append("  simslim on: median \(Self.gb(median)) s over \(slow.slimRuns) runs") }
            for entry in slow.nearLimit {
                lines.append("  \(entry.event) \(entry.name): \(Self.gb(entry.seconds)) s of \(Self.gb(entry.limitSeconds)) s at \(entry.time)")
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    static func tenths(_ value: Double) -> Double { (value * 10).rounded() / 10 }

    static func gb(_ value: Double) -> String { String(format: "%.1f", value) }

    /// Left-aligned columns, two spaces apart, no trailing spaces.
    static func columns(_ header: [String], _ rows: [[String]]) -> [String] {
        let all = [header] + rows
        let widths = header.indices.map { column in all.map { $0[column].count }.max() ?? 0 }
        return all.map { row in
            row.enumerated().map { column, text in
                column == row.count - 1 ? text : text.padding(toLength: widths[column], withPad: " ", startingAt: 0)
            }.joined(separator: "  ").replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
        }
    }
}

extension StatusReport.SimulatorRow {
    var json: JSONValue {
        .object([
            ("udid", udid.map(JSONValue.string) ?? .null),
            ("name", .string(name)),
            ("set", .string(set)),
            ("state", .string(state)),
            ("simctlState", simctlState.map(JSONValue.string) ?? .null),
            ("device", .string(device)),
            ("runtime", .string(runtime)),
            ("dedicated", dedicatedProject.map(JSONValue.string) ?? .null),
            ("slimmed", .bool(slimmed)),
            ("dirty", .bool(dirty)),
            ("lastCheckout", lastCheckout.map(JSONValue.string) ?? .null),
            ("apps", .array(apps.map { .string($0) })),
            ("claim", claimID.map(JSONValue.string) ?? .null),
            ("warmMinutesLeft", warmMinutesLeft.map(JSONValue.int) ?? .null),
            ("busy", busy.map { busy in
                .object([
                    ("step", .string(busy.step.rawValue)), ("pid", .int(Int(busy.owner.pid))),
                    ("prepare", .bool(busy.prepare)), ("started", .string(Milliseconds.format(busy.started))),
                ])
            } ?? .null),
        ])
    }
}

extension StatusReport.ClaimRow {
    var json: JSONValue {
        .object([
            ("id", .string(id)),
            ("udid", .string(udid)),
            ("simulator", simulator.map(JSONValue.string) ?? .null),
            ("set", .string(key.set)),
            ("checkout", .string(key.checkout)),
            ("identity", key.identity.map(JSONValue.string) ?? .null),
            ("name", key.name.map(JSONValue.string) ?? .null),
            ("device", device.map(JSONValue.string) ?? .null),
            ("runtime", runtime.map(JSONValue.string) ?? .null),
            ("owner", owner.map { .object([("pid", .int(Int($0.pid))), ("state", .string(ownerState))]) } ?? .null),
            ("leaseMinutes", .int(leaseMinutes)),
        ])
    }
}

extension StatusReport.OlderRuntimeRow {
    var json: JSONValue {
        .object([
            ("udid", udid.map(JSONValue.string) ?? .null),
            ("name", .string(name)),
            ("project", .string(project)),
            ("set", .string(set)),
            ("runtime", .string(runtime)),
            ("newest", newest.map(JSONValue.string) ?? .null),
            ("runtimeMissing", .bool(runtimeMissing)),
        ])
    }
}
