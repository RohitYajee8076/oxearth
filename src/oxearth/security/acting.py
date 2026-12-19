from __future__ import annotations

import ctypes
import errno
import json
import os
from pathlib import Path
import stat
import sys
from threading import Lock
from typing import Optional

try:
    import fcntl
except ImportError:
    fcntl = None

try:
    import msvcrt
except ImportError:
    msvcrt = None

# Lock a high sentinel byte on Windows so mandatory byte-range locking never blocks read_text() on metadata bytes 0..N.
_WIN_LOCK_OFFSET = 0x7FFF_0000


class ActingLockError(RuntimeError):
    """The desktop input lock is busy or could not be established safely."""


class _ProcBSDInfo(ctypes.Structure):
    # Darwin <sys/proc_info.h>: twelve 32-bit identity fields, names, six
    # 32-bit scheduler fields, then the two start time components.
    _fields_ = [
        ("identity", ctypes.c_uint32 * 12),
        ("comm", ctypes.c_char * 16),
        ("name", ctypes.c_char * 32),
        ("scheduler", ctypes.c_uint32 * 6),
        ("start_sec", ctypes.c_uint64),
        ("start_usec", ctypes.c_uint64),
    ]


def _process_start(pid: int) -> tuple[int, int]:
    if sys.platform == "darwin":
        info = _ProcBSDInfo()
        proc_pidinfo = ctypes.CDLL(None, use_errno=True).proc_pidinfo
        proc_pidinfo.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_uint64, ctypes.c_void_p, ctypes.c_int]
        proc_pidinfo.restype = ctypes.c_int
        size = ctypes.sizeof(info)
        if proc_pidinfo(pid, 3, 0, ctypes.byref(info), size) == size and info.identity[3] == pid and info.start_sec:
            return info.start_sec, info.start_usec
    elif sys.platform.startswith("linux"):
        try:
            fields = Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()
            ticks = int(fields[19])
            hz = os.sysconf("SC_CLK_TCK")
            return ticks // hz, ticks % hz * 1_000_000 // hz
        except (OSError, ValueError, IndexError):
            pass
    elif sys.platform == "win32":
        class _FILETIME(ctypes.Structure):
            _fields_ = [("dwLowDateTime", ctypes.c_uint32), ("dwHighDateTime", ctypes.c_uint32)]
        k32 = ctypes.windll.kernel32  # type: ignore[attr-defined]
        k32.GetCurrentProcess.restype = ctypes.c_void_p
        k32.GetProcessTimes.argtypes = [
            ctypes.c_void_p,
            ctypes.POINTER(_FILETIME),
            ctypes.POINTER(_FILETIME),
            ctypes.POINTER(_FILETIME),
            ctypes.POINTER(_FILETIME),
        ]
        k32.GetProcessTimes.restype = ctypes.c_int
        handle = k32.GetCurrentProcess()
        ct, et, kt, ut = _FILETIME(), _FILETIME(), _FILETIME(), _FILETIME()
        if k32.GetProcessTimes(handle, ctypes.byref(ct), ctypes.byref(et), ctypes.byref(kt), ctypes.byref(ut)):
            ft = (ct.dwHighDateTime << 32) | ct.dwLowDateTime
            unix_us = max(1, (ft - 116444736000000000) // 10)
            return unix_us // 1_000_000, unix_us % 1_000_000
    raise ActingLockError("Could not verify process start time for desktop input.")


class ActingLock:
    """Non-blocking, per-user desktop input mutex held across the entire acting session.

    PID/start time metadata is diagnostic, never permission to steal a lock.
    The kernel owns lock lifetime; the inode is intentionally never unlinked.
    """

    def __init__(self, path: Optional[Path] = None, *, mode: str = "drive") -> None:
        self.path = (path or (Path.home() / ".oxearth" / "runtime" / "acting.lock")).expanduser()
        self._skip = mode.strip().lower().replace("_", "-") in {"dry-run", "guide"}
        self._fd: Optional[int] = None
        self._owner_pid: Optional[int] = None
        self._mutex = Lock()

    @property
    def held(self) -> bool:
        with self._mutex:
            return self._fd is not None and self._owner_pid == os.getpid()

    def acquire(self) -> bool:
        """Return False on contention, or True without touching the file for Dry-run/Guide."""
        if self._skip:
            return True
        if fcntl is None and msvcrt is None:
            raise ActingLockError("Desktop input locking is unavailable on this platform.")
        pid = os.getpid()
        with self._mutex:
            if self._fd is not None:
                if self._owner_pid == pid:
                    return False
                os.close(self._fd)  # Drop a descriptor inherited across fork without unlocking the parent.
                self._fd = self._owner_pid = None
            fd = self._open_lock()
            retained = False
            try:
                if fcntl is not None:
                    try:
                        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    except OSError as exc:
                        if exc.errno in (errno.EAGAIN, errno.EACCES):
                            return False
                        raise
                else:
                    try:
                        os.lseek(fd, _WIN_LOCK_OFFSET, os.SEEK_SET)
                        msvcrt.locking(fd, msvcrt.LK_NBLCK, 1)  # type: ignore[union-attr]
                    except OSError:
                        return False
                sec, usec = _process_start(pid)
                metadata = json.dumps({"pid": pid, "start_time_sec": sec, "start_time_usec": usec}).encode() + b"\n"
                if hasattr(os, "fchmod"):
                    os.fchmod(fd, 0o600)
                os.lseek(fd, 0, os.SEEK_SET)
                os.ftruncate(fd, 0)
                if os.write(fd, metadata) != len(metadata):
                    raise ActingLockError("Could not write desktop input lock ownership.")
                os.fsync(fd)
                self._fd, self._owner_pid = fd, pid
                retained = True
                return True
            except OSError as exc:
                raise ActingLockError("Could not establish desktop input lock.") from exc
            finally:
                if not retained:
                    os.close(fd)

    def _open_lock(self) -> int:
        try:
            self.path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
            if os.name == "nt":
                if self.path.parent.is_symlink() or self.path.is_symlink():
                    raise ActingLockError("Desktop input lock cannot use symlinks.")
                return os.open(str(self.path), os.O_RDWR | os.O_CREAT, 0o600)
            dir_fd = os.open(self.path.parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
            try:
                info = os.fstat(dir_fd)
                if info.st_uid != os.getuid() or info.st_mode & 0o022:
                    raise ActingLockError("Desktop input lock directory must be writable only by its owner.")
                fd = os.open(
                    self.path.name, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600, dir_fd=dir_fd
                )
                try:
                    info = os.fstat(fd)
                    if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_nlink != 1:
                        raise ActingLockError("Desktop input lock must be a user-owned regular file.")
                except BaseException:
                    os.close(fd)
                    raise
                return fd
            finally:
                os.close(dir_fd)
        except OSError as exc:
            raise ActingLockError("Could not safely open the desktop input lock.") from exc

    def release(self) -> None:
        with self._mutex:
            fd, owner_pid = self._fd, self._owner_pid
            self._fd = self._owner_pid = None
            if fd is not None:
                try:
                    if owner_pid == os.getpid():
                        if fcntl is not None:
                            fcntl.flock(fd, fcntl.LOCK_UN)
                        elif msvcrt is not None:
                            try:
                                os.lseek(fd, _WIN_LOCK_OFFSET, os.SEEK_SET)
                                msvcrt.locking(fd, msvcrt.LK_UNLCK, 1)
                            except OSError:
                                pass
                finally:
                    os.close(fd)

    def __enter__(self) -> ActingLock:
        if not self.acquire():
            raise ActingLockError("Another OxEarth session is controlling desktop input.")
        return self

    def __exit__(self, exc_type: object, exc: object, traceback: object) -> None:
        self.release()
