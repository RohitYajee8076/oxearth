#!/usr/bin/env python3
"""Reproducible local benchmark harness for OxEarth compile vs $0 replay vs self-heal latency."""
from __future__ import annotations

import argparse
import json
from pathlib import Path
import platform
import statistics
import tempfile
import time

from oxearth.demo_server import DemoServer
from oxearth.lanes.browser import BrowserLane
from oxearth.llm import LLMConfig, LiteLLMClient, OfflineDemoLLM
from oxearth.runner import FlowRunner
from oxearth.savings import SavingsLedger
from oxearth.security.gate import SafetyGate


def _percentile(values: list, pct: float) -> float:
    if not values:
        return 0.0
    ordered = sorted(values)
    idx = min(len(ordered) - 1, int(round((pct / 100.0) * (len(ordered) - 1))))
    return float(ordered[idx])


def run_benchmark(runs: int = 10, live_llm: bool = False) -> dict:
    if runs < 1:
        raise ValueError("runs must be >= 1")
    # Offline mode must never read .env, so only resolve LLM config for live runs.
    cfg = LLMConfig.from_env() if live_llm else None
    llm = LiteLLMClient(cfg) if live_llm else OfflineDemoLLM()
    engine = f"{cfg.model} @ {cfg.base_url}" if cfg else "OfflineDemoLLM (local pipeline fixture)"

    compile_ms = []
    replay_v1_ms = []
    heal_ms = []
    replay_v2_ms = []

    with tempfile.TemporaryDirectory() as tmp:
        tmp_dir = Path(tmp)
        ledger = SavingsLedger(tmp_dir / "ledger.json")
        with DemoServer() as srv:
            browser = BrowserLane(headless=True, allow_loopback=True)
            gate = SafetyGate(allow_test_decider=False, allow_loopback=True)
            runner = FlowRunner(browser=browser, gate=gate, ledger=ledger)
            try:
                flow_path = tmp_dir / "bench.oxflow.yaml"
                t0 = time.perf_counter()
                r1 = runner.run_and_compile(
                    prompt='Filter invoices for "Acme Corp" and export the report',
                    flow_name="bench-invoice",
                    out_path=flow_path,
                    llm=llm,
                    start_url=srv.v1_url,
                    inputs={"client": "Acme Corp"},
                    auto_confirm=True,
                )
                compile_ms.append(int((time.perf_counter() - t0) * 1000))

                for _ in range(runs):
                    t = time.perf_counter()
                    r2 = runner.replay(flow_path=flow_path, llm=llm, auto_confirm=True)
                    assert r2.llm_calls == 0
                    replay_v1_ms.append(int((time.perf_counter() - t) * 1000))

                th = time.perf_counter()
                r3 = runner.replay(flow_path=flow_path, llm=llm, override_url=srv.v2_url, auto_confirm=True)
                assert len(r3.healed_steps) == 2
                heal_ms.append(int((time.perf_counter() - th) * 1000))

                for _ in range(runs):
                    t = time.perf_counter()
                    r4 = runner.replay(flow_path=flow_path, llm=llm, override_url=srv.v2_url, auto_confirm=True)
                    assert r4.llm_calls == 0
                    replay_v2_ms.append(int((time.perf_counter() - t) * 1000))
            finally:
                browser.close()

    return {
        "environment": {
            "os": f"{platform.system()} {platform.release()} ({platform.machine()})",
            "python": platform.python_version(),
            "engine": engine,
            "replay_runs": runs,
            "scope": "End-to-end wall-clock including YAML load, DOM action, and postcondition check on local fixture",
        },
        "compile_ms": compile_ms[0],
        "compile_llm_calls": r1.llm_calls,
        "replay_v1_p50_ms": round(statistics.median(replay_v1_ms), 1),
        "replay_v1_p95_ms": round(_percentile(replay_v1_ms, 95), 1),
        "replay_v1_llm_calls": 0,
        "self_heal_ms": heal_ms[0],
        "self_heal_llm_calls": r3.llm_calls,
        "replay_v2_p50_ms": round(statistics.median(replay_v2_ms), 1),
        "replay_v2_p95_ms": round(_percentile(replay_v2_ms, 95), 1),
        "replay_v2_llm_calls": 0,
    }


def main() -> int:
    ap = argparse.ArgumentParser(description="Run reproducible OxEarth local benchmark")
    ap.add_argument("--runs", type=int, default=10, help="Replay runs per phase (must be >= 1)")
    mode = ap.add_mutually_exclusive_group()
    mode.add_argument("--offline", action="store_true", help="Use the offline fixture planner (default); never reads .env")
    mode.add_argument("--live-llm", action="store_true", help="Use the configured live LLM gateway")
    ap.add_argument("--out", help="Write JSON output to file")
    args = ap.parse_args()
    if args.runs < 1:
        ap.error("--runs must be >= 1")

    result = run_benchmark(runs=args.runs, live_llm=args.live_llm)
    text = json.dumps(result, indent=2)
    if args.out:
        Path(args.out).write_text(text + "\n", encoding="utf-8")
    print(text)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
