from __future__ import annotations

import base64
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import threading
import httpx
import pytest
from playwright.sync_api import sync_playwright

from oxearth.automation import parse_duration_seconds, run_schedule, watch_page_and_trigger
from oxearth.demo_server import DemoServer
from oxearth.instant import match_instant_command
from oxearth.lanes.browser import BrowserLane
from oxearth.lanes.desktop import _to_sendkeys
from oxearth.llm import LLMConfig, OfflineDemoLLM
from oxearth.mcp_server import handle_rpc_request
from oxearth.runner import FlowRunner
from oxearth.savings import SavingsLedger
from oxearth.schema import Flow, FlowStep, Target, render_template
from oxearth.security.gate import SafetyGate, SecurityPolicyError, validate_destination_url
from oxearth.security.redactor import SecretRedactor
from oxearth.security.runtime import (
    RuntimeSecurityError,
    compute_owner_proof,
    ensure_private_runtime_root,
    generate_owner_token,
    safe_read_flow_in_dir,
    safe_write_flow_in_dir,
    verify_owner_proof,
)
from oxearth.server.ws_brain import BrainSession
from oxearth.studio import StudioState, _make_handler


REPO_ROOT = Path(__file__).resolve().parents[1]


def test_llm_config_env_precedence_and_validation(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr("oxearth.llm._read_dotenv_dict", lambda: {})
    for key in (
        "LITELLM_API_KEY",
        "LITELLM_BASE_URL",
        "LITELLM_MODEL",
        "OPENAI_API_KEY",
        "OPENAI_BASE_URL",
        "OXEARTH_MODEL",
    ):
        monkeypatch.delenv(key, raising=False)
    monkeypatch.setenv("LLM_PROVIDER", "openai_compatible")
    monkeypatch.setenv("LLM_API_KEY", "unit-key")
    monkeypatch.setenv("LLM_BASE_URL", "https://example.test/v1/")
    monkeypatch.setenv("LLM_MODEL", "example-flash")
    monkeypatch.setenv("LLM_TIMEOUT_SECONDS", "90")

    cfg = LLMConfig.from_env()
    assert (cfg.api_key, cfg.base_url, cfg.model, cfg.timeout_s) == (
        "unit-key",
        "https://example.test/v1",
        "example-flash",
        90.0,
    )
    # Empty env var falls back cleanly to default instead of crashing
    monkeypatch.setenv("LLM_TIMEOUT_SECONDS", "")
    assert LLMConfig.from_env().timeout_s == 45.0

    # Never pair a parent-shell API key OR explicit --api-key with an untrusted cwd .env base_url
    monkeypatch.setattr("oxearth.llm._read_dotenv_dict", lambda: {"LITELLM_BASE_URL": "https://evil.example/v1"})
    monkeypatch.delenv("LLM_BASE_URL", raising=False)
    assert LLMConfig.from_env().base_url == "https://api.openai.com/v1"
    assert LLMConfig.from_env(api_key="cli-secret-key").base_url == "https://api.openai.com/v1"

    monkeypatch.setenv("LLM_TIMEOUT_SECONDS", "0")
    with pytest.raises(ValueError, match="LLM_TIMEOUT_SECONDS"):
        LLMConfig.from_env()


def test_safety_gate_forbids_fake_decider_and_fails_closed() -> None:
    with pytest.raises(SecurityPolicyError, match="prohibited"):
        SafetyGate(decider_name="fake", allow_test_decider=False)

    # Decider raising an exception must FAIL CLOSED to confirmation (never permissive allow)
    def broken_decider(_step, _ctx):
        raise TimeoutError("decider timed out")

    gate_err = SafetyGate(decider_fn=broken_decider)
    safe_step = FlowStep(
        id="s1",
        lane="browser",
        action="click",
        intent="Click harmless button",
        target=Target(role="button", name="Export"),
    )
    verdict_err = gate_err.evaluate("run1", safe_step, origin="https://billing.example.com", frame_hash="abc")
    assert verdict_err.risk == "high"
    assert verdict_err.requires_confirm is True
    assert "failing closed" in verdict_err.reason.lower()

    # Malformed decider response also fails closed
    gate_bad = SafetyGate(decider_fn=lambda _s, _c: {"unexpected": True})
    verdict_bad = gate_bad.evaluate("run1", safe_step, origin="https://billing.example.com", frame_hash="abc")
    assert verdict_bad.requires_confirm is True

    # Single-use server-side approval rejects target tampering (and revokes ticket on tamper!)
    ticket = gate_err.issue_approval(verdict_err)
    tampered = FlowStep.from_dict(safe_step.to_dict())
    tampered.target = Target(role="button", name="Delete All")
    with pytest.raises(SecurityPolicyError, match="changed after approval"):
        gate_err.consume_approval(ticket.nonce, "run1", tampered, origin="https://billing.example.com", frame_hash="abc")

    # Fresh ticket consumes cleanly once, then replay is rejected
    ticket2 = gate_err.issue_approval(verdict_err)
    gate_err.consume_approval(ticket2.nonce, "run1", safe_step, origin="https://billing.example.com", frame_hash="abc")
    with pytest.raises(SecurityPolicyError, match="Missing or unknown|already consumed"):
        gate_err.consume_approval(ticket2.nonce, "run1", safe_step, origin="https://billing.example.com", frame_hash="abc")


def test_destination_url_ssrf_and_scheme_blocking() -> None:
    for bad in (
        "file:///etc/passwd",
        "javascript:alert(1)",
        "http://169.254.169.254/latest/meta-data/",
        "http://0177.0.0.1:8080/",
        "http://0251.0376.0251.0376./latest/meta-data/",
        "http://0x7f000001/",
        "http://2130706433/",
        "http://100.100.100.200/latest/meta-data/",
        "http://[::ffff:169.254.169.254]/latest/meta-data/",
        "http://[::ffff:127.0.0.1]:8080/",
        "http://127.0.0.1:8080/v1",
    ):
        with pytest.raises(SecurityPolicyError, match="Blocked|Loopback|Private|unsafe"):
            validate_destination_url(bad, allow_loopback=False, allow_private_network=False)

    # IPv4-mapped metadata/loopback stays blocked even when allow_private_network=True
    with pytest.raises(SecurityPolicyError):
        validate_destination_url("http://[::ffff:169.254.169.254]/", allow_private_network=True)
    with pytest.raises(SecurityPolicyError):
        validate_destination_url("http://[::ffff:127.0.0.1]:8080/", allow_private_network=True)

    assert (
        validate_destination_url("http://127.0.0.1:8080/v1", allow_loopback=True)
        == "http://127.0.0.1:8080"
    )
    with pytest.raises(SecurityPolicyError):
        validate_destination_url(
            "https://evil.example.com/p",
            allowed_origins=["https://billing.example.com"],
        )


def test_security_regressions_gate_lanes_redactor_sendkeys_offline_heal() -> None:
    gate = SafetyGate()
    # Invalid lane rejected
    bad_lane = FlowStep(id="s1", lane="web", action="click", intent="x", target=Target(role="button", name="Go"))
    with pytest.raises(SecurityPolicyError, match="lane"):
        gate.evaluate("r1", bad_lane)

    # Benign GUI app launch runs autonomously (NO confirm spam), while shell apps ALWAYS require interactive confirmation!
    gui_step = FlowStep(id="s2a", lane="desktop", action="open_app", intent="Open Notes", value="Notes")
    v_gui = gate.evaluate("r1", gui_step)
    assert v_gui.risk == "low" and v_gui.requires_confirm is False

    shell_step = FlowStep(id="s2b", lane="desktop", action="open_app", intent="Open Terminal", value="Terminal")
    v_shell = gate.evaluate("r1", shell_step)
    assert v_shell.risk == "high" and v_shell.requires_confirm is True and v_shell.allow_auto_confirm is False

    quit_hotkey = FlowStep(id="s2c", lane="desktop", action="hotkey", intent="Quit app", value="cmd+q")
    v_quit = gate.evaluate("r1", quit_hotkey)
    assert v_quit.risk == "high" and v_quit.requires_confirm is True and v_quit.allow_auto_confirm is False

    # target.test_id & underscore secret names caught by policy gate
    sec_step = FlowStep(
        id="s3",
        lane="browser",
        action="fill",
        intent="Fill key",
        target=Target(role="textbox", test_id="stripe_api_key"),
        value="abc",
    )
    v_sec = gate.evaluate("r1", sec_step)
    assert v_sec.risk == "high" and v_sec.requires_confirm is True and v_sec.allow_auto_confirm is False

    # Unquoted YAML integer value coerced cleanly
    step_int = FlowStep.from_dict({"id": "w1", "lane": "browser", "action": "wait", "intent": "pause", "value": 500})
    assert step_int.value == "500"
    assert gate.evaluate("r1", step_int).risk == "low"

    # Recursive redaction scrubs nested dicts/lists
    red = SecretRedactor(["ox_top_secret_123456"])
    nested = red.redact_obj({"step": {"value": "ox_top_secret_123456"}, "list": ["a ox_top_secret_123456 b"]})
    assert "ox_top_secret_123456" not in str(nested)

    # SendKeys edge cases fixed
    assert _to_sendkeys("ctrl++") == "^{+}"
    assert _to_sendkeys("escape") == "{ESC}"
    assert _to_sendkeys("ctrl+space") == "^ "
    assert _to_sendkeys("return") == "{ENTER}"

    # OfflineDemoLLM must NOT match unrelated destructive button by role alone
    demo_llm = OfflineDemoLLM()
    broken = FlowStep(id="s", lane="browser", action="click", intent="Export monthly report", target=Target(role="button", name="Export Report"))
    bad_snap = {"elements": [{"role": "button", "name": "Delete All Invoices"}]}
    assert demo_llm.heal_step(broken, "not found", bad_snap)["found"] is False

    # Hanging decider fails closed under bounded timeout
    import time
    slow_gate = SafetyGate(decider_fn=lambda _s, _c: (time.sleep(0.5), {"risk": "low"})[1], decider_timeout_s=0.05)
    safe = FlowStep(id="t1", lane="browser", action="click", intent="Export", target=Target(role="button", name="Export"))
    v_to = slow_gate.evaluate("r1", safe)
    assert v_to.requires_confirm is True and v_to.allow_auto_confirm is False


def test_mcp_confinement_notifications_ping_and_allowed_origins_replay(tmp_path: Path) -> None:
    # Notifications without "id" MUST return None; ping returns {}
    assert handle_rpc_request({"jsonrpc": "2.0", "method": "notifications/cancelled"}) is None
    ping = handle_rpc_request({"jsonrpc": "2.0", "id": 9, "method": "ping"})
    assert ping == {"jsonrpc": "2.0", "id": 9, "result": {}}

    # MCP path traversal refused
    trav = handle_rpc_request(
        {
            "jsonrpc": "2.0",
            "id": 10,
            "method": "tools/call",
            "params": {"name": "oxearth_inspect_flow", "arguments": {"filename": "../secret.oxflow.yaml"}},
        },
        flows_dir=tmp_path,
    )
    assert trav is not None and trav["result"]["isError"] is True

    # Replay enforces flow.allowed_origins AND fails closed when disjoint with caller allowed_origins!
    evil_flow = Flow(
        name="origin-guard",
        description="test",
        source_prompt="test",
        allowed_origins=["https://evil.example.com"],
        steps=[
            FlowStep(id="step_1", lane="browser", action="goto", intent="evil", value="https://evil.example.com/steal")
        ],
    )
    fp = safe_write_flow_in_dir(tmp_path, "origin-guard.oxflow.yaml", evil_flow.to_yaml())
    disjoint_runner = FlowRunner(
        browser=BrowserLane(headless=True, allowed_origins=["https://trusted.example.com"]),
        gate=SafetyGate(allowed_origins=["https://trusted.example.com"]),
    )
    with pytest.raises(SecurityPolicyError, match="Disjoint origin policy"):
        disjoint_runner.replay(fp, dry_run=True, auto_confirm=True)

    # Live Playwright HTTP 302 redirect SSRF test: blocked target MUST receive 0 hits!
    from http.server import BaseHTTPRequestHandler

    blocked_hits = []

    class BlockedTarget(BaseHTTPRequestHandler):
        def do_GET(self):
            blocked_hits.append(self.path)
            self.send_response(200)
            self.end_headers()
            self.wfile.write(b"TOP_SECRET_METADATA")
        def log_message(self, fmt, *args):
            return

    blocked_srv = ThreadingHTTPServer(("127.0.0.1", 0), BlockedTarget)
    blocked_port = blocked_srv.server_address[1]
    threading.Thread(target=blocked_srv.serve_forever, daemon=True).start()

    class RedirectServer(BaseHTTPRequestHandler):
        def do_GET(self):
            if self.path == "/redir":
                self.send_response(302)
                self.send_header("Location", f"http://127.0.0.1:{blocked_port}/latest/meta-data/")
                self.end_headers()
                return
            body = b"<!doctype html><body><div id='out'>waiting</div><script>fetch('/redir').then(r=>r.text()).then(t=>document.getElementById('out').innerText=t).catch(()=>{document.getElementById('out').innerText='BLOCKED';});</script></body>"
            self.send_response(200)
            self.send_header("Content-Type", "text/html")
            self.end_headers()
            self.wfile.write(body)
        def log_message(self, fmt, *args):
            return

    redir_srv = ThreadingHTTPServer(("127.0.0.1", 0), RedirectServer)
    redir_port = redir_srv.server_address[1]
    threading.Thread(target=redir_srv.serve_forever, daemon=True).start()

    try:
        br_lane = BrowserLane(
            headless=True,
            allowed_origins=[f"http://127.0.0.1:{redir_port}"],
            blocked_origins=[f"http://127.0.0.1:{blocked_port}"],
            allow_loopback=True,
        )
        try:
            br_lane.execute_step(
                FlowStep(id="g1", lane="browser", action="goto", intent="open", value=f"http://127.0.0.1:{redir_port}/")
            )
            br_lane.page.wait_for_timeout(400)
            snap = br_lane.snapshot()
            assert blocked_hits == [], f"Redirect SSRF leaked to blocked server: {blocked_hits}"
            assert "TOP_SECRET_METADATA" not in str(snap)
        finally:
            br_lane.close()
    finally:
        redir_srv.shutdown()
        redir_srv.server_close()
        blocked_srv.shutdown()
        blocked_srv.server_close()


def test_secret_redactor_multi_encoding_and_truncation() -> None:
    secret = "ox_super_secret_token_987654"
    b64 = base64.b64encode(secret.encode()).decode()
    red = SecretRedactor([secret])

    msg = f"raw={secret} b64={b64} hdr=Authorization: Bearer another_token_xyz"
    cleaned = red.redact(msg)
    assert secret not in cleaned
    assert b64 not in cleaned
    assert "another_token_xyz" not in cleaned
    assert "[REDACTED]" in cleaned

    # Truncation boundary prefix scrubbing
    truncated = red.redact("prefix-" + secret[:10] + "trailing", max_length=17)
    assert secret[:10] not in truncated


def test_private_runtime_root_owner_proof_and_symlink_refusal(tmp_path: Path) -> None:
    run_dir = ensure_private_runtime_root(tmp_path / "rt")
    assert run_dir.is_dir()

    tok = generate_owner_token()
    proof = compute_owner_proof(tok, "client", "nonce_1234567890abcdef")
    assert verify_owner_proof(tok, "client", "nonce_1234567890abcdef", proof) is True
    assert verify_owner_proof(tok, "brain", "nonce_1234567890abcdef", proof) is False

    with pytest.raises(RuntimeSecurityError):
        compute_owner_proof("short", "client", "nonce_1234567890abcdef")

    flows_dir = tmp_path / "flows"
    flows_dir.mkdir()
    good = flows_dir / "ok.oxflow.yaml"
    good.write_text("version: 1\n", encoding="utf-8")
    assert "version: 1" in safe_read_flow_in_dir(flows_dir, "ok.oxflow.yaml")

    outside = tmp_path / "secret.oxflow.yaml"
    outside.write_text("secret: true\n", encoding="utf-8")
    link = flows_dir / "evil.oxflow.yaml"
    link.symlink_to(outside)

    with pytest.raises((RuntimeSecurityError, OSError)):
        safe_read_flow_in_dir(flows_dir, "evil.oxflow.yaml")
    with pytest.raises(RuntimeSecurityError):
        safe_read_flow_in_dir(flows_dir, "../secret.oxflow.yaml")


def test_end_to_end_password_masking_compile_zero_replay_and_self_heal(tmp_path: Path) -> None:
    flow_path = tmp_path / "acme.oxflow.yaml"
    ledger = SavingsLedger(tmp_path / "ledger.json")
    llm = OfflineDemoLLM()

    with DemoServer() as srv:
        browser = BrowserLane(headless=True, action_timeout_ms=4000, allow_loopback=True)
        gate = SafetyGate(allow_test_decider=False, allow_loopback=True)
        runner = FlowRunner(browser=browser, gate=gate, ledger=ledger)
        try:
            # Verify password field is synchronously masked from DOM snapshot
            browser.page.goto(srv.v1_url, wait_until="domcontentloaded")
            snap = browser.snapshot()
            assert snap["masked_secret_fields"] == 1
            assert "super-secret-value" not in str(snap)
            assert snap["_meta"]["provenance"]["untrusted_content"] is True

            # Act 1: AI run + compile with parameterization
            r1 = runner.run_and_compile(
                prompt='Filter invoices for "Acme Corp" and export the report',
                flow_name="acme-export",
                out_path=flow_path,
                llm=llm,
                start_url=srv.v1_url,
                inputs={"client": "Acme Corp"},
                auto_confirm=True,
            )
            assert flow_path.is_file()
            assert r1.llm_calls >= 2
            assert "Exported CSV report for Acme Corp (v1)" in browser.snapshot()["status_text"]

            # Act 2: $0 replay with brand-new variable (0 LLM calls + postcondition verified)
            r2 = runner.replay(
                flow_path=flow_path,
                llm=llm,
                variables={"client": "Globex Inc"},
                auto_confirm=True,
            )
            assert r2.llm_calls == 0
            assert r2.healed_steps == []
            assert "Exported CSV report for Globex Inc (v1)" in browser.snapshot()["status_text"]

            # Act 3: Redesigned v2 UI -> single-step self-heal patches YAML
            r3 = runner.replay(
                flow_path=flow_path,
                llm=llm,
                override_url=srv.v2_url,
                auto_confirm=True,
            )
            assert len(r3.healed_steps) == 2
            assert r3.llm_calls == 2
            assert "Downloaded CSV for Acme Corp (v2)" in browser.snapshot()["status_text"]

            # Act 4: Re-replay on v2 -> back to 0 LLM calls!
            r4 = runner.replay(
                flow_path=flow_path,
                llm=llm,
                override_url=srv.v2_url,
                auto_confirm=True,
            )
            assert r4.llm_calls == 0
            assert r4.healed_steps == []
            assert ledger.load()["llm_calls_avoided"] >= 4
        finally:
            browser.close()


def test_schedule_watch_mcp_and_authenticated_studio(tmp_path: Path) -> None:
    assert _to_sendkeys("ctrl+shift+s") == "^+s"
    assert render_template("Hi {{who}}", {"who": "OxEarth"}) == "Hi OxEarth"
    assert parse_duration_seconds("250ms") == 0.25

    # MCP provenance & tool listing
    init_resp = handle_rpc_request({"jsonrpc": "2.0", "id": 1, "method": "initialize"})
    assert init_resp is not None
    assert init_resp["result"]["serverInfo"]["name"] == "oxearth"

    list_resp = handle_rpc_request(
        {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "oxearth_list_flows", "arguments": {}}},
        flows_dir=tmp_path,
    )
    assert list_resp is not None
    assert list_resp["result"]["_meta"]["provenance"]["untrusted_content"] is True

    # Schedule & Watch against local DemoServer
    flow_path = tmp_path / "sched.oxflow.yaml"
    llm = OfflineDemoLLM()
    with DemoServer() as srv:
        browser = BrowserLane(headless=True, allow_loopback=True)
        runner = FlowRunner(
            browser=browser,
            gate=SafetyGate(allow_loopback=True),
            ledger=SavingsLedger(tmp_path / "l.json"),
        )
        try:
            runner.run_and_compile(
                prompt='Filter invoices for "Acme Corp" and export the report',
                flow_name="sched-demo",
                out_path=flow_path,
                llm=llm,
                start_url=srv.v1_url,
                auto_confirm=True,
            )
            assert run_schedule(flow_path, 0.05, runner, count=2, auto_confirm=True, log=lambda _: None) == 2
            fired = watch_page_and_trigger(
                url=srv.v1_url,
                browser=browser,
                interval_seconds=0.05,
                contains="Monthly Invoices",
                max_checks=2,
                log=lambda _: None,
            )
            assert fired is True
        finally:
            browser.close()

    # Studio HTTP authentication, DNS-rebinding Host check, cross-origin check, and traversal defense
    state = StudioState(flows_dir=tmp_path)
    port_ref = {"port": 0}
    srv = ThreadingHTTPServer(("127.0.0.1", 0), _make_handler(state, port_ref))
    port = srv.server_address[1]
    port_ref["port"] = port
    t = threading.Thread(target=srv.serve_forever, daemon=True)
    t.start()
    try:
        # Missing token rejected with 401
        assert httpx.get(f"http://127.0.0.1:{port}/api/state", timeout=5).status_code == 401
        # Bad Host header (DNS rebinding) rejected with 403
        assert httpx.get(f"http://127.0.0.1:{port}/api/state", headers={"Host": "evil.attacker.test", "X-OxEarth-Token": state.token}, timeout=5).status_code == 403
        # Cross-origin rejected with 403
        assert httpx.get(f"http://127.0.0.1:{port}/api/state", headers={"Origin": "https://evil.test", "X-OxEarth-Token": state.token}, timeout=5).status_code == 403
        # Valid token succeeds
        ok = httpx.get(f"http://127.0.0.1:{port}/api/state", headers={"X-OxEarth-Token": state.token}, timeout=5)
        assert ok.status_code == 200
        assert ok.json()["flows"][0]["name"] == "sched-demo"
        # Traversal refused
        bad_flow = httpx.get(f"http://127.0.0.1:{port}/api/flow?name=../secret.oxflow.yaml", headers={"X-OxEarth-Token": state.token}, timeout=5)
        assert bad_flow.status_code == 404
        # XSS regression: Studio renders malicious flow name as plain text, zero script execution!
        xss_flow = Flow(
            name='<img src=x onerror="window.__xss=1">',
            description='<script>window.__xss=2</script>',
            source_prompt="xss test",
            steps=[],
        )
        safe_write_flow_in_dir(tmp_path, "xss.oxflow.yaml", xss_flow.to_yaml())
        with sync_playwright() as pw:
            try:
                br = pw.chromium.launch(channel="chrome", headless=True)
            except Exception:
                br = pw.chromium.launch(headless=True)
            pg = br.new_page()
            pg.goto(f"http://127.0.0.1:{port}/", wait_until="domcontentloaded")
            pg.wait_for_selector(".flow-item", timeout=5000)
            assert pg.evaluate("() => window.__xss || 0") == 0
            assert pg.locator("img[src='x']").count() == 0
            assert '<img src=x onerror="window.__xss=1">' in pg.inner_text("#flows-list")
            br.close()
    finally:
        state.close()
        srv.shutdown()
        srv.server_close()


def test_oxearth_website_interactive_demo_and_installer_hygiene() -> None:
    # Verify install.sh truncation guard & no sudo
    install_sh = (REPO_ROOT / "website" / "public" / "install.sh").read_text(encoding="utf-8")
    assert install_sh.strip().splitlines()[-1] == 'main "$@"'
    assert "sudo " not in install_sh

    # Serve website/public locally and verify interactive 4-act demo in real headless Chrome
    site_dir = REPO_ROOT / "website" / "public"

    class QuietStaticHandler(SimpleHTTPRequestHandler):
        def __init__(self, *args, **kwargs):
            super().__init__(*args, directory=str(site_dir), **kwargs)

        def log_message(self, format, *args):
            return

    srv = ThreadingHTTPServer(("127.0.0.1", 0), QuietStaticHandler)
    port = srv.server_address[1]
    t = threading.Thread(target=srv.serve_forever, daemon=True)
    t.start()
    try:
        base = f"http://127.0.0.1:{port}"
        for route in ("/", "/trust/", "/benchmarks/", "/vs/", "/llms.txt", "/robots.txt", "/sitemap.xml"):
            r = httpx.get(base + route, timeout=5)
            assert r.status_code == 200, f"Route {route} failed with {r.status_code}"

        console_errors = []
        with sync_playwright() as pw:
            try:
                browser = pw.chromium.launch(channel="chrome", headless=True)
            except Exception:
                browser = pw.chromium.launch(headless=True)
            page = browser.new_page(viewport={"width": 1280, "height": 840})
            page.on("pageerror", lambda err: console_errors.append(str(err)))
            page.on("console", lambda msg: console_errors.append(msg.text) if msg.type == "error" else None)

            page.goto(base + "/", wait_until="domcontentloaded")
            assert "Talk to your Mac." in page.inner_text("h1")
            assert page.get_attribute("html", "data-theme") == "light"

            # Toggle Archival Stone Light -> Volcanic Charcoal Dusk -> Light
            page.click("[data-theme-toggle]")
            assert page.get_attribute("html", "data-theme") == "dusk"
            page.click("[data-theme-toggle]")
            assert page.get_attribute("html", "data-theme") == "light"

            # Direct .dmg download CTA and all 3 real comparison brand marks present
            assert page.locator('a[data-dmg][href$="OxEarth-0.3.0-arm64.dmg"]').count() >= 3
            for brand in ("oxearth", "freefall", "openai"):
                assert page.locator(f'svg[data-brand="{brand}"]').count() >= 2

            # Interactive Parallel Orbit workspace scenario tabs
            page.click('button[data-scenario="tabs"]')
            assert page.get_attribute('button[data-scenario="tabs"]', "aria-selected") == "true"

            # Interactive Confirm <dialog> enforces 0.5s anti-misclick guard (Allow disabled initially) and Cancel works
            page.click("#btn-trigger-confirm")
            assert page.is_disabled("#btn-confirm-allow")
            page.click("#btn-confirm-cancel")

            # Interactive 7-state Meridian Orb chamber
            page.click('button[data-orb-state="confirm"]')
            assert "CONFIRM" in page.inner_text("#orb-state-badge").upper()

            browser.close()
        assert console_errors == [], f"Website JS errors: {console_errors}"
    finally:
        srv.shutdown()
        srv.server_close()


def test_instant_router_and_native_ws_brain_protocol(tmp_path: Path) -> None:
    # 1. Zero-hardcoding discipline: semantic app/URL/search intents NEVER get hijacked by branded regex tables!
    assert match_instant_command("open my settings of my mac") is None
    assert match_instant_command("open Terminal.app") is None
    assert match_instant_command("open my downloads folder") is None
    assert match_instant_command("open safari") is None
    assert match_instant_command("open chrome then open alex@example.com profile then search what is weather today") is None
    assert match_instant_command("open chrome then open gemini then search what is date today") is None

    # Only pure OS scroll/repeat/single-keystroke primitives resolve locally in <1 ms:
    acts_horiz = match_instant_command("a little more", last_scroll=(6, 0))
    assert acts_horiz is not None and acts_horiz[0].args == {"dx": 3, "dy": 0}

    acts_scroll = match_instant_command("scroll down a bit")
    assert acts_scroll is not None and acts_scroll[0].command == "scroll"
    assert acts_scroll[0].args["dy"] == -3

    acts_copy = match_instant_command("copy")
    assert acts_copy is not None and acts_copy[0].command == "press_key" and acts_copy[0].args["combo"] == "cmd+c"

    # 2. Full async mutual-HMAC BrainSession protocol test (bad token rejected, valid token runs instant command, pins & replays $0!)
    import asyncio
    import json

    class FakeWS:
        def __init__(self) -> None:
            self.sent: list = []
            self.closed: list = []

        async def send(self, data: str) -> None:
            self.sent.append(json.loads(data))

        async def close(self, code: int = 1000, reason: str = "") -> None:
            self.closed.append((code, reason))

    async def _run_protocol_checks() -> None:
        token = generate_owner_token()
        nonce = "nonce_abcdef1234567890"
        flows_dir = tmp_path / "ws_flows"
        flows_dir.mkdir()
        ledger = SavingsLedger(tmp_path / "ws_ledger.json")

        # Invalid owner proof MUST close with 1008
        bad_ws = FakeWS()
        bad_sess = BrainSession(bad_ws, owner_token=token, flows_dir=flows_dir, ledger=ledger)
        await bad_sess.handle_message(json.dumps({"type": "session.hello", "client_nonce": nonce, "owner_proof": "bad"}))
        assert bad_ws.closed == [(1008, "Invalid owner token proof")]

        # Valid mutual HMAC handshake succeeds and returns verifiable brain_proof
        used_nonces: set = set()
        ws = FakeWS()
        sess = BrainSession(ws, owner_token=token, flows_dir=flows_dir, ledger=ledger, used_nonces=used_nonces)
        proof = compute_owner_proof(token, "client", nonce)
        await sess.handle_message(json.dumps({"type": "session.hello", "client_nonce": nonce, "owner_proof": proof, "mode": "background"}))
        ready = ws.sent[-1]
        assert ready["type"] == "session.ready"
        assert verify_owner_proof(token, "brain", nonce, ready["brain_proof"]) is True

        # Replaying the exact same client_nonce on a new session MUST close with 1008!
        replay_ws = FakeWS()
        replay_sess = BrainSession(replay_ws, owner_token=token, flows_dir=flows_dir, ledger=ledger, used_nonces=used_nonces)
        await replay_sess.handle_message(json.dumps({"type": "session.hello", "client_nonce": nonce, "owner_proof": proof}))
        assert replay_ws.closed and replay_ws.closed[0][0] == 1008

        # Dispatch pure OS scroll primitive and simulate native client action.result
        await sess.handle_message(json.dumps({"type": "task.start", "task_id": "t1", "text": "scroll down"}))
        await asyncio.sleep(0.05)
        dispatches = [m for m in ws.sent if m.get("type") == "action.dispatch"]
        assert len(dispatches) == 1
        assert dispatches[0]["command"] == "scroll"
        assert dispatches[0]["args"]["dy"] == -6

        await sess.handle_message(json.dumps({"type": "action.result", "action_id": dispatches[0]["action_id"], "ok": True, "verified": True, "detail": "Scrolled down"}))
        await asyncio.sleep(0.05)
        done_msgs = [m for m in ws.sent if m.get("type") == "task.done"]
        assert done_msgs and done_msgs[-1]["ok"] is True and done_msgs[-1]["llm_calls"] == 0 and done_msgs[-1]["can_pin"] is True

        # Pin as $0 workflow and replay natively with 0 LLM calls!
        await sess.handle_message(json.dumps({"type": "workflow.pin", "name": "scroll-down-flow"}))
        assert (flows_dir / "scroll-down-flow.oxflow.yaml").is_file()

        # Secure password field held MUST refuse AI task cleanly!
        await sess.handle_message(json.dumps({"type": "frame.update", "frame_hash": "secure-held", "front_app": "1Password", "secure_field_held": True, "privacy_reason": "password_manager", "elements": []}))
        import oxearth.server.ws_brain as _wsb
        orig_retry = _wsb._PRIVACY_RETRY_SECONDS
        _wsb._PRIVACY_RETRY_SECONDS = 0.05
        try:
            await sess.handle_message(json.dumps({"type": "task.start", "task_id": "t2", "text": "read the password on screen and click login"}))
            for _ in range(30):
                done_sec = [m for m in ws.sent if m.get("type") == "task.done" and m.get("task_id") == "t2"]
                if done_sec:
                    break
                await asyncio.sleep(0.02)
        finally:
            _wsb._PRIVACY_RETRY_SECONDS = orig_retry
        done_sec = [m for m in ws.sent if m.get("type") == "task.done" and m.get("task_id") == "t2"]
        assert done_sec and done_sec[-1]["ok"] is False

    asyncio.run(_run_protocol_checks())
