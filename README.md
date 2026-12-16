<h1 align="center">simflock</h1>

<p align="center">
  <b>A shared pool of slim iOS simulators for coding agents.</b><br>
  An agent claims a simulator, uses it with its own tools, and gives it back.
</p>

<p align="center">
  <a href="https://github.com/danmunoz/simflock/actions/workflows/ci.yml"><img src="https://github.com/danmunoz/simflock/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue.svg" alt="License: MIT"></a>
  <img src="https://img.shields.io/badge/macOS-27%2B%20%C2%B7%20Apple%20silicon-lightgrey.svg" alt="macOS 27 or later, Apple silicon">
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset=".github/assets/pool-dark.svg">
    <img src=".github/assets/pool-light.svg" width="880" alt="Three agents, two Claude Code and one Codex, each claim a simulator from one pool. The pool also holds a free warm simulator, a free shut-down one and room for a new one, and a meter shows 16.7 of a 24 GB memory budget in use.">
  </picture>
</p>

When several coding agents work on one Mac, each one that needs an iOS simulator boots its own, or
takes the one that is already booted and taps through another agent's test. A stock simulator
takes about 10 GB of memory with an app running, so a few of them run the Mac out of memory.

simflock gives them one pool. An agent such as Claude Code or Codex claims a simulator that has
the services its task needs, uses it with its own tools (`xcodebuild`, `simctl`, the Xcode MCP),
then gives it back. One pool serves every project on the Mac, bounded by a memory budget and a
simulator count. Every simulator is slimmed with [SimSlim](https://github.com/MobAI-App/simslim)
before its first boot, so it runs only the iOS services its task needs.

> [!NOTE]
> **Version 0.1.0.** `claim`, `release`, `status`, `setup`, `init`, `doctor`,
> `uninstall` and `hook` work end to end.

## Features

- **One simulator per agent.** A claim belongs to one caller in one checkout: a session, a
  subagent, or a named worker. Nobody else is handed that simulator until it is released or its
  lease runs out.
- **Claims that survive a timeout.** Running the same `claim` again returns the same simulator and
  renews its lease, so an agent whose tool call timed out does not end up with two.
- **Slim from the first boot.** A new simulator is created, slimmed and verified before anyone
  uses it. A `base` simulator is budgeted at 3.8 GB, a stock one at 10 GB.
- **Four service sets.** `base`, `account`, `intelligence` and `widgets` each keep the iOS services
  a kind of task needs, and the agent picks one per claim.
- **A memory budget.** Warm simulators are shut down to make room, the least recently used free
  one is deleted when the pool is full, and nothing boots under critical memory pressure.
- **Warm between claims.** `release` resets the simulator and keeps it booted, so the next claim
  gets it without a boot. `--app` prefers a simulator that already has the app installed.
- **Cleans up after agents.** A claim lasts 2 hours unless it is renewed, and a hook releases a
  session's claims when the session ends.
- **Made for agents.** Every command prints one JSON object, and every failure names what to do
  next: `retry`, `tell_owner` or `fix_command`. A skill teaches the agent the whole loop.
- **Your own simulators stay yours.** simflock counts a running simulator it did not create against
  the budget, and never shuts it down, erases it or hands it out.
- **No daemon.** The pool is one state file behind a lock. Nothing runs between commands.

## Requirements

- A Mac with Apple silicon, running macOS 27 or later
- Xcode 27.2 (Swift 6.2)
- [SimSlim](https://github.com/MobAI-App/simslim) 0.15.x: Homebrew installs it inside simflock's
  keg; a source install needs it on the `PATH` (simflock refuses to slim with another minor
  version)
- Claude Code or Codex, for the agent integration (optional: simflock also works by hand)

## Install

```sh
brew install danmunoz/tap/simflock
```

The formula builds SimSlim 0.15 into simflock's own `libexec`, where only simflock runs it, so a
SimSlim you installed yourself (any version, or none) does not matter. It also installs the agent
skill at `$(brew --prefix)/opt/simflock/share/simflock/skills/simflock`. Bottles are arm64 for
macOS 27; elsewhere it builds from source, which needs Xcode 27.

**From source:**

```sh
git clone https://github.com/danmunoz/simflock.git
cd simflock
Scripts/install-local.sh
```

The script builds a release binary and installs it at `~/.local/bin/simflock`, with SimSlim and
a copy of the agent skill beside it. Make sure `~/.local/bin` is on your `PATH`. Run the script
again after pulling changes: until then agents keep the version you installed.
`Scripts/brew-local-tap.sh` instead installs this checkout through the Homebrew formula, from a
local tap.

Then set up your agents:

```sh
simflock setup --recommended --dry-run   # see what it would write
simflock setup --recommended             # or just `simflock setup`, in a terminal
```

In a terminal, `simflock setup` takes three steps: **Agents** (tick boxes per agent found, with
the recommended items already ticked: the skill and hooks, and the sandbox rule only where that
agent's sandbox is on or cannot be told), **Default device** (a list you can filter by typing, with
the device the config file already saves preselected) and **Review** (every change grouped by file,
then a question before anything is written, and a short result). Space ticks, Return goes on, Esc
goes back a step. Colour appears only in a terminal and stays off with `NO_COLOR` or `TERM=dumb`.
With an item flag (such as `--recommended`) or without a terminal, `setup` does what the flags name
and prints one JSON object; with no flag and no terminal it writes only the config file.

`setup` writes the config file and, for each agent it finds (Claude Code, Codex):

- **Skill:** links the installed skill folder into `~/.claude/skills/simflock` or
  `~/.agents/skills/simflock`. The skill tells the agent how to claim, use and release a
  simulator. A Homebrew install links through `opt/simflock`, so the link survives `brew upgrade`.
- **Hooks:** a `SessionEnd` hook that releases a session's claims when it ends, including one
  still being prepared (and ends other sessions' lapsed claims and shuts down overdue warm
  simulators), and in Claude Code a
  `PreToolUse` hook that keeps each subagent's claims apart. Codex runs its hook only once you trust
  it in `/hooks`; `simflock doctor` warns until you do.
- **Sandbox rule:** lets `simflock` run outside the agent's sandbox, where it can reach
  CoreSimulator.

It keeps every other setting and copies each file it changes to `<file>.bak` first. Pick items with
`--skill`, `--hooks`, `--sandbox` and `--harness claude|codex`. `simflock setup --help` prints the
same entries if you prefer to add them by hand.

> [!IMPORTANT]
> If you use Device Hub, turn off **Settings › Stop simulators on quit**, or quit it with Option
> held. Otherwise quitting it shuts down every agent's simulator.

### Install with an agent

You can ask Claude Code or Codex to do the install, for example:

> Install simflock with `brew install danmunoz/tap/simflock`, run `simflock setup --recommended`,
> then check it with `simflock doctor --human`.

The skill, the hooks and the sandbox rule apply from the agent's next session, so start a new
one before the first claim.

### Check the install

```bash
simflock doctor --human
```

`doctor` reports what would stop a claim in the current folder (Xcode, the runtimes, SimSlim, the
config file, the project's manifest), each setup item's state per agent with the command that sets
it up, and the pool. Without `--human` it prints one JSON object, with `ok`, `problems` and
`warnings`. It exits 0 whatever it finds.

`simflock doctor --fix` repairs only what broke: it deletes pool simulators whose runtime is no
longer installed, and points a skill link whose destination is gone at the skill folder again. It
never writes a setup item, and it never deletes a dedicated simulator. When a signed-in dedicated
simulator lost its record (the state folder was removed), `doctor` names it and
`simflock doctor --adopt "<name>"` records it again, sign-in kept.

### Uninstall

```bash
simflock uninstall --dry-run   # what it would delete
simflock uninstall             # in a terminal: shows it all and asks
brew uninstall simflock        # then the binary, SimSlim and the skill folder
```

`uninstall` removes everything simflock made on the Mac, in this order: the simulators it
recorded (dedicated ones first, since they may hold a sign-in), simulators named like its own
that it has no record of (listed apart), the skill links that point at its skill folder, the
hooks and sandbox rules `setup` wrote, Codex's `/hooks` trust of simflock's hook in
`~/.codex/config.toml` (each file copied to `<file>.bak` first), the config file, and last the
state folder. Anything else at those paths is listed and kept. It then
lists the `.simflock.json` manifests it leaves in your projects. It refuses while agents hold
claims; `--force` releases them first. Without a terminal it needs `--yes`. Run it before
removing the binary: a failure part-way leaves the state folder, and running it again finishes.
If you ran `brew uninstall` first, install simflock again, run `simflock uninstall`, then
`brew uninstall simflock`. `brew uninstall` never touches simulators, settings or state, and
`simflock uninstall` never touches Homebrew's files.

Run it yourself, in a terminal of your own. Inside a Claude Code or Codex session it deletes
nothing, whatever the flags, and fails with `owner_only`; there only `--dry-run` works.

`simflock setup --remove` takes out only what `setup` wrote, with the same item flags and
`--dry-run`; in a terminal with no item flag it shows what it would remove, asks, and prints a
short text result instead of JSON. It keeps Codex's trust of the hook, so a `setup` after it needs no new trust in
`/hooks`; after `uninstall`, Codex asks again. `Scripts/install-local.sh --remove` takes a local install out. It first runs
`simflock setup --remove`, so no hook is left calling a missing binary (with another `simflock`
still on the `PATH`, such as a Homebrew one, it removes only this install's skill links);
`config.json`, the state folder and the simulators stay unless you run `simflock uninstall` first,
and it lists any that remain.

## Quick start

With the skill installed, an agent runs this loop on its own. You can run it by hand too:

```sh
simflock claim base                        # prints JSON: udid, destination, release, …
xcodebuild test -destination 'id=<udid>' -parallel-testing-enabled NO …
simflock release --claim <id>              # the claim's `release` field
```

`claim` prints one line of JSON, shown here on several:

```json
{
  "udid": "37C89ED8-B71D-4412-A0BC-A46EF7D1BEF0",
  "name": "simflock base 1",
  "set": "base",
  "device": "iPhone 18 Pro",
  "runtime": "27.2",
  "destination": "id=37C89ED8-B71D-4412-A0BC-A46EF7D1BEF0",
  "leaseMinutes": 120,
  "resumed": false,
  "needsSignIn": false,
  "agent": "6f1c2a9e-4b7d-4e0a-9c35-d2a81f7b6e44/main",
  "release": "simflock release --claim c-b9a1eb17",
  "otherClaims": [],
  "overBudget": false
}
```

`simflock status --human` shows the pool while it is in use, for example:

```
SIMULATOR                STATE     SET           DEVICE         RUNTIME  CLAIM       NOTE  UDID
simflock base 1          claimed   base          iPhone 18 Pro  27.2     c-b9a1eb17        37C89ED8-B71D-4412-A0BC-A46EF7D1BEF0
simflock base 2          shutdown  base          iPhone 18 Pro  27.2     -                 958CDF43-3D4B-46D8-AFBF-B20E80AA5CC1
simflock base 3          shutdown  base          iPhone Duo     27.2     -                 8CB91C78-200D-4F42-B6E6-88A515704EB0
simflock intelligence 1  shutdown  intelligence  iPhone 18 Pro  27.2     -                 18C794EF-0453-4FA0-818B-67794BD900D7

CLAIM       SIMULATOR        CHECKOUT          IDENTITY                                   NAME  OWNER          LEASE
c-b9a1eb17  simflock base 1  ~/Repos/shop-app  6f1c2a9e-4b7d-4e0a-9c35-d2a81f7b6e44/main  -     81227 (alive)  119 min

 Memory   13.8 of 16.0 GB budget · ceiling 24.0 · pressure normal
          pool 3.8 · test clones 0.0 · other simulators 10.0
          iPhone 18 Pro (default set, Booted): 10.0 GB
 Disk     60.2 GB free · the pool takes 5.6 GB
 Pool     4 of 8 simulators · 0 dedicated · 0 of 2 prepares running
```

## How agents use it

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

| Action | Exit code | What the agent does |
|---|---:|---|
| `retry` | 10 | Runs the same command again |
| `tell_owner` | 12 | Stops and reports `message` to you |
| `fix_command` | 64 | Fixes the command; `next` is the corrected command or its help |
| `report_bug` | 1 | Reports a bug in simflock |

### Service sets

Each set is a SimSlim profile: the services the simulator keeps running. A smaller set costs less
memory, so agents claim the smallest one that covers the task.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset=".github/assets/memory-dark.svg">
    <img src=".github/assets/memory-light.svg" width="720" alt="Memory per running simulator as bars to one scale: a stock simulator 10 GB, and simflock's sets base 3.8 GB, account 4.0 GB, intelligence 5.3 GB and widgets 8.5 GB">
  </picture>
</p>

| Set | Memory | For |
|---|---:|---|
| `base` (default) | 3.8 GB | UI flows, UI tests, bug repros; StoreKit, PhotosPicker, universal links, MKMapSnapshotter |
| `account` | 4.0 GB | Sign in with Apple, CloudKit, Apple Account flows |
| `intelligence` | 5.3 GB | Spotlight, App Intents and Shortcuts, Siri, Recents in Files and the document picker, on-device models (Foundation Models) |
| `widgets` | 8.5 GB | Home and Lock Screen widgets, anything that shows the wallpaper |

These are the figures simflock budgets with. The sets were measured on iOS 27.2 with an app
running for 5 minutes (`Scripts/measure-costs.sh`); `account` is estimated as `base` plus 0.2 GB.
A simulator that simflock did not create counts as 10 GB.

- **`account` is dedicated.** Each project gets one `account` simulator of its own, which is never
  evicted. The project is the `name` in `.simflock.json`, else the repository's folder name: two
  repositories with the same folder name share one unless one sets its own `name`.
- **On-device models run only on `intelligence`,** and only when the Mac has Apple Intelligence
  turned on. On every other set `SystemLanguageModel` reports `modelNotReady`. A model request in
  the first minute after a boot can fail; the same request succeeds once the model services are up.
- **No set covers HealthKit, HomeKit, Contacts or EventKit.** They need services that no set keeps;
  use a stock simulator for those.

### Claim options

| Option | Effect |
|---|---|
| `--name <name>` | Keeps parallel workers in one checkout apart; each passes its own name |
| `--device '<model>'`, `--runtime <version>` | A specific device type and iOS version, for example `--device 'iPhone 18 Pro' --runtime 27.2` |
| `--app <bundle-id>` | Prefer a free simulator that already has this app installed, even a shut-down one over a warm one |
| `--erase` | Erase the simulator before handing it out |

With `--app`, the claim prints `appInstalled`, and when it is `false`, `appElsewhere`: the
simulators that have the app, in any set. When none has it, `projectApps` lists the apps on this
project's simulators, so a wrong ID shows. Bundle IDs match ignoring case.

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
and name. Write it with `simflock init`: in a terminal a form with a row each for the device,
runtime, default set and name (`←`/`→` change a row, Space lists every device or runtime; values
read `Automatic (…)` until you pick one), or flags (`--device`, `--runtime`, `--default`, `--name`,
`--unset`). In a linked git worktree, `init` writes the main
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
| `simflock doctor [--fix] [--human]` | Diagnose the Mac, the project and the pool; `--fix` repairs only what broke |
| `simflock uninstall [--dry-run] [--force] [--yes]` | Undo `setup` and delete simflock's simulators, config file and state |
| `simflock hook` | Entry point for Claude Code and Codex hooks; not run by hand |

`simflock help <command>` shows every flag.

## How it works

```
agent ─► simflock claim base ─┬─► its own claim       returned again, lease renewed
                              ├─► a free simulator    booted if it was shut down
                              └─► a new simulator     create ─► slim ─► verify ─► boot

agent ─► xcodebuild, simctl, the Xcode MCP ─► the claimed UDID

agent ─► simflock release ─► reset, kept warm for the next claim
```

- **Every command does the same four steps.** It takes a lock, reads `state.json`, reconciles it
  with the simulators the Mac really has, and writes it back. There is no daemon, no socket and no
  background process.
- **A claim has an owner and a lease.** A claim whose lease lapsed ends at the next simflock
  command or at any agent's session end. Its simulator goes to the next claimant, or shuts down
  when its warm window has passed.
- **A set is a SimSlim profile.** simflock applies it while the simulator is shut down, before its
  first boot, and verifies it after the boot.
- **The agent keeps its own tools.** simflock only hands out a UDID. Builds, tests, installs and
  taps go through whatever the project already uses.

## Acknowledgements

simflock builds on [SimSlim](https://github.com/MobAI-App/simslim) by MobAI, which does the
slimming. Its design learned from the tools that lease simulators to agents, among them
[simpool](https://github.com/xianchenxc/simpool),
[SimLease](https://github.com/yadaniyil/SimLease) and
[sim-helper](https://github.com/ruby109/sim-helper).

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) for building, the test tiers and the repository layout. To
report a security issue, see [SECURITY.md](SECURITY.md). Changes are listed in the
[changelog](CHANGELOG.md).

## License

MIT. See [LICENSE](LICENSE).

simflock is an independent project and has not been authorized, sponsored or otherwise approved by
Apple Inc. Apple, iPhone, Mac, macOS and Xcode are trademarks of Apple Inc.
