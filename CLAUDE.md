# cc-gitflow-regulator

## Layout

- `scripts/cc-gitflow-regulator.sh` — all logic. Subcommands `rename` / `notify` / `end`
- `scripts/finish-feature.sh` - wrap-up: merge into the recorded base, push it, remove worktree + local branch, offer the origin delete. Modes `plan` / `finish` / `delete-remote`
- `scripts/land-features.sh` - many feature branches onto one new tested `landing/*` branch, built in a temporary worktree; holds back branches that conflict or break the tests. Modes `plan` / `land`
- `scripts/start-feature.sh` - start-up counterpart: syncs base, creates `feature/<name>`, records its base, detects the test suite. Modes `plan` / `start`
- `scripts/start-release.sh` / `scripts/finish-release.sh` - releases and hotfixes (type as first argument). Modes `plan` / `start`; `plan` / `finish` / `sync-main` / `publish`
- `scripts/common.sh` (roots, switches, branch lookups, test detection) and `scripts/release-lib.sh` (versions, manifests, changelog) - sourced libraries; `scripts/run-tests.sh` runs the detected tests
- `scripts/prune-merged.sh` - session-start cleanup: delete local branches whose work origin's long-lived branches hold. Modes `plan` / `run` / `session` (the hook)
- `tests/*.sh` — behaviour tests for the command scripts (`tests/lib.sh` builds a throwaway origin + clone); run them after any script change
- `bench/cooperbench/` — not part of the plugin: `run.py` scores branch merging on CooperBench tasks (`--arm git` free, `--arm claude` spends API credit). Four repositories are held out (`HELD_OUT`); do not run or read their tasks before the final check
- `hooks/hooks.json` — wires subcommands to `PostToolUse[EnterWorktree]`, `Stop` (async), `SessionEnd`, and `prune-merged.sh session` to `SessionStart` (startup, resume).

## Considerations

- Gitflow: feature branches off `develop` (configurable)
- Hooks only target `.claude/worktrees/`, except the session-start prune, which deletes local branches whose tip an origin long-lived branch contains and sits on no long-lived first-parent line (never one checked out anywhere, never a worktree); the user-invoked commands (`/start-*`, `/finish-*` for features, releases, hotfixes) act on the user's own checkout
- `finish-feature.sh finish` holds a lock (`common.sh` `lock_main_checkout`) from its first lookup to exit, so parallel finishes take turns in the main checkout. `land-features.sh` needs none: it never touches that checkout, and never pushes
- Hooks never push. Every merge stage has a mode, `pr` | `push` | `local` (`common.sh` `merge_mode`): feature → base `CC_GITFLOW_REGULATOR_FEATURE_MERGE` / `gitflow.feature.merge` (default `push`), release/hotfix → main `CC_GITFLOW_REGULATOR_RELEASE_MERGE` / `gitflow.release.merge` (default `pr`, the highest-stakes merge), merge back `CC_GITFLOW_REGULATOR_BACK_MERGE` / `gitflow.release.backMerge` (default `push`, PR from main). A `pr` stage refuses rather than falling back to a local merge; `/finish-feature` also pushes the feature branch for a PR on conflict; never a force push
- Off by default: `gitflow.release.prOpenedCommand`, the user's own command, run by finish once the PR into main is open or updated (`common.sh` `after_release_pr`); a failure warns, never stops the release
- Default-on: deleting a local branch once a long-lived branch holds it, deleting the local release/hotfix branch once its PR into main is open (origin holds it; the next finish restores it), stopping a `done`/`failed` background job that holds its worktree, the changelog entry, the GitHub Release page
- Gated on the user's explicit yes: deleting a branch on origin, discarding worktree leftovers, stopping a `blocked` job, pushing a release tag (and publishing)


