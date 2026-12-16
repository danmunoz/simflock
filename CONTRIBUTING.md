# Contributing to simflock

Thanks for your interest. Issues and pull requests are welcome.

## Before you start

- For anything larger than a small fix, open an issue first so we can agree on the approach.
- simflock deletes and erases simulators. Changes to the pool, reset or eviction logic need tests
  that show they only ever touch simulators simflock created.

## Build

Requirements: Apple silicon, macOS 27, Xcode 27.2 (Swift 6.2). [SimSlim](https://github.com/MobAI-App/simslim)
0.15.x is needed only for the real-simulator tests and a local install.

```sh
swift build
swift test
```

CI builds and tests with `-Xswiftc -warnings-as-errors`; please keep the build warning-free.

To try your build with real agents, `Scripts/install-local.sh` installs it at
`~/.local/bin/simflock` (see the [README](README.md#install)). `simflock --version` then shows the
commit it was built from. `Scripts/brew-local-tap.sh` builds and installs it through the Homebrew
formula instead, from a local tap; run it after changing `Packaging/homebrew/Formula/simflock.rb`.

## Tests

There are three tiers:

1. **Unit tests** (`Tests/SimflockCoreTests/`): the core logic against fakes of the process table,
   process runner, clock and environment.
2. **Process tests** (`Tests/SimflockProcessTests/`): run the built `simflock` binary in real
   processes against a fake `simctl` and `simslim` (`simflock-fakesim`). A pool checker verifies the
   pool's invariants after every `claim` and `release` test.
3. **Real-simulator tests** (`Tests/SimflockRealSimTests/`): real `simctl` and SimSlim on your Mac.
   Skipped unless `SIMFLOCK_REAL_SIMS=1`.

`swift test` runs tiers 1 and 2. Neither touches a real simulator, the real state folder or the real
config file: the process tests point `SIMFLOCK_HOME` and `SIMFLOCK_CONFIG` at files of their own.

Those test-only variables (`SIMFLOCK_HOME`, `SIMFLOCK_CONFIG`, `SIMFLOCK_SIMCTL`, `SIMFLOCK_SIMSLIM`,
`SIMFLOCK_SKILL`, `SIMFLOCK_TIMING` and the memory ones, listed in
`SystemEnvironment.testVariables`) work only in debug builds. A release build ignores them, because
`setup --sandbox` lets agents run simflock outside their sandbox.

Tier 3 creates, prepares, claims and releases real simulators, including races, killed prepares, a
memory budget and the error paths, in scratch repositories made by `Scripts/sample-repos.sh`. It
deletes only simulators it created. It takes about 15 minutes and needs SimSlim:

```sh
SIMFLOCK_REAL_SIMS=1 SIMFLOCK_SIMSLIM=$(which simslim) swift test --filter Real
```

The cases that need a compile running read the build command from `SIMFLOCK_LOAD_BUILD` (any build
of 3 minutes or more) and are skipped without it.

### The skill file

`skills/simflock/SKILL.md` is generated from `SkillText`, and a test checks that they match. After
changing `SkillText`, regenerate the file:

```sh
SIMFLOCK_RECORD_SKILL=1 swift test --filter skillFileHoldsTheSkillText
```

### Fixtures

`Tests/Fixtures/` holds recorded `simctl`, `simslim` and hook output. Scrub anything you record:
stock device names only, made-up UDIDs and session IDs, `/Users/tester` for home folders and
`sample-app` for project names.

## Measurements

The prepare limit and the set costs are constants measured on a real Mac. To re-measure them after
a runtime update, or on another Mac, run these with nothing else loading the machine:

```sh
Scripts/measure-prepares.sh            # idle only; about 10 minutes
SIMFLOCK_LOAD_BUILD='xcodebuild clean build …' Scripts/measure-prepares.sh   # also under a build
Scripts/measure-costs.sh               # every set, 2 at once, 5 minutes each; about 12 minutes
```

Each takes an output folder as its last argument (default under `$TMPDIR/simflock-measure/`) and
writes its raw lines and `summary.md` there. The simulators are named `simflock-measure …` and are
deleted at the end, also when the script is interrupted.

## Repository layout

| Path | What it is |
|---|---|
| `Sources/SimflockCore/` | The logic, by area: `State/` (lock, state file, event log), `Pool/` (reconcile, matching, limits, eviction, prepare, reset, claim and release planning), `Simulators/` (`simctl` and SimSlim calls), `Inputs/` (service sets, config, project manifest, checkout), `Identity/` (process table, agent identity), `Hook/` (Claude Code and Codex hooks), `Setup/` (`setup` and `init`), `Terminal/` (frames, keys, colour and the filterable list the interactive screens share), `Commands/`, `Skill/`, `Preflight/`, `Support/` |
| `Sources/simflock/` | The command-line tool: argument parsing, one file per command, and the real dependencies passed to Core |
| `Sources/SimflockTestSupport/` | Fakes shared by the test targets (not installed) |
| `Sources/simflock-fakesim/` | A fake `simctl` and `simslim` with simulators on disk and switches for delays and failures (not installed) |
| `Sources/simflock-testhelper/` | A helper the process tests run to contend on the state lock from several processes (not installed) |
| `Tests/` | The three test tiers and their recorded fixtures |
| `skills/simflock/` | The agent skill, generated from `SkillText` |
| `Fixtures/SampleApp/` | A small SwiftUI app with a UI test target, for the real-simulator tests. `SampleApp.xcodeproj` is generated from `project.yml` with XcodeGen and committed |
| `Scripts/` | Local install (`install-local.sh`, or `brew-local-tap.sh` through the formula), scratch sample repositories and the measurement scripts |
| `Packaging/homebrew/` | The Homebrew formula and the tap's CI, copied into `danmunoz/homebrew-tap` ([how](Packaging/homebrew/README.md)) |

## Pull requests

- Keep each pull request to one change, with tests.
- Use [Conventional Commits](https://www.conventionalcommits.org/) for commit messages
  (`feat:`, `fix:`, `refactor:`, `test:`, `docs:` and so on).
- Update the README and `simflock help` texts in the same pull request when behaviour changes.
- Make sure `swift build` and `swift test` pass without warnings.

By contributing, you agree that your contributions are licensed under the [MIT License](LICENSE).
