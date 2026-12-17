#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."

scenario=${1:-background}
case "$scenario" in background|scroll_notes|guide|privacy) ;; *) echo "Unknown E2E scenario: $scenario" >&2; exit 2 ;; esac
[[ $(uname -s) == Darwin ]] || { echo "OxEarth E2E requires macOS." >&2; exit 2; }
python=${OXEARTH_PYTHON:-.venv/bin/python}
[[ -x "$python" ]] || { echo "OxEarth E2E needs .venv; run make venv-dev." >&2; exit 2; }

umask 077
mkdir -p app/.build
work="app/.build/e2e-$scenario-$$"
mkdir "$work"
trap 'rm -rf "$work"' EXIT

swift build --package-path app --product FixtureApp
swift build --package-path app --target OxEarthClient
bin=$(swift build --package-path app --show-bin-path)

cat > "$work/Probe.swift" <<'SWIFT'
import AppKit
import ApplicationServices
import ImageIO
import OxEarthClient
import OxEarthCore

typealias JSON = [String: Any]

func fail(_ reason: String) -> Never {
    FileHandle.standardError.write(Data((reason + "\n").utf8))
    exit(1)
}

func json(_ path: String) throws -> JSON {
    try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as? JSON ?? [:]
}

func emit(_ record: JSON) throws {
    FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: record))
}

func box(_ record: Any?) -> RectBox? {
    guard let r = record as? JSON, let x = r["x"] as? Double, let y = r["y"] as? Double,
          let w = r["w"] as? Double, let h = r["h"] as? Double else { return nil }
    return RectBox(x: x, y: y, w: w, h: h)
}

func rectangle(_ record: Any?) -> CGRect? {
    box(record).map { CGRect(x: $0.x, y: $0.y, width: $0.w, height: $0.h) }
}

func ax(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
}

func snapshot(_ state: JSON) -> LiveSnapshot {
    let pid = state["pid"] as! pid_t
    let trusted = AXIsProcessTrusted()
    let live = trusted ? AXInspector.captureFrontApp(targetPID: pid) : nil
    var nodes = trusted ? [AXUIElementCreateApplication(pid)] : []
    var byIdentifier: [String: AXUIElement] = [:]
    while let element = nodes.popLast() {
        if let identifier = ax(element, kAXIdentifierAttribute) as? String {
            byIdentifier[identifier] = element
        }
        nodes.append(contentsOf: ax(element, kAXChildrenAttribute) as? [AXUIElement] ?? [])
    }
    var refs: [String: AXUIElement] = [:]
    let elements: [AXElementSnapshot] = (state["elements"] as! [JSON]).compactMap { element in
        let id = element["id"] as! String
        let name = element["identifier"] as! String
        guard name != "password-field" else { return nil }
        var frame = box(element["frame"])
        var role = element["role"] as! String
        if trusted {
            guard let ref = byIdentifier[name], let rect = AXInspector.frame(of: ref) else {
                fail("Cross-process AX could not resolve \(name) in FixtureApp pid \(pid).")
            }
            refs[id] = ref
            frame = RectBox(x: rect.minX, y: rect.minY, w: rect.width, h: rect.height)
            role = AXInspector.role(of: ref)
        }
        return AXElementSnapshot(id: id, role: role, name: name, title: "", frame: frame)
    }
    let display = box(state["display"])!
    return LiveSnapshot(
        frontApp: "OxEarth Fixture", bundleID: "dev.oxearth.fixture", pid: pid,
        windowTitle: "OxEarth Fixture", activeURL: "", screenWidth: Int(display.w), screenHeight: Int(display.h),
        elements: elements, secureFieldHeld: live?.secureFieldHeld ?? false,
        frameHash: live?.frameHash ?? "fixture-appkit", elementRefs: refs
    )
}

func rgba(_ image: CGImage) -> [UInt8] {
    var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
    bytes.withUnsafeMutableBytes { data in
        let context = CGContext(
            data: data.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
            bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        )!
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    }
    return bytes
}

let argv = CommandLine.arguments
switch argv[1] {
case "trust":
    try emit(["trusted": AXIsProcessTrusted()])
case "snapshot":
    let result = snapshot(try json(argv[2]))
    let elements = try JSONSerialization.jsonObject(with: JSONEncoder().encode(result.elements))
    try emit(["elements": elements, "secure_field_held": result.secureFieldHeld, "frame_hash": result.frameHash])
case "execute":
    let result = snapshot(try json(argv[2]))
    let payload = try json(argv[3])
    let mode = OxMode(rawValue: payload["mode"] as! String)!
    var overlay: JSON = [:]
    let response = NativeExecutor.execute(
        command: payload["command"] as! String, args: payload["args"] as! JSON, mode: mode,
        snapshot: result, targetFrame: box(payload["target_frame"]),
        expectedFrameHash: payload["expected_frame_hash"] as? String
    ) { point, rect, text, _, _ in
        overlay = ["label": text]
        if let p = point { overlay["point"] = ["x": p.x, "y": p.y] }
        if let r = rect { overlay["frame"] = ["x": r.x, "y": r.y, "w": r.w, "h": r.h] }
    }
    try emit(["ok": response.ok, "detail": response.detail, "overlay": overlay])
case "privacy":
    let state = try json(argv[2])
    let bounds = rectangle(state["capture_rect"])!
    let search = rectangle(state["search_rect"])!
    let field = rectangle(state["password_rect"])
    let url = URL(fileURLWithPath: argv[3])
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let capture = CGImageSourceCreateImageAtIndex(source, 0, nil),
          let screenBitmap = CGContext(
            data: nil, width: capture.width, height: capture.height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
          ) else { fail("Missing AppKit window capture.") }
    // Like a screen frame, the fixture's input to masking is opaque device RGB.
    screenBitmap.draw(capture, in: CGRect(x: 0, y: 0, width: capture.width, height: capture.height))
    guard let raw = screenBitmap.makeImage() else { fail("Could not normalize the window capture.") }

    var rects = field.map { [$0] } ?? []
    if AXIsProcessTrusted() {
        let pid = state["pid"] as! pid_t
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        guard front == pid else { fail("Fixture must be frontmost to test SecureFieldMask.evaluateSynchronously.") }
        let decision = SecureFieldMask.evaluateSynchronously()
        guard !decision.blocked else { fail("Unexpected privacy hold: \(decision.reason)") }
        if let field {
            guard decision.maskRects.contains(where: {
                abs($0.minX - field.minX) <= 1 && abs($0.minY - field.minY) <= 1 &&
                abs($0.width - field.width) <= 1 && abs($0.height - field.height) <= 1
            }) else { fail("Live AX evaluator did not mask the real password field.") }
        } else if !decision.maskRects.isEmpty {
            fail("A password-free fixture produced spurious mask rectangles.")
        }
        rects = decision.maskRects
    }

    let masked = SecureFieldMask.applyMaskRects(rects, to: raw, displayBounds: bounds)
    guard masked.width == raw.width, masked.height == raw.height else { fail("Unexpected full-frame blackout.") }
    let original = rgba(raw), actual = rgba(masked)
    func pixels(_ rect: CGRect, _ inspect: (Int) -> Void) -> Int {
        let sx = CGFloat(raw.width) / bounds.width, sy = CGFloat(raw.height) / bounds.height
        let x1 = Int(ceil((rect.minX - bounds.minX) * sx)), x2 = Int(floor((rect.maxX - bounds.minX) * sx))
        let y1 = Int(ceil((rect.minY - bounds.minY) * sy)), y2 = Int(floor((rect.maxY - bounds.minY) * sy))
        guard 0 <= x1, x1 < x2, x2 <= raw.width, 0 <= y1, y1 < y2, y2 <= raw.height else {
            fail("Fixture AX rectangle lies outside the real capture.")
        }
        for y in y1..<y2 {
            for x in x1..<x2 { inspect((y * raw.width + x) * 4) }
        }
        return (x2 - x1) * (y2 - y1)
    }
    let searched = pixels(search) { i in
        guard original[i..<i+4].elementsEqual(actual[i..<i+4]) else {
            fail("Search pixel at byte \(i) changed from \(Array(original[i..<i+4])) to \(Array(actual[i..<i+4])).")
        }
    }
    var black = 0
    if let field {
        var changed = false
        black = pixels(field) { i in
            let pixel = actual[i..<i+4]
            guard pixel.elementsEqual([0, 0, 0, 255]) else { fail("Password pixel was not opaque black.") }
            changed = changed || !original[i..<i+4].elementsEqual(pixel)
        }
        guard changed else { fail("Fixture password region was already black.") }
    } else {
        guard original == actual else { fail("Password-free pixels changed.") }
    }
    try emit(["black": black, "unchanged_search": searched, "mask_count": rects.count])
default:
    fail("Unknown probe command")
}
SWIFT

if [[ -f "$bin/libOxEarthClient.a" ]]; then
    modules=("$bin/libOxEarthClient.a" "$bin/libOxEarthCore.a")
else
    modules=("$bin"/OxEarthClient.build/*.swift.o "$bin"/OxEarthCore.build/*.swift.o)
fi
swiftc -I "$bin" -I "$bin/Modules" "$work/Probe.swift" "${modules[@]}" -o "$work/Probe" \
    -framework AppKit -framework ApplicationServices -framework Carbon -framework AVFoundation \
    -framework Speech -framework ScreenCaptureKit -framework CoreImage -framework CoreMedia \
    -framework CoreVideo -framework Security

"$python" - "$scenario" "$work" "$bin/FixtureApp" <<'PYTHON'
import asyncio
from contextlib import contextmanager
import hashlib
import json
import math
import os
from pathlib import Path
import secrets
import subprocess
import sys
import time

from oxearth.llm import LLMConfig
from oxearth.savings import SavingsLedger
from oxearth.security.runtime import compute_owner_proof
from oxearth.server.ws_brain import BrainSession

scenario, directory, executable = sys.argv[1:]
work = Path(directory)
probe_exe = work / "Probe"
state_path, command_path, capture_path = (work / name for name in ("state.json", "command.json", "window.png"))
token = secrets.token_hex(32)


def probe(*args):
    return json.loads(subprocess.check_output([probe_exe, *args], timeout=10))


def send_to_fixture(message):
    staging = command_path.with_suffix(".pending")
    staging.write_text(json.dumps(message))
    staging.replace(command_path)


def until(predicate, description, timeout=5):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if result := predicate():
            return result
        time.sleep(0.025)
    raise AssertionError(f"Timed out: {description}")


def state():
    try:
        return json.loads(state_path.read_text())
    except FileNotFoundError:
        return {}


@contextmanager
def fixture(hide_password=False):
    for path in (state_path, command_path, capture_path):
        path.unlink(missing_ok=True)
    env = {
        **os.environ, "FIXTURE_STATE_FILE": str(state_path), "FIXTURE_COMMAND_FILE": str(command_path),
        "FIXTURE_CAPTURE_FILE": str(capture_path), "FIXTURE_HIDE_PASSWORD": str(int(hide_password)),
    }
    with (work / "fixture.log").open("w+") as log:
        process = subprocess.Popen([executable], env=env, stdout=log, stderr=log)
        try:
            def ready():
                if process.poll() is not None:
                    log.seek(0)
                    raise RuntimeError(f"FixtureApp exited {process.returncode}: {log.read()}")
                return state() if capture_path.is_file() else {}
            until(ready, "FixtureApp window (a macOS graphical login or virtual display is required)", 10)
            yield
        finally:
            if process.poll() is None:
                try:
                    send_to_fixture({"action_id": "shutdown", "command": "quit"})
                    assert process.wait(timeout=5) == 0, "FixtureApp did not exit cleanly"
                finally:
                    if process.poll() is None:
                        process.terminate()
                        try:
                            process.wait(timeout=3)
                        except subprocess.TimeoutExpired:
                            process.kill()
                            process.wait()


trusted = probe("trust")["trusted"]
if not trusted:
    print("NOTICE: shell Accessibility not granted. Using real fixture AppKit AX/state and protocol checks; "
          "cross-process AX/HID and the live privacy classifier are not exercised. "
          "To enable them, grant the launching shell Accessibility in System Settings.", flush=True)


def shot(point, origin, size, pixels):
    return math.floor((point - origin) * pixels / size)


def frame(current, *, tick=""):
    native = probe("snapshot", state_path)
    display = current["display"]
    width = min(1280, int(display["w"]))
    height = round(width * display["h"] / display["w"])
    ax = native["elements"]
    digest = hashlib.sha256(json.dumps([
        native["frame_hash"], current["search_value"], current["notes_value"],
        current["scroll_y"], current["send_clicks"], tick,
    ]).encode()).hexdigest()[:26]
    return {
        "type": "frame.update", "frame_hash": digest, "elements": ax, "active_url": "",
        "front_app": "OxEarth Fixture", "bundle_id": "dev.oxearth.fixture", "window_title": "OxEarth Fixture",
        "screen_width": display["w"], "screen_height": display["h"],
        "display_origin_x": display["x"], "display_origin_y": display["y"],
        "image_width": width, "image_height": height, "secure_field_held": native["secure_field_held"],
    }


class ScriptedProvider:
    def __init__(self, turns):
        self.turns = iter(turns)
        self.calls = 0

    async def stream_command_events(self, system, payload, **kwargs):
        self.calls += 1
        assert json.loads(payload)["untrusted_snapshot"]["front_app"] == "OxEarth Fixture"
        for line in next(self.turns, ['done "Fixture scenario complete"']):
            yield line

    async def aclose(self):
        pass


class Client:
    def __init__(self):
        self.dispatched = []
        self.annotations = asyncio.Queue()
        self.completed = asyncio.Queue()
        self.error = None

    async def event(self, message):
        await self.session.handle_message(json.dumps(message))

    async def send(self, raw):
        message = json.loads(raw)
        try:
            if message["type"] == "action.dispatch":
                await self.action(message)
            elif message["type"] == "confirm.request":
                await self.event({
                    "type": "confirm.response", "allow": True, "confirm_id": message["confirm_id"],
                    "ticket_nonce": message["ticket_nonce"], "frame_hash": self.session.latest_frame["frame_hash"],
                })
            elif message["type"] == "task.done":
                await self.completed.put(message)
        except Exception as error:
            self.error = error
            if message["type"] == "action.dispatch":
                await self.event({"type": "action.result", "action_id": message["action_id"], "ok": False,
                                  "detail": str(error)})

    async def action(self, message):
        self.dispatched.append(message)
        before = state()
        command = message["command"]
        if message["mode"] == "guide":
            assert command == "annotate", f"Guide dispatched a mutation: {command}"
        else:
            assert message["mode"] == "background"
        if command == "scroll":
            bounds = next(el["frame"] for el in before["elements"] if el["identifier"] == "scroll-list")
            args = message["args"]
            assert bounds["x"] <= args["x"] <= bounds["x"] + bounds["w"]
            assert bounds["y"] <= args["y"] <= bounds["y"] + bounds["h"]
        if trusted or message["mode"] == "guide":
            native_payload = work / "native.json"
            wire = dict(message)
            if wire.get("expected_frame_hash"):
                assert wire["expected_frame_hash"] == self.session.latest_frame["frame_hash"]
                wire["expected_frame_hash"] = probe("snapshot", state_path)["frame_hash"]
            native_payload.write_text(json.dumps(wire))
            result = probe("execute", state_path, native_payload)
            assert result["ok"], result["detail"]
        else:
            send_to_fixture(message)
            def reply():
                result = state().get("command_result") or {}
                return result if result.get("action_id") == message["action_id"] else None
            result = until(reply, f"fixture-backed {command}")
            assert result["ok"], message
        if message["mode"] == "guide":
            await self.annotations.put((message, result["overlay"]))
        if command == "scroll" or (command == "press_key" and message["args"]["combo"] == "pagedown"):
            after = until(lambda: state() if state()["scroll_y"] > before["scroll_y"] else None, command)
        elif command == "type_text":
            text = message["args"]["text"]
            value_key = "notes_value" if scenario == "scroll_notes" else "search_value"
            after = until(lambda: state() if state()[value_key] == text else None, "complete text landing")
            result["verified_value"] = after[value_key]
        elif command == "press_key":
            after = until(lambda: state() if state()["search_value"] == before["search_value"][:-1] else None,
                          "backspace received")
        elif command == "ax_press":
            after = until(lambda: state() if state()["send_clicks"] == before["send_clicks"] + 1 else None,
                          "fixture button counter incremented")
        else:
            after = state()
        if scenario == "background":
            assert before["cursor"] == after["cursor"], (command, before["cursor"], after["cursor"])
        if command == "annotate":
            snap = self.session.latest_frame
        else:
            snap = frame(after)
        await self.event({
            "type": "action.result", "action_id": message["action_id"], "ok": True, "verified": True,
            "verified_value": result.get("verified_value"), "snapshot": snap,
        })


async def protocol():
    config = LLMConfig("", "https://api.openai.com/v1", "fixture-scripted")
    # Do not read a user's key, .env, MCP configuration, or existing state.
    LLMConfig.from_env = classmethod(lambda cls: config)
    client = Client()
    session = client.session = BrainSession(
        client, token, work, SavingsLedger(work / "ledger.json"), orbits_path=work / "orbits.json",
        mcp_config_path=work / "mcp.json", memory_path=work / "memory.json", app_notes_path=work / "notes.json",
    )
    initial = state()
    snapshot = frame(initial)
    elements = {el["name"]: el for el in snapshot["elements"]}
    assert set(elements) == {"search-field", "notes-editor", "scroll-list", "confirm-send"}
    for el in elements.values():
        assert el["frame"]["w"] > 0 and el["frame"]["h"] > 0, el
    ident = {name: el["id"] for name, el in elements.items()}
    nonce = secrets.token_hex(16)
    mode = "guide" if scenario == "guide" else "background"
    await client.event({
        "type": "session.hello", "protocol_version": 2, "mode": mode, "client_nonce": nonce,
        "owner_proof": compute_owner_proof(token, "client", nonce),
    })
    assert session.authenticated and session.mode == mode
    await client.event(snapshot)
    search, notes, rows = (ident[name] for name in ("search-field", "notes-editor", "scroll-list"))
    if scenario == "guide":
        turns = [
            [f"click {search}"] + [f'draw highlight {notes} "Too early {i}"' for i in range(10)],
            [f'draw highlight {notes} "Review notes"'],
            [f'draw highlight {search} "Review search again"'],
        ]
    elif scenario == "background":
        text = "Background fixture!"
        turns = [[f"focus {search}", f"type {json.dumps(text)}", "press backspace", f"press {ident['confirm-send']}",
                  'done "Background fixture updated"']]
    else:
        rect = elements["scroll-list"]["frame"]
        x = shot(rect["x"] + rect["w"] / 2, snapshot["display_origin_x"],
                 snapshot["screen_width"], snapshot["image_width"])
        y = shot(rect["y"] + rect["h"] / 2, snapshot["display_origin_y"],
                 snapshot["screen_height"], snapshot["image_height"])
        text = "\n".join(f"{i:02d}. Hotel Meridian City Centre and Convention Suites — ₹{i * 569:,}"
                         for i in range(1, 11))
        turns = [[f"focus {notes}", f"type {json.dumps(text, ensure_ascii=False)}", f"focus {rows}",
                  f"scroll {x} {y} 0 -3", "press pagedown", 'done "All 10 lines are in the fixture notes"']]
    planner = session.llm = ScriptedProvider(turns)
    goal = "Guide me through the fixture controls" if scenario == "guide" else "Act on the fixture controls"
    try:
        await client.event({"type": "task.run", "text": goal, "mode": mode, "lane": "native"})
        if scenario == "guide":
            first, overlay = await asyncio.wait_for(client.annotations.get(), 5)
            assert first["step_number"] == 1 and overlay["label"].startswith("1. "), overlay
            assert all(abs(overlay["frame"][key] - initial["search_rect"][key]) <= 1
                       for key in ("x", "y", "w", "h")), overlay
            await asyncio.sleep(0.2)
            assert len(client.dispatched) == 1 and planner.calls == 1
            orbit = first["orbit_id"]
            await client.event({"type": "guide.next", "orbit_id": orbit, "step_number": 2})
            await asyncio.sleep(0.2)
            assert len(client.dispatched) == 1 and planner.calls == 1
            await client.event({"type": "guide.next", "orbit_id": orbit, "step_number": 1})
            second, _ = await asyncio.wait_for(client.annotations.get(), 5)
            assert second["step_number"] == 2
            await client.event(frame(state(), tick="changed observation"))
            third, _ = await asyncio.wait_for(client.annotations.get(), 5)
            assert third["step_number"] == 3
            await client.event({"type": "guide.done", "orbit_id": orbit, "step_number": 3})
        done = await asyncio.wait_for(client.completed.get(), 20)
        if client.error:
            raise client.error
        assert done["ok"], done
        final = state()
        if scenario == "guide":
            assert all(event["command"] == "annotate" for event in client.dispatched)
            assert final["search_value"] == initial["search_value"] == ""
            return "PASS e2e_guide: search annotation within 1 pt; steps 1–3 gated; no input"
        if scenario == "background":
            assert final["search_value"] == text[:-1], final["search_value"]
            assert final["send_clicks"] == 1
            assert initial["cursor"] == final["cursor"], (initial["cursor"], final["cursor"])
            return "PASS e2e_background: typing, Backspace and button press verified; cursor delta 0 px; clean exit"
        assert final["notes_value"] == text and len(text.splitlines()) == 10 and text.count("₹") == 10
        assert final["scroll_y"] > 0, final["scroll_y"]
        return f"PASS e2e_scroll_notes: 10 intact Unicode lines; scroll + Page Down; scroll_y={final['scroll_y']:g}"
    finally:
        await session._cancel_active_task("Fixture E2E finished", notify=False)


if scenario == "privacy":
    with fixture():
        covered = probe("privacy", state_path, capture_path)
        assert covered["black"] > 0 and covered["unchanged_search"] > 0 and covered["mask_count"] > 0
    with fixture(hide_password=True):
        clear = probe("privacy", state_path, capture_path)
        assert clear["black"] == 0 and clear["mask_count"] == 0 and clear["unchanged_search"] > 0
    print(f"PASS e2e_privacy: {covered['black']} opaque black password pixels; "
          f"{covered['unchanged_search']} search pixels unchanged; clean frame unchanged")
else:
    with fixture():
        summary = asyncio.run(protocol())
    print(summary)
PYTHON
