# CooperBench merge baseline

Measures how well something merges many finished feature branches into one. Each
[CooperBench](https://github.com/cooperbench/CooperBench) task has 2 to 12 features written for the same
starting commit. The runner turns them into finished branches, lets one arm merge them, then runs every
feature's own tests on the result. **The number that matters: the share of tasks where every feature passes.**

- `--arm git`: plain git, in number order, conflicts skipped. Free.
- `--arm claude`: one Claude agent per task, through the Claude Agent SDK. Costs API credit.

## Before you spend anything

You need Docker running, git, Python 3.9 or later, and about 40 GB of free disk (one task's image can take over
12 GB; each is deleted after its task). The benchmark's images are
built for Intel/AMD Linux; on an Apple Silicon Mac they run emulated, which is slower and not tested here.

Try the free arm on one task first. It checks your setup without a key:

```bash
python3 bench/cooperbench/run.py --arm git --tasks samuelcolvin_dirty_equals_task/task43
```

It should say `1 of 9 features pass`.

## Paying with promotional credits only

The API has no "promotional credits only" switch: once they run out, it goes on with purchased credits. So set
that up in the [Claude Console](https://platform.claude.com):

1. Open Billing. Check the amount and expiry date under Promotional credits, and that auto-reload is off.
2. Use an organization with no purchased credits. Then requests simply stop when the promotional ones are gone.
3. Create a workspace for this, set its spend limit to $100, and create an API key in it.

The credits cover the Agent SDK but not Claude Code, so this arm is Claude Code's prompt and tools run through the
SDK: a close stand-in for plain Claude Code, not the same product.

## Run it

Type the key at the prompt, so that it is not saved in your shell history:

```bash
read -rs ANTHROPIC_API_KEY && export ANTHROPIC_API_KEY
```

```bash
python3 bench/cooperbench/run.py --arm claude --budget 100
```

It asks for a yes, then works through 22 tasks one at a time. Stop it whenever you like: the same command carries on
where it stopped. `--summary` prints the results so far.

It keeps to the budget by the SDK's own price estimate, which can differ a little from the bill:

- one task may spend $10 at most (`--per-task`) and 45 minutes (`--minutes`)
- a run that never reports its cost counts as its whole limit
- the last $2 are never handed out, because a limit is only checked between an agent's turns

## Sharing the results

`results/results.jsonl` has the scores and costs, and nothing secret. Keep the folders beside it to yourself: a
transcript could contain your API key, if the agent happened to print its environment.

## What keeps the score honest

- The merge container has no tests, no reference merge and no upstream history, and no web tools. The Claude one can
  reach `api.anthropic.com` only.
- Before a task costs anything, the benchmark's own reference merge must pass every feature on your machine.
  Otherwise the task is skipped.
- A feature whose tests fail is tested once more, on its own, for both arms and the reference merge; `passed_on_retry` in the
  results names any that then passed. CooperBench itself runs them once.
- Four of the twelve repositories are held out for the final check, and the runner refuses them.
- The projects are public and older, so the model may know them. Read the score with that in mind.

## Behind a proxy

`BENCH_DOCKER_RUN_ARGS` and `BENCH_DOCKER_BUILD_ARGS` add arguments to `docker run` (scoring) and `docker build`. If you
set a proxy there, also set `NO_PROXY=localhost,127.0.0.1`: some tests talk to a server of their own. The
build takes an extra certificate as `--secret id=ca,src=<file>`.
