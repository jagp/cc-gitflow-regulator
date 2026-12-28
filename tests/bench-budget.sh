#!/usr/bin/env bash
# The money rules of bench/cooperbench/run.py: no Docker, no network, no key.
source "$(dirname "$0")/lib.sh"
command -v python3 >/dev/null 2>&1 || { echo "SKIP  python3 not found"; exit 0; }
bench="$REPO/bench/cooperbench"; export PYTHONDONTWRITEBYTECODE=1
py() { (cd "$bench" && python3 -c "import run
start = lambda name, limit: {'event': 'start', 'run': name, 'limit': limit}
cost = lambda name, dollars: {'event': 'cost', 'run': name, 'cost': dollars}
print($1)"); }

check "a finished run counts what it cost" '[ "$(py "run.spent([start(1, 10), cost(1, 3.5), start(2, 10), cost(2, 0)])")" = 3.5 ]'
check "a run that never reported counts as its whole limit" \
  '[ "$(py "run.spent([start(1, 10), start(2, 8), cost(2, None)])")" = 18 ]'
check "a task gets at most the per-task limit" '[ "$(py "run.next_limit([], 100, 10)")" = 10 ]'
check "near the end it gets what is left, minus the reserve" \
  '[ "$(py "run.next_limit([start(1, 10), cost(1, 93)], 100, 10)")" = 5.0 ]'
check "with too little left, no task starts" '[ "$(py "run.next_limit([start(1, 10), cost(1, 97.5)], 100, 10)")" = None ]'
out="$(python3 "$bench/run.py" --arm git --tasks typst_task/task6554 2>&1)"
check "held-out tasks are refused" 'echo "$out" | grep -q "held out for the final check"'

echo "$failures failure(s)"
[ "$failures" = 0 ]
