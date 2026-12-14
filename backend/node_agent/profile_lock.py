"""Cross-platform exclusive ProfileLock preventing concurrent Tier 1 headless & Tier 2 visual Chromium writes."""

from __future__ import annotations

import asyncio
import json
import os
import threading
import time
from contextlib import asynccontextmanager, contextmanager
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, AsyncIterator, Iterator, Optional


class ProfileLockError(RuntimeError):
    """Base error for profile lock failures."""


class ProfileLockBusyError(ProfileLockError):
    """Raised when a profile directory is already locked by another holder."""

    def __init__(
        self,
        message: str,
        *,
        holder: Optional[str] = None,
        lock_info: Optional[dict[str, Any]] = None,
        lock_path: Optional[Path] = None,
    ) -> None:
        super().__init__(message)
        self.holder = holder
        self.lock_info = lock_info or {}
        self.lock_path = lock_path


class ProfileLock:
    """Exclusive cross-platform lock for `/data/profiles/<account_id>`.

    Uses atomic `os.open(..., os.O_CREAT | os.O_EXCL | os.O_WRONLY)` lockfile creation
    containing JSON `{holder, pid, acquired_at}`, plus optional POSIX `fcntl.flock`
    ONLY when `os.name == "posix"` (never imported at top-level so Windows works cleanly).
    """

    def __init__(
        self,
        profile_dir: str | Path,
        *,
        lock_filename: str = ".profile.lock",
        default_holder: str = "node_agent",
    ) -> None:
        self.profile_dir = Path(profile_dir)
        self.lock_path = self.profile_dir / lock_filename
        self.default_holder = default_holder
        self._thread_lock = threading.RLock()
        self._posix_fd: Optional[int] = None
        self._owned_holder: Optional[str] = None

    def read_lock_info(self) -> Optional[dict[str, Any]]:
        """Read `{holder, pid, acquired_at}` metadata from the lockfile, or None if unlocked."""
        if not self.lock_path.exists():
            return None
        try:
            raw = self.lock_path.read_text(encoding="utf-8")
            if not raw.strip():
                return {"holder": "unknown", "pid": None, "acquired_at": None}
            data = json.loads(raw)
            if isinstance(data, dict):
                return data
            return {"holder": str(data), "pid": None, "acquired_at": None}
        except FileNotFoundError:
            return None
        except (OSError, json.JSONDecodeError):
            return {"holder": "unknown", "pid": None, "acquired_at": None}

    def current_holder(self) -> Optional[str]:
        """Return the active holder name, or None when the profile is unlocked."""
        info = self.read_lock_info()
        if not info:
            return None
        holder = info.get("holder")
        return str(holder) if holder is not None else None

    def is_locked(self) -> bool:
        """Return True if a lockfile currently guards this profile directory."""
        return self.lock_path.exists()

    def acquire(
        self,
        holder: str,
        *,
        timeout: float = 0.0,
        poll_interval: float = 0.05,
    ) -> dict[str, Any]:
        """Atomically acquire the exclusive profile lock for `holder`."""
        cleaned_holder = (holder or "").strip()
        if not cleaned_holder:
            raise ValueError("Lock holder must be a non-empty string")

        self.profile_dir.mkdir(parents=True, exist_ok=True)
        deadline = time.monotonic() + max(0.0, float(timeout))

        while True:
            with self._thread_lock:
                fd: Optional[int] = None
                try:
                    fd = os.open(
                        str(self.lock_path),
                        os.O_CREAT | os.O_EXCL | os.O_WRONLY,
                        0o600,
                    )
                except FileExistsError:
                    info = self.read_lock_info() or {}
                    existing_holder = info.get("holder", "unknown")
                    if time.monotonic() < deadline:
                        pass
                    else:
                        raise ProfileLockBusyError(
                            f"Profile directory '{self.profile_dir}' is already locked by '{existing_holder}'",
                            holder=str(existing_holder),
                            lock_info=info,
                            lock_path=self.lock_path,
                        )
                else:
                    payload = {
                        "holder": cleaned_holder,
                        "pid": os.getpid(),
                        "acquired_at": datetime.now(timezone.utc).isoformat(),
                    }
                    encoded = json.dumps(payload, ensure_ascii=False, sort_keys=True).encode("utf-8")
                    try:
                        if os.name == "posix":
                            import fcntl  # Lazy POSIX-only import (safe on Windows)

                            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                        os.write(fd, encoded)
                        try:
                            os.fsync(fd)
                        except OSError:
                            pass
                        if os.name == "posix":
                            # Keep descriptor open to retain POSIX advisory flock until release().
                            self._posix_fd = fd
                            fd = None
                        else:
                            # On Windows, close descriptor immediately so unlink() works cleanly.
                            os.close(fd)
                            fd = None
                        self._owned_holder = cleaned_holder
                        return payload
                    except Exception:
                        if fd is not None:
                            try:
                                os.close(fd)
                            except OSError:
                                pass
                        try:
                            os.unlink(self.lock_path)
                        except FileNotFoundError:
                            pass
                        raise

            time.sleep(max(0.005, poll_interval))

    def release(self, holder: Optional[str] = None, *, force: bool = False) -> bool:
        """Release the lockfile if held by `holder` (or forcibly when `force=True`)."""
        with self._thread_lock:
            if not self.lock_path.exists():
                self._close_posix_fd_locked()
                self._owned_holder = None
                return False

            info = self.read_lock_info() or {}
            existing_holder = info.get("holder")
            expected = holder if holder is not None else self._owned_holder
            if not force and expected is not None and existing_holder is not None and existing_holder != expected:
                raise ProfileLockError(
                    f"Refusing to release lock held by '{existing_holder}' on behalf of '{expected}'"
                )

            self._close_posix_fd_locked()
            try:
                os.unlink(self.lock_path)
            except FileNotFoundError:
                self._owned_holder = None
                return False

            self._owned_holder = None
            return True

    def _close_posix_fd_locked(self) -> None:
        if self._posix_fd is not None:
            try:
                if os.name == "posix":
                    import fcntl  # Lazy POSIX-only import

                    try:
                        fcntl.flock(self._posix_fd, fcntl.LOCK_UN)
                    except OSError:
                        pass
                os.close(self._posix_fd)
            except OSError:
                pass
            finally:
                self._posix_fd = None

    @contextmanager
    def hold(self, holder: str, *, timeout: float = 0.0) -> Iterator[dict[str, Any]]:
        """Context manager acquiring lock under a specific `holder` name."""
        info = self.acquire(holder, timeout=timeout)
        try:
            yield info
        finally:
            try:
                self.release(holder)
            except ProfileLockError:
                pass

    @asynccontextmanager
    async def ahold(
        self,
        holder: str,
        *,
        timeout: float = 0.0,
        poll_interval: float = 0.05,
    ) -> AsyncIterator[dict[str, Any]]:
        """Async context manager acquiring lock without blocking the event loop."""
        deadline = time.monotonic() + max(0.0, float(timeout))
        while True:
            try:
                info = self.acquire(holder, timeout=0.0)
                break
            except ProfileLockBusyError:
                if time.monotonic() >= deadline:
                    raise
                await asyncio.sleep(max(0.01, poll_interval))
        try:
            yield info
        finally:
            try:
                self.release(holder)
            except ProfileLockError:
                pass

    def __enter__(self) -> "ProfileLock":
        self.acquire(self.default_holder)
        return self

    def __exit__(self, exc_type: Any, exc: Any, tb: Any) -> None:
        try:
            self.release(self.default_holder)
        except ProfileLockError:
            pass
