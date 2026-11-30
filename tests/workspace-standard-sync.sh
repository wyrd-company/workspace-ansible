#!/usr/bin/env bash
# Exercises the installed script with the real helper and an isolated Git remote.
# Needs Git, Python 3, yq, and a workflows checkout with bin/workspace-standard.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
workflows=${1:-/workflows/main}
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT

remote="$tmp/remote"
git init --quiet --initial-branch=main "$remote"
mkdir -p "$remote/bin" "$remote/standard"
git -C "$workflows" show HEAD:bin/workspace-standard >"$remote/bin/workspace-standard"
printf 'steps:\n  - run: echo fixture\n' >"$remote/standard/standard-fixture.yml"
git -C "$remote" add bin standard
git -C "$remote" -c user.name=Fixture -c user.email=fixture@example.invalid \
  commit --quiet -m 'Fixture with a standard workflow'

export WORKSPACE_STANDARD_REPO="$tmp/workflows.git"
export WORKSPACE_STANDARD_DAGS="$tmp/dags"
git clone --quiet --bare "$remote" "$WORKSPACE_STANDARD_REPO"
git -C "$WORKSPACE_STANDARD_REPO" config remote.origin.fetch '+refs/heads/*:refs/remotes/origin/*'
mkdir "$WORKSPACE_STANDARD_DAGS"

script="$root/templates/usr/local/bin/workspace-standard-sync"
bash "$script"
installed="$WORKSPACE_STANDARD_DAGS/_standard"
test "$(cat "$installed/.commit")" = "$(git -C "$remote" rev-parse main)"
test -s "$installed/standard-fixture.yml"
cp -a "$installed" "$tmp/expected"

# A failed fetch must still sync from the cached ref and fail for notification.
git -C "$WORKSPACE_STANDARD_REPO" remote set-url origin "$tmp/unreachable"
rm "$installed/standard-fixture.yml"
rc=0
bash "$script" >"$tmp/sync.log" 2>&1 || rc=$?
test "$rc" -eq 1
grep -Fq 'could not fetch origin/main; using the cached ref' "$tmp/sync.log"
diff -r "$tmp/expected" "$installed"
echo 'ok - failed fetch restored the cached copy and returned 1'
