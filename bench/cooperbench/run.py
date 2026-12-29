#!/usr/bin/env python3
"""Merge baselines on CooperBench: N finished feature branches in, one branch out.

    python3 run.py --arm git                    free: plain git, conflicts skipped
    python3 run.py --arm claude --budget 100    paid: one Claude agent per task

For each task:
  1. Check the scoring: the benchmark's own reference merge must pass every
     feature here. If it does not, the task is skipped before it costs anything.
  2. Merge, in a container without the tests, the reference merge or the
     project's later history. The Claude container reaches api.anthropic.com only.
  3. Score the merged branch the way CooperBench does: its image, its test
     script, one fresh container per feature.

Results go to results/results.jsonl, one line per event. Money is counted from
that file, so stopping and starting again neither forgets nor repeats spending.
Needs Docker, git and Python 3.9+. See README.md.
"""
import argparse, ast, concurrent.futures, json, os, pathlib, re, shutil, subprocess, sys, tempfile, time

HERE = pathlib.Path(__file__).resolve().parent
WORK, RESULTS = HERE / "work", HERE / "results"
LEDGER = RESULTS / "results.jsonl"
DATASET_URL = "https://github.com/cooperbench/CooperBench"
DATASET_COMMIT = "5dc92519f5970f441063af6370fd46c52fc7cb6f"
SDK_VERSION = "0.2.205"
API_HOST = "api.anthropic.com:443"
PLATFORM = "linux/amd64"  # the only one the benchmark's images are built for
SDK_VOLUME = f"cooperbench-agent-sdk-{SDK_VERSION}"
NETWORK, PROXY = "cooperbench-agent", "cooperbench-proxy"
DISK_GB = 25     # one image unpacks to over 12 GB, on top of its download and the test runs
RESERVE = 2.0    # dollars kept back: the limit is checked between turns, so a task can end a little over it
MINIMUM = 1.0    # do not start a task with less than this to spend

# Kept for the final check, unseen until then: picked by hash from the
# repositories not already used in a trial. This runner refuses them.
HELD_OUT = {"huggingface_datasets_task", "llama_index_task", "openai_tiktoken_task", "typst_task"}
# In this order: the three from the first trial, then one per repository at a
# time, so that a budget that runs out still covers most repositories.
TASKS = """pallets_click_task/task2068 pallets_jinja_task/task1621 samuelcolvin_dirty_equals_task/task43
 go_chi_task/task26 dottxt_ai_outlines_task/task1371 dspy_task/task8394 pillow_task/task25 react_hook_form_task/task85
 pallets_click_task/task2800 pallets_jinja_task/task1465 go_chi_task/task27 dottxt_ai_outlines_task/task1655
 dspy_task/task8563 pillow_task/task68 react_hook_form_task/task153 pallets_click_task/task2956
 pallets_jinja_task/task1559 go_chi_task/task56 dottxt_ai_outlines_task/task1706 dspy_task/task8587
 pillow_task/task290 dspy_task/task8635""".split()
# The SDK has no Alpine build: the agent (not the scoring) gets the Debian twin.
DEBIAN_TWIN = {"go_chi_task/task26": "golang:1.22-bookworm", "go_chi_task/task27": "golang:1.21-bookworm",
               "go_chi_task/task56": "golang:1.21-bookworm"}
# Extra `docker run` / `docker build` arguments, e.g. for a company proxy.
RUN_ARGS = os.environ.get("BENCH_DOCKER_RUN_ARGS", "").split()
BUILD_ARGS = os.environ.get("BENCH_DOCKER_BUILD_ARGS", "").split()


def sh(*args, check=True, timeout=None, **more):
    done = subprocess.run([str(a) for a in args], capture_output=True, text=True, errors="replace", timeout=timeout, **more)
    if check and done.returncode:
        raise RuntimeError(f"{' '.join(map(str, args[:4]))} ... failed:\n{(done.stdout + done.stderr)[-3000:]}")
    return done


def read_patch(path):
    """As it is, byte for byte: patches can hold CRLF lines and odd encodings."""
    return path.read_bytes().decode("utf-8", "surrogateescape") if path.exists() else ""


# --- money and results -----------------------------------------------------------
def read_ledger():
    return [json.loads(line) for line in LEDGER.read_text().splitlines()] if LEDGER.exists() else []


def record(**event):
    RESULTS.mkdir(exist_ok=True)
    with open(LEDGER, "a") as ledger:
        ledger.write(json.dumps({"at": time.strftime("%Y-%m-%dT%H:%M:%S"), **event}) + "\n")


def spent(events):
    """Dollars so far. A run that started but never reported its cost (a crash, a
    pulled plug) counts as its whole limit: better to stop early than overspend."""
    total = {e["run"]: e["limit"] for e in events if e["event"] == "start"}
    total.update({e["run"]: e["cost"] for e in events if e["event"] == "cost" and e["cost"] is not None})
    return sum(total.values())


def next_limit(events, budget, per_task):
    """What the next task may spend, or None when the budget is used up."""
    limit = min(per_task, budget - spent(events) - RESERVE)
    return round(limit, 2) if limit >= MINIMUM else None


# --- the dataset -------------------------------------------------------------------
def dataset():
    folder = WORK / "CooperBench"
    if not (folder / ".git" / "fetched").exists():
        shutil.rmtree(folder, ignore_errors=True)
        folder.mkdir(parents=True)
        sh("git", "init", "-q", folder)
        sh("git", "-C", folder, "-c", "core.autocrlf=false", "fetch", "-q", "--depth", "1", DATASET_URL, DATASET_COMMIT)
        sh("git", "-C", folder, "-c", "core.autocrlf=false", "checkout", "-q", "FETCH_HEAD")
        (folder / ".git" / "fetched").touch()
    return folder


def official(folder):
    """CooperBench's own rules for dropping test files from a merge and for counting
    passed tests, read from its source so that they cannot drift from it."""
    wanted = {"_filter_test_files", "_is_test_path", "_parse_results", "_TEST_DIR_RE", "_TEST_FILE_RE"}
    tree = ast.parse((folder / "src/cooperbench/eval/sandbox.py").read_text())
    tree.body = [n for n in tree.body if getattr(n, "name", None) in wanted
                 or isinstance(n, ast.Assign) and n.targets[0].id in wanted]
    space = {"re": re}
    exec(compile(tree, "sandbox.py", "exec"), space)
    return space["_filter_test_files"], space["_parse_results"]


def task_image(task):
    repo, number = task.split("/")
    return f"akhatua/cooperbench-{repo[:-5].replace('_', '-')}:{number}"


def pull(image):
    if sh("docker", "image", "inspect", image, check=False).returncode:
        print(f"  pulling {image}", flush=True)
        sh("docker", "pull", "-q", "--platform", PLATFORM, image)


def features(task):
    return sorted(int(p.name[7:]) for p in (dataset() / "dataset" / task).glob("feature*"))


def require_disk():
    """A full disk makes tests fail that have nothing wrong with them. Asked inside
    a container: on a Mac or Windows, Docker's disk is not the computer's."""
    pull("python:3.12-slim")
    free = int(sh("docker", "run", "--rm", "python:3.12-slim", "df", "--output=avail", "-B1G", "/").stdout.split()[-1])
    if free < DISK_GB:
        sys.exit(f"stopped: Docker has {free} GB of free disk, and a task needs up to {DISK_GB}. Free some, then run the same command")


# --- scoring -------------------------------------------------------------------------
def score_one(task, number, patch, folder):
    keep_code, count = official(dataset())
    patch = keep_code(patch)
    if not patch.strip():
        return {"passed": False, "why": "nothing landed"}
    name = f"cooperbench-score-{os.getpid()}-{task.split('/')[1]}-{number}"
    with tempfile.TemporaryDirectory(dir=WORK) as patches:
        pathlib.Path(patches, "agent.patch").write_bytes(patch.encode("utf-8", "surrogateescape"))
        shutil.copy(dataset() / "dataset" / task / f"feature{number}" / "tests.patch", patches)
        try:
            done = sh("docker", "run", "--rm", "--name", name, "--platform", PLATFORM, *RUN_ARGS, "-v", f"{patches}:/patches",
                      "--entrypoint", "bash", task_image(task), "/usr/local/bin/runner.sh", "tests.patch", "agent.patch",
                      check=False, timeout=1200)
        except subprocess.TimeoutExpired:
            sh("docker", "rm", "-f", name, check=False)
            return {"passed": False, "why": "tests ran out of time"}
    output = done.stdout + done.stderr
    folder.mkdir(parents=True, exist_ok=True)
    (folder / f"feature{number}.log").write_text(output)
    tests = count(output)
    return {"passed": done.returncode == 0 and tests["passed"] > 0, "tests": tests}


def score(task, patch, folder, jobs):
    """Every feature's result. A failure is run once more, for every arm alike and
    with nothing beside it: some tests have tight time limits, and a busy machine or
    a random failure should not decide the result. `retried` marks those."""
    numbers = features(task)
    with concurrent.futures.ThreadPoolExecutor(jobs) as pool:
        scores = dict(zip(numbers, pool.map(lambda n: score_one(task, n, patch, folder), numbers)))
    for number, first in scores.items():
        if not first["passed"] and first.get("why") != "nothing landed":
            scores[number] = {**score_one(task, number, patch, folder), "retried": True}
    return scores


def scoring_works(task, jobs):
    """Does the reference merge pass every feature on this machine? Asked once."""
    folder = RESULTS / "reference" / task.replace("/", "-")
    answer = folder / "scores.json"
    if not answer.exists():
        print("  checking the scoring with the reference merge", flush=True)
        scores = score(task, read_patch(dataset() / "dataset" / task / "combined.patch"), folder, jobs)
        answer.write_text(json.dumps(scores))
    failed = [n for n, s in json.loads(answer.read_text()).items() if not s["passed"]]
    if failed:
        print(f"  skipped: the reference merge itself fails feature {', '.join(failed)} here (logs in {folder})")
    return not failed


# --- merging ----------------------------------------------------------------------------
def install_sdk():
    """Python and the SDK in a volume, once per SDK version, shared by all tasks."""
    if sh("docker", "volume", "inspect", SDK_VOLUME, check=False).returncode:
        print("building the agent's tools (once)", flush=True)
        sh("docker", "build", "--progress", "plain", "--platform", PLATFORM, "-t", SDK_VOLUME, *BUILD_ARGS,
           "--build-arg", f"SDK_VERSION={SDK_VERSION}", "-f", HERE / "Dockerfile", HERE)
        # Docker fills a new named volume from the image's folder at that path.
        sh("docker", "run", "--rm", "--platform", PLATFORM, "-v", f"{SDK_VOLUME}:/opt/cooperbench", SDK_VOLUME, "true")


def merge_input(task, folder):
    """What the container gets to see: scripts, feature patches and descriptions.
    No tests, no reference merge."""
    for name in ("prepare.sh", "merge-git.sh", "agent.py"):
        shutil.copy(HERE / name, folder)
    for number in features(task):
        target = pathlib.Path(folder, "features", str(number))
        target.mkdir(parents=True)
        for name in ("feature.patch", "feature.md"):
            shutil.copy(dataset() / "dataset" / task / f"feature{number}" / name, target)


def start_proxy():
    sh("docker", "rm", "-f", PROXY, check=False)
    if sh("docker", "network", "inspect", NETWORK, check=False).returncode:
        sh("docker", "network", "create", "--internal", NETWORK)
    sh("docker", "run", "-d", "--name", PROXY, "-v", f"{HERE / 'proxy.py'}:/proxy.py:ro",
       "python:3.12-slim", "python", "/proxy.py", API_HOST)
    sh("docker", "network", "connect", NETWORK, PROXY)


def merge(task, arm, folder, limit, args):
    """Run one arm in its container. Returns (landed patch, what the agent reported)."""
    name, image, twin = f"cooperbench-merge-{os.getpid()}", task_image(task), DEBIAN_TWIN.get(task)
    if arm == "git":
        command, extra, seconds = "bash /bench/merge-git.sh", ["--network", "none"], 600
    else:
        command, seconds = "exec /opt/cooperbench/agent/bin/python /bench/agent.py", 60 * args.minutes + 300
        extra = ["--network", NETWORK, "-v", f"{SDK_VOLUME}:/opt/cooperbench:ro",
                 "-e", "ANTHROPIC_API_KEY",  # by name: the value never shows in a command line
                 "-e", f"HTTPS_PROXY=http://{PROXY}:3128", "-e", f"BENCH_MODEL={args.model}", "-e", f"BENCH_LIMIT={limit}",
                 "-e", f"BENCH_MINUTES={args.minutes}", "-e", "IS_SANDBOX=1",
                 "-e", "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1"]
    volumes = []
    if twin:  # carry the checkout and Go's module cache over to the Debian image
        volumes = ["-v", f"{name}-workspace:/workspace", "-v", f"{name}-go:/go"]
        sh("docker", "run", "--rm", "--platform", PLATFORM, *volumes, "--entrypoint", "true", image)
        pull(twin)
    folder.mkdir(parents=True, exist_ok=True)
    try:
        with tempfile.TemporaryDirectory(dir=WORK) as given:
            merge_input(task, given)
            done = sh("docker", "run", "--rm", "--name", name, "--platform", PLATFORM, *extra, *volumes, "-v", f"{folder}:/out",
                      "-v", f"{given}:/bench:ro", "-w", "/workspace/repo", "--entrypoint", "bash", twin or image,
                      "-c", f"bash /bench/prepare.sh && {command}", check=False, timeout=seconds)
        (folder / "container.log").write_text(done.stdout + done.stderr)
    except subprocess.TimeoutExpired:
        pass
    finally:
        sh("docker", "rm", "-f", name, check=False)
        if twin:
            sh("docker", "volume", "rm", f"{name}-workspace", f"{name}-go", check=False)
    report = folder / "agent.json"
    return (read_patch(folder / "landed.patch"),
            json.loads(report.read_text()) if report.exists() else {"cost": None, "ended": "container died"})


# --- the run ---------------------------------------------------------------------------------
def confirm_billing(budget):
    if not os.environ.get("ANTHROPIC_API_KEY"):
        sys.exit("error: set ANTHROPIC_API_KEY to a key from the Console organization that holds your promotional credits")
    print(f"""This spends up to ${budget:g} of Claude API credit, by the Agent SDK's own price estimate.
The API cannot be told "promotional credits only", and this script cannot see your balance. In the Console, check that
  - the key belongs to the organization with the promotional credits, and they cover ${budget:g}
  - auto-reload is off, and the organization has no purchased credits you want to keep
  - the key's workspace has a spend limit of ${budget:g} (a stop that does not depend on this script)""")
    if input("Type yes to start: ").strip().lower() != "yes":
        sys.exit("stopped: nothing was spent")


def summary():
    events = read_ledger()
    costs = {e["run"]: e["cost"] for e in events if e["event"] == "cost"}
    for arm in ("git", "claude"):
        rows = [e for e in events if e["event"] == "score" and e["arm"] == arm]
        if not rows:
            continue
        whole = sum(e["landed"] == e["features"] for e in rows)
        print(f"\n{arm}: {whole} of {len(rows)} tasks landed whole ({whole / len(rows):.0%}); "
              f"{sum(e['landed'] for e in rows)} of {sum(e['features'] for e in rows)} features pass")
        for e in rows:
            paid = costs.get(e["run"])
            print(f"  {e['task']:<46} {e['landed']:>2} of {e['features']:<2}" + (f"  ${paid:.2f}" if paid else ""))
    print(f"\nspent: ${spent(events):.2f}   results: {LEDGER}")


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--arm", choices=["git", "claude"], help="who merges")
    parser.add_argument("--summary", action="store_true", help="only print the results so far")
    parser.add_argument("--tasks", nargs="+", default=TASKS, metavar="REPO/TASK", help="default: 22 tasks from 8 repositories")
    parser.add_argument("--budget", type=float, default=100, help="dollars, over all runs in results.jsonl (default 100)")
    parser.add_argument("--per-task", type=float, default=10, help="most dollars for one task (default 10)")
    parser.add_argument("--minutes", type=float, default=45, help="most minutes for one agent (default 45)")
    parser.add_argument("--model", default="claude-opus-5-6")
    parser.add_argument("--jobs", type=int, default=3, help="scoring containers at once (default 3)")
    parser.add_argument("--keep-images", action="store_true", help="keep each task's Docker images (some are over 12 GB)")
    args = parser.parse_args()
    if args.summary:
        return summary()
    if not args.arm:
        parser.error("--arm is required")
    for task in args.tasks:
        if task.split("/")[0] in HELD_OUT:
            sys.exit(f"error: {task} is held out for the final check")
        if task not in TASKS:
            sys.exit(f"error: no task {task}")
    if sh("docker", "info", check=False).returncode:
        sys.exit("error: Docker is not running")
    WORK.mkdir(exist_ok=True)
    if args.arm == "claude":
        confirm_billing(args.budget)
        install_sdk()
        start_proxy()
    try:
        for task in args.tasks:
            events = read_ledger()
            if any(e["event"] == "score" and (e["task"], e["arm"], e.get("model")) ==
                   (task, args.arm, args.model if args.arm == "claude" else None) for e in events):
                continue  # done in an earlier run
            print(f"{task} ({len(features(task))} features)", flush=True)
            require_disk()
            pull(task_image(task))
            if not scoring_works(task, args.jobs):
                if not args.keep_images:
                    sh("docker", "rmi", task_image(task), check=False)
                continue
            run, limit = f"{task}/{args.arm}/{int(time.time())}", 0
            folder = RESULTS / args.arm / run.replace("/", "-")
            if args.arm == "claude":
                limit = next_limit(events, args.budget, args.per_task)
                if limit is None:
                    print(f"  stopped: ${spent(events):.2f} of ${args.budget:g} is spent, too little is left for another task")
                    break
                record(event="start", run=run, limit=limit)
            patch, report = merge(task, args.arm, folder, limit, args)
            if args.arm == "claude":
                record(event="cost", run=run, cost=report["cost"], ended=report["ended"])
                if report.get("is_error") and report.get("api_status"):
                    sys.exit(f"stopped: the API refused with status {report['api_status']} (credit used up, or a bad key?): "
                             f"{report.get('result')}\nThis task is not scored; run the same command to carry on")
                if report["ended"] == "error_max_budget_usd" and limit < args.per_task:
                    print("  stopped: the total budget ran out during this task, so it is not scored")
                    break
                if report["cost"] is None:
                    print(f"  the agent reported no cost, so its whole ${limit:g} limit counts as spent (see {folder})")
            scores = score(task, patch, folder, args.jobs)
            landed = [n for n, s in scores.items() if s["passed"]]
            record(event="score", run=run, task=task, arm=args.arm, model=args.model if args.arm == "claude" else None,
                   landed=len(landed), features=len(scores), failed=[n for n in scores if n not in landed],
                   passed_on_retry=[n for n in landed if scores[n].get("retried")],
                   seconds=report.get("seconds"), turns=report.get("turns"), key_source=report.get("key_source"),
                   claude_code=report.get("claude_code"), ended=report["ended"] if args.arm == "claude" else None)
            print(f"  {len(landed)} of {len(scores)} features pass" + (f", ${report['cost']:.2f}" if report.get("cost") else ""), flush=True)
            if not args.keep_images:
                sh("docker", "rmi", task_image(task), check=False)
    finally:
        if args.arm == "claude":
            sh("docker", "rm", "-f", PROXY, check=False)
            sh("docker", "network", "rm", NETWORK, check=False)
    summary()


if __name__ == "__main__":
    main()
