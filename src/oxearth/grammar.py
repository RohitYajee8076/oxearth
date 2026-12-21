from __future__ import annotations

from dataclasses import dataclass, field
import json
import math
import re
import string
from typing import Any, Dict, List, Optional, Tuple


@dataclass
class ParsedCommand:
    """Normalized command produced by OxEarth's compact 1-line grammar or NDJSON fallback."""

    command: str
    args: Dict[str, Any] = field(default_factory=dict)
    intent: str = ""
    done: bool = False
    summary: str = ""
    raw: str = ""

    def to_dict(self) -> Dict[str, Any]:
        out: Dict[str, Any] = {
            "command": self.command,
            "args": dict(self.args),
            "intent": self.intent,
        }
        if self.done:
            out["done"] = True
            out["summary"] = self.summary
        return out


_SMART_QUOTES = str.maketrans(
    {
        "\u201c": '"',
        "\u201d": '"',
        "\u201e": '"',
        "\u2018": "'",
        "\u2019": "'",
        "\u00a0": " ",
    }
)

_BULLET_PREFIX_RE = re.compile(r"^(?:[-*•]\s+|\d{1,3}[.)]\s+)")
_ELEMENT_ID_RE = re.compile(r"^#\d+$")
_KV_RE = re.compile(r"""(\w+)\s*=\s*(?:"((?:[^"\\]|\\.)*)"|'((?:[^'\\]|\\.)*)'|([^"'\s]+))(?=\s|$)""")
_MCP_RE = re.compile(r"^mcp\s+([A-Za-z0-9_.-]+)(?:\s+(.*))?$", re.IGNORECASE)
_PROSE_STOP_WORDS = {"the", "a", "an", "to", "for", "of", "in", "on", "with", "and", "then", "now", "will", "should"}
_ESCAPES = {"n": "\n", "r": "\r", "t": "\t", '"': '"', "'": "'", "\\": "\\"}
_KEY_ALIASES = {
    "enter": "return", "ret": "return", "bksp": "delete", "backspace": "delete",
    "del": "forwarddelete", "esc": "escape", "pgup": "pageup", "pgdn": "pagedown",
}
_MODIFIERS = {"cmd": "cmd", "command": "cmd", "ctrl": "ctrl", "control": "ctrl",
              "alt": "alt", "option": "alt", "shift": "shift"}
_MAC_KEYS = set(string.ascii_lowercase + string.digits + "`-=[]\\;',./") | {
    "return", "tab", "space", "delete", "forwarddelete", "escape", "plus",
    "left", "right", "up", "down", "home", "end", "pageup", "pagedown",
    *(f"f{n}" for n in range(1, 13)),
}
_COMMAND_VERBS = {
    "done", "say", "answer", "note", "task", "inspect",
    "open", "chrome", "url", "folder",
    "click", "double", "right", "move", "drag", "stroke",
    "hold", "release", "press", "focus", "fill", "type", "key", "scroll", "wait",
    "draw", "box", "circle", "ellipse", "arrow", "step", "label", "erase", "clear",
    "cdp", "mcp",
}
_HOLDABLE_MODIFIERS = {"cmd", "command", "ctrl", "control", "alt", "option", "shift", "space"}
_MOUSE_BUTTONS = {"left", "right", "middle"}


def normalize_key_combo(raw: str) -> Optional[str]:
    if raw == "+":
        raw = "plus"
    elif raw.endswith("++"):
        raw = raw[:-1] + "plus"
    parts = raw.lower().split("+")
    key = _KEY_ALIASES.get(parts[-1], parts[-1])
    mods = [_MODIFIERS.get(part) for part in parts[:-1]]
    if key not in _MAC_KEYS or None in mods or len(set(mods)) != len(mods):
        return None
    return "+".join([*(modifier for modifier in mods if modifier is not None), key])


def _clean_line(raw: str) -> str:
    s = (raw or "").translate(_SMART_QUOTES).strip()
    if not s:
        return ""
    if s.startswith("```"):
        return ""
    s = _BULLET_PREFIX_RE.sub("", s).strip()
    if len(s) >= 2 and s[0] == "`" and s[-1] == "`" and s.count("`") == 2:
        s = s[1:-1].strip()
    return s


def _unescape_quoted(text: str) -> str:
    return re.sub(r"\\(.)", lambda m: _ESCAPES.get(m[1], m[0]), text)


def _key_values(rest: str) -> Optional[Dict[str, str]]:
    result: Dict[str, str] = {}
    while rest:
        match = _KV_RE.match(rest)
        if match is None:
            return None
        key = match[1].lower()
        if key in result:
            return None
        quoted = match[2] if match[2] is not None else match[3]
        result[key] = _unescape_quoted(quoted) if quoted is not None else match[4]
        rest = rest[match.end():].lstrip()
    return result


def _try_float(tok: str) -> Optional[float]:
    try:
        val = float(tok)
        return val if math.isfinite(val) else None
    except (ValueError, TypeError):
        return None


def _try_int(tok: str) -> Optional[int]:
    f = _try_float(tok)
    if f is None:
        return None
    return int(round(f))


def _is_submit_token(tok: str) -> bool:
    return tok.strip().lower() in ("submit", "enter", "return", "submit=true")


def _split_tokens(line: str) -> Optional[List[str]]:
    tokens = []
    while line:
        if line[0] in ('"', "'"):
            quoted = _extract_quoted_or_tail(line)
            if quoted is None:
                return None
            token, line = quoted
        else:
            parts = line.split(None, 1)
            token, line = parts[0], parts[1] if len(parts) == 2 else ""
            if '"' in token or "'" in token:
                return None
        tokens.append(token)
    return tokens


def _parse_json_fallback(line: str, raw: str) -> Optional[ParsedCommand]:
    if not line.startswith("{"):
        return None
    try:
        obj = json.loads(line)
    except Exception:
        return None
    if not isinstance(obj, dict):
        return None
    if obj.get("done"):
        summary = str(obj.get("summary") or "Completed.").strip()
        return ParsedCommand(command="done", args={"summary": summary}, intent=summary, done=True, summary=summary, raw=raw)
    if "say" in obj and isinstance(obj["say"], str):
        txt = obj["say"].strip()
        return ParsedCommand(command="say", args={"text": txt}, intent=txt, raw=raw)
    cmd = str(obj.get("command") or "").strip()
    if not cmd:
        return None
    args = dict(obj.get("args") or {}) if isinstance(obj.get("args"), dict) else {}
    if cmd == "press_key":
        combo = normalize_key_combo(str(args.get("combo") or ""))
        if combo is None:
            return None
        args["combo"] = combo
    intent = str(obj.get("intent") or obj.get("summary") or cmd).strip()
    return ParsedCommand(command=cmd, args=args, intent=intent, raw=raw)


def _extract_quoted_or_tail(rest: str) -> Optional[Tuple[str, str]]:
    """Extract a leading quoted string and remaining tail, or None if not quoted."""
    s = rest.strip()
    if not s or s[0] not in ('"', "'"):
        return None
    quote = s[0]
    i = 1
    while i < len(s):
        ch = s[i]
        if ch == "\\" and i + 1 < len(s):
            i += 2
            continue
        if ch == quote:
            tail = s[i + 1:]
            if tail and not tail[0].isspace():
                return None
            return _unescape_quoted(s[1:i]), tail.strip()
        i += 1
    return None


def _normalize_scroll_delta(val: int) -> int:
    if val == 0:
        return 0
    # Models occasionally emit pixel-scale deltas (-400, +1500) instead of scroll lines (-6, -12).
    if abs(val) > 24:
        scaled = max(4, min(16, round(abs(val) / 60.0)))
        return -scaled if val < 0 else scaled
    return max(-20, min(20, val))


def parse_command_line(raw: str) -> Optional[ParsedCommand]:
    """Parse one compact OxEarth v2 command line (or NDJSON object); return None for prose/fences."""
    if "\n" in raw or "\r" in raw.rstrip("\r"):
        return None
    line = _clean_line(raw)
    if not line:
        return None

    # 1. JSON / NDJSON backwards-compatible fallback
    if line.startswith("{"):
        return _parse_json_fallback(line, raw)

    # 2. MCP Tool Fusion: `mcp <server.tool> <json>` (parse BEFORE shlex so JSON braces stay intact!)
    m_mcp = _MCP_RE.match(line)
    if m_mcp:
        tool_name = m_mcp.group(1).strip()
        if "." not in tool_name:
            return None
        json_tail = (m_mcp.group(2) or "").strip()
        arguments: Dict[str, Any] = {}
        if json_tail:
            try:
                parsed_args = json.loads(json_tail)
            except Exception:
                return None
            if not isinstance(parsed_args, dict):
                return None
            arguments = parsed_args
        return ParsedCommand(
            command="mcp_call",
            args={"tool": tool_name, "arguments": arguments},
            intent=f"MCP {tool_name}",
            raw=raw,
        )

    # Split head verb + remainder
    parts = line.split(None, 1)
    verb = parts[0].lower()
    rest = parts[1].strip() if len(parts) > 1 else ""

    # 3. `done ["final summary"]`
    if verb == "done":
        if not rest:
            return ParsedCommand(command="done", args={"summary": "Completed."}, intent="Completed.", done=True, summary="Completed.", raw=raw)
        q = _extract_quoted_or_tail(rest)
        if q is not None:
            if q[1]:
                return None
            summary = q[0].strip() or "Completed."
            return ParsedCommand(command="done", args={"summary": summary}, intent=summary, done=True, summary=summary, raw=raw)
        return None

    # 4. `say "short status"` / `answer "markdown answer card"` / `note "working scratchpad"`
    if verb == "say":
        q = _extract_quoted_or_tail(rest)
        if q is None or q[1]:
            return None
        txt = q[0].strip()
        if not txt:
            return None
        return ParsedCommand(command="say", args={"text": txt}, intent=txt, raw=raw)

    if verb == "answer":
        q = _extract_quoted_or_tail(rest)
        if q is None or q[1]:
            return None
        txt = q[0].strip()
        if not txt:
            return None
        return ParsedCommand(command="answer_card", args={"text": txt}, intent="Answer card", raw=raw)

    if verb == "note":
        q = _extract_quoted_or_tail(rest)
        if q is None or q[1]:
            return None
        txt = q[0].strip()
        if not txt:
            return None
        return ParsedCommand(command="note", args={"text": txt}, intent=f"Note: {txt[:48]}", raw=raw)

    # 4b. `task add "..."` | `task activate ID` | `task done ID`
    if verb == "task":
        sub_parts = rest.split(None, 1)
        if len(sub_parts) != 2:
            return None
        sub, tail = sub_parts[0].lower(), sub_parts[1].strip()
        if sub == "add":
            q = _extract_quoted_or_tail(tail)
            if q is None or q[1] or not q[0].strip():
                return None
            title = q[0].strip()
            return ParsedCommand(command="task_op", args={"op": "add", "title": title}, intent=f"Task + {title[:48]}", raw=raw)
        if sub in ("activate", "done"):
            tid = _try_int(tail)
            if tid is None or tid <= 0:
                return None
            return ParsedCommand(command="task_op", args={"op": sub, "id": tid}, intent=f"Task {sub} #{tid}", raw=raw)
        return None

    # 4c. `inspect X Y W H` (high-resolution Retina crop zoom for next turn)
    if verb == "inspect":
        toks = _split_tokens(rest.replace(",", " "))
        if toks and len(toks) == 4:
            vals = [_try_int(t) for t in toks]
            if all(v is not None for v in vals):
                ix, iy, iw, ih = vals  # type: ignore[misc]
                if iw > 0 and ih > 0:
                    return ParsedCommand(
                        command="inspect",
                        args={"x": ix, "y": iy, "w": iw, "h": ih},
                        intent=f"Inspect ({ix}, {iy}, {iw}x{ih})",
                        raw=raw,
                    )
        return None

    # 4d. `hold <modifier|mouse [left|right|middle]>` / `release <modifier|mouse [left|right|middle]|all>`
    if verb in ("hold", "release"):
        toks = _split_tokens(rest)
        if not toks:
            return None
        head = toks[0].lower()
        cmd_name = "hold_input" if verb == "hold" else "release_input"
        if verb == "release" and head == "all" and len(toks) == 1:
            return ParsedCommand(command=cmd_name, args={"target": "all"}, intent="Release all held inputs", raw=raw)
        if head == "mouse":
            if len(toks) == 1:
                btn = "left"
            elif len(toks) == 2 and toks[1].lower() in _MOUSE_BUTTONS:
                btn = toks[1].lower()
            else:
                return None
            return ParsedCommand(
                command=cmd_name,
                args={"target": "mouse", "button": btn},
                intent=f"{verb.title()} mouse {btn}",
                raw=raw,
            )
        if len(toks) == 1 and head in _HOLDABLE_MODIFIERS:
            norm = _MODIFIERS.get(head, head)
            return ParsedCommand(
                command=cmd_name,
                args={"target": "key", "key": norm},
                intent=f"{verb.title()} {norm}",
                raw=raw,
            )
        return None

    # 5. `open "Safari"` (strictly require quoted arg or 1-2 clean app-name words without prose)
    if verb == "open":
        if not rest:
            return None
        q = _extract_quoted_or_tail(rest)
        if q is not None:
            app_name = q[0].strip()
            if not app_name or q[1]:
                return None
            return ParsedCommand(command="open_app", args={"app": app_name}, intent=f"Open {app_name}", raw=raw)
        words = rest.split()
        if 1 <= len(words) <= 2 and all(re.fullmatch(r"[A-Za-z0-9._-]+", w) for w in words):
            if not any(w.lower() in _PROSE_STOP_WORDS for w in words):
                app_name = " ".join(words)
                return ParsedCommand(command="open_app", args={"app": app_name}, intent=f"Open {app_name}", raw=raw)
        return None

    # 6. `chrome profile="..." url="..."` / `chrome url="..."` / `chrome profile="..."`
    if verb == "chrome":
        if not rest:
            return ParsedCommand(command="open_chrome", args={"profile": "", "url": ""}, intent="Open Google Chrome", raw=raw)
        kv = _key_values(rest)
        if kv:
            if not set(kv.keys()).issubset({"profile", "profile_dir", "url"}):
                return None
            profile = kv.get("profile") or kv.get("profile_dir") or ""
            url = kv.get("url") or ""
            intent_parts = ["Open Chrome"]
            if profile:
                intent_parts.append(f"({profile})")
            if url:
                intent_parts.append(url)
            args: Dict[str, Any] = {"profile": profile, "url": url}
            if kv.get("profile_dir"):
                args["profile_dir"] = kv["profile_dir"]
            return ParsedCommand(command="open_chrome", args=args, intent=" ".join(intent_parts), raw=raw)
        q = _extract_quoted_or_tail(rest)
        if q is not None and not q[1] and q[0].startswith(("http://", "https://")):
            return ParsedCommand(command="open_chrome", args={"profile": "", "url": q[0]}, intent=f"Open Chrome {q[0]}", raw=raw)
        return None

    # 7. `url "https://..."`
    if verb == "url":
        if not rest:
            return None
        q = _extract_quoted_or_tail(rest)
        if q is not None:
            target_url, tail = q
            args = {"url": target_url.strip()}
            if tail:
                options = _key_values(tail)
                if options is not None and options.keys() == {"app"}:
                    args["app"] = options["app"]
                else:
                    return None
            return ParsedCommand(command="open_url", args=args, intent=f"Open {args['url']}", raw=raw)
        if re.fullmatch(r"(?:https?://|mailto:)[^\"'\s]+", rest, flags=re.IGNORECASE):
            return ParsedCommand(command="open_url", args={"url": rest}, intent=f"Open {rest}", raw=raw)
        return None

    # 8. `folder "~/Downloads"`
    if verb == "folder":
        if not rest:
            return None
        q = _extract_quoted_or_tail(rest)
        if q is not None and not q[1]:
            return ParsedCommand(command="open_folder", args={"path": q[0].strip()}, intent=f"Open folder {q[0].strip()}", raw=raw)
        if len(rest.split()) == 1 and not rest.startswith(('"', "'")) and (rest.startswith(("~", "/")) or "/" in rest):
            return ParsedCommand(command="open_folder", args={"path": rest}, intent=f"Open folder {rest}", raw=raw)
        return None

    # 9. `click X Y` / `click #N` / `double X Y` / `right X Y`
    if verb in ("click", "double", "right"):
        toks = _split_tokens(rest)
        if not toks:
            return None
        if verb == "click" and len(toks) == 1 and _ELEMENT_ID_RE.match(toks[0]):
            return ParsedCommand(command="ax_press", args={"element_id": toks[0]}, intent=f"Click {toks[0]}", raw=raw)
        if len(toks) == 2:
            x = _try_float(toks[0])
            y = _try_float(toks[1])
            if x is not None and y is not None:
                cmd_name = {"click": "click", "double": "double_click", "right": "right_click"}[verb]
                return ParsedCommand(
                    command=cmd_name,
                    args={"x": int(round(x)), "y": int(round(y))},
                    intent=f"{cmd_name} ({int(round(x))}, {int(round(y))})",
                    raw=raw,
                )
        return None

    # 9b. `move X Y`, `drag X1 Y1 X2 Y2`, `stroke X1 Y1 X2 Y2 [X3 Y3 ...]`
    if verb == "move":
        toks = _split_tokens(rest.replace(",", " "))
        if toks and len(toks) == 2:
            x, y = _try_float(toks[0]), _try_float(toks[1])
            if x is not None and y is not None:
                ix, iy = int(round(x)), int(round(y))
                return ParsedCommand(command="move", args={"x": ix, "y": iy}, intent=f"Move ({ix}, {iy})", raw=raw)
        return None

    if verb == "drag":
        toks = _split_tokens(rest.replace(",", " "))
        if toks and len(toks) == 4:
            vals = [_try_float(t) for t in toks]
            if all(v is not None for v in vals):
                x1, y1, x2, y2 = (int(round(v)) for v in vals)  # type: ignore[arg-type]
                return ParsedCommand(
                    command="drag",
                    args={"x": x1, "y": y1, "x2": x2, "y2": y2},
                    intent=f"Drag ({x1}, {y1}) -> ({x2}, {y2})",
                    raw=raw,
                )
        return None

    if verb == "stroke":
        toks = _split_tokens(rest.replace(",", " "))
        if toks and len(toks) >= 4 and len(toks) % 2 == 0 and len(toks) <= 240:
            vals = [_try_float(t) for t in toks]
            if all(v is not None for v in vals):
                points = [
                    {"x": int(round(vals[i])), "y": int(round(vals[i + 1]))}  # type: ignore[arg-type]
                    for i in range(0, len(vals), 2)
                ]
                return ParsedCommand(
                    command="stroke",
                    args={"points": points},
                    intent=f"Stroke ({len(points)} pts)",
                    raw=raw,
                )
        return None

    # 10. `press #N` (AX press) OR `press <combo>` (key press)
    if verb in ("press", "key"):
        if verb == "press" and _ELEMENT_ID_RE.fullmatch(rest):
            return ParsedCommand(command="ax_press", args={"element_id": rest}, intent=f"Press {rest}", raw=raw)
        combo = normalize_key_combo(rest)
        if combo:
            return ParsedCommand(command="press_key", args={"combo": combo}, intent=f"Press {combo}", raw=raw)
        return None

    # 11. `focus #N`
    if verb == "focus":
        toks = _split_tokens(rest)
        if toks and len(toks) == 1 and _ELEMENT_ID_RE.match(toks[0]):
            return ParsedCommand(command="ax_focus", args={"element_id": toks[0]}, intent=f"Focus {toks[0]}", raw=raw)
        return None

    # 12. `fill #N "text" [submit]` / `type #N "text" [submit]` / `type "text" [submit]`
    if verb in ("fill", "type"):
        if not rest:
            return None
        # Check for `#N` element prefix
        m_el = re.match(r"^(#\d+)\s+(.+)$", rest)
        if m_el:
            el_id = m_el.group(1)
            after_el = m_el.group(2).strip()
            q = _extract_quoted_or_tail(after_el)
            if q is None:
                return None
            txt, tail = q
            submit = False
            if tail:
                if _is_submit_token(tail):
                    submit = True
                else:
                    return None
            return ParsedCommand(
                command="ax_fill",
                args={"element_id": el_id, "text": txt, "submit": submit},
                intent=f"Fill {el_id}" + (" and submit" if submit else ""),
                raw=raw,
            )
        if verb == "type":
            q = _extract_quoted_or_tail(rest)
            if q is None:
                return None
            txt, tail = q
            submit = False
            if tail:
                if _is_submit_token(tail):
                    submit = True
                else:
                    return None
            return ParsedCommand(
                command="type_text",
                args={"text": txt, "submit": submit},
                intent="Type text" + (" and submit" if submit else ""),
                raw=raw,
            )
        return None

    # 14. `scroll [X Y] DX DY`
    if verb == "scroll":
        toks = _split_tokens(rest)
        if not toks:
            return None
        if len(toks) in (2, 4):
            values = [_try_int(token) for token in toks]
            if all(value is not None for value in values):
                args = dict(zip(("x", "y", "dx", "dy") if len(toks) == 4 else ("dx", "dy"), values))
                args["dx"] = _normalize_scroll_delta(int(args["dx"]))
                args["dy"] = _normalize_scroll_delta(int(args["dy"]))
                return ParsedCommand(command="scroll", args=args, intent=f"Scroll ({args['dx']}, {args['dy']})", raw=raw)
        if len(toks) == 1 and toks[0].lower() in ("down", "up", "left", "right"):
            dx, dy = {"down": (0, -6), "up": (0, 6), "left": (6, 0), "right": (-6, 0)}[toks[0].lower()]
            return ParsedCommand(command="scroll", args={"dx": dx, "dy": dy}, intent=f"Scroll {toks[0].lower()}", raw=raw)
        return None

    # 15. `wait MS`
    if verb == "wait":
        toks = _split_tokens(rest)
        if toks and len(toks) == 1:
            m_ms = re.fullmatch(r"(\d+)(?:ms)?", toks[0].lower())
            if m_ms:
                ms = int(m_ms.group(1))
                if 0 <= ms <= 60000:
                    return ParsedCommand(command="wait", args={"ms": ms}, intent=f"Wait {ms} ms", raw=raw)
        return None

    # 16. Visual overlays: `draw <shape> ...` OR direct `box|circle|ellipse|arrow|step|label|erase|clear ...`
    if verb == "draw":
        return _parse_draw_command(rest, raw)
    if verb in ("box", "circle", "ellipse", "arrow", "step", "label", "erase", "clear"):
        return _parse_draw_command(f"{verb} {rest}".strip(), raw)

    # 17. Live Browser CDP: `cdp goto|click|fill|read ...`
    if verb == "cdp":
        return _parse_cdp_command(rest, raw)

    return None


def _parse_draw_command(rest: str, raw: str) -> Optional[ParsedCommand]:
    parts = rest.split(None, 1)
    if not parts:
        return None
    shape = parts[0].lower()
    if shape not in ("circle", "arrow", "highlight", "box", "ellipse", "step", "label", "erase", "clear"):
        return None
    tail = parts[1].strip() if len(parts) == 2 else ""
    args: Dict[str, Any] = {"shape": shape}

    if shape == "clear":
        if tail:
            return None
        return ParsedCommand(command="annotate", args=args, intent="Clear overlays", raw=raw)

    if shape == "erase":
        toks = _split_tokens(tail)
        if not toks or len(toks) != 1:
            return None
        args["target_id"] = toks[0].lstrip("@")
        return ParsedCommand(command="annotate", args=args, intent=f"Erase @{args['target_id']}", raw=raw)

    # Support key=value form as well as positional coordinates
    if re.match(r"\w+\s*=", tail):
        pairs = _key_values(tail)
        if not pairs:
            return None
        for k, v_str in pairs.items():
            num = _try_float(v_str)
            if k in {"x", "y", "x2", "y2", "w", "h", "r", "radius", "step_number"}:
                if num is None:
                    return None
                args[k] = int(round(num))
            elif k in {"element_id", "label", "id", "target_id"}:
                args[k] = v_str
            else:
                return None
        return ParsedCommand(command="annotate", args=args, intent=str(args.get("label") or f"Draw {shape}"), raw=raw)

    rem = _split_tokens(tail)
    if rem is None:
        return None
    if rem and _ELEMENT_ID_RE.fullmatch(rem[0]):
        args["element_id"] = rem[0]
        args["label"] = " ".join(rem[1:])
        return ParsedCommand(command="annotate", args=args, intent=args["label"] or f"Draw {shape}", raw=raw)
    nums: List[int] = []
    label_parts: List[str] = []
    for tok in rem:
        if not label_parts:
            iv = _try_int(tok)
            if iv is not None:
                nums.append(iv)
                continue
        label_parts.append(tok)
    label = " ".join(label_parts).strip()

    if shape == "circle":
        if len(nums) < 2:
            return None
        args["x"], args["y"] = nums[0], nums[1]
        if len(nums) >= 3:
            args["radius"] = nums[2]
    elif shape == "arrow":
        if len(nums) < 4:
            return None
        args["x"], args["y"], args["x2"], args["y2"] = nums[0], nums[1], nums[2], nums[3]
    elif shape in ("highlight", "box", "ellipse"):
        if len(nums) < 4:
            return None
        args["x"], args["y"], args["w"], args["h"] = nums[0], nums[1], nums[2], nums[3]
    elif shape == "step":
        if len(nums) < 3:
            return None
        args["step_number"], args["x"], args["y"] = nums[0], nums[1], nums[2]
    elif shape == "label":
        if len(nums) < 2 or not label:
            return None
        args["x"], args["y"] = nums[0], nums[1]
    if label:
        args["label"] = label
    return ParsedCommand(command="annotate", args=args, intent=label or f"Draw {shape}", raw=raw)


def _parse_cdp_command(rest: str, raw: str) -> Optional[ParsedCommand]:
    if not rest:
        return None
    sub_parts = rest.split(None, 1)
    sub = sub_parts[0].lower()
    tail = sub_parts[1].strip() if len(sub_parts) > 1 else ""

    if sub == "read":
        if tail:
            return None
        return ParsedCommand(command="cdp_read", args={}, intent="Read live browser DOM", raw=raw)

    if sub == "goto":
        if not tail:
            return None
        q = _extract_quoted_or_tail(tail)
        if q is not None and not q[1]:
            return ParsedCommand(command="cdp_goto", args={"url": q[0].strip()}, intent=f"CDP goto {q[0].strip()}", raw=raw)
        if re.fullmatch(r"https?://\S+", tail):
            return ParsedCommand(command="cdp_goto", args={"url": tail}, intent=f"CDP goto {tail}", raw=raw)
        return None

    if sub == "click":
        if not tail:
            return None
        q = _extract_quoted_or_tail(tail)
        if q is not None and not q[1]:
            return ParsedCommand(command="cdp_click", args={"target": q[0].strip()}, intent=f"CDP click {q[0].strip()}", raw=raw)
        if len(tail.split()) == 1 and not tail.startswith(('"', "'")):
            return ParsedCommand(command="cdp_click", args={"target": tail}, intent=f"CDP click {tail}", raw=raw)
        return None


    if sub == "fill":
        if not tail:
            return None
        q1 = _extract_quoted_or_tail(tail)
        if q1 is None:
            return None
        target_str, after_target = q1
        q2 = _extract_quoted_or_tail(after_target)
        if q2 is None:
            return None
        value_str, after_val = q2
        submit = False
        if after_val:
            if _is_submit_token(after_val):
                submit = True
            else:
                return None
        return ParsedCommand(
            command="cdp_fill",
            args={"target": target_str, "text": value_str, "submit": submit},
            intent=f"CDP fill {target_str}" + (" and submit" if submit else ""),
            raw=raw,
        )

    return None


class CommandStreamParser:
    """Track non-command output and precise correction hints without executing malformed lines."""

    def __init__(self) -> None:
        self.unparsed_lines: List[str] = []
        self.errors: List[str] = []

    def parse(self, raw: str) -> Optional[ParsedCommand]:
        cmd = parse_command_line(raw)
        line = _clean_line(raw)
        if cmd is None and line:
            self.unparsed_lines.append(raw)
            parts = line.split(None, 1)
            verb = parts[0].lower()
            rest = parts[1] if len(parts) == 2 else ""
            if ((verb in {"key", "press"} and (len(rest.split()) <= 1 or "+" in rest))
                    or (line.startswith("{") and '"press_key"' in line)):
                self.errors.append(
                    "Invalid macOS key combo: use cmd/ctrl/alt/shift plus one supported key "
                    "(e.g. return, pagedown, f12, or cmd+[)."
                )
            elif line.startswith("{") or (verb in _COMMAND_VERBS and ('"' in rest or rest.startswith(("'", "#")))):
                self.errors.append(
                    f"Malformed {verb if verb in _COMMAND_VERBS else 'JSON'} command: "
                    r"emit one complete command per line, close quotes on that line, and escape newlines as \n."
                )
        return cmd


class StreamGuard:
    """Deduplicates retransmitted offset-tagged deltas, reorders bounded out-of-order chunks,
    and aborts cleanly on contradictory mid-stream restarts."""

    def __init__(self, max_buffer: int = 256):
        self.max_buffer = max_buffer
        self.committed: str = ""
        self.cursor: int = 0
        self.pending: Dict[int, str] = {}
        self.aborted: bool = False
        self.abort_reason: Optional[str] = None
        self._line_buf: str = ""

    def _abort(self, reason: str) -> str:
        self.aborted = True
        self.abort_reason = reason
        self.pending.clear()
        return ""

    def feed(self, delta: str, offset: Optional[int] = None) -> str:
        if self.aborted or not delta:
            return ""
        pos = self.cursor if offset is None else offset
        if pos < 0:
            return self._abort(f"Negative stream offset: {pos}")

        end = pos + len(delta)

        # Case 1: Fully within already-committed prefix -> verify identical retransmit
        if end <= self.cursor:
            if self.committed[pos:end] != delta:
                return self._abort(
                    f"Contradictory mid-stream restart at offset {pos}: "
                    f"expected {self.committed[pos:end]!r}, got {delta!r}"
                )
            return ""

        # Case 2: Partial overlap with committed prefix -> verify overlap then trim
        if pos < self.cursor:
            overlap = self.cursor - pos
            if self.committed[pos:] != delta[:overlap]:
                return self._abort(
                    f"Contradictory overlapping delta at offset {pos}"
                )
            delta = delta[overlap:]
            pos = self.cursor

        # Case 3: Future out-of-order chunk -> buffer up to max_buffer
        if pos > self.cursor:
            existing = self.pending.get(pos)
            if existing is not None:
                if existing != delta:
                    return self._abort(f"Contradictory buffered delta at offset {pos}")
                return ""
            if len(self.pending) >= self.max_buffer:
                return self._abort("Out-of-order stream buffer overflow")
            self.pending[pos] = delta
            return ""

        # Case 4: Exact next contiguous chunk at self.cursor
        emitted_parts: List[str] = [delta]
        self.committed += delta
        self.cursor += len(delta)

        # Drain any buffered chunks that are now contiguous or overlapping
        while self.pending:
            next_pos = min(self.pending.keys())
            if next_pos > self.cursor:
                break
            chunk = self.pending.pop(next_pos)
            c_end = next_pos + len(chunk)
            if c_end <= self.cursor:
                if self.committed[next_pos:c_end] != chunk:
                    return self._abort(f"Contradictory buffered retransmit at offset {next_pos}")
                continue
            if next_pos < self.cursor:
                overlap = self.cursor - next_pos
                if self.committed[next_pos:] != chunk[:overlap]:
                    return self._abort(f"Contradictory buffered overlap at offset {next_pos}")
                chunk = chunk[overlap:]
            emitted_parts.append(chunk)
            self.committed += chunk
            self.cursor += len(chunk)

        return "".join(emitted_parts)

    def feed_lines(self, delta: str, offset: Optional[int] = None) -> List[str]:
        """Feed a delta and return every newly completed newline-terminated line immediately."""
        accepted = self.feed(delta, offset=offset)
        if not accepted:
            return []
        self._line_buf += accepted
        lines: List[str] = []
        while "\n" in self._line_buf:
            line, self._line_buf = self._line_buf.split("\n", 1)
            lines.append(line)
        return lines

    def flush(self) -> List[str]:
        """Return any final trailing line when the stream ends (unless aborted)."""
        if self.aborted or not self._line_buf.strip():
            self._line_buf = ""
            return []
        tail = self._line_buf
        self._line_buf = ""
        return [tail]
