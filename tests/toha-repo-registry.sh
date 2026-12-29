#!/usr/bin/env bash
# Proves the toha/repo template checks repo-registry before cloning and registers after ensure-t3-project.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT

bin_dir="$tmp/bin"
mkdir -p "$bin_dir"
log="$tmp/calls.log"
: >"$log"

cat >"$bin_dir/repo-registry" <<SCRIPT
#!/usr/bin/env bash
echo "repo-registry \$*" >>"$log"
if [[ "\${1:-}" == "check" && "\${TEST_CONFLICT:-0}" == "1" ]]; then
  echo "repo-registry: conflict" >&2
  exit 4
fi
exit 0
SCRIPT

cat >"$bin_dir/ensure-t3-project" <<SCRIPT
#!/usr/bin/env bash
echo "ensure-t3-project \$*" >>"$log"
exit 0
SCRIPT

cat >"$bin_dir/git-automation" <<SCRIPT
#!/usr/bin/env bash
echo "git-automation \$*" >>"$log"
exit 0
SCRIPT

chmod +x "$bin_dir/repo-registry" "$bin_dir/ensure-t3-project" "$bin_dir/git-automation"

# Validate template YAML structure and hook ordering.
yq -o=json '.' "$root/toha/repo/template.yml" | python3 -c '
import json, sys
doc = json.load(sys.stdin)
reqs = [r["program"] if isinstance(r, dict) else r for r in doc["requires"]]
assert "repo-registry" in reqs, f"repo-registry missing from requires: {reqs}"
hooks = [step["hook"] for step in doc["interview"] if isinstance(step, dict) and "hook" in step]
assert len(hooks) == 4, f"expected 4 hooks, got {len(hooks)}: {hooks}"
assert hooks[0]["run"][:2] == ["repo-registry", "check"], hooks[0]
assert hooks[1]["script"] == "scripts/ensure-clone", hooks[1]
assert hooks[2]["run"][0] == "ensure-t3-project", hooks[2]
assert hooks[3]["run"][:2] == ["repo-registry", "register"], hooks[3]
'

# Exercise a real `toha apply` against a local bare origin repository when `toha` is installed.
if command -v toha >/dev/null 2>&1; then
  origin="$tmp/origin.git"
  git init --bare -b main "$origin" >/dev/null 2>&1
  seed="$tmp/seed"
  git clone -q "$origin" "$seed"
  git -C "$seed" -c user.name=Test -c user.email=test@example.com commit --allow-empty -m "init" >/dev/null 2>&1
  git -C "$seed" push -q origin main

  # Stub `git` wrapper for `git automation clone` to clone our local origin instead of GitHub.
  real_git=$(command -v git)
  cat >"$bin_dir/git" <<SCRIPT
#!/usr/bin/env bash
if [[ "\${1:-}" == "automation" && "\${2:-}" == "clone" ]]; then
  echo "git-clone \$*" >>"$log"
  shift 2
  args=()
  for a in "\$@"; do
    if [[ "\$a" == git@github.com:* ]]; then args+=("$origin"); else args+=("\$a"); fi
  done
  exec "$real_git" clone "\${args[@]}"
fi
if [[ "\${1:-}" == "-C" && "\${3:-}" == "automation" && "\${4:-}" == "fetch" ]]; then
  dir="\$2"
  shift 4
  exec "$real_git" -C "\$dir" fetch "\$@"
fi
exec "$real_git" "\$@"
SCRIPT
  chmod +x "$bin_dir/git"

  answers="$tmp/answers.json"
  python3 -c 'import json, sys; print(json.dumps({"template": sys.argv[1], "answers": {"org": "wyrd-company", "fork": False, "proceed": True}}))' "$root/toha/repo" >"$answers"

  # 1. Conflict must reach repo-registry check and stop before ensure-clone runs.
  project_conflict="$tmp/proj-conflict"
  mkdir -p "$project_conflict"
  git init -q "$project_conflict"
  if PATH="$bin_dir:$PATH" TEST_CONFLICT=1 toha apply "$root/toha/repo" "$project_conflict/demo" \
      --answers "$answers" --trust >/dev/null 2>&1; then
    echo "FAIL: expected toha apply to fail on repo-registry conflict" >&2
    exit 1
  fi
  mapfile -t conflict_calls <"$log"
  if [[ "${#conflict_calls[@]}" -ne 1 || "${conflict_calls[0]}" != "repo-registry check wyrd-company/demo --path ." ]]; then
    echo "FAIL: expected exact conflict trace [repo-registry check wyrd-company/demo --path .], got: ${conflict_calls[*]:-<empty>}" >&2
    exit 1
  fi

  # 2. Clean apply runs check -> clone -> ensure-t3-project -> register in order.
  : >"$log"
  project_ok="$tmp/proj-ok"
  mkdir -p "$project_ok"
  git init -q "$project_ok"
  PATH="$bin_dir:$PATH" toha apply "$root/toha/repo" "$project_ok/demo" \
      --answers "$answers" --trust >/dev/null
  mapfile -t calls <"$log"
  [[ "${calls[0]}" == "repo-registry check wyrd-company/demo --path ." ]]
  [[ "${calls[1]}" == git-clone* ]]
  [[ "${calls[2]}" == "ensure-t3-project --icon-from main . demo" ]]
  [[ "${calls[3]}" == "repo-registry register wyrd-company/demo --path ." ]]
  echo "ok - toha/repo checks repo-registry before clone, aborts on conflict, and registers after ensure-t3-project"
else
  echo "ok - toha/repo template hook order verified (toha binary not installed)"
fi
