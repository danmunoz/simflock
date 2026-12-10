# Homebrew packaging

<!-- read_when: changing the formula, moving the SimSlim resource, or cutting a release -->

The source of the tap's formula and its CI. The tap is `danmunoz/tap`
(`github.com/danmunoz/homebrew-tap`), which also holds the Cruftless cask; these files are copied
into it, at the same paths:

| Here | In the tap |
|---|---|
| `Formula/simflock.rb` | `Formula/simflock.rb` |
| `.github/workflows/formula.yml` | `.github/workflows/formula.yml`: `brew test-bot` on `xcode-27`, uploads the `arm64_golden_gate` bottle |
| `.github/workflows/publish.yml` | `.github/workflows/publish.yml`: `brew pr-pull`, run by hand |

The formula: one formula for everything; SimSlim built with Go from a
`resource` at the exact version simflock is tested with (`SimSlim.testedVersion`), into
`libexec/simslim` with its license as `libexec/simslim-LICENSE`, not linked into the `PATH`; the
skill at `share/simflock/skills/simflock`; arm64 and macOS 27 only; `caveats` naming
`simflock setup` and `simflock uninstall`; a `test do` on `--version`.

## Try it from this checkout

```sh
Scripts/brew-local-tap.sh           # build HEAD through the formula, install, test, check
Scripts/brew-local-tap.sh --remove  # brew uninstall, untap simflock/local
```

It archives `HEAD`, points the formula's `url` and `sha256` at that tarball in a local tap
(`simflock/local`), runs `brew install --build-from-source`, `brew test`, `brew style` and
`brew audit --strict`, then checks in a scratch `HOME` that `simflock doctor` finds the bundled
SimSlim and that `simflock setup --skill` links through `opt/simflock`.

## A release

1. Set `SimflockVersion.current`, tag `vX.Y.Z` and push the tag. A pre-release is
   `X.Y.Z-rc.N` (or `alpha`, `beta`): Homebrew reads `-dev` out of a tag as `X.Y.Z` itself, so `brew upgrade` would never
   move past it, and its bottle release would take the final version's name.
2. In the tap, on a branch: copy `Formula/simflock.rb`, with `url` set to the tag's archive and
   `sha256` to its checksum (`curl -sL <url> | shasum -a 256`). Open a pull request.
3. `Formula` builds the bottle and uploads it as an artifact. When it is green, run
   `brew pr-pull` (Actions > brew pr-pull) with the pull request's number: it publishes the
   bottle as a release of the tap, adds the `bottle do` block, and pushes to `main`.
4. Copy the `bottle do` block back here, so the next release starts from it.

## Moving SimSlim

Change the `simslim` resource's `url` and `sha256` (the tag archive of `mobai-app/simslim`) and
`SimSlim.testedVersion` together, after the real-simulator suite
(`SIMFLOCK_REAL_SIMS=1 swift test --filter RealSim`) passes on that version.
