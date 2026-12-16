#!/usr/bin/env bash
# Checks Docker-in-Docker /etc/docker/daemon.json deployment, detection, fork overrides,
# and live SIGHUP reload behavior in a temporary directory. Never modifies /etc.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

ansible_py=$(head -1 "$(command -v ansible-playbook)" | sed 's/^#! *//')
fail() { echo "FAIL: $*" >&2; exit 1; }

# Prepare a runnable copy of tasks/docker.yml without owner/group (unprivileged test run).
mkdir -p "$tmp/play/tasks" "$tmp/play/templates" "$tmp/fake-s6"
cp "$root/templates/docker-daemon.json.j2" "$tmp/play/templates/docker-daemon.json.j2"

"$ansible_py" -I - "$root/tasks/docker.yml" "$tmp/play/tasks/docker.yml" <<'PY'
import sys, yaml
src, dst = sys.argv[1:]
tasks = yaml.safe_load(open(src))
for task in tasks:
    for mod in task.values():
        if isinstance(mod, dict):
            mod.pop("owner", None)
            mod.pop("group", None)
with open(dst, "w") as f:
    yaml.safe_dump(tasks, f, sort_keys=False)
PY

# Fake s6 helpers that record s6-svc invocations to S6_LOG.
cat > "$tmp/fake-s6/s6-svok" <<'SH'
#!/usr/bin/env bash
[ -f "$1/supervised" ]
SH
cat > "$tmp/fake-s6/s6-svstat" <<'SH'
#!/usr/bin/env bash
# Called as: s6-svstat -o up <svc>
cat "$3/up"
SH
cat > "$tmp/fake-s6/s6-svc" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${S6_LOG:?}"
SH
chmod 0755 "$tmp/fake-s6/s6-svok" "$tmp/fake-s6/s6-svstat" "$tmp/fake-s6/s6-svc"

run_case() {
    local case_dir=$1
    shift
    cat > "$tmp/play/play.yml" <<YAML
---
- name: docker-daemon test
  hosts: localhost
  connection: local
  gather_facts: false
  tasks:
    - name: Load workspace options
      ansible.builtin.include_vars:
        file: "$case_dir/config.yml"
    - name: Check fork vars
      ansible.builtin.stat:
        path: "$case_dir/fork/vars.yml"
      register: fork_vars_stat
    - name: Load fork vars
      ansible.builtin.include_vars:
        file: "$case_dir/fork/vars.yml"
      when: fork_vars_stat.stat.exists
    - name: Check fork daemon template
      ansible.builtin.stat:
        path: "$case_dir/fork/templates/etc/docker/daemon.json.j2"
      register: fork_tpl_stat
    - name: Simulate etc_templates rendering for fork daemon.json
      when: fork_tpl_stat.stat.exists
      block:
        - name: Record etc_templates entry
          ansible.builtin.set_fact:
            etc_templates:
              docker/daemon.json.j2: "$case_dir/fork/templates/etc/docker/daemon.json.j2"
        - name: Ensure parent dir for fork template
          ansible.builtin.file:
            path: "$case_dir/etc/docker"
            state: directory
            mode: '0755'
        - name: Render fork daemon.json
          ansible.builtin.template:
            src: "$case_dir/fork/templates/etc/docker/daemon.json.j2"
            dest: "$case_dir/etc/docker/daemon.json"
            mode: '0644'
          register: fork_rendered
        - name: Record rendered_templates
          ansible.builtin.set_fact:
            rendered_templates:
              results:
                - "{{ fork_rendered }}"
    - name: Run docker tasks
      ansible.builtin.import_tasks: tasks/docker.yml
YAML
    S6_LOG="$case_dir/s6.log" ANSIBLE_LOCALHOST_WARNING=False ANSIBLE_INVENTORY_UNPARSED_WARNING=False \
        ansible-playbook "$tmp/play/play.yml" \
        -e "docker_daemon_config_path=$case_dir/etc/docker/daemon.json" \
        -e "docker_in_docker_s6_rc_dir=$case_dir/s6-rc.d/docker-in-docker" \
        -e "docker_in_docker_service_dir=$case_dir/run-svc/docker-in-docker" \
        -e "s6_command_dir=$tmp/fake-s6" \
        "$@" > "$case_dir/ansible.log" 2>&1 || { cat "$case_dir/ansible.log"; fail "playbook failed for $case_dir"; }
}

assert_json() {
    local path=$1 expr=$2
    python3 - "$path" "$expr" <<'PY' || fail "JSON check failed for $path: $expr"
import json, sys
data = json.load(open(sys.argv[1]))
assert eval(sys.argv[2], {"__builtins__": {}}, {"data": data}), f"got {data!r}"
PY
}

# 1. docker: docker-in-docker creates daemon.json with defaults; live running service gets SIGHUP once; second run is idempotent.
c1="$tmp/c1"
mkdir -p "$c1/run-svc/docker-in-docker"
touch "$c1/run-svc/docker-in-docker/supervised"
echo "true" > "$c1/run-svc/docker-in-docker/up"
printf 'workspace: ws\ndocker: docker-in-docker\n' > "$c1/config.yml"
run_case "$c1"
[ -f "$c1/etc/docker/daemon.json" ] || fail "c1: daemon.json not created"
assert_json "$c1/etc/docker/daemon.json" \
    "data == {'log-driver': 'json-file', 'log-opts': {'max-size': '10m', 'max-file': '3'}, 'builder': {'gc': {'enabled': True, 'defaultKeepStorage': '10GB'}}}"
[ "$(wc -l < "$c1/s6.log")" -eq 1 ] || fail "c1: expected 1 SIGHUP on initial change"
grep -qx -- "-h $c1/run-svc/docker-in-docker" "$c1/s6.log" || fail "c1: unexpected s6-svc args: $(cat "$c1/s6.log")"

# Idempotent second run: no additional SIGHUP.
run_case "$c1"
[ "$(wc -l < "$c1/s6.log")" -eq 1 ] || fail "c1: unexpected SIGHUP on idempotent rerun"

# 2. Boot-time (docker-in-docker supervised but not yet up): creates daemon.json and sends no SIGHUP.
c2="$tmp/c2"
mkdir -p "$c2/run-svc/docker-in-docker"
touch "$c2/run-svc/docker-in-docker/supervised"
echo "false" > "$c2/run-svc/docker-in-docker/up"
printf 'workspace: ws\ndocker: docker-in-docker\n' > "$c2/config.yml"
run_case "$c2"
[ -f "$c2/etc/docker/daemon.json" ] || fail "c2: daemon.json not created at boot"
[ ! -e "$c2/s6.log" ] || fail "c2: sent SIGHUP while service was down"

# 3. docker: none and docker: docker-outside-of-docker leave /etc/docker untouched, even if s6 dir existed.
for mode in none docker-outside-of-docker; do
    cm="$tmp/c-$mode"
    mkdir -p "$cm/s6-rc.d/docker-in-docker"
    printf 'workspace: ws\ndocker: %s\n' "$mode" > "$cm/config.yml"
    run_case "$cm"
    [ ! -e "$cm/etc/docker/daemon.json" ] || fail "$mode: daemon.json should not be created"
done

# 4. Pre-rebuild fallback: docker omitted from config.yml -> uses s6-rc.d/docker-in-docker presence.
c4_yes="$tmp/c4-yes"
mkdir -p "$c4_yes/s6-rc.d/docker-in-docker"
printf 'workspace: ws\n' > "$c4_yes/config.yml"
run_case "$c4_yes"
[ -f "$c4_yes/etc/docker/daemon.json" ] || fail "c4-yes: pre-rebuild DinD fallback did not create daemon.json"

c4_no="$tmp/c4-no"
mkdir -p "$c4_no"
printf 'workspace: ws\n' > "$c4_no/config.yml"
run_case "$c4_no"
[ ! -e "$c4_no/etc/docker/daemon.json" ] || fail "c4-no: non-DinD workspace without docker key created daemon.json"

# 5. Fork vars override individual defaults (including integer max-file coerced to string) and merge extra config.
c5="$tmp/c5"
mkdir -p "$c5/fork"
printf 'workspace: ws\ndocker: docker-in-docker\n' > "$c5/config.yml"
cat > "$c5/fork/vars.yml" <<'YAML'
docker_daemon_log_driver: local
docker_daemon_log_max_size: 25m
docker_daemon_log_max_file: 5
docker_daemon_buildkit_gc_default_keep_storage: 20GB
docker_daemon_config:
  live-restore: true
YAML
run_case "$c5"
assert_json "$c5/etc/docker/daemon.json" \
    "data == {'log-driver': 'local', 'log-opts': {'max-size': '25m', 'max-file': '5'}, 'builder': {'gc': {'enabled': True, 'defaultKeepStorage': '20GB'}}, 'live-restore': True}"

# 6. docker_daemon_managed: false opts out cleanly.
c6="$tmp/c6"
mkdir -p "$c6/fork"
printf 'workspace: ws\ndocker: docker-in-docker\n' > "$c6/config.yml"
printf 'docker_daemon_managed: false\n' > "$c6/fork/vars.yml"
run_case "$c6"
[ ! -e "$c6/etc/docker/daemon.json" ] || fail "c6: docker_daemon_managed: false still created daemon.json"

# 7. Fork template overlay at fork/templates/etc/docker/daemon.json.j2 is preserved and still triggers SIGHUP.
c7="$tmp/c7"
mkdir -p "$c7/fork/templates/etc/docker" "$c7/run-svc/docker-in-docker"
touch "$c7/run-svc/docker-in-docker/supervised"
echo "true" > "$c7/run-svc/docker-in-docker/up"
printf 'workspace: ws\ndocker: docker-in-docker\n' > "$c7/config.yml"
printf '{"log-driver": "none"}\n' > "$c7/fork/templates/etc/docker/daemon.json.j2"
run_case "$c7"
assert_json "$c7/etc/docker/daemon.json" "data == {'log-driver': 'none'}"
[ "$(wc -l < "$c7/s6.log")" -eq 1 ] || fail "c7: fork template change did not trigger SIGHUP"

echo ok
