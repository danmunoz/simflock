/// The body of `skills/simflock/SKILL.md`: the task loop and the set catalog, under 30 lines.
/// `SkillTests` checks the file holds exactly this text. It never mentions `--agent` or the hook:
/// those are the hook's business, not the agent's.
public enum SkillText {
    public static let maxLines = 29

    public static var body: String {
        let lines = ["# simflock", ""] + loop + ["", "## Sets", ""] + ServiceSet.allCases.map(setLine)
        return lines.joined(separator: "\n") + "\n"
    }

    static let loop = [
        "Run each simflock command as a command of its own: not chained with `&&`, `;` or `|`, and not inside `$(…)`, `bash -c`, `env`, `time` or a wrapper.",
        "",
        "1. Pick a set below by its `when` line; `base` when none fits. HealthKit, HomeKit, Contacts, EventKit: no set; only for these, use a stock simulator outside the pool.",
        "2. `simflock claim <set>`. More than one worker in a checkout: each passes its own `--name` (a parent gives each subagent one). Claim the device model and OS the task needs, else the ones the project names: add `--device '<model>' --runtime <version>`, with the model's exact simulator name. When the task is about one app, add `--app <bundle-id>`: a simulator that already has it is preferred, but it may still be missing or logged out, so check. Build in the same step with the project's own tools: a compile needs no simulator (`-destination 'generic/platform=iOS Simulator' ARCHS=arm64 ONLY_ACTIVE_ARCH=NO`).",
        "3. Point everything that uses a simulator at the claim's `destination` (`id=<udid>`). On test actions pass `-parallel-testing-enabled NO`: parallel testing clones the simulator, about 10 GB each, outside the pool. Pool simulators are named `simflock <set> <n>`, so never select one by `name=`, and inside one `SIMULATOR_DEVICE_NAME` is that name: the model is the claim's `device`, and in code `SIMULATOR_MODEL_IDENTIFIER`.",
        "4. Install, launch and drive the claimed UDID with whatever the project uses (`simctl`, RocketSim, the Xcode MCP). Use only the simulator of your own claim. A UDID your parent handed you is its claim: use it, and do not claim or release it. With the Xcode MCP, `XcodeSwitchRunDestination` to the claim's `name` before `BuildProject` or a `DeviceInteraction` tool, and start device sessions with `DeviceInteractionStartWorkspaceSession`; a workspace has one run destination, so one worker per checkout uses the MCP. Taps acknowledged but not landing: `xcrun simctl reboot <udid>`.",
        "5. On every exit path run the claim's `release` field (`simflock release --claim <id>`; it works from any folder). Lost it? `simflock release` with the claim's set and `--name` lists the claims you hold, with `next`. A parent that stopped a subagent runs that subagent's `release`; on Codex, stop a subagent that holds a claim with `close_agent`, not `interrupt_agent`. Run `simflock status` before reporting that everything is released.",
        "6. A long run ahead (the lease is 2 h), or the simulator shut down or gone: run the same `claim` again, from the same folder (from another folder it is a second claim). `resumed: true` on a first claim means another worker holds it: claim with a `--name`.",
        "7. `claim --erase` when leftover state matters; install the app again afterwards.",
        "8. On a failure, read the JSON on stderr and follow `action`: `retry` runs the same command again; `tell_owner` stops and reports `message`; `fix_command` fixes the command, or runs `next` when present. On `sandboxed`, run the same command again outside the sandbox (ask the owner to approve it) and tell the owner that `simflock setup --sandbox` makes that permanent. On `setup`, tell the owner the command `message` names. A simflock error never means use a simulator outside the pool (step 1's services are the only case): `retry` up to 3 times, then stop and tell the owner. `overBudget: true` is for the owner: carry on, release promptly, mention it in your report.",
    ]

    static func setLine(_ set: ServiceSet) -> String {
        var line = "- `\(set.rawValue)`: \(set.when)."
        if set.isDedicated {
            line += " Its one simulator per project is never shared: a second claim waits for it, so `release` it as soon as you are done."
                + " Check the claim's `project` (two folders of one name share one; the owner sets `name` in `.simflock.json`)."
                + " `needsSignIn: true`: ask the owner to sign in; `false` only means not newly created, so check the account"
                + " before relying on it. `--erase`, `--device` and `--runtime` are refused."
        }
        return line
    }
}
