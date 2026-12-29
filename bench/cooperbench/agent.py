"""Runs inside the container: one Claude agent merges every feature branch.

Uses the Agent SDK with Claude Code's own system prompt and tools. Writes
/out/agent.json (cost, turns, how it ended), /out/landed.patch (what `landing`
adds to `base`) and /out/transcript/.
"""
import asyncio, json, os, pathlib, shutil, subprocess, time

from claude_agent_sdk import (ClaudeAgentOptions, ClaudeSDKClient, ResultMessage, SystemMessage)

OUT = pathlib.Path("/out")
REPO = "/workspace/repo"


def git(*args):
    return subprocess.run(["git", "-C", REPO, *args], capture_output=True, text=True).stdout


def prompt():
    branches = git("for-each-ref", "--sort=version:refname", "--format=%(refname:short)", "refs/heads/feature").split()
    return (
        f"This repository has {len(branches)} finished feature branches, all cut from `base`: {', '.join(branches)}. "
        "Each branch's commit message describes its feature.\n\n"
        "Create a branch named `landing` from `base` that contains all of them. Resolve every conflict so that every "
        "feature works as its commit message describes, next to all the others. Commit everything on `landing`. "
        "Each feature's own tests, which you do not have, will then be run on `landing`.\n\n"
        "There is no network access. The project's dependencies are already installed."
    )


async def main():
    info = {"cost": None, "ended": "no result", "key_source": None}
    options = ClaudeAgentOptions(
        cwd=REPO,
        model=os.environ["BENCH_MODEL"],
        system_prompt={"type": "preset", "preset": "claude_code"},
        tools={"type": "preset", "preset": "claude_code"},
        # These run on Anthropic's side, past the proxy, and could look the answers up.
        disallowed_tools=["WebSearch", "WebFetch"],
        permission_mode="bypassPermissions",  # the container is the sandbox
        setting_sources=[],
        max_budget_usd=float(os.environ["BENCH_LIMIT"]),
        wait_for_background_agents=True,
    )
    started = time.time()
    deadline = started + 60 * float(os.environ["BENCH_MINUTES"])

    async def listen(client):
        async for message in client.receive_response():
            if isinstance(message, SystemMessage) and message.subtype == "init":
                info["key_source"] = message.data.get("apiKeySource")
                info["claude_code"] = message.data.get("claude_code_version")
            elif isinstance(message, ResultMessage):
                info.update(cost=message.total_cost_usd, turns=message.num_turns, ended=message.subtype,
                            is_error=message.is_error, api_status=message.api_error_status,
                            errors=message.errors, result=(message.result or "")[-2000:])

    try:
        async with ClaudeSDKClient(options=options) as client:
            await client.query(prompt())
            listener = asyncio.create_task(listen(client))
            done, _ = await asyncio.wait({listener}, timeout=deadline - time.time())
            if not done:  # out of time: stop it politely, so that it still reports its cost
                await client.interrupt()
                await asyncio.wait({listener}, timeout=60)
                info["ended"] = "out of time"
            if listener.done():
                listener.result()
            else:
                listener.cancel()
    except Exception as error:  # the cost and the branch so far still matter
        info["exception"] = f"{type(error).__name__}: {error}"[:1000]
    finally:
        info["seconds"] = round(time.time() - started)
        info["has_landing"] = bool(git("rev-parse", "-q", "--verify", "refs/heads/landing"))
        with open(OUT / "landed.patch", "w") as patch:
            if info["has_landing"]:
                subprocess.run(["git", "-C", REPO, "diff", "--binary", "--full-index", "base", "landing"], stdout=patch)
        (OUT / "agent.json").write_text(json.dumps(info, indent=1))
        transcripts = pathlib.Path.home() / ".claude" / "projects"
        if transcripts.exists():
            shutil.copytree(transcripts, OUT / "transcript", dirs_exist_ok=True)


asyncio.run(main())
