# cc-gitflow-regulator common — shared by the start/finish scripts. Sourced,
# never run on its own. Sourcing it from inside a git repo sets:
#   root            the main clone (shared refs live there, even in a worktree)
#   here            the checkout the caller is standing in
#   PLUGIN_SCRIPTS  this scripts/ folder, so printed commands can point back here
#
# Functions, roughly in the order a start/finish script needs them:
#   fail <message>             print "error: <message>" and exit 2 (refused)
#   G <git args...>            git, run against the main clone (refs, config)
#   W <git args...>            git, run in the current checkout (files, commits)
#   checked_out_at <branch>    the checkout folder that has <branch>, if any
#   same_folder <a> <b>        do two paths (C:/x vs /c/x) name one folder?
#   has_ref <full ref>         does refs/heads/x, refs/tags/x, ... exist?
#   fast_forward_to_origin <b> move <b> up to origin/<b> when strictly behind
#   open_branches <type>       the open release/* (or hotfix/*) branches, local or on origin
#   restore_from_origin <b>    recreate the local <b> at origin's tip
#   switch_on <ENV> <git.key>  on/off settings: env var first, then git config,
#                              then on. 0/false/off/no (any case) mean off.
#   merge_mode <ENV> <key> <default>  pr | push | local for one merge stage
#   require_pr_tools <setting> refuse unless origin and a logged-in gh exist
#   refuse_squashed_pr <base> <head>  refuse a PR GitHub squashed/rebased
#   open_pr <base> <head> <title> <body>  open (or reuse) a PR, print its URL
#   production_branch          gitflow.branch.master if set, else main, else master
#   integration_branch         CC_GITFLOW_REGULATOR_BASE if set, else gitflow.branch.develop, else develop, else dev
#   long_lived_branches        every name a branch's work may rest in for good
#   steady_git                 make this script's git calls sit out ref locks
#   create_new <file> <text>   create a file only if absent; one winner in a race
#   lock_main_checkout         wait for our turn to change the main checkout
#   ensure_worktrees_excluded  keep .claude/worktrees/ out of the index
#   require_clean_tree <dir>   refuse when tracked files have uncommitted changes
#   shell_test_suites <dir>    the *.sh test scripts in tests/ or test/
#   detect_tests <dir>         one "test: <command>   (from <signal>)" line per runner
#   run_tests <dir>            run them; 0 = passed or none found, 1 = failed

fail() { echo "error: $*" >&2; exit 2; }

PLUGIN_SCRIPTS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
common_dir="$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" \
  || fail "not inside a git repository"
root="${common_dir%/.git}"
here="$(git rev-parse --show-toplevel)"
# MSYS_NO_PATHCONV: Git Bash on Windows rewrites arguments that look like
# paths, so "release/1.0.0:dir/file.json" would reach git as a Windows path
# list. Off for git calls only; no-op everywhere else.
G() { MSYS_NO_PATHCONV=1 git -C "$root" "$@"; }
# W: git in the checkout the user is standing in (a worktree, possibly).
# Anything that touches files — add, commit, merge, switch — goes through W,
# so it lands in that checkout and never in the main clone's.
W() { MSYS_NO_PATHCONV=1 git -C "$here" "$@"; }
has_ref() { G show-ref --verify -q "$1"; }

# checked_out_at <branch>: the folder of the checkout (main clone or any
# worktree) that has <branch> checked out; empty when none does.
checked_out_at() {
  G worktree list --porcelain | awk -v wanted="branch refs/heads/$1" '
    /^worktree / { folder = substr($0, 10) }
    $0 == wanted { print folder; exit }'
}

# same_folder <a> <b>: do two paths name the same folder? (git may print
# C:/x where the shell says /c/x, so compare them resolved.)
same_folder() { [ "$(cd "$1" 2>/dev/null && pwd -P)" = "$(cd "$2" 2>/dev/null && pwd -P)" ]; }

# fast_forward_to_origin <branch>: move <branch> up to origin/<branch>, but
# only when it is strictly behind (no commits of its own). The caller fetches.
# How it moves depends on where <branch> is checked out:
#   nowhere        -> update-ref moves just the ref
#   in this folder -> merge --ff-only moves the ref and the files
#   elsewhere      -> left alone: that checkout's files would go stale and its
#                     next commit would quietly undo the new commits
# Returns 0 moved, 1 nothing to do (up to date, ahead, diverged, or no
# origin copy), 2 checked out elsewhere, 3 the move itself failed.
fast_forward_to_origin() {
  local branch="$1" folder
  has_ref "refs/remotes/origin/$branch" || return 1
  [ "$(G rev-list --count "$branch..origin/$branch")" != 0 ] || return 1   # not behind
  [ "$(G rev-list --count "origin/$branch..$branch")" = 0 ] || return 1    # has its own commits
  folder="$(checked_out_at "$branch")"
  if [ -z "$folder" ]; then G update-ref "refs/heads/$branch" "refs/remotes/origin/$branch" || return 3
  elif same_folder "$folder" "$here"; then W merge -q --ff-only "origin/$branch" || return 3
  else return 2; fi
}

# open_branches <type>: the <type>/* branches still open (type: release or
# hotfix), one name per line, nothing when none.
#   1. local branches, when there are any
#   2. otherwise origin's, asked LIVE (ls-remote), so:
#      - a release whose local copy finish deleted once its PR opened still
#        counts (finish-release.sh, "into production by PR")
#      - a teammate's pushed branch counts before it is fetched
#      - a branch deleted on origin since the last fetch does NOT count, so it
#        is never brought back from a stale origin/* ref
open_branches() {
  local found
  found="$(G for-each-ref --format='%(refname:short)' "refs/heads/$1/")"
  if [ -z "$found" ] && G remote get-url origin >/dev/null 2>&1; then
    found="$(G ls-remote --heads origin "refs/heads/$1/*" 2>/dev/null | sed 's|.*refs/heads/||')"
  fi
  [ -z "$found" ] || printf '%s\n' "$found"
}

# restore_from_origin <branch>: recreate a deleted local <branch> at origin's
# tip. Fetches the one branch first (its origin/* ref may be missing or old),
# then points the new local branch at it.
restore_from_origin() {
  G fetch -q origin "+refs/heads/$1:refs/remotes/origin/$1" 2>/dev/null \
    && G branch -q "$1" "refs/remotes/origin/$1" \
    && echo "ok: restored $1 from origin"
}

# switch_value <ENV> <git.key>: a setting's raw value, lowercased. Where it
# comes from, in order:
#   1. the env var, when set (it is the "everywhere" switch)
#   2. else the git config key (the "this repo only" switch)
#   3. else empty: the caller's default applies
switch_value() {
  local env_name="$1" config_key="$2" value
  value="${!env_name:-}"
  [ -n "$value" ] || value="$(G config --get "$config_key" 2>/dev/null || true)"
  printf '%s' "$value" | tr '[:upper:]' '[:lower:]'
}
# switch_on: is an on-by-default setting on? Only 0/false/off/no turn it off.
switch_on() {
  case "$(switch_value "$1" "$2")" in 0|false|off|no) return 1 ;; *) return 0 ;; esac
}

# merge_mode <ENV> <git.key> <default>: how one merge stage lands.
#   pr     push the branch, open a GitHub PR and stop; the merge happens there
#   push   merge here, then push the result to origin
#   local  merge here, push nothing
# Read like a switch (env var, then git config, then <default>). Any other
# value refuses: a typo must not quietly pick the wrong route. It runs in a
# $( ), so callers add `|| exit 2` to stop on that refusal.
merge_mode() {
  local value; value="$(switch_value "$1" "$2")"; value="${value:-$3}"
  case "$value" in pr|push|local) printf '%s' "$value" ;;
    *) fail "$1 / $2 is '$value' — expected pr, push or local" ;; esac
}

# require_pr_tools <setting>: the pr mode needs an origin remote and gh,
# installed and logged in. It refuses instead of falling back to a local
# merge: a stage set to pr must never land any other way.
require_pr_tools() {
  G remote get-url origin >/dev/null 2>&1 || fail "$1=pr needs an origin remote to open the PR on"
  (cd "$root" && gh auth status) >/dev/null 2>&1 || fail "$1=pr needs gh, installed and logged in (gh auth login)"
}

# refuse_squashed_pr <base> <head>: GitHub merged a PR from <head> into
# <base>, yet origin/<base> does not contain <head>. Then it was squashed or
# rebased: the commits were COPIED, so git can't tell <head> landed, and the
# next steps (cleanup, tagging) would act on a guess. A human sorts it out.
refuse_squashed_pr() {
  local url
  url="$(cd "$root" && gh pr list --head "$2" --base "$1" --state merged --json url --jq '.[0].url' 2>/dev/null)"
  [ -n "$url" ] || return 0
  G merge-base --is-ancestor "$2" "refs/remotes/origin/$1" 2>/dev/null && return 0
  fail "$url was merged, but $1 does not contain $2 — it was squashed or rebased, not merged with a merge commit; merge $2 into $1 with a merge commit by hand"
}

# open_pr <base> <head> <title> <body>: make sure a PR from <head> into
# <base> is open, and print its URL in an ok: line. An open one is reused
# (a re-run must not open a second); else gh creates it. The caller pushed
# <head> first. Returns 1 when gh could not create it.
open_pr() {
  local url
  url="$(cd "$root" && gh pr list --head "$2" --base "$1" --state open --json url --jq '.[0].url' 2>/dev/null)"
  if [ -n "$url" ]; then echo "ok: PR already open: $url"; return 0; fi
  url="$(cd "$root" && gh pr create --base "$1" --head "$2" --title "$3" --body "$4" 2>/dev/null)" || return 1
  echo "ok: opened PR $url"
}

# after_release_pr <branch>: run the user's own command now that the PR from
# <branch> into production is open (or was updated), so release automation can
# start at once instead of finding the PR on its next schedule:
#   CC_GITFLOW_REGULATOR_PR_OPENED_COMMAND, else gitflow.release.prOpenedCommand
# Unset (the default): nothing runs. The command gets the branch in
# GITFLOW_PR_BRANCH. The PR is open either way, so a failure only warns.
after_release_pr() {
  local command output code
  command="${CC_GITFLOW_REGULATOR_PR_OPENED_COMMAND:-$(G config --get gitflow.release.prOpenedCommand 2>/dev/null)}"
  [ -n "$command" ] || return 0
  output="$(cd "$root" && GITFLOW_PR_BRANCH="$1" bash -c "$command" 2>&1)"; code=$?
  if [ "$code" = 0 ]; then echo "ok: ran gitflow.release.prOpenedCommand"
  else echo "warn: gitflow.release.prOpenedCommand failed (exit $code): $(printf '%s' "$output" | tail -1)"; fi
}

# production_branch: where releases land and get tagged. git-flow's own
# setting (gitflow.branch.master) wins when it names a branch that exists.
production_branch() {
  local configured candidate
  configured="$(G config --get gitflow.branch.master 2>/dev/null || true)"
  for candidate in $configured main master; do
    if has_ref "refs/heads/$candidate"; then echo "$candidate"; return 0; fi
  done
}

# integration_branch: where features meet (develop). Same order as
# start-feature.sh and finish-feature.sh use.
integration_branch() {
  local candidate
  # Order: the override, then git-flow's own per-repo setting (a repo with no
  # develop can name main here), then the usual names. The same order is used
  # in finish-feature.sh (base fallback) and cc-gitflow-regulator.sh (detect_base).
  for candidate in ${CC_GITFLOW_REGULATOR_BASE:-} $(G config --get gitflow.branch.develop 2>/dev/null) develop dev; do
    if has_ref "refs/heads/$candidate"; then echo "$candidate"; return 0; fi
  done
}

# long_lived_branches: the names a feature's or release's work may rest in for
# good, so the branch that carried it can be deleted. Printed space-separated;
# names that don't exist are fine (callers check). The list:
#   1. the usual names: develop, dev, main, master
#   2. the CC_GITFLOW_REGULATOR_BASE override
#   3. git-flow's per-repo names (gitflow.branch.develop / gitflow.branch.master),
#      so a repo whose integration branch is "trunk" counts it too
# Used by finish-feature.sh (cleanup) and prune-merged.sh (session pruning).
long_lived_branches() {
  echo "develop dev main master ${CC_GITFLOW_REGULATOR_BASE:-}"     "$(G config --get gitflow.branch.develop 2>/dev/null)" "$(G config --get gitflow.branch.master 2>/dev/null)"
}

# steady_git: settings for every git call this script makes from here on.
#   - git starts maintenance (gc, pack-refs) by itself after merges and fetches,
#     and newer versions detach it: it then locks refs at a random later moment,
#     and the next merge fails. Keep it in the foreground, so it ends with the
#     command that started it.
#   - someone else's (an agent committing in its worktree) can still hold a ref:
#     wait up to 10s for it, instead of git's 0.1s (1s for packed refs).
# Passed by environment (git 2.31+), added after any the caller already set.
steady_git() {
  local setting n="${GIT_CONFIG_COUNT:-0}"
  for setting in maintenance.autoDetach=false gc.autoDetach=false \
                 core.filesRefLockTimeout=10000 core.packedRefsTimeout=10000; do
    export "GIT_CONFIG_KEY_$n=${setting%%=*}" "GIT_CONFIG_VALUE_$n=${setting#*=}"
    n=$((n + 1))
  done
  export GIT_CONFIG_COUNT="$n"
}

# create_new <file> <text>: create <file>, only if it is not there yet. Of many
# processes trying at once, exactly one succeeds. This is bash's own noclobber
# redirect, not mkdir: the Rust mkdir (uutils, Ubuntu 25.10 on) can report
# success to two at once. flock is missing on macOS and Git Bash.
create_new() { (set -C; echo "$2" > "$1") 2>/dev/null; }

# lock_main_checkout: one finish at a time. Finishing switches, merges and
# pushes in the ONE main checkout, so agents finishing at the same moment
# would trip over each other's half-done merge. Each takes this lock (a file
# holding its pid) and the rest wait, up to CC_GITFLOW_REGULATOR_LOCK_WAIT
# seconds (default 600). Released on exit.
#   - a lock whose holder died is taken over
#   - the takeover has its own guard file: without it, two waiters could both
#     see the dead pid, and the slower one would delete the faster one's NEW lock
lock_main_checkout() {
  local lock="$common_dir/cc-gitflow-finish.lock" began="$SECONDS" told=0 holder
  local limit="${CC_GITFLOW_REGULATOR_LOCK_WAIT:-600}"
  until create_new "$lock" "$$"; do
    holder="$(cat "$lock" 2>/dev/null)"
    if [ -n "$holder" ] && ! kill -0 "$holder" 2>/dev/null && create_new "$lock.takeover" "$$"; then
      [ "$(cat "$lock" 2>/dev/null)" = "$holder" ] && rm -f "$lock"
      rm -f "$lock.takeover"
      continue
    fi
    [ $((SECONDS - began)) -lt "$limit" ] \
      || fail "another finish (process ${holder:-unknown}) has held the main checkout for ${limit}s — run this again once it is done; if nothing is running, delete $lock and $lock.takeover"
    [ "$told" = 0 ] && echo "ok: another finish is using the main checkout — waiting for it"
    told=1; sleep 0.2
  done
  finish_lock="$lock"
  trap 'rm -f "$finish_lock"' EXIT
}

# ensure_worktrees_excluded: same rule as the rename hook's (cc-gitflow-regulator.sh).
ensure_worktrees_excluded() {
  mkdir -p "$common_dir/info"
  grep -qs '^\.claude/worktrees/$' "$common_dir/info/exclude" \
    || printf '.claude/worktrees/\n' >> "$common_dir/info/exclude"
}

# require_clean_tree: untracked files are allowed on purpose (a local .claude/
# folder rides along harmlessly); tracked changes would be lost or carried.
require_clean_tree() {
  [ -z "$(git -C "$1" status --porcelain --untracked-files=no)" ] \
    || fail "uncommitted changes in $1 — commit or stash them first"
}

# shell_test_suites: plain shell-script test suites, the kind this plugin uses.
#   1. every *.sh directly in tests/ or test/
#   2. minus helpers: a file another script there sources ("source x.sh" or
#      ". x.sh") is shared setup, not a test of its own
# Prints paths relative to <dir>, one per line, sorted.
shell_test_suites() {
  local dir="$1" folder script name
  for folder in tests test; do
    [ -d "$dir/$folder" ] || continue
    for script in "$dir/$folder"/*.sh; do
      [ -f "$script" ] || continue
      name="$(basename "$script")"
      # Sourced by a sibling? Then it is a helper — skip it.
      if grep -qE "^[[:space:]]*(source|\.)[[:space:]].*${name//./\\.}" \
           $(ls "$dir/$folder"/*.sh | grep -vF "/$name") /dev/null 2>/dev/null; then
        continue
      fi
      echo "$folder/$name"
    done
  done
}

# detect_tests: name every test runner found, most specific signal first.
#   1. git config gitflow.testCommand, if set, is the only answer
#   2. package.json scripts.test, pytest config, Cargo.toml, go.mod, a
#      Makefile test target, *.bats files, plain shell-script suites
#   3. nothing: say whether a tests/ folder exists, so a human can look
detect_tests() {
  local dir="$1" configured package runner folder found=0
  emit() { echo "test: $1   (from $2)"; found=1; }
  configured="$(G config --get gitflow.testCommand 2>/dev/null || true)"
  if [ -n "$configured" ]; then emit "$configured" "git config gitflow.testCommand"; return 0; fi
  package="$dir/package.json"
  if [ -f "$package" ] && grep -Eq '"test"[[:space:]]*:' "$package" && ! grep -q 'no test specified' "$package"; then
    runner=npm                                                   # `run test` works for all four runners
    [ -f "$dir/pnpm-lock.yaml" ] && runner=pnpm
    [ -f "$dir/yarn.lock" ] && runner=yarn
    { [ -f "$dir/bun.lockb" ] || [ -f "$dir/bun.lock" ]; } && runner=bun
    emit "$runner run test" "package.json scripts.test"
  fi
  if [ -f "$dir/pytest.ini" ] || [ -f "$dir/conftest.py" ] \
     || grep -qs '^\[tool\.pytest' "$dir/pyproject.toml" \
     || grep -qs '^\[tool:pytest\]' "$dir/setup.cfg" \
     || grep -qs '^\[pytest\]' "$dir/tox.ini"; then
    emit "pytest" "pytest config"
  fi
  [ -f "$dir/Cargo.toml" ] && emit "cargo test" "Cargo.toml"
  [ -f "$dir/go.mod" ] && emit "go test ./..." "go.mod"
  grep -qs '^test:' "$dir/Makefile" && emit "make test" "Makefile test target"
  for folder in tests test; do
    if ls "$dir/$folder"/*.bats >/dev/null 2>&1; then emit "bats $folder" "$folder/*.bats"; fi
  done
  [ -n "$(shell_test_suites "$dir")" ] \
    && emit "bash \"$PLUGIN_SCRIPTS/run-tests.sh\"" "tests/*.sh shell suites"
  if [ "$found" = "0" ]; then
    if [ -d "$dir/tests" ] || [ -d "$dir/test" ]; then
      echo "test: a tests/ or test/ folder exists but no recognized runner — inspect it manually"
    else
      # Point at the override so it's discoverable. Deliberately not in the
      # "   (from ...)" shape, which run_tests (below) would execute as a runner.
      echo "test: none found — set one with: git config gitflow.testCommand \"<command>\""
    fi
  fi
  return 0
}

# run_tests: run what detect_tests found, from <dir>.
#   - gitflow.testCommand set: run just that
#   - shell suites: run each with bash, ALL of them even after one fails, so
#     the report names every failing suite
#   - other runners: run each detected command
#   - nothing found: warn and pass (a repo without tests can still release)
# Prints "tests: passed" or "tests: FAILED (<what failed>)".
run_tests() {
  local dir="$1" configured failed="" line command suite suite_output ran=0
  configured="$(G config --get gitflow.testCommand 2>/dev/null || true)"
  if [ -n "$configured" ]; then
    ran=1; (cd "$dir" && eval "$configured") || failed="$configured"
  else
    while IFS= read -r line; do
      case "$line" in "test: "*"   (from "*) ;; *) continue ;; esac
      command="${line#test: }"; command="${command%%   (from *}"
      ran=1
      case "$command" in
        *run-tests.sh*)                                          # shell suites, one by one
          for suite in $(shell_test_suites "$dir"); do
            # Quiet on success; on failure, show the suite's last lines (its
            # FAIL lines and error), prefixed with its name, so a CI log says why.
            if ! suite_output="$(cd "$dir" && bash "$suite" 2>&1)"; then
              failed="${failed:+$failed, }$suite"
              printf '%s\n' "$suite_output" | tail -n 15 | sed "s|^|$suite: |"
            fi
          done ;;
        *) (cd "$dir" && eval "$command") || failed="${failed:+$failed, }$command" ;;
      esac
    done <<< "$(detect_tests "$dir")"
  fi
  if [ "$ran" = "0" ]; then echo "warn: no tests ran — no test suite found"; return 0; fi
  if [ -n "$failed" ]; then echo "tests: FAILED ($failed)"; return 1; fi
  echo "tests: passed"
}
