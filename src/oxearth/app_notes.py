from __future__ import annotations

import json
import os
from pathlib import Path
import secrets
import stat
from threading import RLock
from typing import Dict, Optional
import unicodedata


MAX_APP_KEY_LENGTH = 160
MAX_NOTE_LENGTH = 2000
_MAX_STORE_BYTES = 256 * 1024


def normalize_app_key(app: str) -> str:
    key = " ".join(unicodedata.normalize("NFKC", app).casefold().split())
    if not key or len(key) > MAX_APP_KEY_LENGTH or any(ord(char) < 32 or ord(char) == 127 for char in key):
        raise ValueError("Invalid app notes key.")
    return key


class AppNotes:
    """Private, explicitly user-maintained planner hints, separate from run and habit storage."""

    def __init__(self, path: Optional[Path] = None):
        self.path = (path or Path.home() / ".oxearth" / "app_notes.json").expanduser()
        self._lock = RLock()

    def _open_dir(self, create: bool) -> int:
        if create:
            self.path.parent.mkdir(parents=True, mode=0o700, exist_ok=True)
        fd = os.open(self.path.parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        info = os.fstat(fd)
        if info.st_uid != os.getuid() or stat.S_IMODE(info.st_mode) & 0o022:
            os.close(fd)
            raise PermissionError("App notes require an owner-controlled directory.")
        return fd

    def _read(self, dfd: int) -> Dict[str, str]:
        try:
            fd = os.open(self.path.name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=dfd)
        except FileNotFoundError:
            return {}
        with os.fdopen(fd, "rb") as file:
            info = os.fstat(file.fileno())
            if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or stat.S_IMODE(info.st_mode) != 0o600:
                raise PermissionError("App notes must be an owner-only (0600) regular file.")
            raw = file.read(_MAX_STORE_BYTES + 1)
        if len(raw) > _MAX_STORE_BYTES:
            raise ValueError("App notes exceed the store size limit.")
        notes = json.loads(raw)
        if not isinstance(notes, dict):
            raise ValueError("App notes must be a JSON object.")
        out: Dict[str, str] = {}
        for key, value in notes.items():
            if not isinstance(value, str) or len(value) > MAX_NOTE_LENGTH:
                raise ValueError("Invalid app note.")
            out[normalize_app_key(key)] = value
        return out

    def _parse_raw(self, raw: bytes) -> Dict[str, str]:
        if len(raw) > _MAX_STORE_BYTES:
            raise ValueError("App notes exceed the store size limit.")
        notes = json.loads(raw)
        if not isinstance(notes, dict):
            raise ValueError("App notes must be a JSON object.")
        out: Dict[str, str] = {}
        for key, value in notes.items():
            if not isinstance(value, str) or len(value) > MAX_NOTE_LENGTH:
                raise ValueError("Invalid app note.")
            out[normalize_app_key(key)] = value
        return out

    def get(self, app: str) -> str:
        if os.name == "nt":
            try:
                key = normalize_app_key(app)
                if not self.path.exists() or self.path.is_symlink() or not self.path.is_file():
                    return ""
                return self._parse_raw(self.path.read_bytes()).get(key, "")
            except (OSError, ValueError):
                return ""
        dfd = None
        try:
            key = normalize_app_key(app)
            dfd = self._open_dir(create=False)
            return self._read(dfd).get(key, "")
        except (OSError, ValueError):
            return ""
        finally:
            if dfd is not None:
                os.close(dfd)

    def set(self, app: str, note: str) -> None:
        key = normalize_app_key(app)
        if not isinstance(note, str) or len(note) > MAX_NOTE_LENGTH:
            raise ValueError(f"App notes cannot exceed {MAX_NOTE_LENGTH} characters.")
        with self._lock:
            if os.name == "nt":
                self.path.parent.mkdir(parents=True, mode=0o700, exist_ok=True)
                if self.path.parent.is_symlink() or self.path.is_symlink():
                    raise PermissionError("App notes cannot use symlinks.")
                notes = self._parse_raw(self.path.read_bytes()) if self.path.exists() else {}
                if note:
                    notes[key] = note
                else:
                    notes.pop(key, None)
                raw = json.dumps(notes, ensure_ascii=False).encode("utf-8")
                if len(raw) > _MAX_STORE_BYTES:
                    raise ValueError("App notes exceed the store size limit.")
                tmp = self.path.parent / f".app_notes-{secrets.token_hex(8)}"
                try:
                    tmp.write_bytes(raw)
                    os.replace(tmp, self.path)
                finally:
                    if tmp.exists():
                        try:
                            tmp.unlink()
                        except OSError:
                            pass
                return
            dfd = self._open_dir(create=True)
            temp = None
            try:
                notes = self._read(dfd)
                if note:
                    notes[key] = note
                else:
                    notes.pop(key, None)
                raw = json.dumps(notes, ensure_ascii=False).encode("utf-8")
                if len(raw) > _MAX_STORE_BYTES:
                    raise ValueError("App notes exceed the store size limit.")
                name = f".app_notes-{secrets.token_hex(8)}"
                fd = os.open(name, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600, dir_fd=dfd)
                temp = name
                with os.fdopen(fd, "wb") as file:
                    os.fchmod(file.fileno(), 0o600)
                    file.write(raw)
                    file.flush()
                    os.fsync(file.fileno())
                os.replace(temp, self.path.name, src_dir_fd=dfd, dst_dir_fd=dfd)
                temp = None
                os.fsync(dfd)
            finally:
                if temp is not None:
                    os.unlink(temp, dir_fd=dfd)
                os.close(dfd)
