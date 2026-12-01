import Foundation

/// The fake `simctl`: the subcommands simflock calls, with simctl's output shapes, texts and
/// exit codes as recorded on Xcode 27.2 (Tests/Fixtures/simctl).
struct FakeSimctl {
    let world: FakeWorld

    func run(_ all: [String]) {
        var arguments = all
        var set = "default"
        if arguments.first == "--set", arguments.count >= 2 {
            set = arguments[1]
            arguments.removeFirst(2)
        }
        guard let command = arguments.first else { FakeSim.fail("Usage: simctl [--set <path>] <subcommand> ...", code: 64) }
        let rest = Array(arguments.dropFirst())
        let step = command == "list" ? "list-\(rest.last ?? "")" : command
        world.logCall(tool: "simctl", step: step, arguments: all)
        if set == "testing" {
            if world.flag("noTestingSet") {
                // Real simctl, for a set folder that does not exist: exit 1, nothing created.
                FakeSim.fail("Provided set path does not exist: \(world.path("XCTestDevices"))", code: 1)
            }
            FakeSim.err("Using Parallel Testing Device Clones Device Set: '\(world.path("XCTestDevices"))'\n")
        }
        if command == "boot" {
            // A boot shows `Booting` for the length of its delay, as a real boot does.
            if let kind = world.failure(for: step) { world.injectedFailure(kind, step: step, simslim: false) }
        } else {
            world.before(step)
        }
        switch command {
        case "list": list(rest, set: set, step: step)
        case "create": create(rest, set: set)
        case "boot": boot(rest, set: set)
        case "bootstatus": bootstatus(rest, set: set)
        case "shutdown": shutdown(rest, set: set)
        case "erase": erase(rest, set: set)
        case "delete": delete(rest, set: set)
        case "listapps": listapps(rest, set: set)
        case "spawn": spawn(rest, set: set)
        case "install", "launch", "terminate": apps(command, rest, set: set)
        case "status_bar", "location", "ui": setting(command, rest, set: set)
        default: FakeSim.fail("simflock-fakesim: unknown subcommand \(command)", code: 64)
        }
        exit(0)
    }

    // MARK: Listings

    private func list(_ arguments: [String], set: String, step: String) {
        guard arguments.contains("-j") || arguments.contains("--json") else {
            FakeSim.fail("simflock-fakesim: only list -j is faked", code: 64)
        }
        let catalog = FakeCatalog(world: world)
        let output: Data
        switch arguments.last {
        case "devicetypes": output = catalog.deviceTypesJSON
        case "runtimes": output = catalog.runtimesJSON
        case "devices": output = devicesJSON(set: set, catalog: catalog)
        default: FakeSim.fail("simflock-fakesim: unknown listing \(arguments.last ?? "")", code: 117)
        }
        world.delay(step, after: true, child: false)
        try? FileHandle.standardOutput.write(contentsOf: output)
        FakeSim.out("\n")
    }

    private func devicesJSON(set: String, catalog: FakeCatalog) -> Data {
        let devices = world.readState().devices.filter { $0.set == set }
        // simctl lists every installed runtime, empty or not, and the runtimes of devices whose
        // runtime is gone.
        var byRuntime: [String: [[String: Any]]] = [:]
        for runtime in catalog.runtimes.keys { byRuntime[runtime] = [] }
        for device in devices {
            let folder = set == "testing" ? "XCTestDevices" : "Devices"
            var entry: [String: Any] = [
                "dataPath": world.path("\(folder)/\(device.udid)/data"),
                "dataPathSize": 18_341_888,
                "logPath": world.path("Logs/\(device.udid)"),
                "udid": device.udid,
                "isAvailable": true,
                "deviceTypeIdentifier": device.deviceType,
                "state": device.state,
                "name": device.name,
            ]
            if let used = device.lastUsedAt { entry["lastUsedAt"] = used }
            if catalog.runtimes[device.runtime] == nil {
                entry["isAvailable"] = false
                entry["availabilityError"] = "runtime profile not found using \"System\" match policy"
            }
            byRuntime[device.runtime, default: []].append(entry)
        }
        return (try? JSONSerialization.data(withJSONObject: ["devices": byRuntime], options: [.prettyPrinted, .sortedKeys]))
            ?? Data()
    }

    // MARK: Lifecycle

    private func create(_ arguments: [String], set: String) {
        guard arguments.count == 3 else { FakeSim.fail("Usage: simctl create <name> <device type id> <runtime id>", code: 64) }
        let catalog = FakeCatalog(world: world)
        guard catalog.deviceTypes.contains(arguments[1]) else { FakeSim.fail("Invalid device type: \(arguments[1])", code: 146) }
        guard catalog.runtimes[arguments[2]] != nil else { FakeSim.fail("Invalid runtime: \(arguments[2])", code: 145) }
        let udid = UUID().uuidString
        world.withState { state in
            state.devices.append(FakeDevice(
                udid: udid, name: arguments[0], deviceType: arguments[1], runtime: arguments[2], set: set, state: "Shutdown"
            ))
        }
        world.note("created", arguments: [arguments[0], udid, set])
        world.delay("create", after: true, child: false)
        FakeSim.out(udid + "\n")
    }

    private func boot(_ arguments: [String], set: String) {
        let udid = arguments.first ?? ""
        let problem = change(udid, set: set, invalid: "Invalid device or device pair: \(udid)") { device in
            guard device.state == "Shutdown" else { return "boot device in current state: \(device.state)" }
            device.state = "Booting"
            device.lastUsedAt = FakeWorld.now()
            return nil
        }
        if problem == nil {
            world.delay("boot", child: false)
            _ = change(udid, set: set, invalid: "Invalid device: \(udid)") { device in
                if device.state == "Booting" { device.state = "Booted" }
                return nil
            }
        }
        finish("boot", problem)
    }

    private func bootstatus(_ arguments: [String], set: String) {
        let udid = arguments.first ?? ""
        let bootIfNeeded = arguments.contains("-b")
        var name = ""
        let problem = change(udid, set: set, invalid: "Invalid device: \(udid)") { device in
            name = device.name
            if device.state == "Booted" { return nil }
            guard bootIfNeeded else { return "fakesim: bootstatus without -b would wait for a boot forever" }
            device.state = "Booted"
            device.lastUsedAt = FakeWorld.now()
            return nil
        }
        if let problem { FakeSim.fail(problem, code: 1) }
        world.delay("bootstatus", after: true, child: false)
        FakeSim.out("Monitoring boot status for \(name) (\(udid)).\nDevice already booted, nothing to do.\n")
    }

    private func shutdown(_ arguments: [String], set: String) {
        let udid = arguments.first ?? ""
        guard udid != "all" else { FakeSim.fail("simflock-fakesim: refuses shutdown all", code: 64) }
        let problem = change(udid, set: set, invalid: "Invalid device: \(udid)") { device in
            guard device.state == "Booted" || device.state == "Booting" else {
                return "shutdown device in current state: \(device.state)"
            }
            device.state = "Shutdown"
            device.running = []
            return nil
        }
        if problem == nil { world.note("down", arguments: [udid, set]) }
        finish("shutdown", problem)
    }

    private func erase(_ arguments: [String], set: String) {
        let udid = arguments.first ?? ""
        guard udid != "all" else { FakeSim.fail("simflock-fakesim: refuses erase all", code: 64) }
        let problem = change(udid, set: set, invalid: "Invalid device: \(udid)") { device in
            guard device.state == "Shutdown" else { return "erase contents and settings in current state: \(device.state)" }
            // Erase removes apps and data and keeps SimSlim's overrides.
            device.userApps = []
            device.settings = [:]
            return nil
        }
        finish("erase", problem)
    }

    private func delete(_ arguments: [String], set: String) {
        let udid = arguments.first ?? ""
        guard udid != "all", udid != "unavailable" else { FakeSim.fail("simflock-fakesim: refuses delete \(udid)", code: 64) }
        let found = world.withState { state in
            guard let index = state.devices.firstIndex(where: { $0.udid == udid && $0.set == set }) else { return false }
            state.devices.remove(at: index)
            return true
        }
        guard found else { FakeSim.fail("Invalid device: \(udid)", code: 148) }
        world.note("down", arguments: [udid, set])
        world.delay("delete", after: true, child: false)
    }

    // MARK: Apps and settings

    private func listapps(_ arguments: [String], set: String) {
        let udid = arguments.first ?? ""
        guard let device = world.readState().devices.first(where: { $0.udid == udid && $0.set == set }) else {
            FakeSim.fail("Invalid device: \(udid)", code: 148)
        }
        var text = "{\n"
        let system = ["com.apple.Bridge", "com.apple.Preferences"]
        for (bundle, type) in system.map({ ($0, "System") }) + device.userApps.map({ ($0, "User") }) {
            text += "    \"\(bundle)\" =     {\n        ApplicationType = \(type);\n"
            text += "        CFBundleIdentifier = \"\(bundle)\";\n        CFBundleName = \(bundle.split(separator: ".").last ?? "");\n    };\n"
        }
        text += "}\n"
        world.delay("listapps", after: true, child: false)
        FakeSim.out(text)
    }

    /// `spawn <udid> launchctl list`, the only `spawn` simflock runs: launchd's jobs as on
    /// iOS 27.2, `PID\tStatus\tLabel`. A running app is `UIKitApplication:<bundle>[<tag>][rb-legacy]`
    /// with its PID; an installed user app that is not running is listed with `-`, which a
    /// reader must not take for running.
    private func spawn(_ arguments: [String], set: String) {
        let udid = arguments.first ?? ""
        guard Array(arguments.dropFirst()) == ["launchctl", "list"] else {
            FakeSim.fail("simflock-fakesim: only spawn <udid> launchctl list is faked", code: 64)
        }
        guard let device = world.readState().devices.first(where: { $0.udid == udid && $0.set == set }) else {
            FakeSim.fail("Invalid device: \(udid)", code: 148)
        }
        guard device.state == "Booted" else {
            FakeSim.fail(
                "An error was encountered processing the command (domain=com.apple.CoreSimulator.SimError, code=405):\n"
                    + "Unable to lookup in current state: \(device.state)\n",
                code: 149
            )
        }
        var text = "PID\tStatus\tLabel\n-\t0\tcom.apple.progressd\n"
        text += "64524\t0\tUIKitApplication:com.apple.family[b097][rb-legacy]\n"
        for (offset, bundle) in device.userApps.enumerated() {
            let pid = device.running.contains(bundle) ? String(70_000 + offset) : "-"
            text += "\(pid)\t0\tUIKitApplication:\(bundle)[\(String(format: "%04x", offset))][rb-legacy]\n"
        }
        world.delay("spawn", after: true, child: false)
        FakeSim.out(text)
    }

    /// `install <udid> <bundle ID>` (the fake takes a bundle ID, not an .app path),
    /// `launch <udid> <bundle ID>`, `terminate <udid> <bundle ID>`.
    private func apps(_ command: String, _ arguments: [String], set: String) {
        guard arguments.count >= 2 else { FakeSim.fail("Usage: simctl \(command) <device> <bundle id>", code: 64) }
        let udid = arguments[0]
        let bundle = arguments[1]
        var notRunning = false
        let problem = change(udid, set: set, invalid: "Invalid device: \(udid)") { device in
            switch command {
            case "install":
                if !device.userApps.contains(bundle) { device.userApps.append(bundle) }
            case "launch":
                guard device.state == "Booted" else { return "launch app in current state: \(device.state)" }
                if !device.running.contains(bundle) { device.running.append(bundle) }
            default:
                guard let index = device.running.firstIndex(of: bundle) else {
                    notRunning = true
                    return nil
                }
                device.running.remove(at: index)
            }
            return nil
        }
        if notRunning {
            // Real simctl took 11 s to say so for an installed app: `notRunningTerminate`
            // in control.json changes it, so a reset that terminates an idle app shows.
            world.note("terminate-not-running", arguments: arguments)
            Thread.sleep(forTimeInterval: world.seconds("notRunningTerminate") ?? 11)
            FakeSim.fail(
                "An error was encountered processing the command (domain=NSPOSIXErrorDomain, code=3):\n"
                    + "Simulator device failed to terminate \(bundle).\nfound nothing to terminate\n",
                code: 3
            )
        }
        finish(command, problem)
    }

    /// `status_bar <udid> clear|override …`, `location <udid> clear|set …`,
    /// `ui <udid> appearance|content_size|increase_contrast <value>`.
    private func setting(_ command: String, _ arguments: [String], set: String) {
        guard arguments.count >= 2 else { FakeSim.fail("Usage: simctl \(command) <device> …", code: 64) }
        let udid = arguments[0]
        let key = command == "ui" ? arguments[1] : command
        let value = command == "ui" ? (arguments.count > 2 ? arguments[2] : "") : arguments.dropFirst().joined(separator: " ")
        let problem = change(udid, set: set, invalid: "Invalid device: \(udid)") { device in
            guard device.state == "Booted" else { return "\(command) in current state: \(device.state)" }
            if value == "clear" { device.settings[key] = nil } else { device.settings[key] = value }
            return nil
        }
        finish(command, problem)
    }

    // MARK: Helpers

    /// Changes one device under the lock. Returns "Unable to <problem>" text, or nil. An unknown
    /// UDID exits 148 with `invalid`.
    private func change(
        _ udid: String, set: String, invalid: String, _ body: (inout FakeDevice) -> String?
    ) -> String? {
        let result: String?? = world.withState { state in
            guard let index = state.devices.firstIndex(where: { $0.udid == udid && $0.set == set }) else { return .none }
            return .some(body(&state.devices[index]))
        }
        guard let problem = result else { FakeSim.fail(invalid, code: 148) }
        return problem
    }

    /// Ends a call: simctl's 405 error (exit 149) for a wrong state, else the delayAfter.
    private func finish(_ step: String, _ problem: String?) {
        if let problem {
            if problem.hasPrefix("fakesim:") { FakeSim.fail(problem, code: 1) }
            FakeSim.fail(
                "An error was encountered processing the command (domain=com.apple.CoreSimulator.SimError, code=405):\n"
                    + "Unable to \(problem)\n",
                code: 149
            )
        }
        world.delay(step, after: true, child: false)
    }
}
