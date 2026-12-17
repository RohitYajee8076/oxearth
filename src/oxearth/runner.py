from __future__ import annotations

from dataclasses import dataclass, field
from pathlib import Path
from threading import Event
import time
from typing import Any, Callable, Dict, List, Optional
import uuid

from oxearth.lanes.browser import BrowserLane, TargetNotFoundError
from oxearth.lanes.desktop import DesktopLane
from oxearth.savings import SavingsLedger
from oxearth.schema import Flow, FlowStep, Postcondition, Target, render_template, utc_now_iso
from oxearth.security.gate import SafetyGate, SecurityPolicyError, canonical_origin, is_secret_surface
from oxearth.security.redactor import SecretRedactor
from oxearth.security.runtime import safe_write_flow_in_dir


ConfirmCallback = Callable[[FlowStep, str], bool]
LogCallback = Callable[[str], None]
EventCallback = Callable[[Dict[str, Any]], None]


class WorkflowCancelled(RuntimeError):
    pass


@dataclass
class RunResult:
    mode: str  # "compile" | "replay"
    flow: Flow
    flow_path: Path
    elapsed_ms: int
    llm_calls: int
    steps_executed: int
    completed: bool = True
    healed_steps: List[str] = field(default_factory=list)
    postcondition_states: Dict[str, str] = field(default_factory=dict)
    summary: str = ""
    outputs: List[str] = field(default_factory=list)


def _default_confirm(step: FlowStep, reason: str) -> bool:
    try:
        ans = input(f"[OXEARTH SAFETY GATE] {step.id} ({step.action}: {step.intent}) — {reason}. Approve once? [y/N]: ")
    except (EOFError, KeyboardInterrupt):
        return False
    return ans.strip().lower() in ("y", "yes")


class FlowRunner:
    """Runs AI tasks once, compiles them to .oxflow.yaml, replays for $0, verifies postconditions, and self-heals."""

    def __init__(
        self,
        browser: Optional[BrowserLane] = None,
        desktop: Optional[DesktopLane] = None,
        gate: Optional[SafetyGate] = None,
        redactor: Optional[SecretRedactor] = None,
        log: Optional[LogCallback] = None,
        on_event: Optional[EventCallback] = None,
        ledger: Optional[SavingsLedger] = None,
        cancel_event: Optional[Event] = None,
    ):
        self.browser = browser or BrowserLane()
        self.desktop = desktop or DesktopLane()
        self.gate = gate or SafetyGate(
            allowed_origins=self.browser.allowed_origins,
            blocked_origins=self.browser.blocked_origins,
            allow_loopback=self.browser.allow_loopback,
            allow_private_network=self.browser.allow_private_network,
        )
        self.redactor = redactor or SecretRedactor.from_environment()
        self.log = log or (lambda _msg: None)
        self.on_event = on_event or (lambda _evt: None)
        self.ledger = ledger or SavingsLedger()
        self._cancel_event = cancel_event

    def _check_cancelled(self) -> None:
        if self._cancel_event is not None and self._cancel_event.is_set():
            raise WorkflowCancelled("Workflow cancelled.")

    def _safe_log(self, msg: str) -> None:
        self.log(self.redactor.redact(msg))

    def _emit(self, event_type: str, **payload: Any) -> None:
        safe_payload = self.redactor.redact_obj({"type": event_type, **payload})
        self.on_event(safe_payload)

    def _exec_lane(self, step: FlowStep, badge_mode: str = "replay") -> str:
        if step.lane == "desktop":
            return self.desktop.execute_step(step)
        if step.lane == "browser":
            return self.browser.execute_step(step, badge_mode=badge_mode)
        raise SecurityPolicyError(f"Unsupported execution lane: {step.lane!r}")

    def _snapshot_lane(self, lane: str, app_name: str = "") -> Dict[str, Any]:
        if lane == "desktop":
            return self.desktop.snapshot(app_name=app_name)
        if lane == "browser":
            return self.browser.snapshot()
        raise SecurityPolicyError(f"Unsupported snapshot lane: {lane!r}")

    def _authorize_and_dispatch(
        self,
        run_id: str,
        step: FlowStep,
        badge_mode: str,
        origin: str,
        frame_hash: str,
        auto_confirm: bool,
        confirm_cb: Optional[ConfirmCallback],
        is_healed: bool = False,
    ) -> str:
        """Fail-closed evaluation + TTL-bounded approval issued BEFORE user prompt + fresh live frame_hash check."""
        self._check_cancelled()
        verdict = self.gate.evaluate(
            run_id=run_id,
            step=step,
            origin=origin,
            frame_hash=frame_hash,
            is_healed=is_healed,
        )
        step.risk = verdict.risk
        step.confirm = verdict.requires_confirm

        ticket_nonce: Optional[str] = None
        if verdict.requires_confirm:
            # Issue server-side TTL ticket BEFORE invoking confirm_cb so TTL bounds human wait time
            ticket = self.gate.issue_approval(verdict)
            ticket_nonce = ticket.nonce
            bypass_allowed = auto_confirm and verdict.allow_auto_confirm
            if not bypass_allowed:
                cb = confirm_cb or _default_confirm
                approved = False
                try:
                    self._check_cancelled()
                    allow = cb(step, verdict.reason)
                    self._check_cancelled()
                    approved = bool(allow)
                finally:
                    if not approved:
                        self.gate.revoke_approval(ticket_nonce)
                if not approved:
                    raise SecurityPolicyError(f"Blocked by OxEarth safety gate on {step.id}: {verdict.reason}")

        # Re-snapshot live origin + frame_hash immediately before consuming approval (closes TOCTOU!)
        if step.lane == "browser" and step.action != "goto":
            live_origin = self.browser.current_origin()
            live_frame_hash = (
                str(self.browser.snapshot().get("frame_hash") or "")
                if ticket_nonce is not None
                else frame_hash
            )
        elif step.action == "goto" and step.value:
            live_origin = canonical_origin(str(step.value))
            live_frame_hash = frame_hash
        else:
            live_origin = origin
            live_frame_hash = frame_hash

        if ticket_nonce is not None:
            self.gate.consume_approval(
                ticket_nonce=ticket_nonce,
                run_id=run_id,
                step=step,
                origin=live_origin,
                frame_hash=live_frame_hash,
            )

        self._check_cancelled()
        return self._exec_lane(step, badge_mode=badge_mode)

    def _sanitize_flow_for_persistence(self, flow: Flow) -> None:
        """Never persist credential-classified step values or secret default inputs into .oxflow.yaml."""
        for k in list(flow.inputs.keys()):
            if is_secret_surface(k):
                flow.inputs[k] = ""
        for st in flow.steps:
            if st.value is not None:
                surface = " ".join(
                    filter(
                        None,
                        [
                            st.intent,
                            st.target.name if st.target else None,
                            st.target.label if st.target else None,
                            st.target.placeholder if st.target else None,
                            st.target.test_id if st.target else None,
                        ],
                    )
                )
                if is_secret_surface(surface) and not (st.value.startswith("{{") and st.value.endswith("}}")):
                    st.value = ""

    def run_and_compile(
        self,
        prompt: str,
        flow_name: str,
        out_path: Path,
        llm: Any,
        start_url: Optional[str] = None,
        default_lane: str = "browser",
        allowed_lanes: Optional[List[str]] = None,
        max_steps: int = 12,
        inputs: Optional[Dict[str, str]] = None,
        auto_confirm: bool = False,
        confirm_cb: Optional[ConfirmCallback] = None,
    ) -> RunResult:
        self._check_cancelled()
        run_id = uuid.uuid4().hex[:12]
        t0 = time.perf_counter()
        start_calls = getattr(llm, "call_count", 0)
        steps: List[FlowStep] = []
        history: List[Dict[str, Any]] = []
        outputs: List[str] = []
        observed_origins: List[str] = []
        permitted_lanes = set(allowed_lanes or [default_lane])

        self._emit("run_start", mode="compile", prompt=prompt, flow_name=flow_name)

        def _record_live_origin() -> None:
            if default_lane == "browser" or "browser" in permitted_lanes:
                try:
                    cur = self.browser.current_origin()
                except Exception:
                    cur = ""
                if cur and cur not in observed_origins:
                    observed_origins.append(cur)

        if start_url:
            origin = canonical_origin(start_url)
            observed_origins.append(origin)
            goto_step = FlowStep(
                id="step_1",
                lane="browser",
                action="goto",
                intent=f"Open {start_url}",
                value=start_url,
                postcondition=Postcondition(origin=origin),
            )
            res = self._authorize_and_dispatch(
                run_id=run_id,
                step=goto_step,
                badge_mode="ai",
                origin=origin,
                frame_hash="",
                auto_confirm=auto_confirm,
                confirm_cb=confirm_cb,
            )
            _record_live_origin()
            steps.append(goto_step)
            safe_res = self.redactor.redact(res)
            history.append({"id": goto_step.id, "action": "goto", "value": start_url, "result": safe_res})
            outputs.append(safe_res)
            self._safe_log(f"  [browser] goto {start_url}")
            self._emit("step_done", step=goto_step.to_dict(), result=safe_res, mode="ai")

        final_summary = ""
        completed = False
        for _ in range(max_steps):
            self._check_cancelled()
            pre_snap = self._snapshot_lane(default_lane)
            origin = self.browser.current_origin() if default_lane == "browser" else ""
            frame_hash = str(pre_snap.get("frame_hash") or "")
            self._emit("planning", step_num=len(steps) + 1)

            plan = llm.plan_next_step(goal=prompt, history=self.redactor.redact_obj(history), snapshot=pre_snap)
            self._check_cancelled()
            if plan.get("done"):
                final_summary = str(plan.get("summary") or "Task completed.")
                completed = True
                break

            step_id = f"step_{len(steps) + 1}"
            target = Target.from_dict(plan.get("target"))
            lane = str(plan.get("lane") or default_lane)
            if lane not in permitted_lanes:
                raise SecurityPolicyError(
                    f"Blocked LLM lane escalation to {lane!r} (allowed lanes: {sorted(permitted_lanes)})."
                )
            action = str(plan.get("action") or "click")
            raw_val = plan.get("value")
            step = FlowStep(
                id=step_id,
                lane=lane,
                action=action,
                intent=str(plan.get("intent") or plan.get("summary") or ""),
                target=target,
                value=None if raw_val is None else str(raw_val),
            )
            res = self._authorize_and_dispatch(
                run_id=run_id,
                step=step,
                badge_mode="ai",
                origin=origin,
                frame_hash=frame_hash,
                auto_confirm=auto_confirm,
                confirm_cb=confirm_cb,
            )
            if lane == "browser":
                _record_live_origin()
                if action == "click":
                    post_snap = self.browser.snapshot()
                    if post_snap.get("status_text") and post_snap.get("status_text") != pre_snap.get("status_text"):
                        step.postcondition = Postcondition(status_changed=True)

            steps.append(step)
            safe_res = self.redactor.redact(res)
            history.append(
                {
                    "id": step.id,
                    "action": step.action,
                    "value": "[MASKED]" if action == "fill" else (step.value or (step.target.name if step.target else None)),
                    "result": safe_res,
                }
            )
            outputs.append(safe_res)
            self._safe_log(f"  [{step.lane}] {step.action} -> {safe_res}")
            self._emit("step_done", step=step.to_dict(), result=safe_res, mode="ai")

        self._check_cancelled()
        elapsed_ms = max(1, int((time.perf_counter() - t0) * 1000))
        llm_calls = getattr(llm, "call_count", 0) - start_calls

        recorded_inputs = dict(inputs or {})
        if recorded_inputs:
            for st in steps:
                if st.value:
                    for k, v in recorded_inputs.items():
                        if v and st.value == v:
                            st.value = "{{" + k + "}}"
                            break

        if not completed and not final_summary:
            final_summary = f"Incomplete: reached max_steps ({max_steps}) before model reported completion."

        flow = Flow(
            name=flow_name,
            completed=completed,
            description=self.redactor.redact(final_summary or prompt),
            source_prompt=self.redactor.redact(prompt),
            start_url=start_url,
            allowed_origins=observed_origins,
            inputs=recorded_inputs,
            steps=steps,
            stats={
                "ai_run_ms": elapsed_ms,
                "ai_llm_calls": llm_calls,
                "last_replay_ms": None,
                "total_replays": 0,
                "total_heals": 0,
            },
        )
        self._sanitize_flow_for_persistence(flow)
        safe_write_flow_in_dir(out_path.parent, out_path.name, flow.to_yaml())
        self.ledger.record_compile(llm_calls=llm_calls)
        summary = final_summary if completed else f"INCOMPLETE ({len(steps)} steps saved to {out_path}): {final_summary}"
        self._emit(
            "run_done",
            mode="compile",
            completed=completed,
            flow_path=str(out_path),
            elapsed_ms=elapsed_ms,
            llm_calls=llm_calls,
            steps_executed=len(steps),
            summary=summary,
        )
        return RunResult(
            mode="compile",
            flow=flow,
            flow_path=out_path,
            elapsed_ms=elapsed_ms,
            llm_calls=llm_calls,
            steps_executed=len(steps),
            completed=completed,
            summary=summary,
            outputs=outputs,
        )

    def replay(
        self,
        flow_path: Path,
        llm: Optional[Any] = None,
        self_heal: bool = True,
        override_url: Optional[str] = None,
        variables: Optional[Dict[str, str]] = None,
        dry_run: bool = False,
        auto_confirm: bool = False,
        confirm_cb: Optional[ConfirmCallback] = None,
        flow_override: Optional[Flow] = None,
        allow_partial: bool = False,
    ) -> RunResult:
        self._check_cancelled()
        run_id = uuid.uuid4().hex[:12]
        flow = flow_override if flow_override is not None else Flow.load(flow_path)
        if not flow.completed and not allow_partial:
            raise ValueError("Refusing to replay incomplete workflow (pass allow_partial=True to override).")
        merged_vars = dict(flow.inputs)
        if variables:
            merged_vars.update(variables)

        t0 = time.perf_counter()
        start_calls = getattr(llm, "call_count", 0) if llm is not None else 0
        healed_steps: List[str] = []
        post_states: Dict[str, str] = {}
        outputs: List[str] = []
        mutated = False

        # Compute effective origin allowlist from flow.allowed_origins (intersected with caller allowlist!)
        prev_gate_origins = list(self.gate.allowed_origins)
        prev_browser_origins = list(self.browser.allowed_origins)
        effective_origins: List[str] = []
        if flow.allowed_origins:
            flow_set = {canonical_origin(o) for o in flow.allowed_origins}
            if override_url:
                rendered_override = render_template(override_url, merged_vars) or override_url
                flow_set.add(canonical_origin(rendered_override))
            if prev_gate_origins:
                caller_set = {canonical_origin(o) for o in prev_gate_origins}
                intersection = sorted(flow_set & caller_set)
                if not intersection:
                    raise SecurityPolicyError(
                        f"Disjoint origin policy: flow origins {sorted(flow_set)} have no overlap with caller allowed_origins {sorted(caller_set)}."
                    )
                effective_origins = intersection
            else:
                effective_origins = sorted(flow_set)
        else:
            effective_origins = list(prev_gate_origins)

        self.gate.allowed_origins = list(effective_origins)
        self.browser.allowed_origins = list(effective_origins)

        self._emit("run_start", mode="replay", flow_name=flow.name, flow_path=str(flow_path))
        applied_override = False

        try:
            for step in flow.steps:
                self._check_cancelled()
                run_step = FlowStep.from_dict(step.to_dict())
                if override_url and not applied_override and run_step.action == "goto" and run_step.lane == "browser":
                    rendered_override = render_template(override_url, merged_vars) or override_url
                    run_step.value = rendered_override
                    if run_step.postcondition and run_step.postcondition.origin:
                        run_step.postcondition.origin = canonical_origin(rendered_override)
                    applied_override = True
                elif run_step.value is not None:
                    run_step.value = render_template(run_step.value, merged_vars)

                if run_step.target:
                    run_step.target = run_step.target.render(merged_vars)
                if run_step.postcondition:
                    run_step.postcondition = run_step.postcondition.render(merged_vars)

                if dry_run:
                    verdict = self.gate.evaluate(
                        run_id=run_id,
                        step=run_step,
                        origin=canonical_origin(run_step.value) if run_step.action == "goto" and run_step.value else "",
                    )
                    badge = "CONFIRM" if verdict.requires_confirm else "SAFE"
                    msg = f"[DRY-RUN:{badge}] {run_step.id}: {run_step.lane}.{run_step.action} ({run_step.target.summary() if run_step.target else run_step.value})"
                    outputs.append(msg)
                    self._safe_log("  " + msg)
                    self._emit("step_done", step=run_step.to_dict(), result=msg, mode="dry-run")
                    continue

                app_name = run_step.target.app if run_step.target and run_step.target.app else ""
                pre_snap = (
                    self._snapshot_lane(run_step.lane, app_name=app_name)
                    if run_step.action != "goto"
                    else {"url": "", "status_text": "", "frame_hash": ""}
                )
                origin = (
                    canonical_origin(run_step.value)
                    if run_step.action == "goto" and run_step.value
                    else (self.browser.current_origin() if run_step.lane == "browser" else "")
                )
                frame_hash = str(pre_snap.get("frame_hash") or "")

                try:
                    res = self._authorize_and_dispatch(
                        run_id=run_id,
                        step=run_step,
                        badge_mode="replay",
                        origin=origin,
                        frame_hash=frame_hash,
                        auto_confirm=auto_confirm,
                        confirm_cb=confirm_cb,
                    )
                    if run_step.lane == "browser" and run_step.postcondition:
                        state = self.browser.verify_postcondition(run_step.postcondition, pre_snap, step=run_step)
                        post_states[run_step.id] = state
                        if state != "verified":
                            self._emit("postcondition_failed", step_id=run_step.id, state=state)
                            raise RuntimeError(
                                f"Postcondition {state!r} on {run_step.id} — halting without blind retry."
                            )
                    safe_res = self.redactor.redact(res)
                    outputs.append(safe_res)
                    self._safe_log(f"  [replay:{run_step.id}] {safe_res}")
                    self._emit("step_done", step=run_step.to_dict(), result=safe_res, mode="replay")
                except TargetNotFoundError as err:
                    self._check_cancelled()
                    if not self_heal or llm is None:
                        raise
                    self._safe_log(f"  [drift:{step.id}] UI changed. Waking AI to self-heal this step...")
                    self._emit("drift", step_id=step.id, error=str(err))
                    snap = self._snapshot_lane(step.lane, app_name=app_name)
                    healed = llm.heal_step(step=run_step, error=str(err), snapshot=snap)
                    if not isinstance(healed, dict) or not healed.get("found") or not isinstance(healed.get("target"), dict):
                        raise TargetNotFoundError(
                            f"Self-heal failed closed on {step.id}: {healed.get('reason', 'no unambiguous match') if isinstance(healed, dict) else 'invalid reply'}"
                        ) from err

                    new_target = Target.from_dict(healed["target"])
                    if new_target is None:
                        raise TargetNotFoundError(f"Self-heal returned empty target for {step.id}.") from err

                    old_summary = step.target.summary() if step.target else "<none>"
                    reason = str(healed.get("reason", ""))
                    run_step.target = new_target

                    fresh_origin = self.browser.current_origin() if step.lane == "browser" else ""
                    fresh_hash = str(snap.get("frame_hash") or "")
                    res = self._authorize_and_dispatch(
                        run_id=run_id,
                        step=run_step,
                        badge_mode="healed",
                        origin=fresh_origin,
                        frame_hash=fresh_hash,
                        auto_confirm=auto_confirm,
                        confirm_cb=confirm_cb,
                        is_healed=True,
                    )
                    if run_step.lane == "browser" and run_step.postcondition:
                        state = self.browser.verify_postcondition(run_step.postcondition, snap, step=run_step)
                        post_states[run_step.id] = state
                        if state != "verified":
                            raise RuntimeError(
                                f"Healed target returned postcondition={state!r} on {run_step.id}; refusing to persist unverified patch."
                            )

                    # Persist healed target and updated risk/confirm ONLY after verified success
                    step.target = new_target
                    step.risk = run_step.risk
                    step.confirm = run_step.confirm
                    step.healed_count += 1
                    mutated = True

                    diff_str = f"{step.id}: {old_summary} -> {new_target.summary()} ({reason})"
                    healed_steps.append(diff_str)
                    flow.heal_history.append(
                        {
                            "timestamp": utc_now_iso(),
                            "step_id": step.id,
                            "old_target": old_summary,
                            "new_target": new_target.summary(),
                            "reason": reason,
                        }
                    )
                    safe_res = self.redactor.redact(res)
                    outputs.append(safe_res)
                    self._safe_log(f"  [healed:{step.id}] {safe_res} — patched {flow_path.name}")
                    self._emit(
                        "healed",
                        step_id=step.id,
                        old_target=old_summary,
                        new_target=new_target.summary(),
                        reason=reason,
                        result=safe_res,
                    )
        finally:
            self.gate.allowed_origins = prev_gate_origins
            self.browser.allowed_origins = prev_browser_origins

        self._check_cancelled()
        elapsed_ms = max(1, int((time.perf_counter() - t0) * 1000))
        llm_calls = (getattr(llm, "call_count", 0) - start_calls) if llm is not None else 0

        if not dry_run:
            # Persist flow file ONLY when mutated (self-healed) to keep git diffs clean on normal replays!
            if mutated:
                flow.stats["last_replay_ms"] = elapsed_ms
                flow.stats["total_heals"] = int(flow.stats.get("total_heals", 0)) + len(healed_steps)
                self._sanitize_flow_for_persistence(flow)
                safe_write_flow_in_dir(flow_path.parent, flow_path.name, flow.to_yaml())
            ai_ms = int(flow.stats.get("ai_run_ms") or elapsed_ms)
            ai_calls = int(flow.stats.get("ai_llm_calls") or max(1, len(flow.steps)))
            self.ledger.record_replay(
                ai_baseline_ms=ai_ms,
                ai_baseline_calls=ai_calls,
                replay_ms=elapsed_ms,
                llm_calls_used=llm_calls,
                healed_count=len(healed_steps),
            )

        summary = (
            f"Replayed {len(flow.steps)} steps in {elapsed_ms} ms "
            f"({llm_calls} LLM calls, {len(healed_steps)} self-healed)."
        )
        self._emit(
            "run_done",
            mode="replay",
            flow_path=str(flow_path),
            elapsed_ms=elapsed_ms,
            llm_calls=llm_calls,
            healed_steps=healed_steps,
            summary=summary,
        )
        return RunResult(
            mode="replay",
            flow=flow,
            flow_path=flow_path,
            elapsed_ms=elapsed_ms,
            llm_calls=llm_calls,
            steps_executed=len(flow.steps),
            healed_steps=healed_steps,
            postcondition_states=post_states,
            summary=summary,
            outputs=outputs,
        )
