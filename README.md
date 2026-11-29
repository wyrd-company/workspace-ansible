# workspace-ansible
Ansible playbooks for workspaces

The playbook provides the root-owned Xolotl MCP configuration: Codex's connection
in `/etc/codex/config.toml` and `/usr/local/bin/xolotl-mcp-headers`. The helper reads
the workspace's key from `kv/xolotl/keys/<xolotl_key>` through Wyrwood with
`bao` and returns a JSON Authorization header. No key is saved in client
configuration. The key's Xolotl policy must grant the `mcp` scope and allow the
upstream servers in `mcp_servers`.

Codex uses `http_headers_helper` and sets the Wyrwood socket address explicitly
because Codex does not pass `BAO_ADDR` or `VAULT_ADDR` to the helper.
Claude Code's user-owned connection in
`~/.claude.json` is managed by workspace-dotfiles, which reads `xolotl_url` from
`/etc/workspace/config.yml` and uses the same helper as `headersHelper`. Claude's
`managedMcpServers` setting rejects header helpers, and `managed-mcp.json`
would disable plugin servers such as mnemonic. Root configuration belongs here;
user configuration belongs in workspace-dotfiles. Run `ansible-sync` to apply
the configuration to an existing workspace, then start a new client session.

The playbook owns `$CARGO_HOME/config.toml` and caps cargo at 4 parallel compile
jobs, since agents build at once. `CARGO_HOME` (`/usr/local/cargo`) is a bind mount
of the host's shared cargo cache, so the cap reaches every workspace on the host.
Override it for one build with `-j N` or `CARGO_BUILD_JOBS=N`.
Workspaces without Rust have no cargo home, and the playbook skips the cap there.

Grok reads `/etc/grok/managed_config.toml`: the grok-4.7 model route through Xolotl (the
model key comes from `/usr/local/bin/xolotl-api-key`, which reads it through Wyrwood on demand), the
git-operator SessionStart hook and the mnemonic MCP server. Its Xolotl MCP connection
uses `headers_helper` (Grok Build 1.0.88 and later), with the same helper as Codex and Claude Code.
Both helpers default `BAO_ADDR` to the Wyrwood socket, since clients may not pass it.

For clients whose remote MCP configuration supports only static HTTP URLs (such as Antigravity),
the playbook also configures a loopback-only Caddy proxy at `http://127.0.0.1:18317/mcp`
(`/etc/caddy/system.d/xolotl-mcp.caddy`) backed by `caddy-header-auth`
(`/etc/caddy-header-auth/conf.d/xolotl-mcp.json`), which invokes `/usr/local/bin/xolotl-mcp-headers`
per request and copies the `Authorization` header upstream to `{{ xolotl_url }}/mcp`.

The installed Toha `project` template asks for an optional remote URL. Toha
initializes the project as a Git repository even when the URL is empty, so it can
save `.toha.json` for template tracking and updates. A target already inside a
repository uses that repository unchanged.

Apply the `repo` template inside a project. It uses the project's Git repository
and records its application in the project's `.toha.json`, without asking for a
separate remote or initializing another setup repository. The cloned repository
keeps its own remote and history.

Both templates register their folder as a T3 Code project through
`ensure-t3-project`, which the playbook installs in `/usr/local/bin`. A project
folder is named `$WORKSPACE_NAME <project>`, and its after-apply message asks for
an icon to be set with T3's `t3_project_update`, since the `t3` CLI cannot set
one. A repo folder is named for the repository; when the default branch
worktree has an icon, in one of T3 Code's own locations or under
`docs/user/assets/`, the hook records it as `iconPath` in the repo folder's
`t3.json`; without one, the after-apply message asks for an icon as for a
project folder. A folder that is already a T3 project keeps its title. The hook skips
the temporary checkouts of toha's `--update` and `--baseline` modes, and does
nothing where there is no `t3` CLI.

The generated ignore rules exclude nested clones and worktrees while keeping
the setup files and template record available for version control.

The `project` template also adds a `.mnemonic` exception to `memory/.gitignore`,
so shared memories can be tracked even when a user's global ignore file excludes
`.mnemonic/`. Reapplying the template repairs existing memory worktrees without
replacing their ignore rules. Mnemonic's own exclusions inside `.mnemonic/`
continue to apply.

To repair only an existing memory worktree, run
`/usr/local/share/toha/project/scripts/ensure-memory-gitignore memory` from the
project folder. Toha's `--update` and `--baseline` modes run hooks in a temporary
checkout, so they do not repair the separate memory repository in place.

Trowel wakes T3 Code threads for their Discord conversations. Its `<workspace>-deck`
relay consumes the deck service's `DECK` stream (`deck.>`) and runs
`/usr/local/bin/deck-wake-t3` with each activity event on stdin. The helper runs
`deck resolve` against the workspace's own deck store, from the client
configuration workspace-dotfiles manages, and sends each resolved session with a
`T3CODE_THREAD_ID` a notice through `t3 thread send`, asking it to run
`deck read`. The notice carries no Discord content. Discord's thread starter
reference (message type 21), which opens a thread started from a text channel
message, is skipped, so a post does not wake the thread that made it. Activity in a thread no local
session touched resolves to no session and wakes nothing, so every workspace can
consume every event. A failed resolve or send fails the delivery, and Trowel
retries it. Run `DECK_WAKE_T3_DRY_RUN=1 deck-wake-t3 < activity.json` to see the
sends without making them.

The `t3c-approvals` service reviews T3 Code approvals with an agent, following
[Send approvals to a reviewer thread](https://wyrd.foo/docs/t3c/watch-approvals.md).
It watches approvals only: questions (user-input requests) stay for a person.
At each start it mints a five-minute pairing token with `t3 auth pairing create`
(the scriptable form of `t3 pair`) and pairs `t3c` with the local server, in a
t3c configuration of its own under `~/.local/state/t3c-approvals/t3c`, so the
user's t3c profiles are untouched. It then runs `t3c requests watch --kind approval`
over the whole server. For each pending approval it starts a reviewer thread in its
own project, by default `~/.local/share/t3c-approvals/reviews`. Only a review that
finished cleanly decides, from the whole first line of the reply: `APPROVE` accepts,
`REJECT` rejects (either unindented, and either may be bold or end in a full stop).
Anything else, a timeout or an error leaves the approval for a person. The first line
is used because no earlier quote or code block can contain it. Approvals from reviewer
threads are never reviewed, also after `review_dir` changes. The service records every
reviewer project it has used in `~/.local/state/t3c-approvals/reviewer-projects` before
any review starts, and tags each reviewer thread `t3c-approvals-reviewer`. When that list
cannot be read, nothing is reviewed. The service needs t3c 0.2.4 or later, for
`requests watch`; with an older one it logs the problem and retries every five
minutes.

`/etc/t3c-approvals/config.toml` sets the prompt, provider, model, effort,
reviewer folder, server, watched projects, concurrency and review timeout. The
playbook renders it from the `t3c_approvals_*` variables, which a fork sets in its
`vars.yml`. The service reads the file at start, and the playbook restarts it
when the file, the script or the run file changes. To try a change by hand, edit
the file and restart the service with `sudo /command/s6-svc -r /run/service/t3c-approvals`.
`T3C_APPROVALS_DRY_RUN=1 t3c-approvals hook < request.json`, run with
`T3C_APPROVALS_REVIEW_PROJECT` set, reviews one request record without
responding to it.

The service is a legacy s6-overlay longrun, `/etc/services.d/t3c-approvals`. An
s6-rc service would not start until the next container start: s6-overlay compiles
`/etc/s6-overlay/s6-rc.d` before the `ansible-setup` oneshot runs the playbook. Its
`legacy-services` oneshot runs after the `user` bundle, which holds `ansible-setup`,
and supervises `/etc/services.d`, so the service starts on the same boot. On a later
`ansible-sync`, `/usr/local/bin/s6-legacy-service` does the same for a service
that is not supervised yet. `tests/s6-legacy-service.sh` proves both in the base image
with Docker; `tests/t3c-approvals.sh` checks the configuration and the hook's
decisions against a fake t3c.

A workspace on forks adds its own vars, `/etc` templates and tasks under `fork/`, which
upstream never commits to; see [docs/fork-overlay.md](docs/fork-overlay.md).

## Dagu failure triage

The playbook configures Dagu with `auth.mode: none` by default (overrideable via
`dagu_auth_mode`, restarting `/run/service/dagu` via `s6-svc -wr` when
`/etc/dagu/config.yml` changes), renders `/etc/dagu/triage.json` (from
`dagu_triage_*` variables, enabled by default; set `dagu_triage_enabled: false`
to roll back), installs `/usr/local/bin/dagu-triage-hook` and
`/usr/local/bin/dagu-triage-reconcile`, creates persistent incident state under
`~/.local/share/dagu/triage-state`, and (when enabled) deploys a scheduled
recovery DAG under `/workflows/local/dags/_managed/dagu-triage-recover.yml`
(git-excluded via `info/exclude`), registers `/workflows/local` as a T3 Code
project through `ensure-t3-project`, and reconciles Dagu's built-in notification
command channel and routes across the global route set, non-inheriting workspace
route sets, and per-DAG notification overrides while preserving existing
destinations.

Note on authentication and network isolation: `workspace-template` binds Dagu
to `127.0.0.1:8080` so other containers on the shared `homelab` Docker network
cannot reach Dagu directly. This playbook checks `/usr/local/bin/dagu-service`
and defaults Dagu to `auth.mode: none` (and enables failure triage by default)
**only** when Dagu binds loopback (`127.0.0.1`, `localhost`, or `::1`).
Pre-rebuild containers that still bind `0.0.0.0:8080` automatically keep
`auth.mode: builtin` (and keep triage disabled unless `dagu_triage_auth_vault_path`
or `dagu_triage_enabled` is explicitly configured), so merging this playbook
before rebuilding workspaces never removes authentication from a `0.0.0.0:8080`
listener. Meanwhile, this playbook deploys an in-container Caddy mTLS proxy at
`/etc/caddy/system.d/dagu-proxy.caddy` (port `18080`, using a local self-signed
server certificate at `/etc/caddy/dagu-proxy.{crt,key}`) that requires a client
certificate signed by `/usr/local/share/ca-certificates/homelab-root.crt` whose
DNS SAN matches `edge.homelab.internal` (overrideable via `dagu_proxy_*`
variables), forwarding verified requests from host Caddy (which enforces Pocket
ID OIDC login) to `127.0.0.1:8080`. Safe rollout order: deploy host Caddy
`roles/edge` (`thelangleys/homelab`), then merge/sync `workspace-ansible`, then
rebuild workspaces with updated `workspace-template`. Forks that restore builtin
authentication while keeping triage enabled must also set
`dagu_triage_auth_vault_path` in `fork/vars.yml` (it defaults to empty under
`auth.mode: none`, so leaving it unset causes `dagu-triage-reconcile` to fail
with HTTP 401):

```yaml
# fork/vars.yml
dagu_auth_mode: builtin
dagu_triage_enabled: true
dagu_triage_auth_vault_path: kv/workspace/dagu/admin
```

The secret at `dagu_triage_auth_vault_path` (read on demand through Wyrwood)
must provide `username` and `password` (or a `token`).

`dagu-triage-reconcile --audit` checks coverage across every effective scope
(including both DAG-wide and subscription event filters) and `--notify-on-gap`
sends an independent `notify-send` alert on drift. The scheduled
`dagu-triage-recover` DAG runs `dagu-triage-reconcile --maintain --notify-on-gap`
before draining pending incidents so fresh containers finish T3 project
registration and route reconciliation automatically after Dagu and T3 Code
start, and ongoing route drift is surfaced automatically. Disabling
`dagu_triage_enabled` removes the recovery schedule and disables the managed
command channel only when triage was provisioned here (via
`triage-state/provisioned.json`), retaining incident state, inline target
secrets, and unrelated notification configuration untouched.
`tests/dagu-failure-triage.sh` verifies template rendering, fork overrides
(including `auth.mode: builtin` with triage enabled and Wyrwood credentials),
s6 restart confirmation and error propagation, bounded post-restart health
waits, reconciliation, secret preservation against a live webhook receiver,
silenced route preservation, coverage audits, first-boot maintenance, and both
unauthenticated and authenticated (`auth.mode: builtin`) Dagu 2.27 instances.
