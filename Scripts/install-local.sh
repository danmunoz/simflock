#!/bin/bash
# Installs a local build of simflock the way the Homebrew formula lays it out:
#
#   <prefix>/bin/simflock                        a copy of the release build
#   <prefix>/libexec/simslim                     a link to SimSlim on the PATH (simflock runs this one)
#   <prefix>/share/simflock/skills/simflock      a copy of this repository's skills/simflock
#   ~/.local/bin/simflock                        a link to <prefix>/bin/simflock, so agents and hooks find it
#
# <prefix> is ~/.local/share/simflock-local (SIMFLOCK_LOCAL_PREFIX moves it; SIMFLOCK_LOCAL_BIN
# moves the folder of the link). The binary and the skill are copies, so neither a rebuild, an edit
# to skills/simflock nor a pull in this repository changes what agents run until this script runs
# again, and moving the clone breaks nothing. It writes no agent settings: run `simflock setup`
# afterwards.
#
# Usage: Scripts/install-local.sh            build and install (again)
#        Scripts/install-local.sh --remove   run `simflock setup --remove`, then remove the link and the prefix
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
prefix="${SIMFLOCK_LOCAL_PREFIX:-$HOME/.local/share/simflock-local}"
bin_dir="${SIMFLOCK_LOCAL_BIN:-$HOME/.local/bin}"
link="$bin_dir/simflock"
simslim_version="0.15"

fail() { echo "install-local: $*" >&2; exit 1; }

ours() { [[ -L "$link" && "$(readlink "$link")" == "$prefix/bin/simflock" ]]; }

if [[ "${1:-}" == "--remove" ]]; then
    # Undo what setup wrote first: the hooks run `simflock hook`, so they must not outlive the binary.
    if ours && [[ -x "$prefix/bin/simflock" ]]; then
        "$link" setup --remove --yes >/dev/null || fail "simflock setup --remove failed; nothing deleted. Fix that, then run this again"
        echo "removed what simflock setup wrote (agent hooks, sandbox rules, skill links)"
    fi
    if [[ -e "$link" || -L "$link" ]]; then
        ours || fail "$link is not this script's link; left as it is"
        rm "$link"
        echo "removed $link"
    fi
    [[ -d "$prefix" ]] && rm -r "$prefix" && echo "removed $prefix"
    echo "~/.config/simflock/config.json and ~/Library/Application Support/simflock/ remain; delete them by hand if you want."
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
# build number), the short commit and `-dirty` when the tree has changes, and the build time. It is
# linked into the binary's __TEXT,__stamp section. The file name changes on every run, so the link
# step always runs again and the stamp is never a stale one.
count="$(git -C "$repo" rev-list --count HEAD)"
commit="$(git -C "$repo" rev-parse --short HEAD)"
[[ -z "$(git -C "$repo" status --porcelain)" ]] || commit="$commit-dirty"
stamp_dir="$(mktemp -d)"
trap 'rm -rf "$stamp_dir"' EXIT
stamp_file="$stamp_dir/stamp-$(date +%s)-$$"
printf 'build %s, %s, %s\n' "$count" "$commit" "$(date -u '+%Y-%m-%d %H:%M UTC')" > "$stamp_file"

echo "building simflock (release)…"
(cd "$repo" && swift build -c release --product simflock \
    -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __stamp -Xlinker "$stamp_file" 2>&1 | tail -1)
built="$(cd "$repo" && swift build -c release --show-bin-path)/simflock"
[[ -x "$built" ]] || fail "no binary at $built"

mkdir -p "$prefix/bin" "$prefix/libexec" "$prefix/share/simflock/skills" "$bin_dir"
cp "$built" "$prefix/bin/.simflock.tmp"
mv -f "$prefix/bin/.simflock.tmp" "$prefix/bin/simflock"
ln -sfn "$(cd "$(dirname "$simslim_path")" && pwd -P)/$(basename "$simslim_path")" "$prefix/libexec/simslim"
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
