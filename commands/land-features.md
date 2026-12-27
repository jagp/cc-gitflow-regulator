---
description: "Land many finished feature branches at once: merge them all onto one new branch, run the tests, hold back the ones that conflict or break it. Pushes nothing."
argument-hint: "[branch...] [--base <branch>] [--into <name>]"
allowed-tools: ["Bash(bash:*)", "Bash(git:*)"]
---

# /land-features

All logic is deterministic and lives in `scripts/land-features.sh`. Do not
improvise git commands, and do not resolve conflicts or edit held branches
unless the user asks for that afterwards.

## 1. Plan (read-only)

```
bash "${CLAUDE_PLUGIN_ROOT}/scripts/land-features.sh" plan $ARGUMENTS
```

Show the output verbatim. On exit 2, report the reason and stop.

## 2. Land

```
bash "${CLAUDE_PLUGIN_ROOT}/scripts/land-features.sh" land $ARGUMENTS
```

It runs the project's tests at least twice, and more often when a branch breaks
them, so give it a long timeout or run it in the background.

## 3. Report

Relay the `landed:`, `held:`, `tests:` and `done:` lines. Exit codes:

- `0`: every branch landed on the new branch, and the tests passed on it
- `3`: some branches were held back. The landing branch has the others and
  passes. Name each held branch with its reason; they are untouched
- `2`: refused, nothing created. Report the reason verbatim, fix nothing

A `warn: no test suite found` line means nothing was checked: say so plainly.

Finish with the `next:` line. Do not run `/finish-feature` on the landing branch
yourself: it pushes the base, so that is the user's step.
