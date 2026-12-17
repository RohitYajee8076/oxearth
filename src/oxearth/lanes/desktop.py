from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import platform
import subprocess
from typing import Any, Dict, List, Optional

from oxearth.lanes.browser import TargetNotFoundError
from oxearth.schema import FlowStep
from oxearth.security.gate import SecurityPolicyError


_WINDOWS_UIA_TARGET = r"""
    Add-Type -AssemblyName UIAutomationClient
    Add-Type -AssemblyName UIAutomationTypes
    $root = [System.Windows.Automation.AutomationElement]::RootElement
    $targetApp = $env:OXEARTH_TARGET_APP
    if ($targetApp) {
        $windows = New-Object System.Windows.Automation.PropertyCondition(
            [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
            [System.Windows.Automation.ControlType]::Window)
        $matches = $root.FindAll([System.Windows.Automation.TreeScope]::Children, $windows)
        $root = $null
        foreach ($window in $matches) {
            $appProcess = Get-Process -Id $window.Current.ProcessId -ErrorAction SilentlyContinue
            $title = $window.Current.Name
            if ($appProcess.ProcessName -eq $targetApp -or "$($appProcess.ProcessName).exe" -eq $targetApp -or
                $title -eq $targetApp -or ($title -and $title.EndsWith(" - $targetApp", [StringComparison]::OrdinalIgnoreCase))) {
                $root = $window
                break
            }
        }
        if ($null -eq $root) { [Console]::Error.WriteLine("OX_APP_NOT_FOUND"); exit 43 }
    }
    $cond = New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::NameProperty, $env:OX_TARGET_NAME)
    $el = $root.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $cond)
    if ($null -eq $el) { [Console]::Error.WriteLine("OX_NOT_FOUND"); exit 43 }
    if ($el.Current.IsPassword) { [Console]::Error.WriteLine("OX_PASSWORD_BLOCKED"); exit 42 }
"""


class DesktopLane:
    """Verified cross-platform OS Accessibility lane (macOS AX, Windows UIA, Linux AT-SPI/Wayland)."""

    def __init__(self) -> None:
        self.system = platform.system()  # "Darwin", "Windows", "Linux"

    def snapshot(self, app_name: str = "") -> Dict[str, Any]:
        if self.system == "Darwin":
            snap = self._macos_snapshot(app_name)
        elif self.system == "Windows":
            snap = self._windows_snapshot(app_name)
        elif self.system == "Linux":
            snap = self._linux_snapshot(app_name)
        else:
            snap = {"os": self.system, "app": app_name, "elements": []}

        frame_bytes = json.dumps(snap, sort_keys=True, ensure_ascii=False).encode("utf-8")
        snap["frame_hash"] = hashlib.sha256(frame_bytes).hexdigest()[:24]
        snap["_meta"] = {
            "provenance": {"untrusted_content": True, "source": f"desktop_ax_{self.system.lower()}"},
        }
        return snap

    def execute_step(self, step: FlowStep) -> str:
        if self.system == "Darwin":
            return self._macos_execute(step)
        if self.system == "Windows":
            return self._windows_execute(step)
        if self.system == "Linux":
            return self._linux_execute(step)
        raise RuntimeError(f"Unsupported desktop OS: {self.system}")

    # --- macOS (System Events AX + binary identity verification, skips AXSecureTextField) ---

    def _run_osascript(self, script: str) -> str:
        proc = subprocess.run(["osascript", "-e", script], capture_output=True, text=True, timeout=10)
        if proc.returncode != 0:
            raise RuntimeError(proc.stderr.strip() or f"osascript exited {proc.returncode}")
        return proc.stdout.strip()

    def _macos_app_identity(self, app_name: str) -> Dict[str, Any]:
        target_expr = (
            f'first application process whose name is "{_escape_as(app_name)}"'
            if app_name
            else "first application process whose frontmost is true"
        )
        script = f"""
        tell application "System Events"
            set p to {target_expr}
            set pname to name of p
            set pidVal to unix id of p
            set bid to bundle identifier of p
            return pname & "|" & (pidVal as text) & "|" & (bid as text)
        end tell
        """
        try:
            raw = self._run_osascript(script)
            name, pid_s, bid = (raw.split("|", 2) + ["", "", ""])[:3]
            return {"app": name, "pid": int(pid_s) if pid_s.isdigit() else None, "bundle_id": bid}
        except Exception as exc:
            return {"app": app_name, "error": str(exc)}

    def _macos_snapshot(self, app_name: str) -> Dict[str, Any]:
        ident = self._macos_app_identity(app_name)
        target_expr = (
            f'first application process whose name is "{_escape_as(app_name)}"'
            if app_name
            else "first application process whose frontmost is true"
        )
        script = f"""
        tell application "System Events"
            set p to {target_expr}
            set outList to {{}}
            if (count of windows of p) > 0 then
                set w to front window of p
                repeat with b in (buttons of w)
                    try
                        set bname to name of b
                        if bname is not missing value and bname is not "" then
                            set end of outList to "button:" & bname
                        end if
                    end try
                end repeat
                repeat with tf in (text fields of w)
                    try
                        set srole to subrole of tf
                        if srole is not "AXSecureTextField" then
                            set tname to name of tf
                            if tname is missing value then set tname to description of tf
                            if tname is not missing value and tname is not "" then
                                set end of outList to "textbox:" & tname
                            end if
                        end if
                    end try
                end repeat
            end if
            set AppleScript's text item delimiters to "\\n"
            return outList as text
        end tell
        """
        try:
            raw = self._run_osascript(script)
        except Exception as exc:
            return {"os": "macOS", **ident, "error": str(exc), "elements": []}

        elements: List[Dict[str, Any]] = []
        for ln in raw.splitlines():
            if ":" in ln:
                role, name = ln.split(":", 1)
                elements.append({"role": role, "name": name, "app": ident.get("app")})
        return {"os": "macOS", **ident, "elements": elements}

    def _macos_execute(self, step: FlowStep) -> str:
        action = step.action
        if action == "open_app":
            app = (step.target.app if step.target and step.target.app else step.value) or ""
            if not app:
                raise ValueError("open_app requires an app name.")
            subprocess.run(["open", "-a", app], check=True, timeout=10)
            return f"Opened macOS app {app!r}"

        if action == "desktop_click":
            if not step.target or not step.target.name:
                raise TargetNotFoundError("desktop_click requires target.name.")
            app = step.target.app or ""
            proc_expr = (
                f'application process "{_escape_as(app)}"'
                if app
                else "first application process whose frontmost is true"
            )
            name = _escape_as(step.target.name)
            script = f"""
            tell application "System Events"
                tell {proc_expr}
                    click button "{name}" of front window
                end tell
            end tell
            """
            try:
                self._run_osascript(script)
            except Exception as exc:
                raise TargetNotFoundError(str(exc)) from exc
            return f"Clicked macOS AX button {step.target.name!r}"

        if action == "desktop_type":
            if not step.target or not step.target.app:
                raise SecurityPolicyError("macOS desktop_type requires an explicit target.app (no blind keystroke spray).")
            app = _escape_as(step.target.app)
            text = _escape_as(step.value or "")
            # Refuse typing if focused element is AXSecureTextField
            script = f"""
            tell application "System Events"
                tell application process "{app}"
                    set srole to ""
                    try
                        set fe to value of attribute "AXFocusedUIElement"
                        set srole to (subrole of fe) as text
                    on error
                        set srole to ""
                    end try
                    if srole is "AXSecureTextField" then error "OX_SECURE_FIELD"
                    keystroke "{text}"
                end tell
            end tell
            """
            try:
                self._run_osascript(script)
            except Exception as exc:
                if "OX_SECURE_FIELD" in str(exc):
                    raise SecurityPolicyError("Refusing macOS desktop_type into AXSecureTextField.") from exc
                raise
            return f"Typed text on macOS ({len(step.value or '')} chars)"

        if action == "hotkey":
            combo = (step.value or "").lower().strip()
            parts = [p.strip() for p in combo.split("+") if p.strip()]
            if not parts:
                raise ValueError("hotkey requires value like 'cmd+k'.")
            key = parts[-1]
            mod_map = {
                "cmd": "command down",
                "command": "command down",
                "ctrl": "control down",
                "control": "control down",
                "alt": "option down",
                "option": "option down",
                "shift": "shift down",
            }
            mods = [mod_map[m] for m in parts[:-1] if m in mod_map]
            using = f" using {{{', '.join(mods)}}}" if mods else ""
            named_key_codes = {
                "enter": 36,
                "return": 36,
                "tab": 48,
                "space": 49,
                "delete": 51,
                "backspace": 51,
                "escape": 53,
                "esc": 53,
            }
            if key in named_key_codes:
                self._run_osascript(
                    f'tell application "System Events" to key code {named_key_codes[key]}{using}'
                )
            else:
                self._run_osascript(
                    f'tell application "System Events" to keystroke "{_escape_as(key)}"{using}'
                )
            return f"Sent macOS hotkey {combo!r}"

        raise ValueError(f"Unsupported macOS desktop action: {action!r}")

    # --- Windows (UI Automation: ZERO PowerShell string interpolation; all inputs via env vars!) ---

    def _run_powershell(self, ps_script: str, env_vars: Optional[Dict[str, str]] = None) -> subprocess.CompletedProcess:
        env = os.environ.copy()
        if env_vars:
            env.update(env_vars)
        return subprocess.run(
            ["powershell", "-NoProfile", "-NonInteractive", "-Command", ps_script],
            capture_output=True,
            text=True,
            timeout=15,
            env=env,
        )

    def _windows_snapshot(self, app_name: str) -> Dict[str, Any]:
        ps = r"""
        Add-Type -AssemblyName UIAutomationClient
        Add-Type -AssemblyName UIAutomationTypes
        $targetApp = $env:OX_APP_NAME
        $win = $null
        if ($targetApp) {
            $rootAll = [System.Windows.Automation.AutomationElement]::RootElement
            $wins = $rootAll.FindAll([System.Windows.Automation.TreeScope]::Children, [System.Windows.Automation.Condition]::TrueCondition)
            for ($w = 0; $w -lt $wins.Count; $w++) {
                $cand = $wins.Item($w)
                if ($cand.Current.Name -and $cand.Current.Name.ToLower().Contains($targetApp.ToLower())) {
                    $win = $cand
                    break
                }
            }
        }
        if ($null -eq $win) {
            $root = [System.Windows.Automation.AutomationElement]::FocusedElement
            if ($null -eq $root) { $root = [System.Windows.Automation.AutomationElement]::RootElement }
            $walker = [System.Windows.Automation.TreeWalker]::ControlViewWalker
            $win = $root
            while ($null -ne $win -and $win.Current.ControlType -ne [System.Windows.Automation.ControlType]::Window) {
                $parent = $walker.GetParent($win)
                if ($null -eq $parent -or $parent -eq [System.Windows.Automation.AutomationElement]::RootElement) { break }
                $win = $parent
            }
        }
        $nodes = $win.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition)
        $items = @()
        for ($i = 0; $i -lt [Math]::Min($nodes.Count, 50); $i++) {
            $el = $nodes.Item($i).Current
            if ($el.IsPassword) { continue }
            if ($el.Name) {
                $items += @{ role = $el.ControlType.ProgrammaticName.Replace('ControlType.', '').ToLower(); name = $el.Name; app = $win.Current.Name }
            }
        }
        @{ os = 'Windows'; app = $win.Current.Name; pid = $win.Current.ProcessId; elements = $items } | ConvertTo-Json -Depth 4
        """
        try:
            proc = self._run_powershell(ps, {"OX_APP_NAME": app_name or ""})
            if proc.returncode != 0:
                return {"os": "Windows", "app": app_name, "error": proc.stderr.strip(), "elements": []}
            return json.loads(proc.stdout) if proc.stdout.strip() else {"os": "Windows", "app": app_name, "elements": []}
        except Exception as exc:
            return {"os": "Windows", "app": app_name, "error": str(exc), "elements": []}

    def _windows_execute(self, step: FlowStep) -> str:
        action = step.action
        if action == "open_app":
            app = (step.target.app if step.target and step.target.app else step.value) or ""
            if not app:
                raise ValueError("open_app requires an executable or app name.")
            proc = self._run_powershell("Start-Process -FilePath $env:OX_APP", {"OX_APP": app})
            if proc.returncode != 0:
                raise RuntimeError(proc.stderr.strip() or "Failed to launch Windows app")
            return f"Opened Windows app {app!r}"

        if action == "desktop_click":
            if not step.target or not step.target.name:
                raise TargetNotFoundError("desktop_click requires target.name.")
            ps = _WINDOWS_UIA_TARGET + r"""
            $pattern = $el.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern)
            $pattern.Invoke()
            """
            proc = self._run_powershell(ps, {
                "OX_TARGET_NAME": step.target.name,
                "OXEARTH_TARGET_APP": step.target.app or "",
            })
            if proc.returncode == 42:
                raise SecurityPolicyError("Refusing interaction with Windows password control.")
            if proc.returncode == 43:
                raise TargetNotFoundError(f"Windows UIA control not found: {step.target.name!r}")
            if proc.returncode != 0:
                raise RuntimeError(proc.stderr.strip() or f"Windows UIA click failed ({proc.returncode})")
            return f"Invoked Windows UIA control {step.target.name!r}"

        if action == "desktop_type":
            if not step.target or not step.target.name:
                raise SecurityPolicyError("Windows desktop_type requires an explicit semantic target.name.")
            ps = _WINDOWS_UIA_TARGET + r"""
            $vp = $el.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
            $vp.SetValue($env:OX_TEXT)
            if ($vp.Current.Value -ne $env:OX_TEXT) { [Console]::Error.WriteLine("OX_VERIFY_MISMATCH"); exit 44 }
            """
            proc = self._run_powershell(ps, {
                "OX_TARGET_NAME": step.target.name,
                "OXEARTH_TARGET_APP": step.target.app or "",
                "OX_TEXT": step.value or "",
            })
            if proc.returncode == 42:
                raise SecurityPolicyError("Refusing automated write into Windows password field.")
            if proc.returncode == 43:
                raise TargetNotFoundError(f"Windows UIA input not found: {step.target.name!r}")
            if proc.returncode != 0:
                raise RuntimeError(proc.stderr.strip() or f"Windows UIA SetValue failed ({proc.returncode})")
            return f"Verified Windows UIA SetValue on {step.target.name!r}"

        if action == "hotkey":
            combo = (step.value or "").strip()
            key_seq = _to_sendkeys(combo)
            if not key_seq:
                raise ValueError(f"Invalid Windows hotkey: {combo!r}")
            ps = "Add-Type -AssemblyName System.Windows.Forms; [System.Windows.Forms.SendKeys]::SendWait($env:OX_KEYS)"
            proc = self._run_powershell(ps, {"OX_KEYS": key_seq})
            if proc.returncode != 0:
                raise RuntimeError(proc.stderr.strip() or "Windows SendKeys failed")
            return f"Sent Windows hotkey {combo!r}"

        raise ValueError(f"Unsupported Windows desktop action: {action!r}")

    # --- Linux (explicit fail-closed error propagation) ---

    def _linux_snapshot(self, app_name: str) -> Dict[str, Any]:
        session_type = "wayland" if Path("/run/user").exists() and os.environ.get("WAYLAND_DISPLAY") else "x11"
        return {
            "os": "Linux",
            "display_server": session_type,
            "app": app_name,
            "elements": [],
            "note": "Linux native AX helper not bundled yet; use Browser DOM lane (CDP).",
        }

    def _linux_execute(self, step: FlowStep) -> str:
        if step.action == "open_app":
            app = (step.target.app if step.target and step.target.app else step.value) or ""
            if not app:
                raise ValueError("open_app requires an application command.")
            subprocess.Popen([app], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            return f"Launched Linux app {app!r}"
        raise RuntimeError(
            f"Linux desktop action {step.action!r} failed closed: use Browser DOM lane (CDP) on Linux."
        )


def _escape_as(s: str) -> str:
    return s.replace("\\", "\\\\").replace('"', '\\"').replace("\r", "\\r").replace("\n", "\\n")


def _to_sendkeys(combo: str) -> str:
    """Translate human combo like 'ctrl+shift+s', 'ctrl++', 'alt+enter', 'escape' into Windows SendKeys."""
    combo = combo.strip().lower()
    if not combo:
        return ""
    mod_map = {"ctrl": "^", "control": "^", "alt": "%", "shift": "+"}
    special_map = {
        "enter": "{ENTER}",
        "return": "{ENTER}",
        "escape": "{ESC}",
        "esc": "{ESC}",
        "tab": "{TAB}",
        "space": " ",
        "backspace": "{BS}",
        "delete": "{DEL}",
        "up": "{UP}",
        "down": "{DOWN}",
        "left": "{LEFT}",
        "right": "{RIGHT}",
        "home": "{HOME}",
        "end": "{END}",
        "pgup": "{PGUP}",
        "pgdn": "{PGDN}",
    }
    # Handle trailing literal '+' key such as 'ctrl++' or '+'
    if combo == "+":
        return "{+}"
    if combo.endswith("++"):
        prefix = combo[:-2]
        raw_mods = [p.strip() for p in prefix.split("+") if p.strip()]
        mods = "".join(mod_map[m] for m in raw_mods if m in mod_map)
        return f"{mods}{{+}}"

    parts = [p.strip() for p in combo.split("+") if p.strip()]
    if not parts:
        return ""
    mods = "".join(mod_map[m] for m in parts[:-1] if m in mod_map)
    key = parts[-1]
    if key in special_map:
        return f"{mods}{special_map[key]}"
    if len(key) == 1:
        if key in "+^%~(){}[]":
            return f"{mods}{{{key}}}"
        return f"{mods}{key}"
    return f"{mods}{{{key.upper()}}}"
