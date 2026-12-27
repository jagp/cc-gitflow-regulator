#!/usr/bin/env bash
# Behaviour tests for many /finish-feature runs at the same moment (the finish
# lock, common.sh lock_main_checkout). Run from anywhere: bash tests/parallel-finish.sh [branches]
source "$(dirname "$0")/lib.sh"
N="${1:-24}"
landed() { local i n=0; for i in $(seq "$N"); do git cat-file -e "$1:f$i.txt" 2>/dev/null && n=$((n + 1)); done; echo "$n"; }

# --- N branches, each adding its own file, all finished at once -------------------
fresh; for i in $(seq "$N"); do wt "f$i" 2>/dev/null; done
for i in $(seq "$N"); do fin finish "feature/f$i" > "$SCRATCH/out.$i" 2>&1 & done; wait
echo "info: $(landed develop) of $N on develop, $(landed origin/develop) of $N on origin/develop," \
  "$(grep -l '^conflict:' "$SCRATCH"/out.* | wc -l | tr -d ' ') reported as conflicts," \
  "$(git status --porcelain -uno | wc -l | tr -d ' ') uncommitted change(s) in the main checkout"
if [ "$(landed develop)" != "$N" ]; then   # say what went wrong, briefly: a CI log keeps few lines
  echo "FAIL  messages: $(grep -hE '^(error|git|warn|conflict):' "$SCRATCH"/out.* | sort | uniq -c | sort -n | cut -c1-160 | tr '\n' ';')"
  echo "FAIL  dirty: $(git status --porcelain -uno | tr '\n' ';')  HEAD: $(git log --oneline -1)"
  echo "FAIL  reflog: $(git reflog -4 --format='%h %gs' | tr '\n' ';')"
fi
check "all $N land on develop" '[ "$(landed develop)" = "$N" ]'
check "all $N reach origin" '[ "$(landed origin/develop)" = "$N" ]'
check "every run exits 0" '[ "$(grep -lx exit=0 "$SCRATCH"/out.* | wc -l)" -eq "$N" ]'
check "main checkout is clean" '[ -z "$(git status --porcelain -uno)" ]'
check "no branch, worktree or lock left behind" \
  '[ -z "$(git for-each-ref refs/heads/feature/)" ] && [ "$(git worktree list | wc -l)" -eq 1 ] && [ ! -e .git/cc-gitflow-finish.lock ]'

# --- the lock itself ----------------------------------------------------------------
fresh; wt a 2>/dev/null; mkdir .git/cc-gitflow-finish.lock; sh -c 'echo $$' > .git/cc-gitflow-finish.lock/pid
out="$(fin finish feature/a 2>&1)"
check "a lock left by a dead process is taken over" 'echo "$out" | grep -q exit=0 && [ ! -e .git/cc-gitflow-finish.lock ]'
wt b 2>/dev/null; mkdir .git/cc-gitflow-finish.lock; echo $$ > .git/cc-gitflow-finish.lock/pid
out="$(CC_GITFLOW_REGULATOR_LOCK_WAIT=1 fin finish feature/b 2>&1)"
check "a live lock: waits, then refuses, touches nothing and leaves the lock" \
  'echo "$out" | grep -q exit=2 && echo "$out" | grep -q "another finish" && [ -d .git/cc-gitflow-finish.lock ] && [ -d .claude/worktrees/b ]'
rm -r .git/cc-gitflow-finish.lock

# --- something else holds the base's ref for a moment (git packing refs, on a slow disk) --
fresh; wt r 2>/dev/null; : > .git/refs/heads/develop.lock; (sleep 1; rm -f .git/refs/heads/develop.lock) &
out="$(fin finish feature/r 2>&1)"; wait
check "a briefly locked ref is waited for" 'echo "$out" | grep -q exit=0 && git cat-file -e develop:r.txt'

# --- a merge that fails without a conflict is not called one ------------------------
fresh; wt c 2>/dev/null; echo mine > c.txt   # untracked here, added by the branch
out="$(fin finish feature/c 2>&1)"
check "a non-conflict failure says why and pushes no branch" \
  'echo "$out" | grep -q exit=2 && echo "$out" | grep -q "would be overwritten" && ! echo "$out" | grep -q "^conflict:" \
   && ! git ls-remote --exit-code origin feature/c >/dev/null'

echo "$failures failure(s)"
[ "$failures" = 0 ]
