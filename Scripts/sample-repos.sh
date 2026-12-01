#!/bin/bash
# Copies Fixtures/SampleApp into scratch git repositories for real use and the real-simulator
# suite. Inside this repository the app's checkout would be simflock's own, so it needs
# repositories of its own:
#
#   <dest>/sample-a          main worktree, with a committed .simflock.json
#   <dest>/sample-a-second   a second worktree of sample-a (branch "second")
#   <dest>/sample-b          another repository, with no manifest
#
# Usage: Scripts/sample-repos.sh <dest>
# <dest> must not exist or be empty. Prints the three checkout paths, one per line.
# The repositories use no git config of this Mac (hooks, signing, templates).
set -euo pipefail

if [[ $# -ne 1 || -z "$1" ]]; then
    echo "usage: $0 <dest>" >&2
    exit 64
fi

source_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/../Fixtures/SampleApp" && pwd -P)"
dest="$1"
if [[ -e "$dest" ]] && [[ -n "$(ls -A "$dest")" ]]; then
    echo "$dest is not empty" >&2
    exit 1
fi
mkdir -p "$dest"
dest="$(cd "$dest" && pwd -P)"

git_clean() {
    GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 \
    GIT_AUTHOR_NAME=simflock GIT_AUTHOR_EMAIL=sample@simflock.invalid \
    GIT_COMMITTER_NAME=simflock GIT_COMMITTER_EMAIL=sample@simflock.invalid \
        git -c init.defaultBranch=main -c core.hooksPath=/dev/null "$@"
}

make_repository() {
    local repo="$1"
    mkdir -p "$repo"
    rsync -a --exclude xcuserdata --exclude DerivedData --exclude .build --exclude .DS_Store "$source_dir/" "$repo/"
    printf 'xcuserdata/\nDerivedData/\n.build/\n' > "$repo/.gitignore"
    git_clean -C "$repo" init -q
}

commit_all() {
    git_clean -C "$1" add -A
    git_clean -C "$1" commit -q -m "$2"
}

make_repository "$dest/sample-a"
printf '{\n  "name": "sample-a",\n  "default": "base"\n}\n' > "$dest/sample-a/.simflock.json"
commit_all "$dest/sample-a" "Sample app with a simflock manifest"
git_clean -C "$dest/sample-a" worktree add -q -b second "$dest/sample-a-second"

make_repository "$dest/sample-b"
commit_all "$dest/sample-b" "Sample app with no manifest"

printf '%s\n' "$dest/sample-a" "$dest/sample-a-second" "$dest/sample-b"
