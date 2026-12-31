#!/usr/bin/env bash
# Exercises the installed service with a disposable s6 supervisor and a fake T3 CLI.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
service_name=workspace-t3-projects
live_service="$tmp/run/service/$service_name"
scan_pid=""
cleanup() {
    if [ -n "$scan_pid" ]; then
        /command/s6-svscanctl -t "$tmp/run/service" || true
        wait "$scan_pid" || true
    fi
    rm -rf "$tmp"
}
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; cat "$tmp/ansible.log" "$tmp/s6.log" 2>/dev/null >&2 || true; exit 1; }

mkdir -p "$tmp"/{bin,toha-tmp,state,workspace,workflows/local,skills,usr/local/bin,run/service,etc/services.d}
mkdir -p "$tmp/play/templates/etc/services.d/$service_name"
export T3_PROJECT_TEST_ROOT="$tmp" TMPDIR="$tmp/toha-tmp"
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
[[ $# == 5 && $1 == project && $2 == add && $4 == --title ]]
root=$T3_PROJECT_TEST_ROOT
printf '%s|%s\n' "$3" "$5" >>"$root/calls"
if [[ ! -e "$root/t3-ready" ]]; then
    echo 'T3 Code is unavailable' >&2
    exit 1
fi
project="$root/state/${3##*/}"
if [[ -e $project ]]; then
    echo 'ProjectAlreadyExistsError' >&2
    exit 1
fi
printf '%s\n' "$5" >"$project"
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
    ansible-playbook -i localhost, "$tmp/play/site.yml" -e dagu_triage_enabled=false >"$tmp/ansible.log" 2>&1 \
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
wait_for grep -qs 'T3 Code is unavailable' "$tmp/s6.log"
touch "$tmp/t3-ready"
wait_for project_pass_finished
[[ $(cat "$tmp/state/workspace") == 'Study Room workspace' ]]
[[ $(cat "$tmp/state/local") == 'Study Room workflows' ]]
[[ $(cat "$tmp/state/skills") == 'Study Room skills' ]]
echo 'ok: the boot service retries and registers all three projects when T3 Code comes up'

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
