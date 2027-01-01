#!/usr/bin/env bash
# Exercises the installed service with a disposable s6 supervisor and a fake T3 CLI.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
service_name=workspace-t3-projects
live_service="$tmp/run/service/$service_name"
scan_pid=""
http_pid=""
stop_supervisor() {
    if [ -n "$scan_pid" ]; then
        /command/s6-svscanctl -t "$tmp/run/service" || true
        wait "$scan_pid" || true
        scan_pid=""
    fi
}
cleanup() {
    stop_supervisor
    if [ -n "$http_pid" ]; then
        kill "$http_pid" 2>/dev/null || true
        wait "$http_pid" || true
    fi
    rm -rf "$tmp"
}
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; cat "$tmp/ansible.log" "$tmp/s6.log" 2>/dev/null >&2 || true; exit 1; }

mkdir -p "$tmp"/{bin,toha-tmp,state,t3-home,workspace,workflows/local,skills,usr/local/bin,run/service,etc/services.d}
mkdir -p "$tmp/play/templates/etc/services.d/$service_name"
export T3_PROJECT_TEST_ROOT="$tmp" TMPDIR="$tmp/toha-tmp"
export T3CODE_HOME="$tmp/t3-home" T3CODE_HOST=127.0.0.1
cat >"$tmp/bin/s6-setuidgid" <<'SH'
#!/bin/sh
[ "$1" = vscode ] || exit 1
shift
exec "$@"
SH
cat >"$tmp/bin/with-contenv" <<'SH'
#!/bin/sh
export WORKSPACE_NAME='Study Room'
export PATH="$T3_PROJECT_TEST_ROOT/bin:$PATH"
exec "$@"
SH
cat >"$tmp/bin/t3" <<'SH'
#!/bin/bash
set -eu
root=$T3_PROJECT_TEST_ROOT
printf '%s|%s\n' "${3:-}" "${5:-}" >>"$root/calls"
[[ $# == 5 && $1 == project && $2 == add && $4 == --title ]]
if [[ ! -e "$root/t3-ready" ]]; then
    echo 'T3 CLI called before the server started' >&2
    exit 1
fi
if [[ "$3" == "$root/workflows/local" && ! -e "$root/workflows-failed" ]]; then
    touch "$root/workflows-failed"
    echo 'Temporary workflows registration error' >&2
    exit 1
fi
project="$root/state/${3##*/}"
if [[ -e $project ]]; then
    echo 'ProjectAlreadyExistsError' >&2
    exit 1
fi
printf '%s\n' "$5" >"$project"
SH
cat >"$tmp/bin/curl" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >>"$T3_PROJECT_TEST_ROOT/http-probes"
exec /usr/bin/curl "$@"
SH
chmod 0755 "$tmp/bin/"*
install -m 0755 "$root/templates/usr/local/bin/ensure-t3-project" "$tmp/usr/local/bin/"
sed -e "s|/etc/services.d|$tmp/etc/services.d|g" -e "s|/run/|$tmp/run/|g" \
    "$root/templates/usr/local/bin/s6-legacy-service" >"$tmp/usr/local/bin/s6-legacy-service"
chmod 0755 "$tmp/usr/local/bin/s6-legacy-service"
sed -e "s|/command/s6-setuidgid|$tmp/bin/s6-setuidgid|" -e "s|/command/with-contenv|$tmp/bin/with-contenv|" \
    -e "s|/usr/local/bin/ensure-t3-project|$tmp/usr/local/bin/ensure-t3-project|" \
    -e "s|/workspace workspace|$tmp/workspace workspace|" -e "s|/workflows/local|$tmp/workflows/local|g" -e "s|/skills|$tmp/skills|g" \
    "$root/templates/etc/services.d/$service_name/run" >"$tmp/play/templates/etc/services.d/$service_name/run"
cp "$root/templates/etc/services.d/$service_name/finish" "$tmp/play/templates/etc/services.d/$service_name/"

ansible_py=$(head -1 "$(command -v ansible-playbook)" | sed 's/^#! *//')
"$ansible_py" -I - "$root" "$tmp" <<'PY'
import pathlib, sys, yaml

repo, tmp = map(pathlib.Path, sys.argv[1:])
task_path = 'tasks/workspace-t3-projects.yml'
container = yaml.safe_load((repo / 'container.yml').read_text())[0]
assert any(task.get('ansible.builtin.import_tasks') == task_path and 'when' not in task
           for task in container['tasks']), 'registration must run independently of Dagu triage'

tasks = yaml.safe_load((repo / task_path).read_text()
                       .replace('/usr/local/bin/', f'{tmp}/usr/local/bin/')
                       .replace('/run/service/', f'{tmp}/run/service/')
                       .replace(' /etc/services.d/', f' {tmp}/etc/services.d/')
                       .replace('"/etc/services.d/', f'"{tmp}/etc/services.d/'))
for task in tasks:
    for module in ('ansible.builtin.file', 'ansible.builtin.copy'):
        if module in task:
            del task[module]['owner'], task[module]['group']
play = [{'hosts': 'localhost', 'connection': 'local', 'gather_facts': False, 'tasks': tasks}]
(tmp / 'play/site.yml').write_text(yaml.safe_dump(play))
PY

sync_projects() {
    PATH="$tmp/bin:$PATH" ansible-playbook -i localhost, "$tmp/play/site.yml" -e dagu_triage_enabled=false >"$tmp/ansible.log" 2>&1 \
        || fail 'Ansible project setup failed'
}

wait_for() {
    for ((attempt = 0; attempt < 100; attempt++)); do
        if "$@"; then return; fi
        sleep 0.1
    done
    fail "timed out waiting for $*"
}

project_pass_finished() {
    [[ $(/command/s6-svstat -o up,wantedup "$live_service") == 'false false' ]]
}

# Reserve a disposable loopback port, but refuse connections until T3 is ready.
python3 - "$tmp" >"$tmp/http.log" 2>&1 <<'PY' &
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
import sys
import time

class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.end_headers()

root = Path(sys.argv[1])
with HTTPServer(('127.0.0.1', 0), Handler, bind_and_activate=False) as server:
    server.server_bind()
    (root / 'port').write_text(str(server.server_port))
    while not (root / 't3-ready').exists():
        time.sleep(0.05)
    server.server_activate()
    server.serve_forever()
PY
http_pid=$!
wait_for test -s "$tmp/port"
export T3CODE_PORT
T3CODE_PORT=$(cat "$tmp/port")

sync_projects
[[ -x "$tmp/etc/services.d/$service_name/run" && -x "$tmp/etc/services.d/$service_name/finish" ]] || fail 'service files were not installed'
[[ ! -e "$tmp/calls" ]] || fail 'image build tried to reach T3 Code'
echo 'ok: setup completes before T3 Code or s6 is running'

# Start the installed service as legacy-services does at boot, with T3 still down.
mkdir -p "$tmp/run/s6/legacy-services"
/command/s6-hiercopy "$tmp/etc/services.d/$service_name" "$tmp/run/s6/legacy-services/$service_name"
ln -s "$tmp/run/s6/legacy-services/$service_name" "$live_service"
/command/s6-svscan "$tmp/run/service" >"$tmp/s6.log" 2>&1 &
scan_pid=$!
wait_for grep -qsF "http://127.0.0.1:$T3CODE_PORT/" "$tmp/http-probes"
[[ ! -e "$tmp/calls" ]] || fail 'startup called the T3 CLI while the server was down'
touch "$tmp/t3-ready"
wait_for project_pass_finished
if grep -qsF 'T3 CLI called before the server started' "$tmp/s6.log"; then fail 'registration must wait for T3'; fi
[[ -e "$tmp/workflows-failed" ]] || fail 'test did not exercise a registration failure while T3 was up'
[[ $(cat "$tmp/state/workspace") == 'Study Room workspace' ]]
[[ $(cat "$tmp/state/local" 2>/dev/null) == 'Study Room workflows' ]] || fail 'workflows project still missing after registration retry'
[[ $(cat "$tmp/state/skills") == 'Study Room skills' ]]
echo 'ok: the boot service waits for T3 Code and retries a failed registration'

printf 'Custom workflows title\n' >"$tmp/state/local"
: >"$tmp/calls"
rmdir "$tmp/skills"
sync_projects
wait_for grep -qsF "$tmp/workflows/local|Study Room workflows" "$tmp/calls"
wait_for project_pass_finished
[[ $(cat "$tmp/state/local") == 'Custom workflows title' ]]
[[ $(cat "$tmp/state/workspace") == 'Study Room workspace' ]]
[[ $(cat "$tmp/state/skills") == 'Study Room skills' ]]
if grep -qF "$tmp/skills|" "$tmp/calls"; then fail 'registration attempted for a missing /skills'; fi
echo 'ok: live sync reruns registration, keeps existing project titles, and skips a missing /skills'

# Exercise the first live sync on a running supervisor without the new service.
stop_supervisor
rm "$live_service"
rm -r "$tmp/run/s6/legacy-services/$service_name"
mkdir "$tmp/skills"
rm "$tmp/state/skills"
mkdir "$T3CODE_HOME/userdata"
printf '{"origin":"http://127.0.0.1:%s"}\n' "$T3CODE_PORT" >"$T3CODE_HOME/userdata/server-runtime.json"
T3CODE_PORT=1 /command/s6-svscan "$tmp/run/service" >>"$tmp/s6.log" 2>&1 &
scan_pid=$!
wait_for test -p "$tmp/run/service/.s6-svscan/control"
sync_projects
wait_for test -s "$tmp/state/skills"
wait_for project_pass_finished
[[ $(cat "$tmp/state/skills") == 'Study Room skills' ]]
echo 'ok: a first live sync starts the new service and uses the advertised T3 port'
