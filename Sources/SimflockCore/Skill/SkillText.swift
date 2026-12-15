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
        "Run each simflock command as a command of its own, in a tool call of its own (not in parallel with others): not chained with `&&`, `;` or `|`, no `$` on the line, and not inside `$(…)`, `bash -c`, `env`, `time` or a wrapper. Otherwise it stays in the sandbox, or counts as another caller and takes a second simulator.",
        "",
        "1. Pick a set below by its `when` line; `base` when none fits. HealthKit, HomeKit, Contacts, EventKit, Mail pickers, Screen Time and Family Sharing, Wallet and App Clips, iMessage and FaceTime, DeviceCheck: no set; only for these, use a stock simulator outside the pool.",
        "2. `simflock claim <set>`. More than one worker in a checkout: each passes its own `--name` (a parent gives each subagent one). Claim the device model and OS the task needs, else the ones the project names: add `--device '<model>' --runtime <version>`, with the model's exact simulator name; none named: leave both out (the project's `.simflock.json`, else the default, applies). When the task is about one app, add `--app <bundle-id>`: a simulator that already has it is preferred, and the claim's `appInstalled` says whether this one does (`false`: `appElsewhere` lists the simulators that do, perhaps in another set; `simflock status` lists every simulator's `apps`; `appElsewhere` empty and your ID not in `projectApps`: check the ID against the project's `PRODUCT_BUNDLE_IDENTIFIER`). It may still be logged out, so check. A `claim` can take minutes on a busy Mac: give its tool call a 10-minute timeout (on Claude Code simflock sets it for you), and if it moves to the background, wait for it there rather than running it again. Build with the project's own tools without waiting for the claim: a compile needs no simulator (`-destination 'generic/platform=iOS Simulator' ARCHS=arm64 ONLY_ACTIVE_ARCH=NO`).",
        "3. Point everything that uses a simulator at the claim's `destination` (`id=<udid>`). On test actions pass `-parallel-testing-enabled NO`: parallel testing clones the simulator, about 10 GB each, outside the pool. Pool simulators are named `simflock <set> <n>`, so never select one by `name=`, and inside one `SIMULATOR_DEVICE_NAME` is that name: the model is the claim's `device`; in code, read `SIMULATOR_MODEL_IDENTIFIER` (a hardware ID such as `iPhone19,2`).",
        "4. Install, launch and drive the claimed UDID with whatever the project uses (`simctl`, RocketSim, the Xcode MCP). Use only the simulator of your own claim. A UDID your parent handed you is its claim: use it, and do not claim or release it. With the Xcode MCP, `XcodeSwitchRunDestination` to the claim's `name` before `BuildProject` or a `DeviceInteraction` tool, and start device sessions with `DeviceInteractionStartWorkspaceSession`; a workspace has one run destination, so one worker per checkout uses the MCP. Taps acknowledged but not landing: `xcrun simctl reboot <udid>`.",
        "5. On every exit path run the claim's `release` field (`simflock release --claim <id>`; it works from any folder). Finishing the task that needed the simulator is one: release before you report, even if the session goes on. Lost it? `simflock status` lists every claim, and yours carry your claim's `agent` as `identity`: `simflock release --claim <id>`. A parent runs the `release` of a subagent that stopped, failed or never reported back; on Codex, `interrupt_agent` does not stop a subagent's running command, so `wait_agent` for a subagent that holds a claim and release it only once the subagent has stopped. Run `simflock status` before reporting that everything is released: no claim may still carry your `agent`.",
        "6. After an hour on a claim, and before each long step (a test run), run the same `claim` again with the same flags, from the same checkout (another repo or worktree makes a second claim): it renews the 2 h lease. A lapsed lease ends the claim at the next simflock command or any agent's session end: the simulator goes to the next claimant, or shuts down 10 min later, even mid-test. Do the same when the simulator shut down or is gone, then use the `destination` and `release` it prints. `resumed: true` you did not expect means you already hold this claim: keep it, and release it once.",
        "7. A pool simulator keeps the apps and data of earlier claims, from any project. When that matters: `release`, then claim again with `--erase` (it applies only to a new claim), and install the app again.",
        "8. On a failure, read the JSON on stderr and follow `action`: `retry` runs the same command again (release first any other claim you no longer need); `tell_owner` stops and reports `message`; `fix_command` fixes the command (`next`, when present, is the corrected command or its help). On `error` `sandboxed`, run the same command again outside the sandbox (ask the owner to approve it) and tell the owner that `simflock setup --sandbox` makes that permanent. A simflock error never means use a simulator outside the pool (step 1's services are the only case): `retry` up to 3 times, then stop and tell the owner; a refusal with `roomComing` (a release is freeing room) is not one of the 3. `overBudget: true` is for the owner: carry on, release promptly, mention it in your report.",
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
