"""Tier 2 Universal Web container adapter (Selkies docker-chromium, Neko v3, jlesage docker-firefox)."""

from __future__ import annotations

import asyncio
import json
import time
from pathlib import Path
from typing import Any, AsyncIterator, Awaitable, Callable, Optional

from .._protocol import LiveEngineType, PlatformType, now_ms
from ..config import NodeAgentConfig, safe_chmod_0600
from ..profile_lock import ProfileLock
from .base import AppAdapter

ENGINE_IMAGES: dict[str, str] = {
    LiveEngineType.SELKIES.value: "lscr.io/linuxserver/chromium:latest",
    LiveEngineType.NEKO.value: "ghcr.io/m1k1o/neko/chromium:latest",
    LiveEngineType.FIREFOX_NOVNC.value: "jlesage/firefox:latest",
}

ENGINE_DEFAULT_PORTS: dict[str, str] = {
    LiveEngineType.SELKIES.value: "127.0.0.1:3001:3001",
    LiveEngineType.NEKO.value: "127.0.0.1:8085:8080",
    LiveEngineType.FIREFOX_NOVNC.value: "127.0.0.1:5800:5800",
}


class WebContainerAdapter(AppAdapter):
    """Tier 2 Universal Web container lifecycle controller.

    Supports `selkies` (`linuxserver/docker-chromium`), `neko` (`m1k1o/neko` v3), and
    `firefox_novnc` (`jlesage/docker-firefox`), strictly enforcing:
      - `ProfileLock` exclusion against concurrent Tier 1 headless access
      - Docker `--shm-size=2gb` for Chromium/Firefox stability
      - 30-second (configurable `live_idle_pause_sec`) idle auto `stream.pause`
      - Interactive live WebSocket controls (`touch`, `key`, `scroll`)
    """

    LOCK_HOLDER = "tier2_web_container"
    SHM_SIZE = "2gb"

    def __init__(
        self,
        config: NodeAgentConfig,
        profile_lock: ProfileLock,
        *,
        on_idle_pause: Optional[Callable[[dict[str, Any]], Awaitable[None] | None]] = None,
    ) -> None:
        super().__init__(config, profile_lock)
        self.engine = (
            config.live_engine.value
            if config.live_engine in {LiveEngineType.SELKIES, LiveEngineType.NEKO, LiveEngineType.FIREFOX_NOVNC}
            else LiveEngineType.SELKIES.value
        )
        self.container_name = config.container_name or f"hub-web-{config.account_id}"
        self.image = ENGINE_IMAGES[self.engine]
        self.container_running: bool = False
        self.last_activity_monotonic: float = time.monotonic()
        self.control_log: list[dict[str, Any]] = []
        self.delivered_files: list[str] = []
        self._on_idle_pause = on_idle_pause
        self._idle_task: Optional[asyncio.Task[None]] = None

    def build_docker_run_command(self) -> list[str]:
        """Construct the Docker CLI launch command with `--shm-size=2gb` and loopback-only binding."""
        port_binding = ENGINE_DEFAULT_PORTS.get(self.engine, "127.0.0.1:3001:3001")
        cmd = [
            self.config.docker_bin,
            "run",
            "-d",
            "--rm",
            "--name",
            self.container_name,
            f"--shm-size={self.SHM_SIZE}",
            "-p",
            port_binding,
            "-v",
            f"{self.config.profile_dir}:/config",
            "-v",
            f"{self.config.workspace_dir}:/workspace",
        ]
        if self.engine == LiveEngineType.FIREFOX_NOVNC.value:
            cmd.extend(["-e", "WEB_AUDIO=0"])
        cmd.append(self.image)
        return cmd

    async def _run_docker(self, args: list[str]) -> tuple[int, str, str]:
        proc = await asyncio.create_subprocess_exec(
            *args,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
        )
        stdout_b, stderr_b = await proc.communicate()
        return (
            proc.returncode or 0,
            stdout_b.decode("utf-8", errors="replace").strip(),
            stderr_b.decode("utf-8", errors="replace").strip(),
        )

    def _start_idle_watcher(self) -> None:
        if self._idle_task is not None and not self._idle_task.done():
            return
        try:
            asyncio.get_running_loop()
        except RuntimeError:
            return
        self._idle_task = asyncio.create_task(self._idle_watch_loop(), name=f"idle-{self.container_name}")

    def _stop_idle_watcher(self) -> None:
        if self._idle_task is not None and not self._idle_task.done():
            self._idle_task.cancel()
        self._idle_task = None

    async def _idle_watch_loop(self) -> None:
        try:
            while self._live_active:
                await asyncio.sleep(min(1.0, max(0.1, self.config.live_idle_pause_sec / 4.0)))
                paused = await self.check_idle_and_pause()
                if paused:
                    break
        except asyncio.CancelledError:
            pass

    async def check_idle_and_pause(self, *, now_monotonic: Optional[float] = None) -> bool:
        """Pause the live stream automatically when idle >= `config.live_idle_pause_sec` (default 30s)."""
        if not self._live_active:
            return False
        current = time.monotonic() if now_monotonic is None else float(now_monotonic)
        idle_elapsed = current - self.last_activity_monotonic
        if idle_elapsed >= float(self.config.live_idle_pause_sec):
            info = await self.pause_live_view()
            info["idle_paused"] = True
            info["idle_seconds"] = round(idle_elapsed, 2)
            if self._on_idle_pause is not None:
                res = self._on_idle_pause(info)
                if asyncio.iscoroutine(res):
                    await res
            return True
        return False

    async def send_message(
        self,
        text: str,
        attachments: Optional[list[dict[str, Any]]] = None,
    ) -> AsyncIterator[dict[str, Any]]:
        self._raise_if_simulated_challenge(text)
        msg = (
            f"[WebContainer:{self.engine}] Received note for '{self.config.alias}': {text.strip()}"
            if text.strip()
            else f"[WebContainer:{self.engine}] Session ready for interactive visual control."
        )
        yield {
            "type": "chat.delta",
            "payload": {
                "delta": msg,
                "index": 0,
                "engine": self.engine,
                "platform": PlatformType.WEB_APP.value,
            },
        }
        yield {
            "type": "chat.done",
            "payload": {
                "text": msg,
                "finish_reason": "stop",
                "engine": self.engine,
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
                "reason": str(info.get("reason") or "Simulated web container login challenge"),
                "platform": PlatformType.WEB_APP.value,
                "tier": self.config.tier.value,
                "engine": self.engine,
            }

        if self.config.mock_upstream:
            return {
                "ok": True,
                "status_code": 200,
                "challenge_detected": False,
                "redirect_url": None,
                "reason": f"mock_{self.engine}_healthy",
                "platform": PlatformType.WEB_APP.value,
                "tier": self.config.tier.value,
                "engine": self.engine,
                "container_running": self.container_running,
                "live_active": self._live_active,
            }

        rc, out, err = await self._run_docker(
            [self.config.docker_bin, "inspect", "-f", "{{.State.Running}}", self.container_name]
        )
        running = rc == 0 and out.strip().lower() == "true"
        self.container_running = running
        return {
            "ok": True,
            "status_code": 200,
            "challenge_detected": False,
            "redirect_url": None,
            "reason": "container_running" if running else f"container_sleeping ({err or 'stopped'})",
            "platform": PlatformType.WEB_APP.value,
            "tier": self.config.tier.value,
            "engine": self.engine,
            "container_running": running,
            "live_active": self._live_active,
        }

    async def wake_live_view(self, fps: int = 20, quality: str = "medium") -> dict[str, Any]:
        # Acquire exclusive ProfileLock so Tier 1 headless and Tier 2 visual Chromium NEVER write concurrently.
        if self.profile_lock.current_holder() != self.LOCK_HOLDER:
            self.profile_lock.acquire(self.LOCK_HOLDER)

        docker_cmd = self.build_docker_run_command()
        if not self.config.mock_upstream and not self.container_running:
            rc, _out, err = await self._run_docker([self.config.docker_bin, "start", self.container_name])
            if rc != 0:
                rc_run, _out2, err2 = await self._run_docker(docker_cmd)
                if rc_run != 0:
                    self.profile_lock.release(self.LOCK_HOLDER)
                    raise RuntimeError(f"Failed to launch {self.engine} container: {err2 or err}")

        self.container_running = True
        self._live_active = True
        self._live_fps = int(fps)
        self._live_quality = str(quality)
        self.last_activity_monotonic = time.monotonic()
        self._start_idle_watcher()

        return {
            "engine": self.engine,
            "image": self.image,
            "container": self.container_name,
            "shm_size": self.SHM_SIZE,
            "resolution": "1280x720",
            "fps": self._live_fps,
            "quality": self._live_quality,
            "live_idle_pause_sec": self.config.live_idle_pause_sec,
            "lock_holder": self.profile_lock.current_holder(),
            "active": True,
            "docker_command": docker_cmd,
        }

    async def pause_live_view(self) -> dict[str, Any]:
        self._live_active = False
        self._stop_idle_watcher()
        return {
            "engine": self.engine,
            "container": self.container_name,
            "active": False,
            "paused": True,
            "container_running": self.container_running,
        }

    async def sleep_container(self) -> dict[str, Any]:
        self._live_active = False
        self._stop_idle_watcher()
        if not self.config.mock_upstream and self.container_running:
            await self._run_docker([self.config.docker_bin, "stop", "-t", "5", self.container_name])
        self.container_running = False
        if self.profile_lock.current_holder() == self.LOCK_HOLDER:
            self.profile_lock.release(self.LOCK_HOLDER)
        return {
            "engine": self.engine,
            "container": self.container_name,
            "active": False,
            "container_running": False,
            "sleeping": True,
            "lock_holder": self.profile_lock.current_holder(),
        }

    async def extract_and_refresh_cookies(self) -> dict[str, Any]:
        cookie_path = self.config.profile_dir / "web_session_meta.json"
        self.config.profile_dir.mkdir(parents=True, exist_ok=True)
        cookie_path.write_text(
            json.dumps(
                {
                    "engine": self.engine,
                    "account_id": self.config.account_id,
                    "refreshed_at_ms": now_ms(),
                },
                indent=2,
            ),
            encoding="utf-8",
        )
        safe_chmod_0600(cookie_path)
        self.clear_simulated_challenge()
        return {"ok": True, "cookie_path": str(cookie_path), "mode": "0600"}

    async def deliver_file(self, path: Path) -> dict[str, Any]:
        self.delivered_files.append(str(path))
        return {
            "ok": True,
            "engine": self.engine,
            "container": self.container_name,
            "path": str(path),
            "container_path": f"/workspace/inbox/{path.name}",
        }

    async def handle_live_control(self, event: dict[str, Any]) -> dict[str, Any]:
        action = str(event.get("action") or event.get("type") or "").strip().lower()
        self.last_activity_monotonic = time.monotonic()

        if action not in {"touch", "key", "scroll", "resize", "fps", "click", "move"}:
            return {
                "ok": False,
                "engine": self.engine,
                "action": action,
                "error": f"Unsupported web live control action '{action}'",
                "timestamp_ms": now_ms(),
            }

        if action == "fps" and "fps" in event:
            self._live_fps = max(1, min(60, int(event["fps"])))

        record = {
            "action": action,
            "event": dict(event),
            "engine": self.engine,
            "timestamp_ms": now_ms(),
        }
        self.control_log.append(record)

        return {
            "ok": True,
            "engine": self.engine,
            "action": action,
            "handled": True,
            "fps": self._live_fps,
            "mock": self.config.mock_upstream,
            "timestamp_ms": record["timestamp_ms"],
        }
