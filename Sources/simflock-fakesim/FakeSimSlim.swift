import Foundation

/// The fake `simslim`: `on` and `verify` with SimSlim 0.15.0's texts and exit codes. Its services are made up: each category has two
/// labels, and a profile disables every label of the categories it does not keep, minus its kept daemons.
struct FakeSimSlimTool {
    let world: FakeWorld

    static let categories = [
        "store", "photos", "icloud", "siri", "search", "widgets", "maps", "health", "home", "gamecenter", "news", "wallet",
    ]

    static func labels(_ category: String) -> [String] {
        ["com.apple.fake.\(category).agent", "com.apple.fake.\(category).daemon"]
    }

    func run(_ arguments: [String]) {
        guard let command = arguments.first else { FakeSim.fail("usage: simslim <command> ...", code: 2) }
        if command == "--version" || command == "version" {
            FakeSim.out("simslim 0.15.0 (simflock-fakesim)\n")
            exit(0)
        }
        world.logCall(tool: "simslim", step: command, arguments: arguments)
        guard command == "on" || command == "verify" else {
            FakeSim.fail("simflock-fakesim: simslim \(command) is not faked", code: 2)
        }
        if command == "on", let udid = arguments.dropFirst().first(where: { !$0.hasPrefix("-") }) {
            // Most of a real `on` is the boot: the simulator shows Booting for the delay.
            let booting = world.withState { state -> Bool in
                guard let index = state.devices.firstIndex(where: { $0.udid == udid && $0.set == "default" }),
                      state.devices[index].state == "Shutdown"
                else { return false }
                state.devices[index].state = "Booting"
                return true
            }
            world.delay(command, child: true)
            if let kind = world.failure(for: command) {
                if booting {
                    world.withState { state in
                        if let index = state.devices.firstIndex(where: { $0.udid == udid && $0.set == "default" }) {
                            state.devices[index].state = "Shutdown"
                        }
                    }
                }
                world.injectedFailure(kind, step: command, simslim: true)
            }
        } else {
            world.before(command, simslim: true)
        }
        let rest = Array(arguments.dropFirst())
        guard let udid = rest.first(where: { !$0.hasPrefix("-") }) else { FakeSim.fail("simslim: missing udid", code: 2) }
        guard let index = rest.firstIndex(of: "--profile"), index + 1 < rest.count else {
            FakeSim.fail("simflock-fakesim: always pass --profile", code: 2)
        }
        let profilePath = rest[index + 1]
        let disabled = profile(profilePath)
        if command == "on" {
            on(udid, disabled: disabled, preserve: rest.contains("--preserve-boot-state"))
        } else {
            verify(udid, disabled: disabled, json: rest.contains("--json"))
        }
    }

    /// The labels the profile disables, sorted; a bad profile exits 1 as SimSlim does.
    private func profile(_ path: String) -> [String] {
        guard let data = FileManager.default.contents(atPath: path),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { FakeSim.fail("simslim: profile \(path): cannot read it", code: 1) }
        let except = object["except"] as? [String] ?? []
        let keep = Set(object["keep"] as? [String] ?? [])
        for category in except where !Self.categories.contains(category) {
            FakeSim.fail("simslim: profile \(path): unknown category \"\(category)\"", code: 1)
        }
        for label in keep where !label.hasPrefix("com.apple.") {
            FakeSim.fail("simslim: profile \(path): \"\(label)\" is not a managed daemon", code: 1)
        }
        return Self.categories.filter { !except.contains($0) }.flatMap(Self.labels).filter { !keep.contains($0) }.sorted()
    }

    private func on(_ udid: String, disabled: [String], preserve: Bool) {
        let found = world.withState { state in
            guard let index = state.devices.firstIndex(where: { $0.udid == udid && $0.set == "default" }) else { return false }
            state.devices[index].disabled = disabled
            if !preserve {
                state.devices[index].state = "Booted"
                state.devices[index].lastUsedAt = FakeWorld.now()
            } else if state.devices[index].state == "Booting" {
                state.devices[index].state = "Shutdown"
            }
            return true
        }
        guard found else { FakeSim.fail("simslim: no simulator with udid \(udid)", code: 1) }
        FakeSim.err(
            "Slimming \(udid): disabling \(disabled.count) background services while it is off, then booting it slim.\n"
                + "Reconfiguring \(disabled.count) background services while the simulator is off...\n"
                + "Booting the simulator (a first boot can take up to a minute)...\n"
        )
        world.delay("on", after: true, child: true)
        FakeSim.out(preserve ? "Done. Original shutdown state restored.\n" : "Done. Simulator reconfigured slim and booted.\n")
    }

    private func verify(_ udid: String, disabled expected: [String], json: Bool) {
        guard let device = world.readState().devices.first(where: { $0.udid == udid && $0.set == "default" }) else {
            FakeSim.fail("simslim: no simulator with udid \(udid)", code: 1)
        }
        guard device.state == "Booted" else {
            // Plain text even with --json, as SimSlim does.
            FakeSim.fail("simslim: simulator must be booted to read its state (it is \(device.state))", code: 1)
        }
        let actual = Set(device.disabled ?? [])
        let missing = expected.filter { !actual.contains($0) }
        let extra = actual.subtracting(expected).sorted()
        let ok = missing.isEmpty && extra.isEmpty
        world.delay("verify", after: true, child: true)
        if json {
            // Go's encoding/json with two-space indent, as SimSlim prints it.
            var lines = ["{", "  \"udid\": \"\(udid)\",", "  \"ok\": \(ok)"]
            for (key, list) in [("missing", missing), ("extra", extra)] where !list.isEmpty {
                lines[lines.count - 1] += ","
                lines.append("  \"\(key)\": [")
                lines.append(list.map { "    \"\($0)\"" }.joined(separator: ",\n"))
                lines.append("  ]")
            }
            lines.append("}")
            FakeSim.out(lines.joined(separator: "\n") + "\n")
        } else if ok {
            FakeSim.out("\(udid) matches the profile: all expected disable overrides are applied.\n")
        } else {
            FakeSim.out("\(udid) does not match the profile (\(missing.count) missing, \(extra.count) extra)\n")
        }
        exit(ok ? 0 : 1)
    }
}
