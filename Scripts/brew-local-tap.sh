#!/bin/bash
# Builds and installs simflock with Homebrew from a local tap, the way a user's
# `brew install <owner>/tap/simflock` would, but from this checkout's HEAD instead of a release:
#
#   1. `git archive HEAD` into a tarball (uncommitted changes are not in it)
#   2. Packaging/homebrew/Formula/simflock.rb, with `url` and `sha256` pointed at that tarball,
#      into the local tap simflock/local (created with `brew tap-new` when missing)
#   3. `brew install --build-from-source`, `brew test`, `brew audit`
#   4. checks, in a scratch HOME: `simflock doctor` finds the bundled SimSlim, and
#      `simflock setup --skill` links through Homebrew's opt path
#
# Homebrew links bin/simflock into $(brew --prefix)/bin. An earlier `simflock` on the PATH (such
# as Scripts/install-local.sh's ~/.local/bin link) still wins; the checks run the keg's binary.
#
# Usage: Scripts/brew-local-tap.sh            build, install (again) and check
#        Scripts/brew-local-tap.sh --remove   brew uninstall simflock, untap simflock/local
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
tap="simflock/local"
formula="$tap/simflock"
work="${TMPDIR:-/tmp}/simflock-brew-local"

fail() { echo "brew-local-tap: $*" >&2; exit 1; }
step() { printf '\n== %s\n' "$*"; }

command -v brew >/dev/null || fail "brew is not on the PATH"

if [[ "${1:-}" == "--remove" ]]; then
    if brew list --formula "$formula" >/dev/null 2>&1; then brew uninstall --formula "$formula"; fi
    if brew tap | grep -qx "$tap"; then brew untap "$tap"; fi
    rm -rf "$work"
    exit 0
fi
[[ $# -eq 0 ]] || fail "usage: $0 [--remove]"

version="$(sed -n 's/.*static let current = "\(.*\)"/\1/p' "$repo/Sources/SimflockCore/Support/Output.swift")"
[[ -n "$version" ]] || fail "no SimflockVersion.current in Sources/SimflockCore/Support/Output.swift"
[[ -z "$(git -C "$repo" status --porcelain -- Sources Package.swift Package.resolved skills Packaging)" ]] \
    || echo "warning: uncommitted changes are not in the build; it is HEAD's tree" >&2

step "tarball of HEAD ($(git -C "$repo" rev-parse --short HEAD)) as simflock $version"
mkdir -p "$work"
tarball="$work/simflock-$version.tar.gz"
git -C "$repo" archive --format=tar.gz --prefix="simflock-$version/" -o "$tarball" HEAD
sha="$(shasum -a 256 "$tarball" | awk '{print $1}')"
echo "$tarball $sha"

step "formula into $tap"
brew tap | grep -qx "$tap" || brew tap-new --no-git --branch=main "$tap" >/dev/null
tap_dir="$(brew --repository "$tap")"
mkdir -p "$tap_dir/Formula"
# Point the release `url` and the first `sha256` (simflock's, not the SimSlim resource's) at the tarball.
awk -v url="file://$tarball" -v sha="$sha" '
    !u && /^  url "/    { print "  url \"" url "\""; u = 1; next }
    !s && /^  sha256 "/ { print "  sha256 \"" sha "\""; s = 1; next }
    { print }
' "$repo/Packaging/homebrew/Formula/simflock.rb" > "$tap_dir/Formula/simflock.rb"

step "brew install --build-from-source $formula"
if brew list --formula "$formula" >/dev/null 2>&1; then
    brew reinstall --build-from-source "$formula"
else
    brew install --build-from-source "$formula"
fi

step "brew test, brew style, brew audit"
brew test "$formula"
brew style "$formula"
# --online is left out: the file:// url has no GitHub repository behind it.
brew audit --strict "$formula"

opt="$(brew --prefix)/opt/simflock"
keg_bin="$opt/bin/simflock"
step "checks with $keg_bin"
"$keg_bin" --version
"$opt/libexec/simslim" --version

# Both checks run in a scratch HOME, so they read no state and write no link of the real one.
scratch_home="$(mktemp -d)"
trap 'rm -rf "$scratch_home"' EXIT
run_keg() { env -u SIMFLOCK_SIMSLIM -u SIMFLOCK_SKILL -u SIMFLOCK_HOME HOME="$scratch_home" "$keg_bin" "$@"; }

# doctor names the SimSlim it found; it must be the keg's (the real path, in the Cellar).
cellar_simslim="$(cd "$opt/libexec" && pwd -P)/simslim"
doctor="$(run_keg doctor 2>&1 || true)"
if grep -qF "\"path\":\"$cellar_simslim\"" <<<"$doctor"; then
    echo "ok: doctor finds the bundled SimSlim at $cellar_simslim"
else
    echo "$doctor" >&2
    fail "doctor does not name the bundled SimSlim ($cellar_simslim)"
fi

# setup --skill links both agents' skill folders; each link must go through the opt path, which
# survives `brew upgrade`, not through the versioned Cellar folder.
run_keg setup --skill
for link in "$scratch_home/.claude/skills/simflock" "$scratch_home/.agents/skills/simflock"; do
    target="$(readlink "$link" || true)"
    [[ "$target" == "$opt/share/simflock/skills/simflock" ]] \
        || fail "$link points at '${target}', not $opt/share/simflock/skills/simflock"
    [[ -f "$link/SKILL.md" ]] || fail "$link/SKILL.md is not readable through the link"
    echo "ok: ${link#"$scratch_home"/} -> $target"
done

cat <<EOF

Installed $("$keg_bin" --version) from $formula.
Remove it with: Scripts/brew-local-tap.sh --remove
EOF
