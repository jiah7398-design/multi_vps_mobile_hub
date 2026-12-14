"""Tier 3 Native Android container adapter (remote-android/redroid + ws-scrcpy / ADB TCP 127.0.0.1:5555)."""

from __future__ import annotations

import asyncio
import json
import os
import platform
import time
from pathlib import Path
from typing import Any, AsyncIterator, Optional

from .._protocol import LiveEngineType, PlatformType, now_ms
from ..config import NodeAgentConfig, safe_chmod_0600
from ..profile_lock import ProfileLock
from .base import AppAdapter

ANDROID_NAV_KEYCODES: dict[str, int] = {
    "BACK": 4,      # KEYCODE_BACK
    "HOME": 3,      # KEYCODE_HOME
    "RECENTS": 187, # KEYCODE_APP_SWITCH
}

DEFAULT_RESOLUTION = "720x1280"
DEFAULT_WIDTH = 720
DEFAULT_HEIGHT = 1280
DEFAULT_DPI = 320
DEFAULT_FPS = 20


class ReDroidAdapter(AppAdapter):
    """Tier 3 Native Android (`remote-android/redroid` + `ws-scrcpy` + ADB TCP) controller."""

    LOCK_HOLDER = "tier3_redroid_android"
    ENGINE_NAME = LiveEngineType.REDROID_WS_SCRCPY.value

    def __init__(self, config: NodeAgentConfig, profile_lock: ProfileLock) -> None:
        super().__init__(config, profile_lock)
        self.adb_target: str = config.adb_target or "127.0.0.1:5555"
        self.ws_scrcpy_url: str = config.ws_scrcpy_url or "ws://127.0.0.1:8000"
        self.container_name: str = config.container_name or f"redroid-{config.account_id}"
        self.adb_bin: str = "adb"
        self.container_running: bool = False
        self.last_activity_monotonic: float = time.monotonic()
        self.pushed_files: list[dict[str, Any]] = []
        self.installed_apks: list[dict[str, Any]] = []
        self.control_log: list[dict[str, Any]] = []

    def preflight_check(
        self,
        *,
        dev_root: Path = Path("/dev"),
        arch_override: Optional[str] = None,
    ) -> dict[str, Any]:
        """Inspect host arch (`aarch64` vs `x86_64`), `/dev/binder*`, `/dev/ashmem`, and `/dev/dri`.

        Returns SwiftShader `guest` GPU fallback flags + `720x1280@20fps` `dpi=320` when `/dev/dri`
        is unavailable.
        """
        raw_arch = (arch_override or platform.machine() or "unknown").strip().lower()
        if raw_arch in {"arm64", "aarch64"}:
            arch = "aarch64"
            recommended_image = "redroid/redroid:13.0.0-arm64"
            translation_note = "Native ARM64 (zero binary translation overhead)"
        elif raw_arch in {"x86_64", "amd64"}:
            arch = "x86_64"
            recommended_image = "redroid/redroid:13.0.0-latest"
            translation_note = "x86_64 host (recommend ARM64 VPS or libndk ARM translation layer)"
        else:
            arch = raw_arch
            recommended_image = "redroid/redroid:13.0.0-latest"
            translation_note = f"Unrecognized architecture '{raw_arch}'"

        binder_candidates = ("binder", "hwbinder", "vndbinder", "binderfs")
        binder_devices: list[str] = []
        if dev_root.exists():
            for name in binder_candidates:
                candidate = dev_root / name
                if candidate.exists():
                    binder_devices.append(str(candidate))
            # Also catch binder0..binderN if present
            try:
                for entry in dev_root.iterdir():
                    if entry.name.startswith("binder") and str(entry) not in binder_devices:
                        binder_devices.append(str(entry))
            except OSError:
                pass

        has_binder = len(binder_devices) > 0
        has_ashmem = (dev_root / "ashmem").exists()
        has_dri = (dev_root / "dri").exists()
        gpu_mode = "host" if has_dri else "guest"

        redroid_flags = [
            f"androidboot.redroid_gpu_mode={gpu_mode}",
            f"androidboot.redroid_width={DEFAULT_WIDTH}",
            f"androidboot.redroid_height={DEFAULT_HEIGHT}",
            f"androidboot.redroid_dpi={DEFAULT_DPI}",
            f"androidboot.redroid_fps={DEFAULT_FPS}",
        ]

        warnings: list[str] = []
        if not has_binder:
            warnings.append(
                "Missing /dev/binder* kernel devices (load binder_linux devices=binder,hwbinder,vndbinder on Linux VPS)."
            )
        if not has_ashmem:
            warnings.append("Missing /dev/ashmem (Android 11+ can use memfd, or load ashmem_linux module).")
        if not has_dri:
            warnings.append(
                "No /dev/dri GPU device detected; falling back to SwiftShader software rendering "
                "(androidboot.redroid_gpu_mode=guest, 720x1280@20fps, dpi=320)."
            )

        return {
            "arch": arch,
            "os_name": os.name,
            "recommended_image": recommended_image,
            "translation_note": translation_note,
            "binder_devices": sorted(binder_devices),
            "has_binder": has_binder,
            "has_ashmem": has_ashmem,
            "has_dri": has_dri,
            "gpu_mode": gpu_mode,
            "resolution": DEFAULT_RESOLUTION,
            "width": DEFAULT_WIDTH,
            "height": DEFAULT_HEIGHT,
            "dpi": DEFAULT_DPI,
            "fps": DEFAULT_FPS,
            "redroid_flags": redroid_flags,
            "adb_target": self.adb_target,
            "ready": bool(has_binder or self.config.mock_upstream),
            "warnings": warnings,
        }

    async def _run_adb(self, args: list[str]) -> tuple[int, str, str]:
        cmd = [self.adb_bin, "-s", self.adb_target, *args]
        proc = await asyncio.create_subprocess_exec(
            *cmd,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
        )
        stdout_b, stderr_b = await proc.communicate()
        return (
            proc.returncode or 0,
            stdout_b.decode("utf-8", errors="replace").strip(),
            stderr_b.decode("utf-8", errors="replace").strip(),
        )

    async def send_message(
        self,
        text: str,
        attachments: Optional[list[dict[str, Any]]] = None,
    ) -> AsyncIterator[dict[str, Any]]:
        self._raise_if_simulated_challenge(text)
        summary = (
            f"[ReDroid:{self.config.alias}] Android container ({self.adb_target}) ready; "
            f"text dispatched to Tab 2 live input: {text.strip()}"
        )
        yield {
            "type": "chat.delta",
            "payload": {
                "delta": summary,
                "index": 0,
                "engine": self.ENGINE_NAME,
                "platform": PlatformType.ANDROID_APP.value,
                "adb_target": self.adb_target,
            },
        }
        yield {
            "type": "chat.done",
            "payload": {
                "text": summary,
                "finish_reason": "stop",
                "engine": self.ENGINE_NAME,
                "attachments_count": len(attachments or []),
            },
        }

    async def check_health(self) -> dict[str, Any]:
        if self._simulated_challenge is not None:
            info = self._simulated_challenge
            return {
                "ok": False,
                "status_code": info.get("status_code", 401),
                "challenge_detected": True,
                "redirect_url": info.get("redirect_url"),
                "reason": str(info.get("reason") or "Simulated Android app login/2FA prompt"),
                "platform": PlatformType.ANDROID_APP.value,
                "tier": self.config.tier.value,
                "engine": self.ENGINE_NAME,
                "adb_target": self.adb_target,
            }

        preflight = self.preflight_check()
        if self.config.mock_upstream:
            return {
                "ok": True,
                "status_code": 200,
                "challenge_detected": False,
                "redirect_url": None,
                "reason": "mock_redroid_healthy",
                "platform": PlatformType.ANDROID_APP.value,
                "tier": self.config.tier.value,
                "engine": self.ENGINE_NAME,
                "adb_target": self.adb_target,
                "preflight": preflight,
            }

        rc, out, err = await self._run_adb(["get-state"])
        online = rc == 0 and "device" in out
        return {
            "ok": online,
            "status_code": 200 if online else 503,
            "challenge_detected": False,
            "redirect_url": None,
            "reason": "adb_device_online" if online else f"adb offline: {err or out}",
            "platform": PlatformType.ANDROID_APP.value,
            "tier": self.config.tier.value,
            "engine": self.ENGINE_NAME,
            "adb_target": self.adb_target,
            "preflight": preflight,
        }

    async def wake_live_view(self, fps: int = DEFAULT_FPS, quality: str = "medium") -> dict[str, Any]:
        if self.profile_lock.current_holder() != self.LOCK_HOLDER:
            self.profile_lock.acquire(self.LOCK_HOLDER)

        preflight = self.preflight_check()
        if not self.config.mock_upstream:
            proc = await asyncio.create_subprocess_exec(
                self.adb_bin,
                "connect",
                self.adb_target,
                stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.PIPE,
            )
            await proc.communicate()

        self.container_running = True
        self._live_active = True
        self._live_fps = int(fps)
        self._live_quality = str(quality)
        self.last_activity_monotonic = time.monotonic()

        return {
            "engine": self.ENGINE_NAME,
            "resolution": DEFAULT_RESOLUTION,
            "fps": self._live_fps,
            "quality": self._live_quality,
            "dpi": DEFAULT_DPI,
            "adb_target": self.adb_target,
            "ws_scrcpy_url": self.ws_scrcpy_url,
            "gpu_mode": preflight["gpu_mode"],
            "redroid_flags": preflight["redroid_flags"],
            "active": True,
        }

    async def pause_live_view(self) -> dict[str, Any]:
        self._live_active = False
        return {
            "engine": self.ENGINE_NAME,
            "adb_target": self.adb_target,
            "active": False,
            "paused": True,
        }

    async def sleep_container(self) -> dict[str, Any]:
        self._live_active = False
        self.container_running = False
        if not self.config.mock_upstream:
            proc = await asyncio.create_subprocess_exec(
                self.config.docker_bin,
                "stop",
                "-t",
                "10",
                self.container_name,
                stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.PIPE,
            )
            await proc.communicate()
        if self.profile_lock.current_holder() == self.LOCK_HOLDER:
            self.profile_lock.release(self.LOCK_HOLDER)
        return {
            "engine": self.ENGINE_NAME,
            "container": self.container_name,
            "adb_target": self.adb_target,
            "active": False,
            "sleeping": True,
        }

    async def extract_and_refresh_cookies(self) -> dict[str, Any]:
        meta_path = self.config.profile_dir / "redroid_session_state.json"
        self.config.profile_dir.mkdir(parents=True, exist_ok=True)
        meta_path.write_text(
            json.dumps(
                {
                    "engine": self.ENGINE_NAME,
                    "adb_target": self.adb_target,
                    "account_id": self.config.account_id,
                    "verified_at_ms": now_ms(),
                },
                indent=2,
            ),
            encoding="utf-8",
        )
        safe_chmod_0600(meta_path)
        self.clear_simulated_challenge()
        return {"ok": True, "state_path": str(meta_path), "mode": "0600"}

    async def deliver_file(self, path: Path) -> dict[str, Any]:
        """Deliver file into ReDroid: `.apk` via `adb install -r`, others via `adb push /sdcard/Download/`."""
        target_path = Path(path)
        is_apk = target_path.suffix.lower() == ".apk"

        if is_apk:
            adb_args = ["install", "-r", str(target_path)]
            full_cmd = [self.adb_bin, "-s", self.adb_target, *adb_args]
            if self.config.mock_upstream:
                record = {
                    "ok": True,
                    "action": "apk_install",
                    "apk": target_path.name,
                    "path": str(target_path),
                    "adb_target": self.adb_target,
                    "command": full_cmd,
                    "installed": True,
                    "mock": True,
                    "timestamp_ms": now_ms(),
                }
                self.installed_apks.append(record)
                return record

            rc, out, err = await self._run_adb(adb_args)
            ok = rc == 0 and "failure" not in (out + err).lower()
            record = {
                "ok": ok,
                "action": "apk_install",
                "apk": target_path.name,
                "path": str(target_path),
                "adb_target": self.adb_target,
                "command": full_cmd,
                "installed": ok,
                "stdout": out,
                "stderr": err,
                "mock": False,
                "timestamp_ms": now_ms(),
            }
            if ok:
                self.installed_apks.append(record)
            return record

        remote_path = f"/sdcard/Download/{target_path.name}"
        adb_args = ["push", str(target_path), remote_path]
        full_cmd = [self.adb_bin, "-s", self.adb_target, *adb_args]
        if self.config.mock_upstream:
            record = {
                "ok": True,
                "action": "adb_push",
                "filename": target_path.name,
                "path": str(target_path),
                "remote_path": remote_path,
                "adb_target": self.adb_target,
                "command": full_cmd,
                "mock": True,
                "timestamp_ms": now_ms(),
            }
            self.pushed_files.append(record)
            return record

        rc, out, err = await self._run_adb(adb_args)
        ok = rc == 0
        record = {
            "ok": ok,
            "action": "adb_push",
            "filename": target_path.name,
            "path": str(target_path),
            "remote_path": remote_path,
            "adb_target": self.adb_target,
            "command": full_cmd,
            "stdout": out,
            "stderr": err,
            "mock": False,
            "timestamp_ms": now_ms(),
        }
        if ok:
            self.pushed_files.append(record)
        return record

    async def handle_live_control(self, event: dict[str, Any]) -> dict[str, Any]:
        """Handle `touch`, `key`, `android_nav` (`BACK`/`HOME`/`RECENTS`), and `apk_install` events."""
        action = str(event.get("action") or event.get("type") or "").strip().lower()
        self.last_activity_monotonic = time.monotonic()

        if action == "touch":
            x = int(event.get("x", 0))
            y = int(event.get("y", 0))
            if "end_x" in event and "end_y" in event:
                end_x = int(event["end_x"])
                end_y = int(event["end_y"])
                dur = int(event.get("duration_ms", 250))
                adb_args = ["shell", "input", "swipe", str(x), str(y), str(end_x), str(end_y), str(dur)]
            else:
                adb_args = ["shell", "input", "tap", str(x), str(y)]

            full_cmd = [self.adb_bin, "-s", self.adb_target, *adb_args]
            ok = True
            stderr = ""
            if not self.config.mock_upstream:
                rc, _out, stderr = await self._run_adb(adb_args)
                ok = rc == 0

            ack = {
                "ok": ok,
                "engine": self.ENGINE_NAME,
                "action": "touch",
                "x": x,
                "y": y,
                "adb_target": self.adb_target,
                "adb_command": full_cmd,
                "mock": self.config.mock_upstream,
                "stderr": stderr,
                "timestamp_ms": now_ms(),
            }
            self.control_log.append(ack)
            return ack

        if action == "key":
            text_val = event.get("text")
            keycode = event.get("keycode") or event.get("key")
            if text_val is not None and keycode is None:
                safe_text = str(text_val).replace(" ", "%s")
                adb_args = ["shell", "input", "text", safe_text]
            else:
                adb_args = ["shell", "input", "keyevent", str(keycode or "KEYCODE_ENTER")]

            full_cmd = [self.adb_bin, "-s", self.adb_target, *adb_args]
            ok = True
            stderr = ""
            if not self.config.mock_upstream:
                rc, _out, stderr = await self._run_adb(adb_args)
                ok = rc == 0

            ack = {
                "ok": ok,
                "engine": self.ENGINE_NAME,
                "action": "key",
                "keycode": keycode,
                "text": text_val,
                "adb_target": self.adb_target,
                "adb_command": full_cmd,
                "mock": self.config.mock_upstream,
                "stderr": stderr,
                "timestamp_ms": now_ms(),
            }
            self.control_log.append(ack)
            return ack

        if action == "android_nav":
            nav_raw = str(event.get("nav") or event.get("button") or event.get("key") or "").strip().upper()
            if nav_raw not in ANDROID_NAV_KEYCODES:
                return {
                    "ok": False,
                    "engine": self.ENGINE_NAME,
                    "action": "android_nav",
                    "error": f"Unsupported android_nav button '{nav_raw}'; expected BACK, HOME, or RECENTS",
                    "timestamp_ms": now_ms(),
                }
            code = ANDROID_NAV_KEYCODES[nav_raw]
            adb_args = ["shell", "input", "keyevent", str(code)]
            full_cmd = [self.adb_bin, "-s", self.adb_target, *adb_args]
            ok = True
            stderr = ""
            if not self.config.mock_upstream:
                rc, _out, stderr = await self._run_adb(adb_args)
                ok = rc == 0

            ack = {
                "ok": ok,
                "engine": self.ENGINE_NAME,
                "action": "android_nav",
                "nav": nav_raw,
                "keycode": code,
                "adb_target": self.adb_target,
                "adb_command": full_cmd,
                "mock": self.config.mock_upstream,
                "stderr": stderr,
                "timestamp_ms": now_ms(),
            }
            self.control_log.append(ack)
            return ack

        if action == "apk_install":
            raw_target = str(event.get("path") or event.get("filename") or "").strip()
            if not raw_target:
                return {
                    "ok": False,
                    "engine": self.ENGINE_NAME,
                    "action": "apk_install",
                    "error": "Missing 'filename' or 'path' for apk_install event",
                    "timestamp_ms": now_ms(),
                }
            apk_path = Path(raw_target)
            if not apk_path.is_absolute():
                apk_path = self.config.workspace_dir / "inbox" / apk_path.name
            if not apk_path.suffix.lower() == ".apk":
                return {
                    "ok": False,
                    "engine": self.ENGINE_NAME,
                    "action": "apk_install",
                    "error": f"Expected .apk file, got '{apk_path.name}'",
                    "timestamp_ms": now_ms(),
                }
            result = await self.deliver_file(apk_path)
            result["engine"] = self.ENGINE_NAME
            self.control_log.append(result)
            return result

        return {
            "ok": False,
            "engine": self.ENGINE_NAME,
            "action": action,
            "error": f"Unsupported ReDroid live control action '{action}'",
            "timestamp_ms": now_ms(),
        }
