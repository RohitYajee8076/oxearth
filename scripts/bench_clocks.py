#!/usr/bin/env python3
"""Measure OxEarth's local runtime with no external network or model calls."""
from __future__ import annotations

import argparse
import asyncio
from datetime import datetime, timezone
import json
import math
from pathlib import Path
import platform
import secrets
import socket
from statistics import median
import sys
from tempfile import TemporaryDirectory
from time import perf_counter_ns
from typing import AsyncIterator, cast
from unittest.mock import patch

# Measure this checkout even if the virtual environment has an older installed wheel.
ROOT = Path(__file__).resolve().parents[1]
sys.dont_write_bytecode = True
sys.path.insert(0, str(ROOT / "src"))

from websockets.asyncio.client import ClientConnection, connect
from websockets.asyncio.server import ServerConnection, serve

from oxearth import __version__
from oxearth.grammar import StreamGuard, parse_command_line
from oxearth.llm import LLMConfig, LiteLLMClient
from oxearth.memory_graph import HabitMemory
from oxearth.orbits import SixClocks
from oxearth.savings import SavingsLedger
from oxearth.schema import FlowStep, Target
from oxearth.security.gate import SafetyGate
from oxearth.security.redactor import SecretRedactor
from oxearth.security.runtime import compute_owner_proof, generate_owner_token, verify_owner_proof
from oxearth.server.ws_brain import BrainSession
from oxearth.settle import FrameSettleRing


CLOCKS = tuple(SixClocks().to_dict())
PLAN = "\n".join(('say "Opening the guide"', 'open "Safari"', "press #4", "key cmd+l", 'done "Guide opened"'))
HABIT_APP = "Fixture Viewer"
HABIT_COUNT = 30
LOOPBACK = "127.0.0.1"
TIMEOUT_S = 5.0
SETTLE_TIMEOUT_S = 2.0
ORBIT_SUMMARY = "Reference panel expanded"


def require(condition: object, message: str) -> None:
    if not condition:
        raise RuntimeError(message)


def elapsed_ms(start_ns: int) -> float:
    return (perf_counter_ns() - start_ns) / 1_000_000


def bench_grammar() -> float:
    started = perf_counter_ns()
    guard = StreamGuard()
    parsed = []
    for offset in range(0, len(PLAN), 7):
        lines = guard.feed_lines(PLAN[offset:offset + 7], offset=offset)
        parsed.extend(parse_command_line(line) for line in lines)
    parsed.extend(parse_command_line(line) for line in guard.flush())
    elapsed = elapsed_ms(started)
    commands = [cmd.command if cmd else None for cmd in parsed]
    require(not guard.aborted and commands == ["say", "open_app", "ax_press", "press_key", "done"],
            "StreamGuard did not yield the expected five commands")
    return elapsed


def bench_gate(gate: SafetyGate) -> float:
    # A numeric policy input exercises URL validation without DNS or navigation.
    nav = FlowStep(
        id="nav", lane="browser", action="goto", intent="Open the guide", value="https://93.184.216.34/guide",
    )
    send = FlowStep(id="send", lane="browser", action="click", intent="Send message", target=Target(name="Send"))
    hotkey = FlowStep(id="hotkey", lane="desktop", action="hotkey", intent="Keyboard shortcut", value="Command + Q")
    started = perf_counter_ns()
    safe = gate.evaluate("benchmark", nav)
    risky = gate.evaluate("benchmark", send, origin="https://mail.google.com", context={"front_app": "Mail"})
    close = gate.evaluate("benchmark", hotkey)
    elapsed = elapsed_ms(started)
    require(safe.allowed and safe.risk == "low" and not safe.requires_confirm, "Safe navigation was not allowed")
    require(risky.risk == "high" and risky.requires_confirm and not risky.allow_auto_confirm,
            "External send did not fail closed to manual confirmation")
    require(close.risk == "high" and close.requires_confirm and "cmd+q" in close.reason,
            "Hotkey alias did not canonicalize to the protected cmd+q")
    return elapsed


async def bench_settle() -> float:
    ring = FrameSettleRing()
    before = ring.push({"frame_hash": "before"})
    arrival_ns = 0

    def push_changed_frame() -> None:
        nonlocal arrival_ns
        arrival_ns = perf_counter_ns()
        ring.push({"frame_hash": "after"})

    asyncio.get_running_loop().call_soon(push_changed_frame)
    changed, waited_ms = await ring.wait_for_change(
        since_seq=before.seq, pre_hash=before.frame_hash, max_wait_s=SETTLE_TIMEOUT_S, min_quiet_s=0.0,
    )
    elapsed = elapsed_ms(arrival_ns)
    require(changed and arrival_ns and waited_ms < SETTLE_TIMEOUT_S * 1000,
            "FrameSettleRing did not wake before its timeout")
    return elapsed


def seed_habits(path: Path) -> HabitMemory:
    memory = HabitMemory(state_path=path, redactor=SecretRedactor())
    for index in range(HABIT_COUNT):
        saved = memory.record_success(
            prompt=f"Browse reference chapter{index:02d}",
            steps=[
                {"command": "open_app", "args": {"app": HABIT_APP}, "ok": True, "verified": True},
                {"command": "ax_press", "args": {"role": "AXButton", "name": f"Chapter {index:02d}"},
                 "ok": True, "verified": True},
            ],
        )
        require(saved, f"HabitMemory rejected fixture pattern {index}")
    loaded = HabitMemory(state_path=path, redactor=SecretRedactor())
    require(loaded.summary()["patterns_count"] == HABIT_COUNT, "HabitMemory did not reload 30 distinct patterns")
    return loaded


def bench_habits(memory: HabitMemory) -> float:
    started = perf_counter_ns()
    hints = memory.build_planner_hints("Browse reference chapter29", front_app=HABIT_APP)
    elapsed = elapsed_ms(started)
    recipes = hints.get("similar_successful_recipes", [])
    require(len(recipes) == 3 and any("Chapter 29" in step for step in recipes[0]["steps"]),
            "HabitMemory did not return the expected top recipe")
    return elapsed


class FixtureStream:
    def __init__(self) -> None:
        self.allow_completion = asyncio.Event()
        self.completion_emitted = False

    async def stream_command_lines(
        self, system_prompt: str, user_text: str, image_jpeg_b64: str | None = None,
    ) -> AsyncIterator[str]:
        yield 'say "Expanding the reference panel"'
        yield "press #4"
        # Completion is unavailable until the other end of the socket receives dispatch and replies.
        await self.allow_completion.wait()
        self.completion_emitted = True
        yield f'done "{ORBIT_SUMMARY}"'

    async def aclose(self) -> None:
        pass


async def send_message(client: ClientConnection, kind: str, **fields: object) -> None:
    await client.send(json.dumps({"type": kind, **fields}))


async def receive_message(client: ClientConnection, kind: str) -> dict:
    while True:
        msg = json.loads(await client.recv())
        if msg["type"] == kind:
            return msg
        require(msg["type"] not in ("error", "confirm.request", "task.done"),
                f"Expected {kind}, got {msg['type']}: {msg.get('summary') or msg.get('message') or ''}")


async def exchange(client: ClientConnection, token: str, stream: FixtureStream) -> dict[str, int]:
    nonce = secrets.token_hex(16)
    await send_message(client, "session.hello", protocol_version=2, client_nonce=nonce,
                       owner_proof=compute_owner_proof(token, "client", nonce))
    ready = await receive_message(client, "session.ready")
    require(ready["protocol_version"] == 2 and verify_owner_proof(token, "brain", nonce, ready["brain_proof"]),
            "Mutual HMAC authentication failed")

    frame = {"x": 20, "y": 30, "w": 80, "h": 24}
    await send_message(client, "frame.update", frame_hash="fixture-frame", front_app=HABIT_APP,
                       elements=[{"id": "#4", "role": "AXButton", "name": "Expand panel", "frame": frame}])
    await send_message(client, "task.run", task_id="benchmark", lane="native", text="Expand the reference panel")
    dispatch = await receive_message(client, "action.dispatch")
    require(not stream.completion_emitted and dispatch["command"] == "ax_press" and dispatch["target_frame"] == frame,
            "The resolved AX press was not dispatched while the stream was open")
    await send_message(client, "action.result", action_id=dispatch["action_id"], orbit_id=dispatch["orbit_id"],
                       ok=True, verified=True, verified_value="Expanded")
    stream.allow_completion.set()

    done = await receive_message(client, "task.done")
    require(done["ok"] and done["task_id"] == "benchmark" and done["orbit_id"] == dispatch["orbit_id"]
            and done["source"] == "orbit" and done["summary"] == ORBIT_SUMMARY
            and done["steps_count"] == 1 and done["llm_calls"] == 1, "The fixture orbit did not complete successfully")
    clocks = done["clocks"]
    require(set(clocks) == set(CLOCKS) and all(type(clocks[name]) is int and clocks[name] >= 1
            and clocks[name] == done[name] for name in CLOCKS), "task.done did not carry all six OrbitTask clocks")
    return clocks


async def bench_orbit(state: Path) -> dict[str, int]:
    token = generate_owner_token()
    stream = FixtureStream()
    config = LLMConfig(api_key="", base_url="https://offline.invalid", model="offline-fixture")

    async def handle(socket_connection: ServerConnection) -> None:
        # The production constructor otherwise unconditionally reads dotenv, even with no API key.
        with patch.object(LLMConfig, "from_env", return_value=config), patch.object(
            SecretRedactor, "from_environment", side_effect=SecretRedactor
        ):
            session = BrainSession(socket_connection, owner_token=token, flows_dir=state / "flows",
                                   ledger=SavingsLedger(state / "ledger.json"), orbits_path=state / "orbits.json",
                                   memory_path=state / "memory.json", mcp_config_path=state / "absent-mcp.json")
        session.llm = cast(LiteLLMClient, stream)
        try:
            async for raw in socket_connection:
                await session.handle_message(raw)
        finally:
            await session._cancel_active_task("Benchmark client disconnected", notify=False)

    async with serve(handle, LOOPBACK, 0, ping_interval=None) as server:
        port = server.sockets[0].getsockname()[1]
        # A preconnected numeric loopback socket also bypasses environment proxies in newer websockets.
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as peer:
            peer.setblocking(False)
            await asyncio.wait_for(asyncio.get_running_loop().sock_connect(peer, (LOOPBACK, port)), timeout=TIMEOUT_S)
            async with connect(f"ws://{LOOPBACK}:{port}/v2/session", sock=peer, ping_interval=None) as client:
                clocks = await asyncio.wait_for(exchange(client, token, stream), timeout=TIMEOUT_S)

    persisted = json.loads((state / "orbits.json").read_text(encoding="utf-8"))["orbits"][0]
    require(persisted["status"] == "done" and persisted["clocks"] == clocks and persisted["steps"][0]["verified"],
            "The persisted orbit did not confirm the action result and clocks")
    return clocks


def summarize(samples: list[int | float]) -> dict:
    ordered = sorted(samples)
    return {
        "p50_ms": round(median(ordered), 3),
        "p95_ms": round(ordered[math.ceil(0.95 * len(ordered)) - 1], 3),
        "max_ms": round(ordered[-1], 3),
        "samples_ms": samples,
    }


async def run_benchmark(runs: int) -> dict:
    if runs < 1:
        raise ValueError("runs must be >= 1")
    samples: dict[str, list[int | float]] = {
        key: [] for key in ("grammar_stream_guard", "safety_gate", "frame_settle_wakeup", "habit_memory_lookup", *CLOCKS)
    }
    with TemporaryDirectory(prefix=".bench-clocks-", dir=ROOT) as temp:
        state = Path(temp)
        gate = SafetyGate(allow_test_decider=False)
        memory = seed_habits(state / "habits.json")
        for index in range(runs):
            samples["grammar_stream_guard"].append(bench_grammar())
            samples["safety_gate"].append(bench_gate(gate))
            samples["frame_settle_wakeup"].append(await bench_settle())
            samples["habit_memory_lookup"].append(bench_habits(memory))
            for name, value in (await bench_orbit(state / f"orbit-{index}")).items():
                samples[name].append(value)

    os_name = platform.system()
    return {
        "mode": "local_runtime_offline",
        "os": "macOS" if os_name == "Darwin" else os_name,
        "machine": platform.machine(),
        "python_version": platform.python_version(),
        "oxearth_version": __version__,
        "date_utc": datetime.now(timezone.utc).date().isoformat(),
        "runs": runs,
        "results": {name: summarize(values) for name, values in samples.items()},
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--runs", type=int, default=25, help="Iterations per scenario (default: 25)")
    parser.add_argument("--out", type=Path, help="Write the measurements and raw samples to JSON")
    args = parser.parse_args()
    if args.runs < 1:
        parser.error("--runs must be >= 1")

    report = asyncio.run(run_benchmark(args.runs))
    print(f"Local runtime only ({args.runs} runs)")
    print(f"{'Metric':<24} {'p50 (ms)':>10} {'p95 (ms)':>10} {'max (ms)':>10}")
    for name, row in report["results"].items():
        print(f"{name:<24} {row['p50_ms']:10.3f} {row['p95_ms']:10.3f} {row['max_ms']:10.3f}")
    if args.out:
        args.out.parent.mkdir(parents=True, exist_ok=True)
        args.out.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
