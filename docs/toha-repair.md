# Toha project and repo repair

The installed Toha `project` template asks for an optional remote URL. Toha initializes the project as a Git repository even when the URL is empty, so it can save `.toha.json` for template tracking and updates. A target already inside a repository uses that repository unchanged.

Apply the `repo` template inside a project. It uses the project's Git repository and records its application in the project's `.toha.json`, without asking for a separate remote or initializing another setup repository. The cloned repository keeps its own remote and history.

Both templates register their folder as a T3 Code project through `ensure-t3-project`, which the playbook installs in `/usr/local/bin`. A project folder is named `$WORKSPACE_NAME <project>`, and its after-apply message asks for an icon to be set with T3's `t3_project_update`, since the `t3` CLI cannot set one. A repo folder is named for the repository; when the default branch worktree has an icon, in one of T3 Code's own locations or under `docs/user/assets/`, the hook records it as `iconPath` in the repo folder's `t3.json`; without one, the after-apply message asks for an icon as for a project folder. A folder that is already a T3 project keeps its title. The hook skips the temporary checkouts of toha's `--update` and `--baseline` modes, and does nothing where there is no `t3` CLI.

The generated ignore rules exclude nested clones and worktrees while keeping the setup files and template record available for version control.

The `project` template also adds a `.mnemonic` exception to `memory/.gitignore`, so shared memories can be tracked even when a user's global ignore file excludes `.mnemonic/`. Reapplying the template repairs existing memory worktrees without replacing their ignore rules. Mnemonic's own exclusions inside `.mnemonic/` continue to apply.

To repair only an existing memory worktree, run this from the project folder. Updates and baselines render in a temporary checkout, where the provisioning hooks skip the memory, tasks, repo and T3 Code setup.

```sh
template_dir=$(toha templates list --system --json | jq -er '.[] | select(.name == "project") | .path')
"$template_dir/scripts/ensure-memory-gitignore" memory
```

## Migrate existing folders

Run `ansible-sync` to upgrade Toha to at least 0.6.0 and install the versioned templates. Work from a clean project Git checkout and review the old answers in its `.toha.json` before starting. A baseline asks the interview questions again. Use the same project remote, repository owner and fork choice where applicable.

Preview and run the baseline once for each project and repo folder. For example, where `my-project` is a project and `my-repo` is one of its repo folders:

```sh
toha apply project my-project --baseline --dry-run
toha apply project my-project --baseline
# Review and commit the project baseline before baselining its repo folders.
toha apply repo my-project/my-repo --baseline --dry-run
toha apply repo my-project/my-repo --baseline
```

The baseline merges from an empty base. If it reports conflicts in a file such as a customized `AGENTS.md`, save your edits before proceeding. Bring the conflicting file to the template's rendered contents, commit it, and rerun the baseline. Then restore and commit the local edits you want to keep, such as project instructions and repository listings. Review and commit the staged files and `.toha.json` after each baseline. Repo folder applications share their project's record. Older entries for `/usr/local/share/toha/project` or `/usr/local/share/toha/repo` can remain in that record. The template names now select the Git-backed entries.

For a scripted run, use `--answers FILE` with the formal name from `toha templates list --system` and the interview answers from the [project](../toha/project/template.yml) or [repo](../toha/repo/template.yml) template.

## Preview updates

```sh
toha apply project my-project --update --dry-run
toha apply repo my-project/my-repo --update --dry-run
```

The preview compares the recorded template revision with the installed revision and shows the changes Toha would merge into your committed files. Toha preserves local whole-file edits when it can merge them. `Already current.` means the update has no changes to apply. Review the preview before running the update without `--dry-run`. See the [Toha update guide](https://wyrd.foo/docs/toha/updating-projects).

## Publish template revisions

Bump the affected template's `version` in the same commit whenever you change any file under `toha/project/` or `toha/repo/`, including scripts and rendered files. Use a full semantic version and reserve each version for one set of template contents. The playbook installs from its committed Git revision and retains installed revisions under `/usr/local/share/toha/template-revisions` so Toha can recreate the merge base on later runs.
