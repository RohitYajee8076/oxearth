from __future__ import annotations

import hashlib
from pathlib import Path
import re
import time
from typing import Any, Callable, Dict, Optional, Tuple

from oxearth.lanes.browser import BrowserLane
from oxearth.runner import FlowRunner
from oxearth.schema import FlowStep
from oxearth.security.gate import validate_destination_url


def parse_duration_seconds(spec: str) -> float:
    spec = spec.strip().lower()
    m = re.fullmatch(r"(\d+(?:\.\d+)?)\s*(ms|s|m|h)?", spec)
    if not m:
        raise ValueError(f"Invalid duration {spec!r}. Use e.g. '10s', '5m', '1h'.")
    val = float(m.group(1))
    unit = m.group(2) or "s"
    if val <= 0:
        raise ValueError("Duration must be greater than 0.")
    mult = {"ms": 0.001, "s": 1.0, "m": 60.0, "h": 3600.0}[unit]
    return val * mult


def run_schedule(
    flow_path: Path,
    every_seconds: float,
    runner: FlowRunner,
    llm: Optional[Any] = None,
    count: int = 0,
    variables: Optional[Dict[str, str]] = None,
    override_url: Optional[str] = None,
    auto_confirm: bool = False,
    log: Callable[[str], None] = print,
) -> int:
    """Run a compiled .oxflow.yaml on a recurring schedule, with optional self-healing."""
    runs = 0
    while True:
        runs += 1
        log(f"[schedule] Run #{runs} of {flow_path.name}...")
        res = runner.replay(
            flow_path=flow_path,
            llm=llm,
            self_heal=llm is not None,
            override_url=override_url,
            variables=variables,
            auto_confirm=auto_confirm,
        )
        log(f"[schedule] Run #{runs} done: {res.summary}")
        if count > 0 and runs >= count:
            return runs
        time.sleep(every_seconds)


def watch_page_and_trigger(
    url: str,
    browser: BrowserLane,
    interval_seconds: float,
    contains: Optional[str] = None,
    not_contains: Optional[str] = None,
    on_change: bool = False,
    max_checks: int = 0,
    on_trigger: Optional[Callable[[Dict[str, Any]], Any]] = None,
    log: Callable[[str], None] = print,
) -> bool:
    """Watch an origin-validated web page for text/change conditions and trigger a compiled flow."""
    if not contains and not not_contains and not on_change:
        raise ValueError("Specify at least one trigger: contains, not_contains, or on_change.")

    validate_destination_url(
        url,
        allowed_origins=browser.allowed_origins or None,
        allow_loopback=browser.allow_loopback,
        allow_private_network=browser.allow_private_network,
    )

    checks = 0
    baseline_hash: Optional[Tuple[str, str]] = None
    goto_step = FlowStep(id="watch_goto", lane="browser", action="goto", intent=f"Watch {url}", value=url)
    while True:
        checks += 1
        # Execute via browser.execute_step so origin, network route, and post-redirect checks run on every poll
        browser.execute_step(goto_step, badge_mode="replay")
        snap = browser.snapshot()
        text_blob = " ".join(
            [
                str(snap.get("title", "")),
                str(snap.get("status_text", "")),
                " ".join(snap.get("headings", [])),
                str(snap.get("visible_text", "")),
            ]
        )

        triggered = False
        reason = ""
        if contains and contains.lower() in text_blob.lower():
            triggered = True
            reason = f"matched text {contains!r}"
        elif not_contains and not_contains.lower() not in text_blob.lower():
            triggered = True
            reason = f"text {not_contains!r} disappeared"
        elif on_change:
            text_hash = hashlib.sha256(text_blob.encode("utf-8")).hexdigest()
            cur_hash = (str(snap.get("frame_hash") or ""), text_hash)
            if baseline_hash is None:
                baseline_hash = cur_hash
            elif cur_hash != baseline_hash:
                triggered = True
                reason = "visible DOM snapshot changed"

        if triggered:
            log(f"[watch] Trigger fired on check #{checks} ({reason})!")
            if on_trigger is not None:
                on_trigger(snap)
            return True

        log(f"[watch] Check #{checks}: waiting...")
        if max_checks > 0 and checks >= max_checks:
            return False
        time.sleep(interval_seconds)
