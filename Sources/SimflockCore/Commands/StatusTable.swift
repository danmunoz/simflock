import Foundation

/// `status --human`: a table of simulators, a table of claims, then memory, disk and pool as aligned
/// lines. Pure: the caller passes the home folder (written as `~`), the width the prose wraps at and
/// the style. A table row is never cut to the width: a UDID must stay copyable.
extension StatusReport {
    private static let labelWidth = 6
    private static let gap = 3

    public func table(home: String, width: Int, style: TerminalStyle = .plain) -> String {
        tableLines(home: home, width: width, style: style).joined(separator: "\n") + "\n"
    }

    func tableLines(home: String, width: Int, style: TerminalStyle) -> [String] {
        var lines: [String] = []
        func table(_ header: [String], _ rows: [[String]]) {
            var rendered = Self.columns(header, rows)
            rendered[0] = style.dim(rendered[0])
            lines += rendered
        }
        if simulators.isEmpty {
            lines.append("No simulators in the pool yet. An agent's first `simflock claim` creates one.")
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
            table(["SIMULATOR", "STATE", "SET", "DEVICE", "RUNTIME", "CLAIM", "NOTE", "UDID"], rows)
        }
        lines.append("")
        if claims.isEmpty {
            lines.append("No claims.")
        } else {
            let rows = claims.map { claim -> [String] in
                [
                    claim.id, claim.simulator ?? claim.udid, TerminalText.abbreviate(claim.key.checkout, home: home),
                    claim.key.identity ?? "-", claim.key.name ?? "-",
                    claim.owner.map { "\($0.pid) (\(claim.ownerState))" } ?? "-", "\(claim.leaseMinutes) min",
                ]
            }
            table(["CLAIM", "SIMULATOR", "CHECKOUT", "IDENTITY", "NAME", "OWNER", "LEASE"], rows)
        }
        lines.append("")
        lines += summaryLines(width: width, style: style)
        return lines
    }

    private func summaryLines(width: Int, style: TerminalStyle) -> [String] {
        func line(_ label: String, _ value: String) -> [String] {
            ReportLayout.labelled(label, value, labelWidth: Self.labelWidth, gap: Self.gap, width: width, labelStyle: { $0 })
        }
        func more(_ value: String) -> [String] {
            ReportLayout.continuation(value, labelWidth: Self.labelWidth, gap: Self.gap, width: width)
        }
        var lines: [String] = []
        let over = overBudget ? " · " + style.red("! over budget by \(Self.gb(memory.usedGB + pendingGB - memory.budgetGB))") : ""
        lines += line(
            "Memory",
            "\(Self.gb(memory.usedGB)) of \(Self.gb(memory.budgetGB)) GB budget\(over) · ceiling \(Self.gb(ceilingGB)) · "
                + "pressure \(pressure?.name ?? "unknown")"
        )
        lines += more(
            "pool \(Self.gb(memory.poolGB)) · test clones \(Self.gb(memory.testingClonesGB)) · other simulators \(Self.gb(memory.otherGB))"
                + (pendingGB > 0 ? " · \(Self.gb(pendingGB)) GB more for claims in progress" : "")
        )
        for other in memory.others {
            lines += more("\(other.name) (\(other.set.rawValue) set, \(other.state)): \(Self.gb(Budget.stockCostGB)) GB")
        }
        let free = freeDiskGB.map { "\(Self.gb($0)) GB free" } ?? "free space unknown"
        lines += line("Disk", "\(free) · the pool takes \(Self.gb(poolDiskGB)) GB")
        lines += line(
            "Pool",
            "\(poolSize) of \(maxSimulators) simulators · \(dedicatedCount) dedicated · "
                + "\(preparing) of \(PoolLimits.prepareLimit) prepares running"
        )
        if !olderRuntime.isEmpty {
            lines += ["", " " + style.bold("Dedicated on an older runtime")]
            for row in olderRuntime {
                let what = row.runtimeMissing
                    ? "its runtime \(row.runtime) is not installed"
                    : "runtime \(row.runtime), newest \(row.newest ?? "-")"
                lines += ReportLayout.paragraph("\(row.name) (\(row.project)): \(what)", width: width)
            }
        }
        if let slow {
            lines.append("")
            lines += line("Slow", SlowReport.hint)
            if let median = slow.medianSlimSeconds { lines += more("simslim on: median \(Self.gb(median)) s over \(slow.slimRuns) runs") }
            for entry in slow.nearLimit {
                lines += more("\(entry.event) \(entry.name): \(Self.gb(entry.seconds)) s of \(Self.gb(entry.limitSeconds)) s at \(entry.time)")
            }
        }
        return lines
    }
}
