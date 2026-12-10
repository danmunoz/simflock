#!/bin/bash
# Installs a local build of simflock the way the Homebrew formula lays it out:
#
#   <prefix>/bin/simflock                        a copy of the release build
#   <prefix>/libexec/simslim                     a copy of SimSlim 0.15.x from the PATH (simflock runs this one)
#   <prefix>/share/simflock/skills/simflock      a copy of this repository's skills/simflock
#   ~/.local/bin/simflock                        a link to <prefix>/bin/simflock, so agents and hooks find it
#
# <prefix> is ~/.local/share/simflock-local (SIMFLOCK_LOCAL_PREFIX moves it; SIMFLOCK_LOCAL_BIN
# moves the folder of the link). The binary, SimSlim and the skill are copies, so neither a rebuild,
# an edit to skills/simflock, a pull in this repository, nor a `brew upgrade` or `brew uninstall` of
# SimSlim changes what agents run until this script runs again, and moving the clone breaks nothing.
# It writes no agent settings: run `simflock setup` afterwards.
#
# Usage: Scripts/install-local.sh            build and install (again)
#        Scripts/install-local.sh --remove   run `simflock setup --remove`, then remove the link and the prefix
#
# --remove keeps the config file, the state folder and the pool's simulators. To delete those too,
# run `simflock uninstall` first, while the binary is still installed.
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
prefix="${SIMFLOCK_LOCAL_PREFIX:-$HOME/.local/share/simflock-local}"
bin_dir="${SIMFLOCK_LOCAL_BIN:-$HOME/.local/bin}"
link="$bin_dir/simflock"
simslim_version="0.15"

fail() { echo "install-local: $*" >&2; exit 1; }

ours() { [[ -L "$link" && "$(readlink "$link")" == "$prefix/bin/simflock" ]]; }

# The `simflock` binaries on the PATH other than this script's link: another install whose hooks
# and sandbox rules would keep working after this one is gone.
others_on_path() {
    local found
    while IFS= read -r found; do
        [[ "$found" == "$link" || "$found" == "$prefix/bin/simflock" ]] || echo "$found"
    done < <(type -ap simflock | awk '!seen[$0]++')
}

if [[ "${1:-}" == "--remove" ]]; then
    [[ $# -eq 1 ]] || fail "usage: $0 [--remove]"
    if [[ -e "$link" || -L "$link" ]] && ! ours; then
        fail "$link is not this script's link; nothing removed"
    fi
    installed="$prefix/bin/simflock"
    other="$(others_on_path | head -1)"
    if [[ -x "$installed" ]]; then
        # Undo what setup wrote first: the hooks run `simflock hook`, so they must not outlive the
        # binary. When another simflock stays on the PATH, its hooks and sandbox rules are the
        # same entries, so only the skill links that point at this install's folder go.
        if [[ -n "$other" ]]; then
            "$installed" setup --remove --skill --yes >/dev/null \
                || fail "simflock setup --remove --skill failed; nothing deleted. Fix that, then run this again"
            echo "removed this install's skill links; hooks and sandbox rules kept for $other"
        else
            "$installed" setup --remove --yes >/dev/null \
                || fail "simflock setup --remove failed; nothing deleted. Fix that, then run this again"
            echo "removed what simflock setup wrote (skill links, hooks, sandbox rules)"
        fi
    fi
    if ours; then
        rm "$link"
        echo "removed $link"
    fi
    # Only what the install step puts in the prefix, so a prefix set by mistake to a folder of
    # other files loses nothing else.
    if [[ -d "$prefix" ]]; then
        rm -f "$prefix/bin/simflock" "$prefix/bin/.simflock.tmp" "$prefix/libexec/simslim" "$prefix/libexec/.simslim.tmp"
        rm -rf "$prefix/share/simflock"
        rmdir "$prefix/bin" "$prefix/libexec" "$prefix/share" "$prefix" 2>/dev/null || true
        if [[ -d "$prefix" ]]; then echo "kept $prefix: it holds files this script did not put there"; else echo "removed $prefix"; fi
    fi
    # `setup --remove` keeps the config file; the state folder and the pool's simulators are
    # `simflock uninstall`'s, which needs a simflock binary.
    state="${SIMFLOCK_HOME:-$HOME/Library/Application Support/simflock}"
    config="${SIMFLOCK_CONFIG:-$HOME/.config/simflock/config.json}"
    left=()
    [[ -e "$config" ]] && left+=("$config")
    [[ -e "$state" ]] && left+=("$state (and the simulators it records)")
    # With another simflock on the PATH they are its too, and stay.
    if [[ -z "$other" && ${#left[@]} -gt 0 ]]; then
        echo "still on this Mac:"
        printf '  %s\n' "${left[@]}"
        echo "To delete them and simflock's simulators: install simflock again, run \`simflock uninstall\`, then this script with --remove."
    fi
    exit 0
fi
[[ $# -eq 0 ]] || fail "usage: $0 [--remove]"

[[ "$(uname -m)" == "arm64" ]] || fail "simflock runs on Apple silicon only"
command -v swift >/dev/null || fail "swift is not on the PATH (install Xcode 27.2)"
simslim_path="$(command -v simslim || true)"
[[ -n "$simslim_path" ]] || fail "simslim is not on the PATH. Install SimSlim $simslim_version.x first"
found_version="$("$simslim_path" --version 2>&1 | awk '{print $NF}')"
[[ "$found_version" == "$simslim_version" || "$found_version" == "$simslim_version".* ]] \
    || fail "simslim is $found_version; simflock is tested with $simslim_version.x"
if [[ -e "$link" || -L "$link" ]] && ! ours; then
    fail "$link exists and is not this script's link. Move it, then run this again"
fi

# The build stamp `simflock --version` prints after the version: the commit count on HEAD (the
# build number), the short commit and `-dirty` when what the build reads has changes, and the build
# time. It is linked into the binary's __TEXT,__stamp section. The file name changes on every run,
# so the link step always runs again and the stamp is never a stale one.
count="$(git -C "$repo" rev-list --count HEAD)"
commit="$(git -C "$repo" rev-parse --short HEAD)"
# Only changes to what the build reads, untracked files there included (an untracked Swift file in
# Sources is built).
[[ -z "$(git -C "$repo" status --porcelain -- Sources Package.swift Package.resolved)" ]] || commit="$commit-dirty"
stamp_dir="$(mktemp -d)"
trap 'rm -rf "$stamp_dir"' EXIT
stamp_file="$stamp_dir/stamp-$(date +%s)-$$"
printf 'build %s, %s, %s\n' "$count" "$commit" "$(date -u '+%Y-%m-%d %H:%M UTC')" > "$stamp_file"

echo "building simflock (release)…"
build_log="$stamp_dir/build.log"
if ! (cd "$repo" && swift build -c release --product simflock \
    -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __stamp -Xlinker "$stamp_file") > "$build_log" 2>&1; then
    cat "$build_log" >&2
    fail "swift build failed"
fi
tail -1 "$build_log"
built="$(cd "$repo" && swift build -c release --show-bin-path)/simflock"
[[ -x "$built" ]] || fail "no binary at $built"

mkdir -p "$prefix/bin" "$prefix/libexec" "$prefix/share/simflock/skills" "$bin_dir"
cp "$built" "$prefix/bin/.simflock.tmp"
mv -f "$prefix/bin/.simflock.tmp" "$prefix/bin/simflock"
# A copy, not a link: Homebrew's bin/simslim follows `brew upgrade` to a minor version simflock
# refuses, and `brew uninstall simslim` would leave a dangling link. (An older install's link is
# replaced: `cp` onto a link would write through it.)
rm -f "$prefix/libexec/.simslim.tmp"
cp "$simslim_path" "$prefix/libexec/.simslim.tmp"
mv -f "$prefix/libexec/.simslim.tmp" "$prefix/libexec/simslim"
skill="$prefix/share/simflock/skills/simflock"
rm -rf "$skill.tmp"
cp -R "$repo/skills/simflock" "$skill.tmp"
if [[ -e "$skill" || -L "$skill" ]]; then rm -r "$skill"; fi
mv "$skill.tmp" "$skill"
ln -sfn "$prefix/bin/simflock" "$link"

echo "installed $("$link" --version) at $link"
case ":$PATH:" in
    *":$bin_dir:"*) ;;
    *) echo "warning: $bin_dir is not on this shell's PATH; agents and hooks run \`simflock\` from the PATH" >&2 ;;
esac
on_path="$(command -v simflock || true)"
if [[ -n "$on_path" && "$on_path" != "$link" ]]; then
    echo "warning: \`simflock\` on the PATH is $on_path, not $link" >&2
fi
cat <<EOF

Next:
  simflock setup --recommended --dry-run    # what it would write
  simflock setup                            # the checklist, or: simflock setup --recommended
EOF
