# Broam

[Broam](https://github.com/wyrd-company/broam) divides the weekly limits of our coding-agent subscriptions into budgets. Its hook asks Broam before each turn of Claude Code, Codex and Antigravity whether the turn may begin. A workspace takes part when `/etc/workspace/config.yml` has Broam's address, in `broam_url`. Without it, or while `broam_hook_version` in `vars/broam.yml` is empty, the playbook installs nothing of Broam.

Three repositories do one part each. A rebuild with only some of them in place works, and Broam is off until all three are.

| Repository | Its part |
| --- | --- |
| `workspace-template` | Asks for the address and renders it as `broam_url` |
| `workspace-ansible` | `tasks/broam.yml`: the package, and the hook of Claude Code and Codex for the whole machine |
| `workspace-dotfiles` | Antigravity's hook, and `broam-hook setup`, which joins the workspace and gives the agents Broam's tools ([its guide](https://github.com/wyrd-company/workspace-dotfiles/blob/main/docs/broam.md)) |

## What the playbook installs

| Path | What it is |
| --- | --- |
| `/usr/local/share/broam-hook/<version>/`, and `current` beside it | The npm package `@wyrd-company/broam-hook`, unpacked. The dotfiles run its commands from here |
| `/usr/local/lib/broam/broam-hook-<digest>.mjs` | The hook, named by the first 16 digits of its SHA-256 |
| `/etc/claude-code/managed-settings.d/broam.json` | Claude Code's `UserPromptSubmit` and `Stop` hooks |
| `/etc/codex/config.toml` | Codex's `UserPromptSubmit` and `Stop` hooks, beside the git-operator hook |
| `/etc/broam/hook.yml` | Broam's address. The workspace's token is in the user's own `~/.config/broam/hook.yml` |

The commands in these files are, character for character, those that `broam-hook setup` writes. So `setup` finds them done, changes nothing in `/etc`, and needs no administrator.

**Who owns `/etc/codex/hooks.json`.** Nobody does, and it should not exist here. All of Codex's hooks for the whole machine are in `/etc/codex/config.toml`, which this playbook renders. Codex reads both files, but warns at each start when one folder has hooks in both. A tool that needs a hook in Codex adds it to `templates/etc/codex/config.toml.j2`. A fork that replaces that template has to add Broam's two entries to its own.

Nothing here stops a rebuild. When the package cannot be fetched or is incomplete, the playbook says so and goes on. The agents then work without the hook, or with the version from before. Without the workspace's token, or while Broam does not answer, the hook lets each turn go ahead.

## Upgrading the hook

`broam_hook_version` in `vars/broam.yml` is the only pin. Every workspace that has an address installs that version and joins, at its next rebuild or `ansible-sync`. Setting it to `''` takes the hook out of all of them. Renovate updates it through the `customManagers` rule in `renovate.json`, which finds the version only when it has no quotes. The dotfiles use whichever version is installed, and join again when it changes. The earlier hook file stays until the next rebuild, because open threads still run it.

To try a version that is not published, set `broam_hook_package` to a packed file or another URL, together with `broam_hook_version`, in `fork/vars.yml` on a branch.

## Taking a workspace out

Empty the address and rebuild, or run `ansible-sync`. The playbook deletes the files that it installed. T3 Code's settings and Antigravity's hooks outlive a rebuild, and the dotfiles take Broam out of them, with a copy of the package's `remove` command that they kept when the workspace joined. So nothing has to be fetched for it.

Two things are left for a person. Open the workspace on Broam's **Environments** page and press **Disconnect**. Then end Broam's sessions in T3 Code: `t3 auth session list` names them `Broam`, and `t3 auth session revoke <session-id>` ends one. Until then they stay until they expire.

Broam that somebody set up by hand, in a workspace that never had the address, is left alone.

## Tests

`tests/broam.sh` runs `tasks/broam.yml` in a temporary directory with a stand-in for the package: with the address, without it, with an upgrade, with a package that cannot be fetched or is incomplete, with the address taken away, and beside an installation by hand.
