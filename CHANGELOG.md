# Changelog

All notable changes to simflock are listed here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow
[Semantic Versioning](https://semver.org/).

## [Unreleased]

## [0.1.1] - 2026-12-16

### Changed

- `setup` in a terminal is three framed steps: Agents (tick boxes, with the recommended items
  already ticked: the skill and hooks for each agent found, and the sandbox rule only where that
  agent's sandbox is on or cannot be told), Default device (a list you filter by typing, with the
  saved device preselected) and Review (the changes grouped by file, a question, then a short result
  with the next steps). Before, only the config file started ticked. `setup` with an item flag or
  without a terminal is unchanged, and still writes only the config file when given no flag there.
- `setup --remove` in a terminal with no item flag shows a review and prints a short text result
  instead of JSON.
- `init` in a terminal skips the "Configure?" question and shows a framed form with Device, Runtime,
  Default set, Name (typed in place) and, in a linked worktree, Location. Space on Device or Runtime
  opens a filterable list, and unset values read `Automatic (…)` instead of `not set: …`.
- Screens are cut to the terminal width, colour shows only in a terminal and stays off with
  `NO_COLOR` or `TERM=dumb`, paths under your home folder show as `~/…`, `q` no longer cancels where
  you can type text, and Esc goes back a step in `setup`.
- `doctor --human` opens with a verdict and aligns its facts, `status --human` aligns its Memory,
  Disk and Pool lines, and `uninstall` in a terminal groups its output under headed sections. Their
  JSON is unchanged.
- `simflock --help` opens with a line for people, `setup --help` starts with a summary of the
  steps, and `--default-device` shows as `<device>`. The Homebrew caveats point to `simflock setup`
  and say to run `simflock uninstall` before `brew uninstall`.

### Fixed

- A form in a narrow terminal window no longer redraws over itself: every screen line is cut to the
  window width.
- `uninstall` also removes Codex's `/hooks` trust of simflock's SessionEnd hook from
  `~/.codex/config.toml` (with a `.bak` copy), with Codex's other settings and only on the owner's
  yes for them. Before, a `setup` after `uninstall` wrote the same hook and Codex ran it on the old
  trust without asking, unlike on a Mac that never had simflock. A record of another hook stays.
  `setup --remove` still keeps the trust.

## [0.1.0] - 2026-12-15

First public version.

### Added

- `claim`, `release` and `status`: a shared pool of SimSlim-slimmed simulators with leases, four
  service sets (`base`, `account`, `intelligence`, `widgets`) and a dedicated `account` simulator per
  project.
- Pool limits: a simulator count with eviction of the least recently used free simulator, a soft
  memory budget, a hard ceiling, a memory-pressure gate and at most two prepares at once.
- `setup`: the config file, and per agent (Claude Code, Codex) the skill link, hooks and sandbox
  rule. `setup --remove` takes out what it wrote. A settings file that is a symbolic link stays one.
  Its "trust the hook in `/hooks`" step for Codex shows only when Codex does not trust it yet.
- `init`: a project's `.simflock.json` (device, runtime, default set, name), with worktree support.
- `hook`: Claude Code `PreToolUse` and `SessionEnd`, and Codex `SessionEnd`.
- The `SessionEnd` hook also reconciles when another session's lease has lapsed or a warm simulator
  is past its window. Its lockless peek of `state.json` decides, so a session with nothing of its
  own and nothing overdue lists nothing. A lapsed lease is enforced at the next session
  end of any agent, not only at the next simflock command, so a long test needs its hourly
  renewal. The reconcile only try-locks (no waiting, so a burst of session ends cannot crowd out
  the one that holds claims); a held lock or a failed listing is a quiet skip.
- The `SessionEnd` hook records each session's end, and a `claim` that began before its session
  ended records no claim: it fails with `session_ended` (`retry`) and leaves the simulator free.
  Before, a `claim` still preparing when `/clear` ended its session recorded its claim under the
  ended session and held the simulator until the lease ended. A session that goes on under the
  same ID (the Claude desktop app) claims again normally.
- The Claude Code `PreToolUse` hook replaces an `--agent` that names another session (one an
  agent copied from an earlier command after a `/clear`) with the current session's.
- `doctor`: one JSON object (text with `--human`) with what would stop a claim here, the tools and
  their versions, the runtimes, the project and its manifest, memory and disk, the pool, and each
  setup item's state per agent with the command that sets it up. It exits 0 whatever it finds, and
  it writes no setup item. It reports pool simulators on runtimes that are no longer installed,
  dedicated simulators on older runtimes, a skill link whose destination is gone, an agent whose
  sandbox has no simflock rule, a Codex hook not yet trusted in `/hooks`, and claims whose
  `--device` or `--runtime` differ from the project's manifest.
- `doctor --fix` deletes pool simulators whose runtime is no longer installed (never a dedicated
  one, never one a claim holds) and re-points a skill link whose destination is gone.
- `uninstall`: undoes `setup` and deletes what simflock made on the Mac, Homebrew's files aside:
  the recorded simulators (dedicated ones first), simulators named like simflock's with no record
  (listed apart), the skill links that point at simflock's skill folder, the hooks and sandbox
  rules `setup` wrote (with a `.bak` copy), the config file and its folder when empty, and last
  the state folder. Anything else at those paths is listed and kept, and so are the
  `.simflock.json` manifests of the checkouts it recorded, which it lists. In a terminal it asks;
  without one it needs `--yes`; `--dry-run` changes nothing. It refuses while claims are live
  (new error `claims_live`, `tell_owner`) unless `--force`, and a failure part-way prints
  `"result": "incomplete"` and keeps the state folder, so a second run finishes. Only the owner
  runs it: inside a Claude Code or Codex session it deletes nothing, whatever the flags (new
  error `owner_only`, `tell_owner`), and only `--dry-run` works there.
- `doctor --adopt "<name>"` records a listed simulator named like a dedicated one
  (`simflock <project> account`) that has no record, so a project keeps its signed-in simulator
  after the state folder was lost. Until then a claim of that set fails with `prepare_failed`.
- `claim --app` matches bundle IDs ignoring case, and when no simulator has the app prints
  `projectApps` (after `appElsewhere`): the apps this project's simulators had (no test runners,
  at most 5), so a wrong ID can be corrected.
- The agent skill in `skills/simflock/SKILL.md`. It counts finishing the task as an exit path
  (release before reporting, even if the session goes on), has a parent release a subagent that
  stopped, failed or never reported back, and says to check a bundle ID that matched nothing
  against `projectApps`.
- A Homebrew formula in the `danmunoz/tap` tap (`brew install danmunoz/tap/simflock`), with
  SimSlim 0.15 built into simflock's own `libexec` and the skill in `share/simflock`; arm64 bottles
  for macOS 27.
- `Scripts/install-local.sh` for installing from source. It copies the binary, SimSlim from the
  `PATH` and the skill, and `--remove` runs `setup --remove` first. `Scripts/brew-local-tap.sh`
  installs a checkout through the formula from a local tap.
- Time limits on `simctl create`, `boot`, `bootstatus` and SimSlim's `on` and `verify`, so a hung
  call cannot hold a prepare slot.
  They are hang guards set for a slow Mac (a security scanner made slims take up to 202 s):
  SimSlim gets its own `--boot-timeout 600s` and `--spawn-timeout 120s`, which catch a stalled
  slim, under simflock's 660 s backstop; a listing may take 30 s, a reset call 30 s, a shutdown
  45 s, a boot 600 s, and a command waits up to 60 s for the lock.
- A SimSlim version check before each `simslim on`: only 0.15.x is used.
- Waiters: a claim held for room is recorded in the state. A `release` that finds one leaves its
  simulator warm and dirty for it (work `deferred`) instead of resetting it first, so the room frees
  at once; the next claimant resets it. A refusal while a release is resetting a simulator carries
  `roomComing`, and the skill does not count it as one of its 3 tries.
- A `slim` event in the event log for each `simslim on`, and a `slow` section in `status` when
  the log shows a slow Mac, with a hint to exclude the simulator folders from a security scanner.
- `simflock hook` gives a `simflock claim` Bash call a 10-minute timeout (Claude Code), so the
  agent waits for a slow claim instead of moving it to the background at 2 minutes.
- `"trace": true` in the config file writes a development trace, `trace.jsonl`, in the state folder,
  for every simflock process: agent commands, hooks and a terminal. Off by default.

### Changed

- `claim --app` prefers a simulator that has the app even when it is shut down and another is warm:
  a boot takes seconds, a missing app a build, an install and perhaps a sign-in. `--erase` turns the
  preference off.
- A new claim made with `--app` prints `appInstalled`, and when that is `false`, `appElsewhere`: the
  simulators that have the app, in any set. Its `claim` event records `app` and `appInstalled`.
- `status` lists each simulator's `apps`.
- With the trace on, `hook` writes a `hook` line to the trace for every `SessionEnd` (released,
  reconciled, skipped, no claims, failed or ignored, with the payload's `reason`) and for each
  `PreToolUse` it rewrote.
- The skill and the `intelligence` set say that on-device models (Foundation Models) run only on
  `intelligence`, and that a model request in the first minute after a boot can fail.
- The skill tells Codex parents to wait for a subagent that holds a claim (`wait_agent`) and release
  only after it stops: Codex has no `close_agent`, and `interrupt_agent` leaves its command running.

### Security

- Release builds ignore the test-only environment variables (`SIMFLOCK_SIMCTL`, `SIMFLOCK_SIMSLIM`,
  `SIMFLOCK_SKILL`, `SIMFLOCK_HOME`, `SIMFLOCK_CONFIG` and the timing and memory ones), so an agent
  cannot make the sandbox-exempt binary run a program of its choosing.
