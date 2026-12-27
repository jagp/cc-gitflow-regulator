#!/usr/bin/env bash
# Behaviour tests for scripts/land-features.sh. Run from anywhere:
#   bash tests/land-features.sh [branches]
source "$(dirname "$0")/lib.sh"
N="${1:-24}"; W=.claude/worktrees
land() { bash "$REPO/scripts/land-features.sh" land --into landing/t "$@" 2>&1; echo "exit=$?"; }
all_on() { local i; for i in $(seq "$N"); do on "$1" "part$i.sh" && on "$1" "checks/f$i.sh" || return 1; done; }
on() { git cat-file -e "$1:$2" 2>/dev/null; }

# project: fresh, plus a small project on develop whose suite checks every feature.
#   greet.sh          defines greet
#   tests/greet.sh    runs every checks/*.sh, the way each feature brings its own test
project() {
  fresh; git switch -q develop; mkdir tests checks
  echo 'greet() { echo "hello $1"; }' > greet.sh
  printf 'for c in checks/*.sh; do [ -e "$c" ] || continue; bash "$c" || { echo "failed: $c"; exit 1; }; done\n' > tests/greet.sh
  echo '. ./greet.sh; [ "$(greet x)" = "hello x" ]' > checks/base.sh
  git add . && git commit -q -m project && git push -q origin develop 2>/dev/null
}
# feature <name> <file> <content> <check>: a worktree branch changing one file, with its test
feature() {
  wt "$1" 2>/dev/null; printf '%s\n' "$3" > "$W/$1/$2"; printf '%s\n' "$4" > "$W/$1/checks/$1.sh"
  git -C "$W/$1" add . && git -C "$W/$1" commit -q -m "feature $1"
}
snapshot() { git for-each-ref refs/heads/feature refs/heads/develop; git worktree list; git status --porcelain; }

# --- many branches, a dirty main checkout ------------------------------------------------
project; for i in $(seq "$N"); do feature "f$i" "part$i.sh" "echo $i" "[ \"\$(bash part$i.sh)\" = $i ]"; done
echo "# mid-edit" >> greet.sh; before="$(snapshot)"; out="$(land)"
echo "$out" | grep -E '^(tests|done):' | sed 's/^/info: /'
check "all $N land, exit 0" 'echo "$out" | grep -q "^done: $N of $N landed" && echo "$out" | grep -q exit=0'
check "every feature's code and test is on the landing branch" \
  'all_on landing/t'
check "main checkout, branches and worktrees are as they were" '[ "$(snapshot)" = "$before" ]'
check "nothing is pushed" '[ -z "$(git ls-remote origin "refs/heads/landing/*" "refs/heads/feature/*")" ]'
git checkout -q greet.sh; fin finish landing/t >/dev/null 2>&1
check "/finish-feature puts the landing branch on the base" 'on origin/develop "part$N.sh" && ! git show-ref -q refs/heads/landing/t'

# --- a clean merge that breaks behaviour -----------------------------------------------------
# b renames greet; d calls it by the old name. Different files, so git sees no conflict.
project
feature a a.sh 'echo a' true
feature b greet.sh 'salute() { echo "hello $1"; }' true; echo '. ./greet.sh; [ "$(salute x)" = "hello x" ]' > $W/b/checks/base.sh
git -C $W/b commit -qam "rename greet"
feature c c.sh 'echo c' true
feature d d.sh '. ./greet.sh; greet d' '[ "$(bash d.sh)" = "hello d" ]'
feature e e.sh 'echo e' true
out="$(land)"
check "the branch that breaks the tests is held, the rest land" \
  'echo "$out" | grep -q "^held: feature/d — tests fail" && echo "$out" | grep -q "^done: 4 of 5" && echo "$out" | grep -q exit=3'
check "it says which test failed" 'echo "$out" | grep -q "failed: checks/d.sh"'
check "the landing branch really passes, without the held one" \
  'git worktree add -q ../check landing/t && (cd ../check && bash tests/greet.sh >/dev/null 2>&1) && ! on landing/t d.sh && on landing/t e.sh'

# --- two breaking branches ---------------------------------------------------------------------
project; for i in 1 2 3 4 5 6; do feature "g$i" "g$i.sh" "echo $i" "$([ $i = 2 ] || [ $i = 5 ] && echo false || echo true)"; done
out="$(land)"
check "several breaking branches are all found" \
  'echo "$out" | grep -q "^done: 4 of 6" && echo "$out" | grep -q "^held: feature/g2 " && echo "$out" | grep -q "^held: feature/g5 "'

# --- conflicts, unfinished work, picking branches ---------------------------------------------------
project; feature a same.sh 'echo a' true; feature b same.sh 'echo b' true; feature c c.sh 'echo c' true
out="$(land)"
check "a conflict is held with its files, the rest land" \
  'echo "$out" | grep -q "^held: feature/b — conflicts in: same.sh" && echo "$out" | grep -q "^done: 2 of 3"'
git branch -q -D landing/t; echo half > $W/c/half.txt; out="$(land)"
check "a branch with uncommitted files is held" 'echo "$out" | grep -q "^held: feature/c — uncommitted files" && [ -e $W/c/half.txt ]'
git branch -q -D landing/t; out="$(land b)"
check "named branches: only those" 'echo "$out" | grep -q "^done: 1 of 1" && [ "$(git show landing/t:same.sh)" = "echo b" ]'
out="$(land)"; check "an existing --into name refuses" 'echo "$out" | grep -q "already exists" && echo "$out" | grep -q exit=2'

# --- refusals leave nothing behind ---------------------------------------------------------------------
clean() { ! git show-ref -q refs/heads/landing/t && [ ! -e $W/landing-t ] && [ "$(git worktree list | wc -l)" -eq "$1" ]; }
project; echo false > checks/base.sh; git commit -qam "red base"; feature a a.sh 'echo a' true; out="$(land)"
check "failing tests on the base refuse" 'echo "$out" | grep -q "fail on develop before" && echo "$out" | grep -q exit=2 && clean 2'
project; feature a a.sh 'echo a' false; out="$(land)"
check "nothing landed: no branch" 'echo "$out" | grep -q "^done: 0 of 1" && echo "$out" | grep -q exit=3 && clean 2'
project; before="$(snapshot)"; feature a a.sh 'echo a' true
out="$(bash "$REPO/scripts/land-features.sh" plan 2>&1)"
check "plan lists branches and tests, changes nothing" 'echo "$out" | grep -q "plan:   feature/a (2 commit" && echo "$out" | grep -q "plan: test: " && clean 2'
slow="sleep 30.$$"   # a number no other process uses, so the pkill below finds only ours
git config gitflow.testCommand "$slow"
bash "$REPO/scripts/land-features.sh" land --into landing/t >/dev/null 2>&1 & pid=$!
for _ in $(seq 50); do [ -e $W/landing-t ] && break; sleep 0.1; done
kill -TERM "$pid"; pkill -xf "$slow"; wait "$pid"
check "stopped half-way: branch and worktree are cleaned up" 'clean 2'

echo "$failures failure(s)"
[ "$failures" = 0 ]
