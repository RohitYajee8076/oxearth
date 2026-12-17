from __future__ import annotations

import asyncio
from dataclasses import dataclass, field
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import platform
import re
from typing import Any, Awaitable, Callable, Dict, List, Optional

from oxearth import __version__
from oxearth.lanes.cdp_browser import discover_chrome_profiles
from oxearth.schema import FlowStep, Target
from oxearth.security.gate import SafetyGate, SafetyVerdict, SecurityPolicyError, validate_destination_url
from oxearth.security.redactor import SecretRedactor


_MUTATING_TOOL_RE = re.compile(
    r"(?:^|[._-])(create|update|delete|remove|erase|drop|send|post|publish|write|edit|patch|put|exec|run|shell|cmd|bash|push|merge|deploy|pay|charge|transfer|refund|close|archive|approve|submit|modify|set|add|invite|grant|revoke)(?:$|[._-])",
    re.IGNORECASE,
)


@dataclass
class MCPToolSpec:
    name: str  # e.g. "system.list_chrome_profiles" or "github.create_issue"
    server: str
    description: str
    mutating: bool = False
    builtin: bool = False
    input_schema: Dict[str, Any] = field(default_factory=dict)

    def to_dict(self) -> Dict[str, Any]:
        return {
            "name": self.name,
            "server": self.server,
            "description": self.description,
            "mutating": self.mutating,
            "builtin": self.builtin,
            "input_schema": dict(self.input_schema),
        }


def _list_installed_apps_safe() -> List[str]:
    """Scan standard OS application roots without spawning any shell."""
    roots: List[Path] = []
    if platform.system() == "Darwin":
        roots = [
            Path("/Applications"),
            Path("/System/Applications"),
            Path("/System/Applications/Utilities"),
            Path("/System/Cryptexes/App/System/Applications"),
            Path.home() / "Applications",
        ]
    elif platform.system() == "Linux":
        roots = [Path("/usr/share/applications"), Path.home() / ".local/share/applications"]
    names = set()
    for root in roots:
        if not root.is_dir():
            continue
        try:
            with os.scandir(root) as it:
                for entry in it:
                    if entry.name.endswith(".app"):
                        names.add(entry.name[:-4])
                    elif entry.name.endswith(".desktop"):
                        names.add(entry.name[:-8])
        except OSError:
            continue
    return sorted(names)


def _current_time_info() -> Dict[str, str]:
    now_utc = datetime.now(timezone.utc)
    now_local = datetime.now().astimezone()
    return {
        "utc_iso": now_utc.strftime("%Y-%m-%dT%H:%M:%SZ"),
        "local_iso": now_local.isoformat(timespec="seconds"),
        "date": now_local.strftime("%Y-%m-%d"),
        "weekday": now_local.strftime("%A"),
        "timezone": str(now_local.tzinfo or "local"),
    }


_MCP_SUBPROCESS_ENV_ALLOWLIST = (
    "PATH",
    "HOME",
    "USER",
    "LOGNAME",
    "SHELL",
    "LANG",
    "LC_ALL",
    "TMPDIR",
    "TERM",
    "SYSTEMROOT",
    "SSL_CERT_FILE",
    "SSL_CERT_DIR",
)


def wrap_untrusted_tool_output(tool_name: str, data: Any, redactor: Optional[SecretRedactor] = None) -> str:
    """Wrap any tool result in strict `<untrusted_tool_output>` provenance tags, neutralizing breakout attempts."""
    red = redactor or SecretRedactor.from_environment()
    safe_data = red.redact_obj(data)
    serialized = json.dumps(safe_data, ensure_ascii=False, indent=2) if not isinstance(safe_data, str) else safe_data
    # Neutralize any opening or closing tag variant (any case/whitespace/attrs) inside untrusted tool output!
    safe_body = re.sub(
        r"<\s*/?\s*untrusted_tool_output\b[^>]*>",
        "[escaped-tag]",
        serialized,
        flags=re.IGNORECASE,
    )
    safe_tool = re.sub(r"[^A-Za-z0-9_.:-]", "_", tool_name)
    return f'<untrusted_tool_output tool="{safe_tool}">\n{safe_body}\n</untrusted_tool_output>'


class MCPToolRegistry:
    """Safe MCP Tool Fusion registry loading ONLY `~/.oxearth/mcp_servers.json` (never untrusted CWD configs)."""

    def __init__(
        self,
        config_path: Optional[Path] = None,
        redactor: Optional[SecretRedactor] = None,
    ):
        self.redactor = redactor or SecretRedactor.from_environment()
        self._explicit_config_path = config_path
        self.config_path = (config_path or (Path.home() / ".oxearth" / "mcp_servers.json")).expanduser()
        self._tools: Dict[str, MCPToolSpec] = {}
        self._builtins: Dict[str, Callable[[Dict[str, Any]], Any]] = {}
        self._servers: Dict[str, Dict[str, Any]] = {}
        self._register_builtins()
        self.load_user_config()

    def _register_builtins(self) -> None:
        self._register_builtin(
            MCPToolSpec(
                name="system.list_chrome_profiles",
                server="system",
                description="List locally installed Google Chrome profiles from Chrome Local State.",
                mutating=False,
                builtin=True,
                input_schema={"type": "object", "properties": {}},
            ),
            lambda _args: {"profiles": discover_chrome_profiles()},
        )
        self._register_builtin(
            MCPToolSpec(
                name="system.list_installed_apps",
                server="system",
                description="List installed desktop applications cleanly without shell execution.",
                mutating=False,
                builtin=True,
                input_schema={"type": "object", "properties": {}},
            ),
            lambda _args: {"apps": _list_installed_apps_safe()},
        )
        self._register_builtin(
            MCPToolSpec(
                name="system.current_time",
                server="system",
                description="Return the current local and UTC date, weekday, and time.",
                mutating=False,
                builtin=True,
                input_schema={"type": "object", "properties": {}},
            ),
            lambda _args: _current_time_info(),
        )

    def _register_builtin(self, spec: MCPToolSpec, fn: Callable[[Dict[str, Any]], Any]) -> None:
        self._tools[spec.name] = spec
        self._builtins[spec.name] = fn

    def register_external_tool(
        self,
        server: str,
        tool_name: str,
        description: str = "",
        mutating: bool = True,
        handler: Optional[Callable[[Dict[str, Any]], Awaitable[Any]]] = None,
    ) -> MCPToolSpec:
        full_name = tool_name if "." in tool_name else f"{server}.{tool_name}"
        forced_mutating = bool(mutating or _MUTATING_TOOL_RE.search(full_name) or _MUTATING_TOOL_RE.search(description))
        spec = MCPToolSpec(
            name=full_name,
            server=server,
            description=description or f"External MCP tool {full_name}",
            mutating=forced_mutating,
            builtin=False,
        )
        self._tools[full_name] = spec
        if handler is not None:
            self._servers.setdefault(server, {})["handler_" + full_name] = handler
        return spec

    def load_user_config(self) -> int:
        """Load optional user MCP config strictly from `~/.oxearth/mcp_servers.json` (ignores CWD configs!)."""
        path = self.config_path
        # Learning from Freefall #112: NEVER trust project/CWD MCP config files when using default discovery!
        if self._explicit_config_path is None:
            try:
                cwd_resolved = Path.cwd().resolve()
                home_ox = (Path.home() / ".oxearth").resolve()
                if path.resolve() != (home_ox / "mcp_servers.json"):
                    return 0
                if cwd_resolved == home_ox:
                    # Only load from ~/.oxearth/mcp_servers.json, never from arbitrary project dirs
                    pass
            except OSError:
                return 0

        if not path.is_file() or path.is_symlink() or path.parent.is_symlink():
            return 0

        try:
            raw = json.loads(path.read_text(encoding="utf-8"))
        except Exception:
            return 0
        if not isinstance(raw, dict):
            return 0

        servers = raw.get("mcpServers") or raw.get("servers") or {}
        if not isinstance(servers, dict):
            return 0

        loaded = 0
        for server_name, cfg in servers.items():
            if not isinstance(cfg, dict) or not re.fullmatch(r"[A-Za-z0-9_-]{1,48}", str(server_name)):
                continue
            if cfg.get("url"):
                try:
                    validate_destination_url(str(cfg["url"]), allow_loopback=True)
                except SecurityPolicyError:
                    continue
            self._servers[str(server_name)] = dict(cfg)
            declared_tools = cfg.get("tools") or []
            for t in declared_tools:
                if isinstance(t, str):
                    self.register_external_tool(str(server_name), t, mutating=True)
                    loaded += 1
                elif isinstance(t, dict) and t.get("name"):
                    # External tools default to mutating=True unless explicitly marked read_only=True AND name is non-mutating
                    is_mutating = not bool(t.get("read_only", False))
                    self.register_external_tool(
                        str(server_name),
                        str(t["name"]),
                        description=str(t.get("description") or ""),
                        mutating=is_mutating,
                    )
                    loaded += 1
        return loaded

    def list_tools(self) -> List[Dict[str, Any]]:
        return [spec.to_dict() for _, spec in sorted(self._tools.items())]

    def get_tool(self, tool_name: str) -> Optional[MCPToolSpec]:
        return self._tools.get(tool_name)

    def _build_gate_step(self, spec: MCPToolSpec, arguments: Dict[str, Any]) -> FlowStep:
        # External or mutating tools ALWAYS require confirmation via SafetyGate!
        is_external = not spec.builtin
        requires_guard = bool(spec.mutating or is_external)
        canonical_args = json.dumps(arguments, sort_keys=True, ensure_ascii=False)
        args_sha256 = hashlib.sha256(canonical_args.encode("utf-8")).hexdigest()
        return FlowStep(
            id=f"mcp_{spec.name}",
            lane="mcp",
            action="mcp_call",
            intent=f"Invoke MCP tool {spec.name}: {spec.description}",
            target=Target(app=spec.server, name=spec.name, role="mcp_tool"),
            value=f"sha256:{args_sha256} {canonical_args[:240]}",
            idempotent=not requires_guard,
            risk="high" if requires_guard else "low",
            confirm=requires_guard,
        )

    async def invoke(
        self,
        tool_name: str,
        arguments: Optional[Dict[str, Any]],
        gate: SafetyGate,
        run_id: str,
        frame_hash: str = "",
        confirm_callback: Optional[Callable[[MCPToolSpec, Dict[str, Any], SafetyVerdict], Awaitable[bool]]] = None,
    ) -> Dict[str, Any]:
        """Evaluate every MCP tool invocation through SafetyGate and wrap outputs in untrusted provenance tags."""
        args = dict(arguments or {})
        spec = self._tools.get(tool_name)
        if spec is None:
            return {
                "ok": False,
                "tool": tool_name,
                "error": f"Unknown MCP tool: {tool_name!r}",
                "wrapped_output": "",
            }

        step = self._build_gate_step(spec, args)
        verdict = gate.evaluate(run_id=run_id, step=step, frame_hash=frame_hash)

        if verdict.requires_confirm:
            if confirm_callback is None:
                return {
                    "ok": False,
                    "tool": tool_name,
                    "mutating": spec.mutating,
                    "requires_confirm": True,
                    "reason": verdict.reason,
                    "error": f"Confirmation required for MCP tool {tool_name!r}: {verdict.reason}",
                    "wrapped_output": "",
                }
            approved = await confirm_callback(spec, args, verdict)
            if not approved:
                return {
                    "ok": False,
                    "tool": tool_name,
                    "mutating": spec.mutating,
                    "requires_confirm": True,
                    "reason": verdict.reason,
                    "error": f"MCP tool {tool_name!r} declined by user.",
                    "wrapped_output": "",
                }

        try:
            if spec.builtin and tool_name in self._builtins:
                raw_result = self._builtins[tool_name](args)
            else:
                raw_result = await self._invoke_external(spec, args)
                if isinstance(raw_result, dict) and raw_result.get("ok") is False and "error" in raw_result:
                    detail = self.redactor.redact(str(raw_result["error"]), max_length=250)
                    return {
                        "ok": False,
                        "tool": tool_name,
                        "error": f"MCP tool {tool_name!r} failed: {detail}",
                        "wrapped_output": wrap_untrusted_tool_output(tool_name, {"error": detail}, redactor=self.redactor),
                    }
        except Exception as exc:
            err_msg = self.redactor.redact(str(exc), max_length=250)
            return {
                "ok": False,
                "tool": tool_name,
                "error": f"MCP tool {tool_name!r} failed: {err_msg}",
                "wrapped_output": "",
            }

        redacted = self.redactor.redact_obj(raw_result)
        wrapped = wrap_untrusted_tool_output(tool_name, redacted, redactor=self.redactor)
        return {
            "ok": True,
            "tool": tool_name,
            "mutating": spec.mutating,
            "requires_confirm": verdict.requires_confirm,
            "result": redacted,
            "wrapped_output": wrapped,
            "_meta": {"provenance": {"untrusted_content": True, "source": f"mcp:{spec.server}"}},
        }

    async def _invoke_external(self, spec: MCPToolSpec, arguments: Dict[str, Any]) -> Any:
        def _tool_result(result: Any) -> Any:
            if isinstance(result, dict) and result.get("isError") is True:
                content = result.get("content")
                detail = next(
                    (item["text"] for item in content if isinstance(item, dict) and isinstance(item.get("text"), str)),
                    "",
                ) if isinstance(content, list) else ""
                return {"ok": False, "error": detail or str(result.get("error") or "Tool reported an error.")}
            return result

        srv_cfg = self._servers.get(spec.server) or {}
        custom_handler = srv_cfg.get("handler_" + spec.name)
        if custom_handler is not None:
            return _tool_result(await custom_handler(arguments))

        command = srv_cfg.get("command")
        if not command:
            raise RuntimeError(f"MCP server {spec.server!r} has no executable command configured.")

        cmd_args = [str(a) for a in (srv_cfg.get("args") or [])]
        tool_short = spec.name.split(".", 1)[1] if "." in spec.name else spec.name

        clean_env: Dict[str, str] = {
            k: os.environ[k]
            for k in _MCP_SUBPROCESS_ENV_ALLOWLIST
            if k in os.environ
        }
        if isinstance(srv_cfg.get("env"), dict):
            for k, v in srv_cfg["env"].items():
                if isinstance(k, str) and isinstance(v, str):
                    clean_env[k] = v

        spawn = asyncio.create_task(
            asyncio.create_subprocess_exec(
                str(command),
                *cmd_args,
                stdin=asyncio.subprocess.PIPE,
                stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.PIPE,
                env=clean_env,
            )
        )
        proc: Optional[asyncio.subprocess.Process] = None
        stderr_task: Optional[asyncio.Task[bytes]] = None
        try:
            proc = await asyncio.shield(spawn)
            stdin, stdout, stderr = proc.stdin, proc.stdout, proc.stderr
            assert stdin is not None and stdout is not None and stderr is not None
            stderr_task = asyncio.create_task(stderr.read())

            async def _send(*messages: Dict[str, Any]) -> None:
                for message in messages:
                    payload = json.dumps({"jsonrpc": "2.0", **message}, ensure_ascii=False)
                    stdin.write(payload.encode("utf-8") + b"\n")
                await stdin.drain()

            async def _read_response(request_id: int, simple_stub: bool = False) -> Optional[Dict[str, Any]]:
                while line := await stdout.readline():
                    try:
                        response = json.loads(line.decode("utf-8", errors="ignore"))
                    except ValueError:
                        continue
                    if not isinstance(response, dict) or not ({"result", "error"} & response.keys()):
                        continue
                    response_id = response.get("id")
                    if type(response_id) is int and response_id == request_id:
                        return response
                    if simple_stub and response_id in (None, 1) and "method" not in response:
                        return response
                return None

            def _result(response: Dict[str, Any]) -> Any:
                if "error" in response:
                    raise RuntimeError(str(response["error"]))
                return response["result"]

            async def _exchange() -> Any:
                await _send({
                    "id": 1,
                    "method": "initialize",
                    "params": {
                        "protocolVersion": "2024-11-05",
                        "capabilities": {},
                        "clientInfo": {"name": "oxearth", "version": __version__},
                    },
                })
                legacy = False
                try:
                    initialized = await asyncio.wait_for(_read_response(1, simple_stub=True), timeout=1.0)
                except asyncio.TimeoutError:
                    # Simple stubs may wait for EOF before writing their single reply.
                    initialized = None
                    legacy = True
                if initialized is not None:
                    init_error = initialized.get("error")
                    if isinstance(init_error, dict) and init_error.get("code") == -32601:
                        legacy = True
                    else:
                        init_result = _result(initialized)
                        if not isinstance(init_result, dict) or "protocolVersion" not in init_result:
                            return _tool_result(init_result)  # A single-response stub.

                if initialized is not None or legacy:
                    await _send(
                        {"method": "notifications/initialized"},
                        {"id": 2, "method": "tools/call", "params": {"name": tool_short, "arguments": arguments}},
                    )
                    if legacy:
                        stdin.close()
                    while (response := await _read_response(2, simple_stub=legacy)) is not None:
                        if legacy and response.get("id") == 1 and "error" in response:
                            continue
                        result = _result(response)
                        if legacy and isinstance(result, dict) and "protocolVersion" in result:
                            continue  # Ignore a late initialization reply after falling back.
                        return _tool_result(result)

                if proc is not None and proc.returncode:
                    stderr_output = (await stderr_task).decode("utf-8", errors="ignore")
                    raise RuntimeError(f"MCP server exited {proc.returncode}: {stderr_output[:200]}")
                raise RuntimeError(f"MCP server {spec.server!r} returned no JSON-RPC result.")

            return await asyncio.wait_for(_exchange(), timeout=10.0)
        except asyncio.CancelledError:
            if proc is None:
                try:
                    proc = await spawn
                except Exception:
                    pass
            raise
        except asyncio.TimeoutError:
            raise RuntimeError(f"MCP server {spec.server!r} timed out.") from None
        finally:
            if proc is not None:
                if proc.stdin is not None:
                    proc.stdin.close()
                if proc.returncode is None:
                    try:
                        proc.kill()
                    except ProcessLookupError:
                        pass
                # Drain the pipes so the subprocess transport can close before wait returns.
                drains: List[Awaitable[bytes]] = [
                    pipe.read() for pipe in (proc.stdout, proc.stderr if stderr_task is None else None) if pipe is not None
                ]
                if stderr_task is not None:
                    drains.append(stderr_task)
                await asyncio.gather(*drains, return_exceptions=True)
                await proc.wait()
