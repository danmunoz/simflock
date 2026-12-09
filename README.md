# simflock

[![CI](https://github.com/danmunoz/simflock/actions/workflows/ci.yml/badge.svg)](https://github.com/danmunoz/simflock/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

A shared pool of slim iOS simulators for coding agents.

Agents such as Claude Code and Codex claim a simulator that has the services their task needs, use
it with their own tools, then give it back. One pool serves every project on the Mac, bounded by a
memory budget and a simulator count, so several agents can work at once without taking each
other's simulator or running the Mac out of memory. Simulators are slimmed with
[SimSlim](https://github.com/MobAI-App/simslim) before their first boot.

> **Status: in development (0.1.0-dev).** `claim`, `release`, `status`, `setup`, `init` and `hook`
> work end to end. There is no `doctor` or `uninstall` command yet, and no Homebrew formula: install
> from source.

## Requirements

- A Mac with Apple silicon, running macOS 27 or later
- Xcode 27.2 (Swift 6.2)
- [SimSlim](https://github.com/MobAI-App/simslim) 0.15.x on the `PATH` (simflock refuses to slim
  with another minor version)
- Claude Code or Codex, for the agent integration (optional: simflock also works by hand)

## Install

```sh
git clone https://github.com/danmunoz/simflock.git
cd simflock
Scripts/install-local.sh
```

The script builds a release binary and installs it at `~/.local/bin/simflock`, with SimSlim and
a copy of the agent skill beside it. Make sure `~/.local/bin` is on your `PATH`. Run the script
again after pulling changes: until then agents keep the version you installed.

`Scripts/install-local.sh --remove` takes the install out. It first runs `simflock setup --remove`,
so no hook is left calling a missing binary. `config.json` and the state folder stay.

Then set up your agents:

```sh
simflock setup --recommended --dry-run   # see what it would write
simflock setup --recommended             # or `simflock setup` for an interactive checklist
```

`setup` writes the config file and, for each agent it finds (Claude Code, Codex):

- **Skill:** links `skills/simflock` into `~/.claude/skills/simflock` or `~/.agents/skills/simflock`.
  The skill tells the agent how to claim, use and release a simulator.
- **Hooks:** a `SessionEnd` hook that releases a session's claims when it ends (and ends other
  sessions' lapsed claims and shuts down overdue warm simulators), and in Claude Code a
  `PreToolUse` hook that keeps each subagent's claims apart.
- **Sandbox rule:** lets `simflock` run outside the agent's sandbox, where it can reach
  CoreSimulator.

It keeps every other setting and copies each file it changes to `<file>.bak` first. Pick items with
`--skill`, `--hooks`, `--sandbox` and `--harness claude|codex`. `simflock setup --help` prints the
same entries if you prefer to add them by hand. `simflock setup --remove` takes out what `setup`
wrote, with the same item flags and `--dry-run`.

If you use Device Hub, turn off **Settings › Stop simulators on quit**, or quit it with Option held.
Otherwise quitting it shuts down every agent's simulator.

## How agents use it

With the skill installed, an agent runs this loop on its own:

```sh
simflock claim base                        # prints JSON: udid, destination, release, …
xcodebuild test -destination 'id=<udid>' -parallel-testing-enabled NO …
simflock release --claim <id>              # the claim's `release` field
```

- **`claim`** returns the caller's existing claim, or hands out a free simulator in the requested
  set, or creates and prepares a new one: create, slim, verify. A claim lasts 2 hours, and running
  the same `claim` again renews it.
- **`release`** resets the simulator and keeps it booted for the next claim, or shuts it down with
  `--shutdown`. The reset stops running apps and restores the status bar, location, appearance,
  text size and contrast. Installed apps, their data and the keychain stay: claim with `--erase`
  for a clean simulator.
- **`status`** shows the pool, the claims and their leases, and memory use against the budget.
  Each simulator lists the `apps` its last reset found installed. `status --human` prints a table
  instead of JSON.

Every command prints one JSON object on stdout. A failure is one JSON object on stderr with
`error`, `action`, `message` and, where there is one, `next`. The exit code follows the action:
10 `retry`, 12 `tell_owner`, 64 `fix_command`, 1 `report_bug`.

### Service sets

Each set is a SimSlim profile: the services the simulator keeps running.

| Set | For |
|---|---|
| `base` (default) | UI flows, UI tests, bug repros; StoreKit, PhotosPicker, universal links, MKMapSnapshotter |
| `account` | Sign in with Apple, CloudKit, Apple Account flows. One dedicated simulator per project, never evicted. The project is the `name` in `.simflock.json`, else the repository's folder name: two repositories with the same folder name share one unless one sets its own `name` |
| `intelligence` | Spotlight, App Intents and Shortcuts, Siri, Recents in Files and the document picker, on-device models (Foundation Models) |
| `widgets` | Home and Lock Screen widgets, anything that shows the wallpaper |

HealthKit, HomeKit, Contacts and EventKit need services that no set keeps; use a stock simulator for
those.

On-device models run only on `intelligence`, and only when the Mac has Apple Intelligence turned on.
On every other set `SystemLanguageModel` reports `modelNotReady`. A model request in the first minute
after a boot can fail; the same request succeeds once the model services are up.

### Claim options

| Option | Effect |
|---|---|
| `--name <name>` | Keeps parallel workers in one checkout apart; each passes its own name |
| `--device '<model>'`, `--runtime <version>` | A specific device type and iOS version, for example `--device 'iPhone 18 Pro' --runtime 27.2` |
| `--app <bundle-id>` | Prefer a free simulator that already has this app installed, even a shut-down one over a warm one. The claim prints `appInstalled`, and when it is `false`, `appElsewhere`: the simulators that have the app, in any set. When none has it, `projectApps` lists the apps on this project's simulators, so a wrong ID shows. Bundle IDs match ignoring case |
| `--erase` | Erase the simulator before handing it out |

## Limits

simflock keeps the pool within a few limits:

- **Simulator count:** at most `maxSimulators` simulators. When the pool is full, the free simulator
  that was used least recently is deleted to make room.
- **Memory budget:** a soft limit. Warm simulators are shut down to make room, and a claim that
  goes past the budget still succeeds but reports `overBudget`.
- **Hard ceiling:** simflock's own simulators never use more than the budget or 75 % of RAM,
  whichever is higher.
- **Memory pressure:** no simulator boots while macOS reports critical memory pressure.
- **Prepares:** at most two new simulators are created and slimmed at the same time.

A claim that finds no room waits up to 30 seconds. Then it fails with `pool_busy`, `budget_full` or
`memory_pressure`, and the action is `retry`.

## Configuration

**Machine:** `~/.config/simflock/config.json`. Every key is optional.

```json
{
  "memoryBudgetGB": "auto",
  "maxSimulators": 8,
  "defaultDevice": "iPhone 18 Pro",
  "trace": false
}
```

`memoryBudgetGB` is `"auto"` (half of RAM) or a number of GB. When `defaultDevice` is not set,
simflock uses the newest iPhone. `trace` turns on the development trace described under **State**.

**Project:** `.simflock.json` at the repository root sets a project's device, runtime, default set
and name. Write it with `simflock init`: an interactive form in a terminal, or flags (`--device`,
`--runtime`, `--default`, `--name`, `--unset`). In a linked git worktree, `init` writes the main
worktree's file by default, which every worktree reads; `--here` writes the checkout's own file
instead. A claim's own flags override the manifest, which overrides the config.

**State:** `~/Library/Application Support/simflock/` holds `state.json` (the pool and its claims)
and `events.jsonl` (every change). With `"trace": true` in the config file, every simflock process
also writes `trace.jsonl` there: every command and every `simctl` and SimSlim call with its
arguments, folders and timings, and what each hook did, rotated at 5 MB. It is off by default, and
the config file is its only switch.

## Commands

| Command | What it does |
|---|---|
| `simflock claim [<set>]` | Get a simulator, or the caller's existing claim (and renew its lease) |
| `simflock release` | Give a claim back: reset and kept warm, or shut down with `--shutdown` |
| `simflock status [--human]` | The pool, its claims and leases, and memory against the budget |
| `simflock setup` | Config file, skill link, hooks and sandbox rule per agent; `--remove` takes them out |
| `simflock init` | Write or update the project's `.simflock.json` |
| `simflock hook` | Entry point for Claude Code and Codex hooks; not run by hand |

`simflock help <command>` shows every flag.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) for building, the test tiers and the repository layout. To
report a security issue, see [SECURITY.md](SECURITY.md).

## License

MIT. See [LICENSE](LICENSE).
