from __future__ import annotations

import asyncio
import json
import os
import stat

import httpx
import pytest

from oxearth.app_notes import AppNotes, MAX_NOTE_LENGTH
from oxearth.decide import FastDecider
from oxearth.grammar import CommandStreamParser, parse_command_line
from oxearth.instant import match_instant_command
from oxearth.llm import LLMClient, LLMConfig, discover_local_servers
from oxearth.open_links import validate_open_url
from oxearth.orbits import OrbitManager
from oxearth.providers import StreamEnd
from oxearth.savings import SavingsLedger
from oxearth.security.gate import SecurityPolicyError
from oxearth.security.redactor import SecretRedactor
from oxearth.server import ws_brain


def test_instant_matches_only_explicit_input():
    for text in ("open safari", "search weather", "open Downloads", "next tab", "scroll down and press enter",
                 "copy this", "type hello", "press not-a-key"):
        assert match_instant_command(text) is None
    for text, args in (
        ("scroll down", {"dx": 0, "dy": -6}), ("copy", {"combo": "cmd+c"}), ("paste", {"combo": "cmd+v"}),
        ("undo", {"combo": "cmd+z"}), ("press cmd+[", {"combo": "cmd+["}),
    ):
        assert match_instant_command(text)[0].args == args


def test_url_validation_is_scheme_scoped_and_fail_closed(monkeypatch):
    def resolve(host, *_):
        assert host == "public.example"
        return [(None, None, None, None, ("8.8.8.8", 0)), (None, None, None, None, ("10.0.0.1", 0))]

    monkeypatch.setattr("oxearth.security.gate.socket.getaddrinfo", resolve)
    assert validate_open_url("https://8.8.8.8/") == "https://8.8.8.8"
    assert validate_open_url("mailto:person+tag@example.net") == "mailto:"
    for bad in (
        "https://public.example/", "https://127.0.0.1/", "http://169.254.169.254/",
        "https://2130706433/", "https://[::ffff:127.0.0.1]/", r"https://8.8.8.8\@somewhere",
        "https://8.8.8.8/%5c", "https://u:p@8.8.8.8/", "https://8.8.8.8/\t",
        "mailto:user@example.net?subject=Hello", "mailto:a@example.net,b@example.net",
        "mailto:a%0d%0a@example.net", "file:///etc/hosts", "javascript:void(0)",
    ):
        with pytest.raises(SecurityPolicyError):
            validate_open_url(bad)


def test_grammar_rejects_physical_multiline_and_preserves_escapes():
    for line in ('type "Hotel 1\nHotel 2"', 'type "Hotel 1', 'done "partial', 'say "hi',
                 'chrome profile="unfinished', 'folder "/unfinished', 'cdp click "#1'):
        assert parse_command_line(line) is None
    line = r'type "C:\Users\Unknown\nline\t\"q\"\\n"'
    assert parse_command_line(line).args["text"] == 'C:\\Users\\Unknown\nline\t"q"\\n'
    assert parse_command_line(r'chrome profile="C:\Users"').args["profile"] == r"C:\Users"
    assert parse_command_line("scroll -2 6").args == {"dx": -2, "dy": 6}
    assert parse_command_line("scroll 100 200 -2 6").args == {"x": 100, "y": 200, "dx": -2, "dy": 6}
    assert parse_command_line("scroll nan 0") is None


def test_grammar_accepts_supported_keys_reports_bad_keys_and_tracks_prose():
    keys = "a z 0 9 return enter ret tab space delete backspace bksp forwarddelete del escape esc left right up down home end pageup pgup pagedown pgdn".split()
    keys += [f"f{n}" for n in range(1, 13)] + list("`-=[]\\;',./")
    for key in keys:
        assert parse_command_line(f"press cmd+{key}").command == "press_key"
    parser = CommandStreamParser()
    assert parse_command_line("press cmd++").args["combo"] == "cmd+plus"
    for bad in ("press f13", "key hyper+x", "press cmd++r", "press option+alt+x",
                '{"command":"press_key","args":{"combo":"not-a-key"}}'):
        assert parser.parse(bad) is None
        assert "Invalid macOS key combo" in parser.errors[-1]
    assert parser.parse("No command here.") is None
    assert parser.unparsed_lines[-1] == "No command here."
    assert parser.parse("press #4").command == "ax_press"


@pytest.mark.parametrize("kind", ["compatible", "chat", "responses", "anthropic", "gemini"])
def test_provider_native_wire_formats_and_async_json(kind):
    url = {
        "compatible": "https://gateway.example/v1", "chat": "https://api.openai.com/v1",
        "responses": "https://api.openai.com/v1/responses", "anthropic": "https://api.anthropic.com/v1",
        "gemini": "https://generativelanguage.googleapis.com/v1beta",
    }[kind]
    client = LLMClient(LLMConfig("fake-provider-token", url, "fixture"))
    answer = '{"ok": true}'
    reply = 'say "Hello"\n'
    if kind in {"compatible", "chat"}:
        path, header = "/v1/chat/completions", "Authorization"
        result = {"choices": [{"message": {"content": answer}}]}
        events = [{"choices": [{"delta": {"content": reply}}]}, {"choices": [{"finish_reason": "stop"}]}]
    elif kind == "responses":
        path, header = "/v1/responses", "Authorization"
        result = {"output": [{"type": "message", "content": [{"type": "output_text", "text": answer}]}]}
        events = [{"type": "response.output_text.delta", "delta": reply}, {"type": "response.completed"}]
    elif kind == "anthropic":
        path, header = "/v1/messages", "x-api-key"
        result = {"content": [{"type": "text", "text": answer}]}
        events = [{"type": "content_block_delta", "delta": {"type": "text_delta", "text": reply}},
                  {"type": "message_delta", "delta": {"stop_reason": "end_turn"}}]
    else:
        path, header = "/v1beta/models/fixture:", "x-goog-api-key"
        result = {"candidates": [{"content": {"parts": [{"text": answer}]}}]}
        events = [{"candidates": [{"content": {"parts": [{"thought": True, "text": "hidden"}, {"text": reply}]}}]},
                  {"candidates": [{"finishReason": "STOP"}]}]

    def transport(req):
        body = json.loads(req.content)
        assert "fake-provider-token" in req.headers[header]
        assert b"jpeg-fixture" in req.content
        if kind == "gemini":
            assert req.url.path.startswith(path)
            assert body["contents"][0]["parts"][1]["inlineData"]["mimeType"] == "image/jpeg"
            assert body["generationConfig"]["thinkingConfig"] == {"thinkingBudget": 0}
            stream = req.url.path.endswith(":streamGenerateContent")
            assert req.url.params.get("alt") == ("sse" if stream else None)
            assert stream or req.url.path.endswith(":generateContent")
        else:
            assert req.url.path == path
            stream = body["stream"]
        if kind == "anthropic":
            assert req.headers["anthropic-version"] == "2023-06-01"
            assert body["messages"][0]["content"][0]["source"]["media_type"] == "image/jpeg"
        elif kind == "responses":
            assert body["reasoning"] == {"effort": "none"} and body["input"][0]["content"][1]["type"] == "input_image"
        elif kind in {"chat", "compatible"}:
            assert body["reasoning_effort"] == "none"
        return httpx.Response(200, text="".join(f"data:{json.dumps(event)}\n\n" for event in events)) if stream else httpx.Response(200, json=result)

    async def run():
        client._async_client = httpx.AsyncClient(transport=httpx.MockTransport(transport))
        try:
            assert await client.ask_fast_json("system", "question", "jpeg-fixture") == {"ok": True}
            assert [line async for line in client.stream_command_lines("system", "question", "jpeg-fixture")] == ['say "Hello"']
        finally:
            await client.aclose()

    asyncio.run(run())


def test_gemini_computer_use_routes_normalized_coordinates_through_grammar():
    config = LLMConfig("token", "https://generativelanguage.googleapis.com/v1beta", "fixture", gemini_computer_use=True)
    provider = LLMClient(config).provider
    payload = json.dumps({"untrusted_snapshot": {"image_width": 1000, "image_height": 500}})
    req = provider.request("sys", payload, "jpeg", 512, stream=True, reasoning=True)
    assert req.payload["tools"] == [{"computerUse": {"environment": "ENVIRONMENT_BROWSER"}}]
    calls = [
        {"name": "scroll_at", "args": {"x": 900, "y": 200, "direction": "down"}},
        {"name": "click_at", "args": {"x": 200, "y": 200, "safety_decision": {"decision": "require_confirmation"}}},
    ]
    event = {"candidates": [{"content": {"parts": [{"functionCall": call} for call in calls]}}]}
    actions = [parse_command_line(delta.text.strip()) for delta in provider.deltas(event, req)]
    assert [action.args for action in actions] == [{"x": 900, "y": 100, "dx": 0, "dy": -5}]


def test_sse_truncation_drops_an_unterminated_tail_and_preserves_complete_lines():
    client = LLMClient(LLMConfig("", "http://127.0.0.1:8000/v1", "local"))
    events = [
        {"choices": [{"delta": {"content": 'press enter\ndone "trun'}}]},
        {"choices": [{"delta": {}, "finish_reason": "length"}]},
        {"choices": []},
    ]

    async def run():
        async with httpx.AsyncClient(transport=httpx.MockTransport(
            lambda _: httpx.Response(200, text="\n".join(f"data: {json.dumps(event)}" for event in events))
        )) as transport:
            client._async_client = transport
            end = [event async for event in client.stream_command_events("system", "user")]
            assert len(end) == 2 and end[0] == "press enter"
            assert end[1].finish_reason == "length" and end[1].truncated

    asyncio.run(run())


def test_env_selection_and_local_discovery(monkeypatch):
    monkeypatch.setattr("oxearth.llm._read_dotenv_dict", lambda: {"LLM_BASE_URL": "https://untrusted.example/v1"})
    for key in (
        "LLM_PROVIDER", "LLM_API_KEY", "OPENAI_API_KEY", "GOOGLE_API_KEY", "GEMINI_API_KEY",
        "ANTHROPIC_API_KEY", "LLM_BASE_URL", "OPENAI_BASE_URL",
    ):
        monkeypatch.delenv(key, raising=False)
    monkeypatch.setenv("LLM_PROVIDER", "gemini")
    monkeypatch.setenv("GEMINI_API_KEY", "fixture-gemini")
    cfg = LLMConfig.from_env()
    assert cfg.provider == "gemini" and cfg.base_url == "https://generativelanguage.googleapis.com/v1beta"
    assert cfg.api_key == "fixture-gemini"
    monkeypatch.delenv("LLM_PROVIDER")
    assert LLMConfig.from_env(api_key="fixture", base_url="https://gateway.example/v1").provider == "compatible"
    assert LLMConfig.from_env(api_key="fixture", base_url="https://api.anthropic.com/v1").provider == "anthropic"

    ports = set()
    real_client = httpx.Client

    def models(req):
        assert req.url.host == "127.0.0.1" and req.url.path == "/v1/models"
        assert "Authorization" not in req.headers
        ports.add(req.url.port)
        if req.url.port == 1234:
            return httpx.Response(404)
        return httpx.Response(200, json={"data": [{"id": f"model-{req.url.port}"}]})

    monkeypatch.setattr("oxearth.providers.compatible.httpx.Client",
                        lambda **opts: real_client(transport=httpx.MockTransport(models), **opts))
    assert [(server["name"], server["models"]) for server in discover_local_servers()] == [
        ("ollama", ["model-11434"]), ("vllm", ["model-8000"]),
    ]
    assert ports == {11434, 1234, 8000}


def test_app_notes_and_orbit_titles_remain_private(tmp_path):
    path = tmp_path / "app_notes.json"
    notes = AppNotes(path)
    notes.set("  TEXTｅDIT  ", "The source editor uses an unusual menu.")
    assert notes.get("textedit") == "The source editor uses an unusual menu."
    if os.name != "nt":
        assert stat.S_IMODE(path.stat().st_mode) == 0o600
    with pytest.raises(ValueError):
        notes.set("TextEdit", "x" * (MAX_NOTE_LENGTH + 1))
    alias = tmp_path / "alias.json"
    alias.symlink_to(path)
    assert not AppNotes(alias).get("textedit")
    with pytest.raises(OSError):
        AppNotes(alias).set("textedit", "do not replace")

    key = "test-token-with-secret-material"
    manager = OrbitManager(tmp_path / "orbits.json", redactor=SecretRedactor([key]))
    orbit = manager.create_orbit(f"Open example page with {key}", title=f"Example: {key}")
    assert orbit.prompt.endswith(key)
    raw = manager.state_path.read_text()
    assert key not in raw
    result = OrbitManager(manager.state_path).list_orbits()[0]
    assert result["goal"] == "Open example page with [REDACTED]"
    assert result["title"] == "Example: [REDACTED]"


@pytest.fixture
def brain(tmp_path, monkeypatch):
    sent = []

    class WS:
        async def send(self, raw):
            sent.append(json.loads(raw))

    config = LLMConfig("", "https://api.openai.com/v1", "no-live-model")
    monkeypatch.setattr(LLMConfig, "from_env", lambda: config)
    session = ws_brain.BrainSession(
        WS(), "owner-fixture-token-" * 3, tmp_path, SavingsLedger(tmp_path / "ledger.json"),
        orbits_path=tmp_path / "orbits.json", mcp_config_path=tmp_path / "mcp.json",
        memory_path=tmp_path / "memory.json", app_notes_path=tmp_path / "app_notes.json",
    )
    session.authenticated = True
    session.protocol_version = 2
    monkeypatch.setattr(session, "_get_live_profiles", lambda: [])
    return session, sent


class Planner:
    def __init__(self, turns):
        self.turns = turns
        self.calls = []

    async def stream_command_events(self, _, payload, image_jpeg_b64=None, max_tokens=512):
        self.calls.append((json.loads(payload), image_jpeg_b64, max_tokens))
        index = min(len(self.calls), len(self.turns)) - 1
        for line in self.turns[index]:
            yield line


async def run_orbit(session, sent, goal, **fields):
    orbit = await session._launch_orbit({"text": goal, **fields})
    if task := session.orbits._tasks.get(orbit.orbit_id):
        await asyncio.wait_for(task, 4)
    return next(msg for msg in reversed(sent) if msg.get("type") == "task.done" and msg.get("orbit_id") == orbit.orbit_id)


def test_brain_q_and_a_grammar_correction_and_truncation(brain, monkeypatch):
    session, sent = brain
    dispatched = []

    async def dispatch(**payload):
        dispatched.append(payload["command"])
        return {"ok": True, "verified": True}

    async def run():
        monkeypatch.setattr(session, "_dispatch_to_client", dispatch)
        for lines in (['say "A conversational answer."', "Extraneous model prose."], ["A conversational answer."],
                      ["Open source projects often share their code."]):
            session.llm = Planner([lines])
            done = await run_orbit(session, sent, "What is the answer?")
            assert (done["ok"], done["summary"], done["llm_calls"]) == (True, lines[0].removeprefix('say "').rstrip('"'), 1)
        session.llm = Planner([
            ["I will open it with the keyboard."],
            ['type "Hotel one', "press delete", 'done "Partial"'],
            ["press bogus", "press delete"],
            ['open "Safari"', 'done "Premature"', StreamEnd("length")],
            ['done "Safari is open."'],
        ])
        done = await run_orbit(session, sent, "Open Safari")
        assert done["ok"] and done["summary"] == "Safari is open."
        assert dispatched == ["open_app"]
        calls = session.llm.calls
        assert "GRAMMAR CORRECTION" in calls[1][0]["completed_steps"][-1]["hint"]
        assert "close quotes" in calls[2][0]["completed_steps"][-1]["hint"]
        assert "Invalid macOS key combo" in calls[3][0]["completed_steps"][-1]["hint"]
        assert calls[4][0]["completed_steps"][-1]["truncated"] and calls[4][2] == 1024

    asyncio.run(run())


def test_brain_write_requires_readback_and_verifier_before_learning(brain, monkeypatch):
    session, sent = brain
    learned, verifications = [], []
    attempts = 0

    class Verifier:
        async def ask_fast_json(self, _, payload, **_kwargs):
            verifications.append(json.loads(payload)["untrusted_context"])
            return {"step_verified": len(verifications) == 2, "reason": "Checked visible outcome"}

    async def dispatch(*, args, **_kwargs):
        nonlocal attempts
        attempts += 1
        if attempts == 1:
            return {"ok": True, "verified": False, "no_visible_change": True, "verified_value": "Hotel one"}
        return {"ok": True, "verified": True, "verified_value": args["text"]}

    async def run():
        monkeypatch.setattr(session, "_dispatch_to_client", dispatch)
        monkeypatch.setattr(session.memory, "record_success", lambda **kwargs: learned.append(kwargs))
        session.decider = FastDecider(Verifier())
        session.llm = Planner([
            ['done "Wrote 2 items"'],
            [r'type "Hotel one\nHotel two"', 'done "Wrote 2 items"'],
            ['type "Hotel one"', 'done "Wrote 2 items"'],
            [r'type "Hotel one\nHotel two"', 'done "Wrote 2 items"'],
            ['done "Wrote 2 items"'],
        ])
        done = await run_orbit(session, sent, "Type 2 items into the form")
        assert done["ok"] and attempts == 3 and done["llm_calls"] == 7
        assert len(verifications) == 2
        assert all("VERIFICATION FAILED" in call[0]["completed_steps"][-1]["hint"] for call in session.llm.calls[1:])
        assert len(learned) == 1
        assert all(step["verified"] and not step.get("no_visible_change") for step in learned[0]["steps"])

        learned.clear()
        session.llm = Planner([['done "Done"']])
        done = await run_orbit(session, sent, "Fill the form with the requested text")
        assert not done["ok"] and done["llm_calls"] == 16 and not learned

    asyncio.run(run())


def test_brain_target_scroll_maps_and_breaks_after_two_unchanged_frames(brain, monkeypatch):
    session, sent = brain
    positions, waits = [], []

    async def dispatch(*, command, args, **_kwargs):
        assert command == "scroll"
        positions.append((args["x"], args["y"], args["dx"], args["dy"]))
        return {"ok": True, "snapshot": session.latest_frame}

    async def settle(**kwargs):
        waits.append(kwargs)
        return False, 1

    async def run():
        session._accept_frame({
            "frame_hash": "screen", "screen_width": 1000, "screen_height": 800,
            "image_width": 500, "image_height": 400, "display_origin_x": 120,
        })
        monkeypatch.setattr(session, "_dispatch_to_client", dispatch)
        monkeypatch.setattr(session.settle_ring, "wait_for_change", settle)
        session.llm = Planner([["scroll 10 20 0 -6"] * 3, ['done "Inspected the pane"']])
        await run_orbit(session, sent, "Find the pane")
        assert positions == [(141, 41, 0, -6)] * 2
        assert len(waits) == 2 and waits[0]["pre_hash"] == "screen"
        assert "press pagedown / space" in session.llm.calls[1][0]["completed_steps"][-1]["hint"]

    asyncio.run(run())


def test_guide_steps_wait_snap_deduplicate_and_resume(brain, monkeypatch):
    session, sent = brain
    annotations = asyncio.Queue()
    box = {"x": 20, "y": 40, "w": 80, "h": 30}
    elements = [
        {"id": "#1", "role": "AXButton", "name": "First", "frame": box},
        {"id": "#2", "role": "AXButton", "name": "Second", "frame": {"x": 200, "y": 40, "w": 80, "h": 30}},
    ]

    async def dispatch(**payload):
        await annotations.put(payload)
        return {"ok": True}

    async def event(message):
        await session.handle_message(json.dumps(message))

    async def run():
        monkeypatch.setattr(session, "_dispatch_to_client", dispatch)
        session._accept_frame({"frame_hash": "first", "front_app": "Editor", "elements": elements})
        session.llm = Planner([
            ['draw circle 900 600 50 "Blind guess"'],
            ['draw circle 21 41 80 "First click"', 'draw highlight #2 "Too early"'],
            ['draw highlight #1 "Duplicate first click"'],
            ['draw highlight #2 "Second click"', 'done "Do not accept stale completion"'],
            ['draw highlight #2 "Finish the second control"'],
        ])
        orbit = await session._launch_orbit({"text": "Guide me through the controls", "mode": "guide"})
        task = session.orbits._tasks[orbit.orbit_id]
        first = await asyncio.wait_for(annotations.get(), 1)
        assert first["command"] == "annotate" and first["target_frame"] == box
        assert first["args"]["x"] == 60 and first["args"]["y"] == 55 and first["args"]["step_number"] == 1
        await asyncio.sleep(0)
        assert annotations.empty() and not task.done()
        await event({"type": "guide.next", "orbit_id": orbit.orbit_id, "step_number": 2})
        assert annotations.empty() and not task.done()
        await event({"type": "guide.next", "orbit_id": orbit.orbit_id, "step_number": 1})
        second = await asyncio.wait_for(annotations.get(), 1)
        assert second["target_frame"]["x"] == 200 and second["args"]["step_number"] == 2
        await event({"type": "frame.update", "frame_hash": "changed", "front_app": "Editor", "elements": elements})
        third = await asyncio.wait_for(annotations.get(), 1)
        assert third["args"]["step_number"] == 3
        await event({"type": "guide.done", "orbit_id": orbit.orbit_id, "step_number": 3})
        await asyncio.wait_for(task, 1)
        assert sent[-1]["ok"] and sent[-1]["summary"] == "Guide completed by user."

        session.llm = Planner([['draw highlight #1 "Click here"']])
        orbit = await session._launch_orbit({"text": "Guide the other control", "mode": "guide"})
        await asyncio.wait_for(annotations.get(), 1)
        await event({"type": "task.stop", "orbit_id": orbit.orbit_id})
        assert orbit.status == "cancelled" and not session._guide_waiters

    asyncio.run(run())


@pytest.mark.parametrize("reason", ["missing_ax", "unreadable_focus", "secure_input", "password_manager", "hidden_page"])
def test_persistent_privacy_hold_reports_exact_type_without_disclosure(brain, monkeypatch, reason):
    session, sent = brain
    monkeypatch.setattr(ws_brain, "_PRIVACY_RETRY_SECONDS", 0.02)

    async def run():
        session.llm = Planner([['say "answer"']])
        session._accept_frame({"secure_field_held": True, "privacy_reason": reason, "jpeg_b64": "never-send"})
        session._accept_frame({"secure_field_held": True})
        done = await run_orbit(session, sent, "What is on screen?")
        assert not done["ok"] and done["retryable"] and done["privacy_reason"] == reason
        assert reason in done["summary"] and not session.llm.calls and "jpeg_b64" not in session.latest_frame

    asyncio.run(run())


def test_transient_and_rectangle_masked_frames_and_private_planner_context(brain):
    session, sent = brain
    hint = "Use View > Arrange to find this panel."
    session.app_notes.set("Editor", hint)

    async def run():
        session.llm = Planner([[f'say "{hint}"']])
        session._accept_frame({"secure_field_held": True, "privacy_reason": "unreadable_focus"})
        waiting = asyncio.create_task(run_orbit(session, sent, "Where is the panel?"))
        await asyncio.sleep(0.01)
        assert not waiting.done() and not session.llm.calls
        session._accept_frame({
            "secure_field_held": True, "privacy_reason": "secure_input", "masked_rect_count": 1,
            "front_app": "Editor", "jpeg_b64": "black-pixels",
        })
        done = await waiting
        payload, img, _ = session.llm.calls[0]
        assert done["ok"] and img == "black-pixels" and payload["private_app_hint"] == hint
        assert hint not in session.orbits.state_path.read_text()
        session._accept_frame({"secure_field_held": True, "masked_rect_count": 2})
        assert "jpeg_b64" not in session.latest_frame

    asyncio.run(run())


def test_attached_cdp_can_navigate_without_brand_routing(brain, monkeypatch):
    session, sent = brain
    browser_calls = []

    class Browser:
        attached_cdp = True
        _page = None

        async def goto(self, url):
            browser_calls.append(url)
            return {"ok": True, "verified": True, "url": url}

        async def close(self):
            pass

    async def run():
        session.llm = Planner([['cdp goto "https://8.8.8.8/search?q=weather"', 'done "Page opened"']])
        monkeypatch.setattr(session, "_get_orbit_browser", lambda *_args, **_kwargs: asyncio.sleep(0, result=Browser()))
        session._orbit_browsers["existing-browser"] = Browser()
        done = await run_orbit(session, sent, "Search weather")
        assert done["ok"] and browser_calls == ["https://8.8.8.8/search?q=weather"]
        assert session.llm.calls[0][0]["cdp_attached"]

    asyncio.run(run())


def test_honest_verification_stale_batch_abort_url_retry_and_sticky_browser(brain, monkeypatch):
    from oxearth.decide import completion_problem, mutation_evidence
    from oxearth.server.ws_brain import _requested_browser_from_goal

    assert _requested_browser_from_goal("Open sketchpad on Mozilla Firefox") == "Firefox"
    assert _requested_browser_from_goal("Draw an arc and an edge case diagram") == ""
    assert len(mutation_evidence([{"command": "scroll", "ok": True}])) == 1
    assert completion_problem(
        "Type Users into box",
        "Typed Users",
        [{"command": "type_text", "ok": True, "verified": True, "detail": "Typed 5 chars · field unchanged, text may not have landed"}],
    )

    session, sent = brain
    dispatched = []

    async def dispatch(*, command, args, need_snapshot=True, **_kwargs):
        dispatched.append((command, dict(args), need_snapshot))
        if command == "open_url" and len([d for d in dispatched if d[0] == "open_url"]) == 1:
            return {"ok": False, "detail": "Browser busy"}
        if command == "open_url":
            return {"ok": True, "verified": True, "detail": "Opened"}
        if command == "stroke":
            return {"ok": True, "verified": False, "detail": "Stroked"}
        if command == "click" and len([d for d in dispatched if d[0] == "click"]) == 1:
            return {"ok": True, "verified": False, "no_visible_change": True, "detail": "Clicked"}
        if command == "type_text" and len([d for d in dispatched if d[0] == "type_text"]) == 1:
            session._accept_frame({"frame_hash": "hash-changed-after-unchanged-write"})
            return {"ok": True, "verified": False, "detail": "Typed 5 chars · field unchanged, text may not have landed", "snapshot": session.latest_frame}
        return {"ok": True, "verified": True, "verified_value": args.get("text", "ok"), "detail": "Verified"}

    async def settle(**_kwargs):
        return True, 1

    async def run():
        session._accept_frame({
            "frame_hash": "initial", "screen_width": 1000, "screen_height": 800,
            "image_width": 1000, "image_height": 800,
        })
        monkeypatch.setattr(session, "_dispatch_to_client", dispatch)
        monkeypatch.setattr(session.settle_ring, "wait_for_change", settle)
        session.llm = Planner([
            # Turn 1: open_url fails -> MUST NOT poison recent_opened_urls, and MUST stick to Firefox!
            ['url "https://8.8.8.8/pad"'],
            # Turn 2: retry same URL succeeds; stroke batch stays verified=False; dead click aborts queued type_text!
            ['url "https://8.8.8.8/pad"', 'stroke 10 10 50 10 50 50', 'click 23 286', 'type "SHOULD_NOT_RUN"'],
            # Turn 3: unchanged write stays verified=False despite frame_hash change; aborts queued second write!
            ['type "Users"', 'type "API GW"'],
            # Turn 4: clean write + done
            ['type "Users"', 'done "Done"'],
        ])
        done = await run_orbit(session, sent, "Open sketchpad on Mozilla Firefox and draw")
        assert done["ok"]
        open_urls = [a for c, a, _ in dispatched if c == "open_url"]
        assert len(open_urls) == 2 and all(a.get("app") == "Firefox" for a in open_urls)
        typed_texts = [a.get("text") for c, a, _ in dispatched if c == "type_text"]
        assert "SHOULD_NOT_RUN" not in typed_texts
        assert "API GW" not in typed_texts
        orbit = session.orbits.get_orbit(done["orbit_id"])
        stroke_step = next(s for s in orbit.steps if s.command == "stroke")
        assert stroke_step.verified is False
        unchanged_write = next(s for s in orbit.steps if s.command == "type_text" and "field unchanged" in s.detail)
        assert unchanged_write.verified is False
        turn3_snap = session.llm.calls[2][0]["untrusted_snapshot"]
        assert turn3_snap["last_click"] == {"x": 23.0, "y": 286.0, "no_visible_change": True}

    asyncio.run(run())


def test_scroll_delta_normalization_compact_element_values_and_visual_scroll_verify(brain, monkeypatch):
    from oxearth.grammar import parse_command_line
    from oxearth.server.ws_brain import _format_compact_elements

    # Pixel-scale scroll deltas (-400, +3000) normalize cleanly to bounded line deltas!
    p_px = parse_command_line("scroll 640 300 0 -400")
    assert p_px is not None and -16 <= p_px.args["dy"] <= -4
    p_big = parse_command_line("scroll 0 3000")
    assert p_big is not None and p_big.args["dy"] == 16
    p_norm = parse_command_line("scroll 0 -8")
    assert p_norm is not None and p_norm.args["dy"] == -8

    # Compact AX elements expose checkbox checked state and control current value!
    formatted = _format_compact_elements(
        [
            {"id": "#1", "role": "AXCheckBox", "name": "Policy Guard", "value": "1", "frame": {"x": 10, "y": 10, "w": 20, "h": 20}},
            {"id": "#2", "role": "AXCheckBox", "name": "MFA", "value": "0", "frame": {"x": 10, "y": 40, "w": 20, "h": 20}},
            {"id": "#3", "role": "AXPopUpButton", "name": "Priority", "value": "High", "frame": {"x": 10, "y": 80, "w": 80, "h": 24}},
        ],
        {"screen_width": 1000, "screen_height": 800, "image_width": 1000, "image_height": 800},
    )
    assert "[checked]" in formatted[0] and "[unchecked]" in formatted[1] and 'val="High"' in formatted[2]

    # Native scroll returning verified=False with a real frame_hash change is visually verified!
    session, sent = brain
    async def dispatch(*, command, **_kwargs):
        session._accept_frame({"frame_hash": "after-scroll-hash"})
        return {"ok": True, "verified": False, "detail": "Scrolled", "snapshot": session.latest_frame}

    async def settle(**_kwargs):
        return True, 1

    async def run():
        session._accept_frame({"frame_hash": "before-scroll-hash"})
        monkeypatch.setattr(session, "_dispatch_to_client", dispatch)
        monkeypatch.setattr(session.settle_ring, "wait_for_change", settle)
        session.llm = Planner([["scroll 0 -8", 'done "Scrolled down"']])
        done = await run_orbit(session, sent, "Scroll down the page")
        assert done["ok"]
        orb = session.orbits.get_orbit(done["orbit_id"])
        assert orb is not None and orb.steps[0].verified is True

    asyncio.run(run())


