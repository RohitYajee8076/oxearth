from __future__ import annotations

import argparse
from pathlib import Path
import platform
import re
import sys
from typing import Any, List, Optional, Tuple

from oxearth import __version__
from oxearth.automation import parse_duration_seconds, run_schedule, watch_page_and_trigger
from oxearth.demo_server import DemoServer
from oxearth.lanes.browser import BrowserLane
from oxearth.lanes.desktop import DesktopLane
from oxearth.llm import LLMConfig, LLMClient, OfflineDemoLLM, _is_loopback_base_url
from oxearth.mcp_server import print_mcp_config, serve_stdio
from oxearth.runner import FlowRunner
from oxearth.savings import SavingsLedger
from oxearth.schema import Flow
from oxearth.security.gate import SafetyGate, SecurityPolicyError
from oxearth.security.redactor import SecretRedactor
from oxearth.server.ws_brain import run_brain_server
from oxearth.studio import run_studio


def _slugify(text: str) -> str:
    slug = re.sub(r"[^a-z0-9]+", "-", text.lower()).strip("-")
    return slug[:40] or "workflow"


def _key_value(item: str) -> Tuple[str, str]:
    key, sep, value = item.partition("=")
    if not sep or not re.fullmatch(r"[a-zA-Z_][a-zA-Z0-9_]*", key.strip()):
        raise argparse.ArgumentTypeError("expected key=value with a nonempty variable name")
    return key.strip(), value.strip()


def _positive_int(value: str) -> int:
    parsed = int(value)
    if parsed < 1:
        raise argparse.ArgumentTypeError("must be at least 1")
    return parsed


def _port(value: str) -> int:
    parsed = int(value)
    if not 1 <= parsed <= 65535:
        raise argparse.ArgumentTypeError("must be between 1 and 65535")
    return parsed


def _serve_port(value: str) -> int:
    parsed = int(value)
    if not 0 <= parsed <= 65535:
        raise argparse.ArgumentTypeError("must be between 0 and 65535")
    return parsed


def _make_llm(args: argparse.Namespace, optional_for_heal: bool = False) -> Any:
    if getattr(args, "offline_demo", False):
        return OfflineDemoLLM()
    cfg = LLMConfig.from_env(
        api_key=getattr(args, "api_key", None),
        base_url=getattr(args, "base_url", None),
        model=getattr(args, "model", None),
    )
    if optional_for_heal and not cfg.api_key and not _is_loopback_base_url(cfg.base_url):
        # Never silently fall back to heuristic OfflineDemoLLM on real replays!
        return None
    redactor = SecretRedactor.from_environment([cfg.api_key] if cfg.api_key else ())
    return LLMClient(cfg, redactor=redactor)


def _cmd_run(args: argparse.Namespace) -> int:
    llm = _make_llm(args)
    prompt = args.prompt or ""
    if args.voice:
        if isinstance(llm, OfflineDemoLLM):
            print("Error: --voice requires an API key (cannot use --offline-demo).", file=sys.stderr)
            return 2
        prompt = llm.transcribe_audio(Path(args.voice))
        print(f"[voice] Transcribed: {prompt!r}")

    if not prompt.strip():
        print("Error: Provide a prompt or --voice <audio.wav>.", file=sys.stderr)
        return 2

    flow_name = args.name or _slugify(prompt)
    out_path = Path(args.out) if args.out else Path("flows") / f"{flow_name}.oxflow.yaml"

    browser = BrowserLane(
        headless=args.headless,
        cdp_url=args.cdp,
        visual=not args.headless,
        visual_delay_ms=200 if not args.headless else 0,
        allow_loopback=args.allow_loopback,
    )
    gate = SafetyGate(allow_test_decider=False, allow_loopback=args.allow_loopback)
    redactor = SecretRedactor.from_environment([getattr(args, "api_key", None) or ""])
    runner = FlowRunner(browser=browser, desktop=DesktopLane(), gate=gate, redactor=redactor, log=print)
    try:
        print(f"[OxEarth] Running once with AI and compiling -> {out_path}")
        res = runner.run_and_compile(
            prompt=prompt,
            flow_name=flow_name,
            out_path=out_path,
            llm=llm,
            start_url=args.url,
            default_lane=args.lane,
            allowed_lanes=[args.lane],
            max_steps=args.max_steps,
            inputs=dict(args.input or []),
            auto_confirm=args.yes,
        )
        tag = "DONE" if res.completed else "INCOMPLETE"
        print(
            f"[{tag}] Compiled {res.steps_executed} steps in {res.elapsed_ms} ms "
            f"({res.llm_calls} LLM calls) -> {res.flow_path}"
        )
        if res.completed:
            print(f"       Replay: oxearth replay {res.flow_path}")
            return 0
        print(f"       Warning: {res.summary}", file=sys.stderr)
        return 1
    finally:
        browser.close()


def _cmd_replay(args: argparse.Namespace) -> int:
    flow_path = Path(args.flow)
    if not flow_path.is_file():
        print(f"Error: Flow file not found: {flow_path}", file=sys.stderr)
        return 2

    llm = None if args.no_heal else _make_llm(args, optional_for_heal=True)

    browser = BrowserLane(
        headless=args.headless,
        cdp_url=args.cdp,
        visual=not args.headless,
        visual_delay_ms=150 if not args.headless else 0,
        allow_loopback=args.allow_loopback,
    )
    gate = SafetyGate(allow_test_decider=False, allow_loopback=args.allow_loopback)
    redactor = SecretRedactor.from_environment([getattr(args, "api_key", None) or ""])
    runner = FlowRunner(browser=browser, desktop=DesktopLane(), gate=gate, redactor=redactor, log=print)
    try:
        res = runner.replay(
            flow_path=flow_path,
            llm=llm,
            self_heal=not args.no_heal and llm is not None,
            override_url=args.url,
            variables=dict(args.var or []),
            dry_run=args.dry_run,
            auto_confirm=args.yes,
        )
        ai_ms = res.flow.stats.get("ai_run_ms")
        speedup = f" ({ai_ms / res.elapsed_ms:.1f}x faster than AI run)" if ai_ms else ""
        print(f"[DONE] {res.summary}{speedup}")
        for h in res.healed_steps:
            print(f"  [self-healed] {h}")
        return 0
    finally:
        browser.close()


def _cmd_inspect(args: argparse.Namespace) -> int:
    flow = Flow.load(Path(args.flow))
    gate = SafetyGate(allowed_origins=flow.allowed_origins or None, allow_loopback=True)
    print(f"Flow: {flow.name} (v{flow.version}, completed={flow.completed})")
    print(f"Prompt: {flow.source_prompt}")
    if flow.allowed_origins:
        print(f"Allowed Origins: {flow.allowed_origins}")
    if flow.inputs:
        print(f"Inputs: {flow.inputs}")
    if flow.stats:
        print(f"Stats: {flow.stats}")
    print("Steps:")
    for step in flow.steps:
        target_str = step.target.summary() if step.target else (step.value or "")
        heal_str = f" [healed x{step.healed_count}]" if step.healed_count else ""
        try:
            verdict = gate.evaluate(run_id="inspect", step=step)
            badge = "CONFIRM" if verdict.requires_confirm else "SAFE"
            print(f"  - {step.id} [{badge}] {step.lane}.{step.action} ({target_str}) — {step.intent}{heal_str}")
        except SecurityPolicyError as exc:
            print(f"  - {step.id} [BLOCKED] {step.lane}.{step.action} ({target_str}) — {exc}")
    if flow.heal_history:
        print("Self-Heal History:")
        for h in flow.heal_history:
            print(f"  - {h.get('timestamp')} {h.get('step_id')}: {h.get('old_target')} -> {h.get('new_target')} ({h.get('reason')})")
    return 0


def _cmd_schedule(args: argparse.Namespace) -> int:
    flow_path = Path(args.flow)
    if not flow_path.is_file():
        print(f"Error: Flow file not found: {flow_path}", file=sys.stderr)
        return 2
    every_s = parse_duration_seconds(args.every)
    parsed_vars = dict(args.var or [])
    llm = None if args.no_heal else _make_llm(args, optional_for_heal=True)
    browser = BrowserLane(headless=args.headless, cdp_url=args.cdp, allow_loopback=args.allow_loopback)
    gate = SafetyGate(allow_test_decider=False, allow_loopback=args.allow_loopback)
    runner = FlowRunner(browser=browser, desktop=DesktopLane(), gate=gate, log=print)
    try:
        run_schedule(
            flow_path=flow_path,
            every_seconds=every_s,
            runner=runner,
            llm=llm,
            count=args.count,
            variables=parsed_vars,
            override_url=args.url,
            auto_confirm=args.yes,
            log=print,
        )
        return 0
    except KeyboardInterrupt:
        print("\nStopped schedule.")
        return 0
    finally:
        browser.close()


def _cmd_watch(args: argparse.Namespace) -> int:
    interval_s = parse_duration_seconds(args.every)
    # Validate --flow and --var upfront before waiting on a watch trigger
    parsed_vars = dict(args.var or [])
    trigger_flow: Optional[Path] = None
    if args.flow:
        trigger_flow = Path(args.flow)
        if not trigger_flow.is_file():
            print(f"Error: Trigger flow file not found: {trigger_flow}", file=sys.stderr)
            return 2

    llm = None if args.no_heal else _make_llm(args, optional_for_heal=True)
    browser = BrowserLane(headless=args.headless, cdp_url=args.cdp, allow_loopback=args.allow_loopback)
    gate = SafetyGate(allow_test_decider=False, allow_loopback=args.allow_loopback)
    runner = FlowRunner(browser=browser, desktop=DesktopLane(), gate=gate, log=print)

    def _on_trigger(_snap: dict) -> None:
        if trigger_flow is not None:
            print(f"[watch] Replaying {trigger_flow}...")
            res = runner.replay(
                flow_path=trigger_flow,
                llm=llm,
                self_heal=not args.no_heal and llm is not None,
                variables=parsed_vars,
                auto_confirm=args.yes,
            )
            print(f"[watch] Flow complete: {res.summary}")

    try:
        fired = watch_page_and_trigger(
            url=args.url,
            browser=browser,
            interval_seconds=interval_s,
            contains=args.contains,
            not_contains=args.not_contains,
            on_change=args.on_change,
            max_checks=args.max_checks,
            on_trigger=_on_trigger,
            log=print,
        )
        return 0 if fired else 1
    except KeyboardInterrupt:
        print("\nStopped watch.")
        return 0
    finally:
        browser.close()


def _cmd_demo(args: argparse.Namespace) -> int:
    cfg = LLMConfig.from_env(api_key=args.api_key, base_url=args.base_url, model=args.model)
    use_live = bool(args.live_llm or (cfg.api_key and not args.offline_demo))
    llm: Any = LLMClient(cfg) if use_live else OfflineDemoLLM()
    engine_label = f"{cfg.model} @ {cfg.base_url}" if use_live else "Offline Demo Heuristic (set LLM_API_KEY for live model)"

    flow_path = Path(args.out or "flows/demo-invoice-export.oxflow.yaml")
    print(f"=== OxEarth 4-Act Self-Healing Demo ({engine_label}) ===")

    with DemoServer() as srv:
        browser = BrowserLane(
            headless=args.headless,
            visual=not args.headless,
            visual_delay_ms=args.visual_delay if not args.headless else 0,
            allow_loopback=True,
        )
        gate = SafetyGate(allow_test_decider=False, allow_loopback=True)
        runner = FlowRunner(browser=browser, desktop=DesktopLane(), gate=gate, log=print)
        try:
            prompt = 'Filter invoices for "Acme Corp" and export the report'
            print("\n[Act 1] RUN ONCE (AI) + COMPILE -> .oxflow.yaml (password field auto-masked)")
            r1 = runner.run_and_compile(
                prompt=prompt,
                flow_name="demo-invoice-export",
                out_path=flow_path,
                llm=llm,
                start_url=srv.v1_url,
                inputs={"client": "Acme Corp"},
                auto_confirm=True,
            )
            print(f"  -> {r1.elapsed_ms} ms | {r1.llm_calls} LLM calls | saved {flow_path}")

            print("\n[Act 2] Replay without an LLM")
            r2 = runner.replay(flow_path=flow_path, llm=llm, auto_confirm=True)
            print(f"  -> {r2.elapsed_ms} ms | {r2.llm_calls} LLM calls")

            print("\n[Act 3] UI REDESIGNED (v1 -> v2) -> VERIFIED SINGLE-STEP SELF-HEAL")
            r3 = runner.replay(flow_path=flow_path, llm=llm, override_url=srv.v2_url, auto_confirm=True)
            print(f"  -> {r3.elapsed_ms} ms | {r3.llm_calls} LLM calls | {len(r3.healed_steps)} step(s) self-healed")
            for h in r3.healed_steps:
                print(f"     * {h}")

            print("\n[Act 4] RE-REPLAY ON v2 AFTER SELF-HEAL (back to 0 LLM calls!)")
            r4 = runner.replay(flow_path=flow_path, llm=llm, override_url=srv.v2_url, auto_confirm=True)
            print(f"  -> {r4.elapsed_ms} ms | {r4.llm_calls} LLM calls")
            return 0
        finally:
            browser.close()


def _cmd_mcp(args: argparse.Namespace) -> int:
    if args.print_config:
        print(print_mcp_config(flows_dir=Path(args.flows_dir)))
        return 0
    return serve_stdio(flows_dir=Path(args.flows_dir))


def _cmd_ui(args: argparse.Namespace) -> int:
    return run_studio(port=args.port, open_browser=not args.no_open, flows_dir=Path(args.flows_dir))


def _cmd_serve(args: argparse.Namespace) -> int:
    return run_brain_server(
        host="127.0.0.1",
        port=args.port,
        flows_dir=Path(args.flows_dir),
        exit_on_stdin_eof=args.exit_on_eof,
    )


def _cmd_doctor(_args: argparse.Namespace) -> int:
    try:
        cfg = LLMConfig.from_env()
    except ValueError as exc:
        print(f"Invalid LLM configuration: {exc} Check your environment or ~/.oxearth/.env.", file=sys.stderr)
        return 1
    ledger = SavingsLedger().load()
    print(f"OxEarth v{__version__}")
    print(f"OS: {platform.system()} {platform.release()} ({platform.machine()})")
    print(f"Python: {platform.python_version()}")
    print(
        f"Desktop lane: {'macOS Accessibility (AX)' if platform.system() == 'Darwin' else ('Windows UI Automation (UIA)' if platform.system() == 'Windows' else 'Linux (X11/Wayland)')}"
    )
    print(f"LLM base URL: {cfg.base_url}")
    print(f"LLM model: {cfg.model}")
    if cfg.api_key:
        print("LLM: configured (API key set)")
    elif _is_loopback_base_url(cfg.base_url):
        print("LLM: configured (local endpoint; no API key needed)")
    else:
        print("LLM: not configured. Set LLM_API_KEY in ~/.oxearth/.env for a hosted provider.")
        print("For local Ollama, set LLM_BASE_URL=http://127.0.0.1:11434/v1 and LLM_MODEL to an installed model.")
    print(
        f"Savings ledger: {ledger['total_replays']} replays | "
        f"{ledger['llm_calls_avoided']} LLM calls avoided | "
        f"{ledger['time_saved_ms'] / 1000:.1f}s saved | "
        f"{ledger['total_heals']} self-heals"
    )
    return 0


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(
        prog="oxearth",
        description="OxEarth — Native macOS AI companion with parallel browser tasks, quiet screen watches, and local habit memory.",
    )
    p.add_argument("--version", action="version", version=f"oxearth {__version__}")
    sub = p.add_subparsers(dest="cmd", required=True)

    def add_llm_flags(sp: argparse.ArgumentParser, offline_group: Optional[Any] = None) -> None:
        sp.add_argument("--api-key", help="Model provider or OpenAI-compatible API key")
        sp.add_argument("--base-url", help="Model provider or OpenAI-compatible base URL")
        sp.add_argument("--model", help="Model ID")
        (offline_group or sp).add_argument("--offline-demo", action="store_true", help="Use the offline demo planner")

    sp_run = sub.add_parser("run", help="Run an AI task and save it as a workflow")
    sp_run.add_argument("prompt", nargs="?", help="What you want OxEarth to do")
    sp_run.add_argument("--voice", help="Audio file for the configured speech-to-text endpoint")
    sp_run.add_argument("--name", help="Workflow slug name")
    sp_run.add_argument("--url", help="Starting URL for browser lane")
    sp_run.add_argument("--lane", choices=["browser", "desktop"], default="browser", help="Where to run the task")
    sp_run.add_argument("--out", help="Output .oxflow.yaml path")
    sp_run.add_argument("--cdp", help="Attach to existing Chrome/Edge over CDP")
    sp_run.add_argument("--headless", action="store_true", help="Run the browser without a visible window")
    sp_run.add_argument("--allow-loopback", action="store_true", help="Permit 127.0.0.1 / localhost browser targets")
    sp_run.add_argument("--max-steps", type=_positive_int, default=12, help="Maximum AI planning steps")
    sp_run.add_argument("--input", type=_key_value, action="append", help="Parameterize workflow inputs as key=value")
    sp_run.add_argument("--yes", action="store_true", help="Skip eligible confirmation prompts")
    add_llm_flags(sp_run)
    sp_run.set_defaults(func=_cmd_run)

    sp_rep = sub.add_parser("replay", help="Replay a saved workflow with optional AI repair")
    sp_rep.add_argument("flow", help="Path to .oxflow.yaml")
    sp_rep.add_argument("--url", help="Override goto URL")
    sp_rep.add_argument("--var", type=_key_value, action="append", help="Override a flow variable as key=value")
    sp_rep.add_argument("--cdp", help="Attach to existing Chrome/Edge over CDP")
    sp_rep.add_argument("--headless", action="store_true", help="Run the browser without a visible window")
    sp_rep.add_argument("--allow-loopback", action="store_true", help="Permit 127.0.0.1 / localhost browser targets")
    sp_rep.add_argument("--no-heal", action="store_true", help="Disable AI self-healing on selector drift")
    sp_rep.add_argument("--dry-run", action="store_true", help="Print steps & safety badges without executing")
    sp_rep.add_argument("--yes", action="store_true", help="Skip eligible confirmation prompts")
    add_llm_flags(sp_rep)
    sp_rep.set_defaults(func=_cmd_replay)

    sp_ins = sub.add_parser("inspect", help="View workflow steps, safety checks, and repair history")
    sp_ins.add_argument("flow", help="Path to .oxflow.yaml")
    sp_ins.set_defaults(func=_cmd_inspect)

    sp_sch = sub.add_parser("schedule", help="Replay a workflow at a regular interval")
    sp_sch.add_argument("flow", help="Path to .oxflow.yaml")
    sp_sch.add_argument("--every", default="60s", help="Interval like 30s, 5m, 1h")
    sp_sch.add_argument("--count", type=_positive_int, default=0, help="Stop after N runs; omit to keep running")
    sp_sch.add_argument("--url", help="Override goto URL")
    sp_sch.add_argument("--var", type=_key_value, action="append", help="Override a flow variable as key=value")
    sp_sch.add_argument("--cdp", help="Attach to existing Chrome/Edge over CDP")
    sp_sch.add_argument("--headless", action="store_true", help="Run the browser without a visible window")
    sp_sch.add_argument("--allow-loopback", action="store_true", help="Permit localhost browser targets")
    sp_sch.add_argument("--no-heal", action="store_true", help="Disable AI repair")
    sp_sch.add_argument("--yes", action="store_true", help="Skip eligible confirmation prompts")
    add_llm_flags(sp_sch)
    sp_sch.set_defaults(func=_cmd_schedule)

    sp_wat = sub.add_parser("watch", help="Watch a web page and optionally replay a workflow on change")
    sp_wat.add_argument("--url", required=True, help="URL to monitor")
    sp_wat.add_argument("--every", default="10s", help="Polling interval")
    sp_wat.add_argument("--contains", help="Trigger when page contains text")
    sp_wat.add_argument("--not-contains", help="Trigger when text disappears")
    sp_wat.add_argument("--on-change", action="store_true", help="Trigger on visible DOM snapshot change")
    sp_wat.add_argument("--flow", help="Optional .oxflow.yaml to replay when triggered")
    sp_wat.add_argument("--var", type=_key_value, action="append", help="Override a flow variable as key=value")
    sp_wat.add_argument("--max-checks", type=int, default=0, help="Stop after N checks (0 means no limit)")
    sp_wat.add_argument("--cdp", help="Attach to existing Chrome/Edge over CDP")
    sp_wat.add_argument("--headless", action="store_true", help="Run the browser without a visible window")
    sp_wat.add_argument("--allow-loopback", action="store_true", help="Permit localhost browser targets")
    sp_wat.add_argument("--no-heal", action="store_true", help="Disable AI repair")
    sp_wat.add_argument("--yes", action="store_true", help="Skip eligible confirmation prompts")
    add_llm_flags(sp_wat)
    sp_wat.set_defaults(func=_cmd_watch)

    sp_ui = sub.add_parser("ui", help="Open the local Studio and voice command bar")
    sp_ui.add_argument("--port", type=_port, default=8769, help="Local Studio port")
    sp_ui.add_argument("--flows-dir", default="flows", help="Directory for saved workflows")
    sp_ui.add_argument("--no-open", action="store_true", help="Do not launch a browser window")
    sp_ui.set_defaults(func=_cmd_ui)

    sp_srv = sub.add_parser("serve", help="Start the local WebSocket server for OxEarth.app")
    sp_srv.add_argument("--port", type=_serve_port, default=8770, help="Local WebSocket port (0 for ephemeral)")
    sp_srv.add_argument("--flows-dir", default="flows", help="Directory for saved workflows")
    sp_srv.add_argument("--exit-on-eof", action="store_true", help="Exit cleanly when parent app closes stdin")
    sp_srv.set_defaults(func=_cmd_serve)

    sp_mcp = sub.add_parser("mcp", help="Start the stdio MCP server")
    sp_mcp.add_argument("--print-config", action="store_true", help="Print example MCP client configuration")
    sp_mcp.add_argument("--flows-dir", default="flows", help="Directory for saved workflows")
    sp_mcp.set_defaults(func=_cmd_mcp)

    sp_demo = sub.add_parser("demo", help="Try workflow recording, replay, and automatic repair")
    sp_demo.add_argument("--headless", action="store_true", help="Run the browser without a visible window")
    demo_mode = sp_demo.add_mutually_exclusive_group()
    demo_mode.add_argument("--live-llm", action="store_true", help="Use the configured LLM")
    sp_demo.add_argument("--visual-delay", type=int, default=350, help="Delay between visible steps in milliseconds")
    sp_demo.add_argument("--out", help="Where to save the compiled demo flow")
    add_llm_flags(sp_demo, offline_group=demo_mode)
    sp_demo.set_defaults(func=_cmd_demo)

    sp_doc = sub.add_parser("doctor", help="Check local setup and LLM configuration")
    sp_doc.set_defaults(func=_cmd_doctor)

    sp_quit = sub.add_parser("quit", help="Cleanly stop any running OxEarth app and local brain")
    sp_quit.set_defaults(func=_cmd_quit)

    return p


def _cmd_quit(_args: argparse.Namespace) -> int:
    import os
    import signal
    import subprocess

    my_pids = {os.getpid(), os.getppid()}
    stopped = []
    failed = []
    try:
        out = subprocess.check_output(["ps", "-axo", "pid=,comm=,args="], text=True, stderr=subprocess.DEVNULL)
    except Exception as exc:
        print(f"Could not inspect running processes: {exc}", file=sys.stderr)
        return 1
    for line in out.splitlines():
        parts = line.strip().split(None, 2)
        if len(parts) < 3 or not parts[0].isdigit():
            continue
        pid = int(parts[0])
        if pid in my_pids:
            continue
        comm = Path(parts[1]).name
        cmdline = parts[2]
        is_app = comm == "OxEarthApp"
        is_brain = comm.startswith(("python", "Python", "oxearth")) and ("oxearth" in cmdline and " serve" in cmdline)
        if not (is_app or is_brain):
            continue
        try:
            os.kill(pid, signal.SIGTERM)
            stopped.append(pid)
        except OSError as exc:
            failed.append((pid, exc))
    if failed:
        for pid, exc in failed:
            print(f"Failed to stop PID {pid}: {exc}", file=sys.stderr)
        return 1
    if stopped:
        print(f"Stopped OxEarth ({len(stopped)} process(es): {', '.join(str(p) for p in stopped)}).")
    else:
        print("OxEarth is not currently running.")
    return 0


def main(argv: Optional[List[str]] = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    if args.cmd == "watch" and not (str(args.contains or "").strip() or args.on_change):
        parser.error("watch requires --contains or --on-change")
    return int(args.func(args))


if __name__ == "__main__":
    raise SystemExit(main())
