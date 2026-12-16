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
