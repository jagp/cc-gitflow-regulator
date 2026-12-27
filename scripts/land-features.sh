#!/usr/bin/env bash
# cc-gitflow-regulator land-features — many finished branches in, one tested
# branch out. Wired to /land-features (commands/land-features.md).
#
# Usage: land-features.sh plan|land [branch...] [--base <branch>] [--into <name>]
#   plan   read-only: which branches would land, onto what, checked by which tests
#   land   build the landing branch
#   branch...   default: every local feature branch with commits its base lacks
#   --base      default: the integration branch (develop); only branches recorded
#               as coming from it are picked up by default
#   --into      the new branch's name, default landing/<date>-<time>
#
# The process, step by step:
#   1. Fetch, and start from the base (origin's copy when that is strictly newer).
#   2. Work in a temporary worktree of our own. The main checkout and the
#      branches' own worktrees are never touched, dirty or not.
#   3. Run the tests on the base alone. If they already fail there, stop: they
#      could not tell a good branch from a bad one.
#   4. Merge every branch, --no-ff, one after the other. One that conflicts is
#      held back, and the rest carry on.
#   5. Run the tests on the result. If they fail, some merge git called clean
#      broke behaviour: halve the list of merges until the first branch that
#      turns the tests red is found, hold it back, and go back to step 4.
#   6. Remove the worktree, keep the landing branch, report every branch.
# So the tests passed on exactly the commit handed back. Nothing is pushed, and
# no branch or worktree of the user's is changed: /finish-feature <landing
# branch> puts it on the base when they are happy with it.
#
# Exit codes: 0 every branch landed   2 refused, nothing created   3 some held back
set -u
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
usage="usage: land-features.sh plan|land [branch...] [--base <branch>] [--into <name>]"
mode="${1:-}"; shift 2>/dev/null || true
case "$mode" in plan|land) ;; *) echo "$usage" >&2; exit 2 ;; esac
PREFIX="${CC_GITFLOW_REGULATOR_PREFIX:-feature/}"
base=""; into="landing/$(date +%Y%m%d-%H%M%S)"; named=()
while [ $# -gt 0 ]; do
  case "$1" in
    --base|--into) [ -n "${2:-}" ] || fail "$1 needs a value"
      if [ "$1" = --base ]; then base="$2"; else into="$2"; fi; shift ;;
    --*) fail "unknown flag $1" ;;
    *) named+=("$1") ;;
  esac
  shift
done

[ "$mode" = land ] && steady_git

# --- 1. the base and the branches ---------------------------------------------
[ -n "$base" ] || base="$(integration_branch)"
[ -n "$base" ] || fail "no local base branch (develop/dev) — pass --base <branch>"
has_ref "refs/heads/$base" || fail "$base is not a local branch"
git check-ref-format --branch "$into" >/dev/null 2>&1 || fail "'$into' is not a valid branch name"
has_ref "refs/heads/$into" && fail "$into already exists — pass another name with --into"
if [ "$mode" = land ] && G remote get-url origin >/dev/null 2>&1; then
  G fetch -q origin 2>/dev/null || echo "warn: fetch from origin failed (offline?) — using the refs already here"
fi
start="refs/heads/$base"
if has_ref "refs/remotes/origin/$base" && G merge-base --is-ancestor "$start" "refs/remotes/origin/$base"; then
  start="refs/remotes/origin/$base"
fi
start="$(G rev-parse "$start")"

# resolve <name>: the full ref for a branch named with or without the prefix.
resolve() {
  local name place
  for place in refs/heads refs/remotes/origin; do
    for name in "$1" "$PREFIX$1" "feature/$1"; do
      if has_ref "$place/$name"; then echo "$place/$name"; return 0; fi
    done
  done
  return 1
}
branches=()   # full refs, in landing order
if [ "${#named[@]}" -gt 0 ]; then
  for name in "${named[@]}"; do
    ref="$(resolve "$name")" || fail "no branch named $name"
    case " ${branches[*]:-} " in *" $ref "*) ;; *) branches+=("$ref") ;; esac
  done
else
  while IFS= read -r ref; do
    [ -n "$ref" ] || continue
    recorded="$(G config --get "gitflow.branch.${ref#refs/heads/}.base" 2>/dev/null || true)"
    [ "${recorded:-$base}" = "$base" ] || continue
    [ "$(G rev-list --count "$start..$ref")" != 0 ] && branches+=("$ref")
  done <<< "$(G for-each-ref --format='%(refname)' "refs/heads/${PREFIX%/}" refs/heads/feature)"
fi
[ "${#branches[@]}" -gt 0 ] || fail "no feature branch has commits that $base lacks"
short() { local name="${1#refs/heads/}"; echo "${name#refs/remotes/}"; }

# A branch whose checkout still has uncommitted files is not finished: landing
# it would silently leave that work out. Untracked files count, except .claude/.
held=(); ready=()
for ref in "${branches[@]}"; do
  folder="$(checked_out_at "$(short "$ref")")"
  if [ -n "$folder" ] && [ -n "$(git -C "$folder" status --porcelain -- . ':(exclude).claude' 2>/dev/null)" ]; then
    held+=("$(short "$ref") — uncommitted files in $folder; commit them and land again")
  else ready+=("$ref"); fi
done

# =============================== plan =========================================
if [ "$mode" = plan ]; then
  echo "plan: base     $base at $(G rev-parse --short "$start")"
  echo "plan: into     a new branch, $into"
  echo "plan: branches ${#ready[@]}"
  for ref in ${ready[@]+"${ready[@]}"}; do echo "plan:   $(short "$ref") ($(G rev-list --count "$start..$ref") commit(s))"; done
  for line in ${held[@]+"${held[@]}"}; do echo "plan: held     $line"; done
  detect_tests "$here" | sed 's/^/plan: /'
  exit 0
fi

# =============================== land =========================================
# --- 2. our own worktree --------------------------------------------------------
ensure_worktrees_excluded
landing="$root/.claude/worktrees/$(echo "$into" | tr '/' '-')"
[ ! -e "$landing" ] || fail "$landing already exists"
log="$(mktemp)"; finished=0
cleanup() {
  cd "$root" 2>/dev/null || cd /
  G worktree remove --force "$landing" >/dev/null 2>&1 || { rm -rf "$landing"; G worktree prune; }
  [ "$finished" = 1 ] || G branch -q -D "$into" >/dev/null 2>&1
  rm -f "$log"
}
trap cleanup EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
G worktree add -q --no-track -b "$into" "$landing" "$start" >"$log" 2>&1 \
  || { finished=1; sed 's/^/git: /' "$log" >&2; fail "could not create a worktree for $into"; }
here="$landing"   # from here on, W is git in the landing worktree

# tests_pass <commit>: run the project's tests on exactly that commit.
test_runs=0
tests_pass() {
  W reset -q --hard "$1" && W clean -fdq || fail "could not check out $1 in $landing"
  test_runs=$((test_runs + 1))
  run_tests "$landing" >"$log" 2>&1
}
show_log() { tail -n 15 "$log" | sed 's/^/test:   /'; }

# --- 3. the base alone ------------------------------------------------------------
if ! tests_pass "$start"; then
  show_log >&2
  fail "the tests fail on $base before anything is merged, in a fresh checkout — fix $base, or if they need setup there (an install step), include it: git config gitflow.testCommand \"<setup> && <tests>\""
fi

# --- 4 + 5. merge all, test, hold back what breaks, repeat ----------------------------
broken=" "   # refs held back for failing tests
known_good=0   # this many merges from the start are known to pass
while :; do
  W reset -q --hard "$start" && W clean -fdq
  merged=(); commits=(); unmerged=()
  for ref in ${ready[@]+"${ready[@]}"}; do
    case "$broken" in *" $ref "*) continue ;; esac
    if W merge --no-ff --no-edit -m "Merge branch '$(short "$ref")' into $into" "$ref" >"$log" 2>&1; then
      merged+=("$ref"); commits+=("$(W rev-parse HEAD)")
    else
      files="$(W diff --name-only --diff-filter=U | tr '\n' ' ')"
      if [ -n "$files" ]; then unmerged+=("$(short "$ref") — conflicts in: ${files% }")
      else unmerged+=("$(short "$ref") — git could not merge it: $(tail -n 1 "$log")"); fi
      W merge --abort 2>/dev/null; W reset -q --hard
    fi
  done
  count="${#merged[@]}"
  [ "$count" -gt "$known_good" ] || break       # nothing untested is left
  tests_pass "${commits[$((count - 1))]}" && break
  low="$known_good"; high="$count"              # low merges pass, high merges fail
  while [ $((high - low)) -gt 1 ]; do
    middle=$(((low + high) / 2))
    if tests_pass "${commits[$((middle - 1))]}"; then low="$middle"; else high="$middle"; fi
  done
  culprit="${merged[$((high - 1))]}"
  tests_pass "${commits[$((high - 1))]}"        # its own failure output, for the report
  echo "broke: $(short "$culprit") merges cleanly, but the tests fail once it joins the branches before it:"
  show_log
  held+=("$(short "$culprit") — tests fail once it is merged")
  broken="$broken$culprit "
  known_good="$low"
done
held+=(${unmerged[@]+"${unmerged[@]}"})

# --- 6. report -------------------------------------------------------------------------
if [ "$count" = 0 ]; then
  for line in "${held[@]}"; do echo "held: $line"; done
  echo "done: 0 of ${#branches[@]} landed — no branch created"
  exit 3
fi
W reset -q --hard "${commits[$((count - 1))]}"
G config "gitflow.branch.$into.base" "$base"    # where /finish-feature takes it
finished=1
for ref in "${merged[@]}"; do echo "landed: $(short "$ref")"; done
for line in ${held[@]+"${held[@]}"}; do echo "held: $line"; done
if grep -q "no tests ran" "$log"; then echo "warn: no test suite found — merged only, nothing was checked"
else echo "tests: passed on $into ($test_runs test run(s))"; fi
echo "done: $count of ${#branches[@]} landed on $into at $(W rev-parse --short HEAD), from $base — nothing pushed"
echo "next: review $into, then /finish-feature $into merges it into $base"
[ "${#held[@]}" = 0 ] || exit 3
exit 0
