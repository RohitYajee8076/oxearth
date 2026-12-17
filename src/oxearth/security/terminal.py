from __future__ import annotations

from collections import OrderedDict
from dataclasses import dataclass, field
import re
from threading import RLock
from typing import Optional


_BLOCKED_PROGRAMS = frozenset({
    "sudo", "su", "doas", "dd", "diskutil", "fdisk", "parted", "mkfs", "mke2fs",
    "ssh", "scp", "sftp", "nc", "ncat", "netcat", "socat", "telnet",
    "sh", "bash", "zsh", "fish", "dash", "ksh", "osascript", "pwsh", "powershell", "cmd.exe",
    "eval", "exec", "source", ".", "xargs", "busybox", "printenv", "set", "export",
    "if", "then", "else", "for", "while", "until", "do", "case", "function",
})
_WRAPPERS = frozenset({"builtin", "command", "env", "nohup", "time", "nice"})
_ASSIGNMENT = re.compile(r"[A-Za-z_][A-Za-z0-9_]*=")
_PYTHON = re.compile(r"python(?:[0-9]+(?:\.[0-9]+)*)?\Z")
_CREDENTIAL_INDICATORS = (".env", ".ssh", ".aws", ".netrc", ".kube", "api_key", "access_token", "id_rsa", "id_ed25519")
_RETURN_KEYS = frozenset({
    "return", "enter", "kp_enter", "ctrl+j", "ctrl+m", "ctrl+o", "ctrl+d",
})


@dataclass(frozen=True)
class TerminalVerdict:
    allowed: bool
    submitted: bool = False
    reason: str = ""


@dataclass(frozen=True)
class TerminalTransition:
    session_id: str
    revision: int
    verdict: TerminalVerdict
    line: Optional[str] = field(repr=False)


class TerminalBufferGuard:
    """Track only observable shell edits; unknown edits cannot silently authorize Return."""

    MAX_COMMAND_LENGTH = 8192
    MAX_SESSIONS = 128

    def __init__(self, *, assume_empty_prompt: bool = True) -> None:
        self._states: OrderedDict[str, tuple[int, Optional[str]]] = OrderedDict()
        self._revision = 0
        self._assume_empty_prompt = assume_empty_prompt
        self._lock = RLock()

    def _state(self, session_id: str) -> tuple[int, Optional[str]]:
        return self._states.get(session_id, (0, "" if self._assume_empty_prompt else None))

    def prepare(
        self, session_id: str, *, text: Optional[str] = None, key: Optional[str] = None, submit: bool = False
    ) -> TerminalTransition:
        if (text is None) == (key is None):
            raise ValueError("Provide either terminal text or a key.")
        with self._lock:
            revision, line = self._state(session_id)
            explicit_submit = submit
            if text is not None:
                # Check size before parsing, including newline detection on an untrusted paste.
                if len(text) > self.MAX_COMMAND_LENGTH:
                    return TerminalTransition(session_id, revision, TerminalVerdict(
                        False, submit, "Terminal paste exceeds the safety limit."
                    ), line)
                if any(ord(char) < 32 and char not in "\t\r\n" or ord(char) == 127 for char in text):
                    return TerminalTransition(session_id, revision, TerminalVerdict(
                        False, submit, "Terminal paste contains untracked control input."
                    ), line)
                submit = submit or "\r" in text or "\n" in text
                if line is not None:
                    if len(line) + len(text) > self.MAX_COMMAND_LENGTH:
                        return TerminalTransition(session_id, revision, TerminalVerdict(
                            False, submit, "Terminal command exceeds the safety limit."
                        ), line)
                    line += text
            else:
                if key in {"\n", "\r"}:
                    combo = "return"
                elif len(key or "") > 128:
                    return TerminalTransition(session_id, revision, TerminalVerdict(
                        False, False, "Terminal key chord exceeds the safety limit."
                    ), line)
                else:
                    parts = [part.strip().lower() for part in (key or "").split("+") if part.strip()]
                    combo = "+".join("ctrl" if part == "control" else part for part in parts)
                if combo in _RETURN_KEYS or combo.rsplit("+", 1)[-1] in _RETURN_KEYS:
                    submit = True
                elif combo in {"ctrl+c", "ctrl+u"}:
                    # Ctrl+U only clears to the cursor. An unknown cursor cannot establish a clean prompt.
                    line = "" if combo == "ctrl+c" or line is not None else None
                elif combo in {"backspace", "delete", "ctrl+h"}:
                    if line is not None:
                        line = line[:-1]
                elif combo == "space" or (len(combo) == 1 and combo.isascii() and combo.isprintable()):
                    if line is not None:
                        if len(line) == self.MAX_COMMAND_LENGTH:
                            return TerminalTransition(session_id, revision, TerminalVerdict(
                                False, False, "Terminal command exceeds the safety limit."
                            ), line)
                        line += " " if combo == "space" else combo
                else:
                    # History, cursor motion, completion and clipboard shortcuts can change unseen text.
                    line = None

            if not submit:
                return TerminalTransition(session_id, revision, TerminalVerdict(True), line)
            if line is None:
                return TerminalTransition(session_id, revision, TerminalVerdict(
                    False, True, "Terminal line could not be verified; cancel it with Ctrl+C before submitting."
                ), line)
            reason = self.dangerous_reason(line)
            # A denied Return was not posted: leave the old line intact so retries still cannot execute it.
            remainder = ""
            if text is not None and not explicit_submit:
                remainder = line.replace("\r", "\n").rsplit("\n", 1)[-1]
            return TerminalTransition(session_id, revision, TerminalVerdict(not reason, True, reason), remainder)

    def commit(self, transition: TerminalTransition) -> bool:
        with self._lock:
            if not transition.verdict.allowed or self._state(transition.session_id)[0] != transition.revision:
                return False
            self._revision += 1
            self._states[transition.session_id] = (self._revision, transition.line)
            self._states.move_to_end(transition.session_id)
            if len(self._states) > self.MAX_SESSIONS:
                self._states.popitem(last=False)
                self._assume_empty_prompt = False
            return True

    def feed_text(self, session_id: str, text: str, *, submit: bool = False) -> TerminalVerdict:
        """Record typed text or a known paste, checking embedded submits before accepting it."""
        with self._lock:
            transition = self.prepare(session_id, text=text, submit=submit)
            self.commit(transition)
            return transition.verdict

    def feed_key(self, session_id: str, key: str) -> TerminalVerdict:
        """Record a key/chord, returning a veto before posting a dangerous submit."""
        with self._lock:
            transition = self.prepare(session_id, key=key)
            self.commit(transition)
            return transition.verdict

    @classmethod
    def dangerous_reason(cls, command: str) -> str:
        """Scan bounded input once; this is a denylist, not a general shell sandbox."""
        if len(command) > cls.MAX_COMMAND_LENGTH:
            return "Terminal command exceeds the safety limit."
        words: list[str] = []
        token: list[str] = []
        quote = ""
        escaped = False
        started = False

        for char in command:
            if escaped:
                if char in "\r\n":
                    return "Shell line continuation prevents safe terminal submission."
                token.append(char)
                escaped = False
                continue
            if char == "\\" and quote != "'":
                escaped = True
                started = True
            elif quote:
                if char == quote:
                    quote = ""
                elif quote == '"' and char in "$`":
                    return "Terminal expansion may execute commands or disclose credentials."
                else:
                    token.append(char)
            elif char in "\"'":
                quote = char
                started = True
            elif char in "$`<>!(){}":
                return "Terminal expansion, redirection or nested shell syntax is blocked."
            elif char in " \t\r\n;|&":
                if started:
                    words.append("".join(token))
                    token.clear()
                    started = False
                if char not in " \t":
                    reason = cls._inspect_words(words)
                    if reason:
                        return reason
                    words.clear()
            elif ord(char) < 32 or ord(char) == 127:
                return "Terminal command contains untracked control input."
            else:
                token.append(char)
                started = True
        if quote or escaped:
            return "Incomplete shell quoting prevents safe terminal submission."
        if started:
            words.append("".join(token))
        return cls._inspect_words(words)

    @staticmethod
    def _inspect_words(words: list[str]) -> str:
        if not words:
            return ""
        lower = [word.lower() for word in words]
        if any(indicator in word for word in lower for indicator in _CREDENTIAL_INDICATORS):
            return "Terminal command may read or disclose credentials."
        for index, word in enumerate(lower):
            if _ASSIGNMENT.match(word):
                continue
            program = word.rsplit("/", 1)[-1]
            if program in _WRAPPERS:
                if index + 1 == len(lower) or lower[index + 1].startswith("-"):
                    return "Terminal wrapper obscures the actual command."
                continue
            args = lower[index + 1:]
            if (
                program in _BLOCKED_PROGRAMS
                or program.startswith("mkfs.")
                or program in {"rm", "chown", "shutdown", "reboot"}
                or (program == "chmod" and any(arg in {"777", "0777", "a+rwx", "ugo+rwx"} for arg in args))
                or (program == "find" and any(arg in {"-delete", "-exec", "-execdir", "-ok"} for arg in args))
                or (_PYTHON.fullmatch(program) and any(arg.startswith("-") and "c" in arg[1:] for arg in args))
                or (program in {"curl", "wget"} and any("@" in arg or arg.startswith("file:") for arg in args))
            ):
                return "Terminal command matches a destructive, privileged, or data-transfer rule."
            return ""
        return ""
