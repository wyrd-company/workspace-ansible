#!/usr/bin/env bash
# Exercises Dagu failure triage configuration rendering and notification
# reconciliation/auditing against isolated local Dagu 2.27 instances (both
# auth.mode: none and auth.mode: builtin with credentials from stubbed Wyrwood).
#
# Usage: tests/dagu-failure-triage.sh
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d /tmp/agent.XXXXXXXX)"
pid=""
cleanup() {
    if [ -n "$pid" ]; then
        kill "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
    fi
    rm -rf "$tmp"
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
checks=0
pass() { checks=$((checks + 1)); echo "ok   $*"; }

# ---------------------------------------------------------------------------
# 1. Template rendering (default + fork overlay override)
# ---------------------------------------------------------------------------
mkdir -p "$tmp/play/templates/etc/dagu" "$tmp/etc" "$tmp/out"
cp "$root/templates/etc/dagu/triage.json.j2" "$tmp/play/templates/etc/dagu/"
printf 'workspace: toolchain\nname: Toolchain\norg: wyrd-company\n' >"$tmp/etc/config.yml"

"$(head -1 "$(command -v ansible-playbook)" | sed 's/^#! *//')" -I - "$root/container.yml" "$tmp" <<'PY'
import sys, yaml
src, tmp = sys.argv[1:]
play = yaml.safe_load(open(src))[0]
tasks = play["tasks"]
root_block = next(t for t in tasks if t["name"] == "Apply system-wide configurations as root")
inner = root_block["block"]
inames = [t["name"] for t in inner]
keep = [t for t in tasks if t["name"] in (
    "Load variables from workspace options", "Look for the fork overlay", "Load the fork's variables")]
block = inner[: inames.index("Render and deploy templates to /etc") + 1]
for t in block:
    for module in t.values():
        if isinstance(module, dict):
            module.pop("owner", None); module.pop("group", None)
    t.pop("become", None)
    if "ansible.builtin.file" in t:
        t["ansible.builtin.file"]["path"] = t["ansible.builtin.file"]["path"].replace('"/etc/', '"' + tmp + '/out/etc/')
out = [{"name": "triage-template", "hosts": "localhost", "connection": "local", "gather_facts": False,
        "tasks": keep + [{"name": "root", "vars": root_block["vars"], "block": block}]}]
body = yaml.safe_dump(out).replace("/etc/workspace/config.yml", tmp + "/etc/config.yml")
body = body.replace("/etc/{{", tmp + "/out/etc/{{").replace('"/etc/{{', '"' + tmp + '/out/etc/{{')
open(tmp + "/play/play.yml", "w").write(body)
PY

ANSIBLE_LOCALHOST_WARNING=False ANSIBLE_INVENTORY_UNPARSED_WARNING=False \
    ansible-playbook "$tmp/play/play.yml" >/dev/null

rendered="$tmp/out/etc/dagu/triage.json"
[ -f "$rendered" ] || fail "triage.json was not rendered"
[ "$(jq -r '.enabled' "$rendered")" = "false" ] || fail "default enabled must be false"
[ "$(jq -r '.workspace' "$rendered")" = "toolchain" ] || fail "workspace mismatch"
[ "$(jq -r '.t3_provider' "$rendered")" = "codex" ] || fail "provider mismatch"
[ "$(jq -r '.t3_model' "$rendered")" = "gpt-6.1-terra" ] || fail "model mismatch"
[ "$(jq -r '.t3_options[0]' "$rendered")" = "reasoningEffort=high" ] || fail "reasoning option mismatch"
[ "$(jq -r '.t3_project' "$rendered")" = "/workflows/local" ] || fail "default project mismatch"
pass "template default rendering"

mkdir -p "$tmp/play/fork"
cat >"$tmp/play/fork/vars.yml" <<'YAML'
dagu_triage_enabled: true
dagu_triage_escalation_target: boblangley
dagu_triage_max_threads_per_hour: 3
YAML
ANSIBLE_LOCALHOST_WARNING=False ANSIBLE_INVENTORY_UNPARSED_WARNING=False \
    ansible-playbook "$tmp/play/play.yml" >/dev/null
[ "$(jq -r '.enabled' "$rendered")" = "true" ] || fail "fork override enabled failed"
[ "$(jq -r '.escalation_target' "$rendered")" = "boblangley" ] || fail "fork override escalation_target failed"
[ "$(jq -r '.max_threads_per_hour' "$rendered")" = "3" ] || fail "fork override max_threads_per_hour failed"
pass "template fork-overlay overrides"

# ---------------------------------------------------------------------------
# 2. Reconciler + audit against live Dagu 2.27 (auth.mode: none)
# ---------------------------------------------------------------------------
reconcile="$root/templates/usr/local/bin/dagu-triage-reconcile"
chmod +x "$reconcile" "$root/templates/usr/local/bin/dagu-triage-hook"

mkdir -p "$tmp/dagu1/dags" "$tmp/dagu1/home" "$tmp/stubs"
cat >"$tmp/dagu1/dags/custom-dag.yml" <<'YAML'
steps:
  - name: hello
    run: echo hi
YAML
cat >"$tmp/dagu1/config.yml" <<YAML
skip_examples: true
auth:
  mode: none
paths:
  dags_dir: $tmp/dagu1/dags
YAML

# Stub notify-send to verify --notify-on-gap fires independently.
cat >"$tmp/stubs/notify-send" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$tmp/gap-alerts.log"
SH
chmod +x "$tmp/stubs/notify-send"

port1=$((18200 + RANDOM % 1000))
DAGU_COORDINATOR_ENABLED=false DAGU_HOME="$tmp/dagu1/home" \
    dagu start-all --host 127.0.0.1 --port "$port1" --config "$tmp/dagu1/config.yml" >"$tmp/dagu1.log" 2>&1 &
pid=$!
for _ in $(seq 1 40); do
    if curl -fsS "http://127.0.0.1:$port1/api/v1/health" >/dev/null 2>&1; then break; fi
    sleep 0.25
done

# Pre-seed an existing webhook channel, global route, non-inheriting workspace route, and per-DAG override.
wh_id=$(curl -fsS -X POST "http://127.0.0.1:$port1/api/v1/notification-channels" \
    -H 'Content-Type: application/json' \
    -d '{"name":"existing-webhook","type":"webhook","enabled":true,"webhook":{"url":"https://example.invalid/hook"}}' \
    | jq -r '.id')

curl -fsS -X PUT "http://127.0.0.1:$port1/api/v1/notification-routes/global" \
    -H 'Content-Type: application/json' \
    -d "{\"enabled\":true,\"routes\":[{\"id\":\"keep-global\",\"channelId\":\"$wh_id\",\"enabled\":true,\"events\":[\"dag.run.failed\"]}]}" \
    >/dev/null

curl -fsS -X POST "http://127.0.0.1:$port1/api/v1/workspaces" \
    -H 'Content-Type: application/json' \
    -d '{"name":"ops"}' >/dev/null

curl -fsS -X PUT "http://127.0.0.1:$port1/api/v1/notification-routes/workspaces/ops" \
    -H 'Content-Type: application/json' \
    -d "{\"enabled\":true,\"inheritGlobal\":false,\"routes\":[{\"id\":\"keep-ops\",\"channelId\":\"$wh_id\",\"enabled\":true,\"events\":[\"dag.run.failed\"]}]}" \
    >/dev/null

curl -fsS -X PUT "http://127.0.0.1:$port1/api/v1/dags/custom-dag/notifications" \
    -H 'Content-Type: application/json' \
    -d "{\"enabled\":true,\"events\":[\"dag.run.failed\"],\"subscriptions\":[{\"id\":\"keep-dag\",\"channelId\":\"$wh_id\",\"enabled\":true,\"events\":[\"dag.run.failed\"]}]}" \
    >/dev/null

cat >"$tmp/triage1.json" <<JSON
{
  "enabled": true,
  "workspace": "fixture",
  "dagu_url": "http://127.0.0.1:$port1",
  "dagu_auth_vault_path": ""
}
JSON

# Initial reconcile -> changed=true, ok=true, 3 scopes (global + ops + custom-dag).
out1=$(python3 "$reconcile" --config "$tmp/triage1.json")
[ "$(jq -r '.ok' <<<"$out1")" = "true" ] || fail "initial reconcile failed: $out1"
[ "$(jq -r '.changed' <<<"$out1")" = "true" ] || fail "initial reconcile expected changed=true: $out1"
[ "$(jq -r '.scopesChecked' <<<"$out1")" = "3" ] || fail "expected 3 scopes checked: $out1"
ch_id=$(jq -r '.channelId' <<<"$out1")
pass "reconcile creates channel and merges global, workspace, and per-DAG routes"

# Verify existing routes & subscriptions were preserved.
curl -fsS "http://127.0.0.1:$port1/api/v1/notification-routes/global" | jq -e '.routes | map(.id) | contains(["keep-global","dagu-failure-triage"])' >/dev/null || fail "global route not preserved"
curl -fsS "http://127.0.0.1:$port1/api/v1/notification-routes/workspaces/ops" | jq -e '.routes | map(.id) | contains(["keep-ops","dagu-failure-triage"])' >/dev/null || fail "ops workspace route not preserved"
curl -fsS "http://127.0.0.1:$port1/api/v1/dags/custom-dag/notifications" | jq -e '.subscriptions | map(.id) | contains(["keep-dag","dagu-failure-triage"])' >/dev/null || fail "custom-dag subscription not preserved"
pass "existing destinations preserved across all scopes"

# Idempotent second run -> changed=false.
out2=$(python3 "$reconcile" --config "$tmp/triage1.json")
[ "$(jq -r '.changed' <<<"$out2")" = "false" ] || fail "reconcile not idempotent: $out2"
[ "$(jq -r '.ok' <<<"$out2")" = "true" ] || fail "second reconcile not ok: $out2"
pass "reconcile is idempotent on reapply"

# Audit passes.
audit_ok=$(python3 "$reconcile" --config "$tmp/triage1.json" --audit)
[ "$(jq -r '.ok' <<<"$audit_ok")" = "true" ] || fail "audit failed unexpectedly: $audit_ok"
pass "coverage audit passes when all scopes covered"

# Simulate UI override removing managed subscription from custom-dag -> audit fails & notifies independently.
curl -fsS -X PUT "http://127.0.0.1:$port1/api/v1/dags/custom-dag/notifications" \
    -H 'Content-Type: application/json' \
    -d "{\"enabled\":true,\"events\":[\"dag.run.failed\"],\"subscriptions\":[{\"id\":\"keep-dag\",\"channelId\":\"$wh_id\",\"enabled\":true,\"events\":[\"dag.run.failed\"]}]}" \
    >/dev/null

set +e
audit_gap=$(PATH="$tmp/stubs:$PATH" python3 "$reconcile" --config "$tmp/triage1.json" --audit --notify-on-gap)
audit_rc=$?
set -e
[ "$audit_rc" -ne 0 ] || fail "audit should fail when DAG override drops triage route"
grep -Fq "custom-dag" <<<"$audit_gap" || fail "audit output missing custom-dag gap: $audit_gap"
grep -Fq "custom-dag" "$tmp/gap-alerts.log" || fail "independent notify-on-gap alert did not fire"
pass "coverage audit detects override gap and sends independent alert"

# Disable (rollback) -> disables managed channel while preserving existing webhook channel.
jq '.enabled = false' "$tmp/triage1.json" >"$tmp/triage1-off.json"
out_off=$(python3 "$reconcile" --config "$tmp/triage1-off.json")
[ "$(jq -r '.changed' <<<"$out_off")" = "true" ] || fail "disable should mark changed=true"
curl -fsS "http://127.0.0.1:$port1/api/v1/notification-channels/$ch_id" | jq -e '.enabled == false' >/dev/null || fail "managed channel was not disabled"
curl -fsS "http://127.0.0.1:$port1/api/v1/notification-channels/$wh_id" | jq -e '.enabled == true' >/dev/null || fail "existing webhook channel was disturbed"
pass "rollback disables managed channel and keeps unrelated channels intact"

kill "$pid"; wait "$pid" 2>/dev/null || true; pid=""

# ---------------------------------------------------------------------------
# 3. Authenticated Dagu 2.27 (auth.mode: builtin + Wyrwood/bao credentials)
# ---------------------------------------------------------------------------
mkdir -p "$tmp/dagu2/dags" "$tmp/dagu2/home"
cat >"$tmp/dagu2/config.yml" <<YAML
skip_examples: true
auth:
  mode: builtin
paths:
  dags_dir: $tmp/dagu2/dags
YAML

port2=$((18300 + RANDOM % 1000))
DAGU_COORDINATOR_ENABLED=false DAGU_HOME="$tmp/dagu2/home" \
    dagu start-all --host 127.0.0.1 --port "$port2" --config "$tmp/dagu2/config.yml" >"$tmp/dagu2.log" 2>&1 &
pid=$!
for _ in $(seq 1 40); do
    if curl -fsS "http://127.0.0.1:$port2/api/v1/health" >/dev/null 2>&1; then break; fi
    sleep 0.25
done

# Bootstrap builtin admin user on the disposable Dagu instance.
curl -fsS -X POST "http://127.0.0.1:$port2/api/v1/auth/setup" \
    -H 'Content-Type: application/json' \
    -d '{"username":"admin","password":"TestAdminPassword123!"}' >/dev/null

cat >"$tmp/triage2.json" <<JSON
{
  "enabled": true,
  "workspace": "fixture-auth",
  "dagu_url": "http://127.0.0.1:$port2",
  "dagu_auth_vault_path": "kv/workspace/dagu/admin"
}
JSON

# Without credentials, reconciler fails clearly on 401.
cat >"$tmp/stubs/bao" <<'SH'
#!/usr/bin/env bash
exit 1
SH
chmod +x "$tmp/stubs/bao"
set +e
unauth_err=$(PATH="$tmp/stubs:$PATH" python3 "$reconcile" --config "$tmp/triage2.json" 2>&1)
unauth_rc=$?
set -e
[ "$unauth_rc" -ne 0 ] || fail "expected 401 failure without credentials"
grep -Fq "HTTP 401" <<<"$unauth_err" || fail "expected HTTP 401 message: $unauth_err"
pass "authenticated Dagu rejects unauthenticated reconcile cleanly"

# With Wyrwood (stubbed bao) returning admin username/password, login + reconcile + audit succeed.
cat >"$tmp/stubs/bao" <<'SH'
#!/usr/bin/env bash
printf '{"data":{"data":{"username":"admin","password":"TestAdminPassword123!"}}}\n'
SH
chmod +x "$tmp/stubs/bao"
auth_out=$(PATH="$tmp/stubs:$PATH" python3 "$reconcile" --config "$tmp/triage2.json")
[ "$(jq -r '.ok' <<<"$auth_out")" = "true" ] || fail "authenticated reconcile failed: $auth_out"
auth_audit=$(PATH="$tmp/stubs:$PATH" python3 "$reconcile" --config "$tmp/triage2.json" --audit)
[ "$(jq -r '.ok' <<<"$auth_audit")" = "true" ] || fail "authenticated audit failed: $auth_audit"
pass "authenticated Dagu reconciles and audits using Wyrwood admin credentials"

echo "PASSED: $checks checks"
