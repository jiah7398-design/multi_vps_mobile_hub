"""Tier 1 Meta Muse (muse.ai Hatch VM) adapter with muse-cli, Muse-Chat-MCP SSE, and CDP cookie extraction."""

from __future__ import annotations

import asyncio
import json
import os
import shutil
import uuid
from pathlib import Path
from typing import Any, AsyncIterator, Optional

import httpx

from .._protocol import LiveEngineType, PlatformType, now_ms
from ..config import NodeAgentConfig, safe_chmod_0600
from ..profile_lock import ProfileLock
from .base import AppAdapter, ChallengeDetectedError

MUSE_HATCH_NOISE_WS_URL = "wss://hatch.metaaivm.com/v1/noise"

# Tiny valid 1x1 PNG placeholder emitted into outbox during deterministic mock presentations.
_MOCK_PNG_BYTES = (
    b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x01\x00\x00\x00\x01"
    b"\x08\x06\x00\x00\x00\x1f\x15\xc4\x89\x00\x00\x00\nIDATx\x9cc\x00\x01"
    b"\x00\x00\x05\x00\x01\r\n-\xb4\x00\x00\x00\x00IEND\xaeB`\x82"
)


class MuseAdapter(AppAdapter):
    """Meta Muse (`muse.ai` Hatch VM) Tier 1 RPC adapter.

    Real-mode transport hierarchy:
      1. `muse-cli` subprocess streaming JSON lines over `wss://hatch.metaaivm.com/v1/noise`
      2. `Muse-Chat-MCP` HTTP OpenAI-compatible SSE endpoint fallback
      3. Local CDP `127.0.0.1:9222` `hatch_sess` extraction saved with `0600` permissions
         inside `profile_dir` after Human-in-the-Loop visual takeover.
    """

    COOKIE_FILENAME = "muse_cookies.json"
    LOCK_HOLDER_CLI = "tier1_muse_cli"
    LOCK_HOLDER_VISUAL = "tier2_visual_takeover"

    def __init__(self, config: NodeAgentConfig, profile_lock: ProfileLock) -> None:
        super().__init__(config, profile_lock)
        self.cookie_path = self.config.profile_dir / self.COOKIE_FILENAME
        self.hatch_ws_url = MUSE_HATCH_NOISE_WS_URL
        self.delivered_files: list[str] = []

    def _load_saved_cookies(self) -> dict[str, Any]:
        if not self.cookie_path.exists():
            return {}
        try:
            data = json.loads(self.cookie_path.read_text(encoding="utf-8"))
            return data if isinstance(data, dict) else {}
        except (OSError, json.JSONDecodeError):
            return {}

    def _save_cookies(self, payload: dict[str, Any]) -> Path:
        self.config.profile_dir.mkdir(parents=True, exist_ok=True)
        self.cookie_path.write_text(
            json.dumps(payload, ensure_ascii=False, indent=2),
            encoding="utf-8",
        )
        safe_chmod_0600(self.cookie_path)
        return self.cookie_path

    async def send_message(
        self,
        text: str,
        attachments: Optional[list[dict[str, Any]]] = None,
    ) -> AsyncIterator[dict[str, Any]]:
        self._raise_if_simulated_challenge(text)

        if self.config.mock_upstream:
            async for frame in self._mock_send_message(text, attachments):
                yield frame
            return

        # Real Mode 1: Prefer `muse-cli` subprocess JSON stream if installed.
        if shutil.which(self.config.muse_cli_bin):
            async for frame in self._stream_via_muse_cli(text, attachments):
                yield frame
            return

        # Real Mode 2: Fall back to `Muse-Chat-MCP` OpenAI-compatible SSE endpoint.
        if self.config.muse_mcp_url:
            async for frame in self._stream_via_mcp_sse(text, attachments):
                yield frame
            return

        raise RuntimeError(
            f"Neither '{self.config.muse_cli_bin}' CLI nor MUSE_MCP_URL is configured "
            "and NODE_MOCK_UPSTREAM is disabled."
        )

    async def _mock_send_message(
        self,
        text: str,
        attachments: Optional[list[dict[str, Any]]],
    ) -> AsyncIterator[dict[str, Any]]:
        att_names = [str(item.get("name") or item.get("filename") or "attachment") for item in (attachments or [])]
        att_note = f" [attachments: {', '.join(att_names)}]" if att_names else ""
        chunks = [
            f"[Muse:{self.config.alias}] ",
            f"Processed prompt: {text.strip()}{att_note}. ",
            "Hatch VM artifact preview generated.",
        ]
        full_text = ""
        for idx, chunk in enumerate(chunks):
            full_text += chunk
            yield {
                "type": "chat.delta",
                "payload": {
                    "delta": chunk,
                    "index": idx,
                    "platform": PlatformType.MUSE.value,
                    "transport": "mock_hatch_noise",
                },
            }
            await asyncio.sleep(0)

        # Write deterministic artifact into workspace outbox and emit delta.presentation
        outbox_dir = self.config.workspace_dir / "outbox"
        outbox_dir.mkdir(parents=True, exist_ok=True)
        artifact_name = "muse_preview.png"
        artifact_path = outbox_dir / artifact_name
        artifact_path.write_bytes(_MOCK_PNG_BYTES)

        yield {
            "type": "chat.presentation",
            "payload": {
                "kind": "image",
                "event": "delta.presentation",
                "artifact_id": f"muse-{uuid.uuid4().hex[:8]}",
                "title": "Muse Hatch VM Presentation",
                "caption": "Generated Hatch VM visual presentation card",
                "filename": artifact_name,
                "mime_type": "image/png",
                "size_bytes": len(_MOCK_PNG_BYTES),
                "url": f"/files/download/{artifact_name}",
                "download_path": f"/files/download/{artifact_name}",
                "platform": PlatformType.MUSE.value,
            },
        }
        yield {
            "type": "chat.done",
            "payload": {
                "text": full_text,
                "finish_reason": "stop",
                "platform": PlatformType.MUSE.value,
                "endpoint": self.hatch_ws_url,
            },
        }

    async def _stream_via_muse_cli(
        self,
        text: str,
        attachments: Optional[list[dict[str, Any]]],
    ) -> AsyncIterator[dict[str, Any]]:
        cookies = self._load_saved_cookies()
        env = dict(os.environ)
        if cookies.get("hatch_sess"):
            env["HATCH_SESS"] = str(cookies["hatch_sess"])
        env["MUSE_HATCH_WS_URL"] = self.hatch_ws_url

        cmd = [self.config.muse_cli_bin, "chat", "--json", "--prompt", text]
        for item in attachments or []:
            att_path = item.get("path") or item.get("filename")
            if att_path:
                cmd.extend(["--attach", str(att_path)])

        async with self.profile_lock.ahold(self.LOCK_HOLDER_CLI, timeout=5.0):
            proc = await asyncio.create_subprocess_exec(
                *cmd,
                stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.PIPE,
                env=env,
            )
            assert proc.stdout is not None
            collected: list[str] = []
            idx = 0
            while True:
                raw_line = await proc.stdout.readline()
                if not raw_line:
                    break
                line = raw_line.decode("utf-8", errors="replace").strip()
                if not line:
                    continue
                try:
                    event = json.loads(line)
                except json.JSONDecodeError:
                    collected.append(line)
                    yield {"type": "chat.delta", "payload": {"delta": line, "index": idx}}
                    idx += 1
                    continue

                ev_type = str(event.get("type") or "")
                if ev_type in {"auth_error", "challenge"} or event.get("status_code") in {401, 403, 429}:
                    proc.kill()
                    await proc.wait()
                    raise ChallengeDetectedError(
                        str(event.get("message") or "Muse Hatch authentication required"),
                        status_code=event.get("status_code") or 401,
                        redirect_url=event.get("redirect_url"),
                    )
                if ev_type == "delta.presentation" or "presentation" in event:
                    pres = event.get("presentation") if isinstance(event.get("presentation"), dict) else event
                    yield {"type": "chat.presentation", "payload": dict(pres)}
                elif ev_type in {"delta.text", "chat.delta"} or "delta" in event:
                    delta_text = str(event.get("delta") or event.get("text") or "")
                    if delta_text:
                        collected.append(delta_text)
                        yield {"type": "chat.delta", "payload": {"delta": delta_text, "index": idx}}
                        idx += 1
                elif ev_type in {"done", "chat.done"}:
                    final_text = str(event.get("text") or "".join(collected))
                    yield {"type": "chat.done", "payload": {"text": final_text, "finish_reason": "stop"}}
                    return

            stderr_bytes = await proc.stderr.read() if proc.stderr else b""
            rc = await proc.wait()
            stderr_text = stderr_bytes.decode("utf-8", errors="replace").strip()
            if rc != 0:
                if any(tok in stderr_text.lower() for tok in ("401", "403", "429", "unauthorized", "login")):
                    raise ChallengeDetectedError(stderr_text or f"muse-cli exited {rc}", status_code=401)
                raise RuntimeError(f"muse-cli exited with code {rc}: {stderr_text}")

            yield {"type": "chat.done", "payload": {"text": "".join(collected), "finish_reason": "stop"}}

    async def _stream_via_mcp_sse(
        self,
        text: str,
        attachments: Optional[list[dict[str, Any]]],
    ) -> AsyncIterator[dict[str, Any]]:
        base_url = (self.config.muse_mcp_url or "").rstrip("/")
        url = f"{base_url}/v1/chat/completions"
        cookies = self._load_saved_cookies()
        headers = {"Accept": "text/event-stream"}
        if cookies.get("hatch_sess"):
            headers["X-Hatch-Sess"] = str(cookies["hatch_sess"])

        body: dict[str, Any] = {
            "model": "muse-hatch",
            "stream": True,
            "messages": [{"role": "user", "content": text}],
        }
        if attachments:
            body["attachments"] = attachments

        collected: list[str] = []
        idx = 0
        async with httpx.AsyncClient(timeout=120.0) as client:
            async with client.stream("POST", url, json=body, headers=headers) as resp:
                if resp.status_code in {401, 403, 429}:
                    raise ChallengeDetectedError(
                        f"Muse-Chat-MCP returned HTTP {resp.status_code}",
                        status_code=resp.status_code,
                    )
                resp.raise_for_status()
                async for line in resp.aiter_lines():
                    if not line or not line.startswith("data:"):
                        continue
                    data_str = line[5:].strip()
                    if data_str == "[DONE]":
                        break
                    try:
                        chunk_obj = json.loads(data_str)
                    except json.JSONDecodeError:
                        continue
                    if "presentation" in chunk_obj:
                        yield {"type": "chat.presentation", "payload": dict(chunk_obj["presentation"])}
                        continue
                    choices = chunk_obj.get("choices") or []
                    if choices and isinstance(choices[0], dict):
                        delta = choices[0].get("delta") or {}
                        content = delta.get("content")
                        if content:
                            collected.append(str(content))
                            yield {"type": "chat.delta", "payload": {"delta": str(content), "index": idx}}
                            idx += 1

        yield {"type": "chat.done", "payload": {"text": "".join(collected), "finish_reason": "stop"}}

    async def check_health(self) -> dict[str, Any]:
        if self._simulated_challenge is not None:
            info = self._simulated_challenge
            return {
                "ok": False,
                "status_code": info.get("status_code", 401),
                "challenge_detected": True,
                "redirect_url": info.get("redirect_url"),
                "reason": str(info.get("reason") or "Simulated 401 challenge"),
                "platform": PlatformType.MUSE.value,
                "tier": self.config.tier.value,
            }

        if self.config.mock_upstream:
            return {
                "ok": True,
                "status_code": 200,
                "challenge_detected": False,
                "redirect_url": None,
                "reason": "mock_muse_healthy",
                "platform": PlatformType.MUSE.value,
                "tier": self.config.tier.value,
                "has_cookie": self.cookie_path.exists(),
            }

        cookies = self._load_saved_cookies()
        if not cookies.get("hatch_sess"):
            return {
                "ok": False,
                "status_code": 401,
                "challenge_detected": True,
                "redirect_url": "https://muse.ai/login",
                "reason": "Missing hatch_sess cookie; human login takeover required",
                "platform": PlatformType.MUSE.value,
                "tier": self.config.tier.value,
            }

        if self.config.muse_mcp_url:
            try:
                async with httpx.AsyncClient(timeout=10.0) as client:
                    resp = await client.get(
                        f"{self.config.muse_mcp_url.rstrip('/')}/health",
                        headers={"X-Hatch-Sess": str(cookies["hatch_sess"])},
                    )
                if resp.status_code in {401, 403, 429}:
                    return {
                        "ok": False,
                        "status_code": resp.status_code,
                        "challenge_detected": True,
                        "redirect_url": str(resp.headers.get("location") or ""),
                        "reason": f"Muse MCP health returned HTTP {resp.status_code}",
                        "platform": PlatformType.MUSE.value,
                        "tier": self.config.tier.value,
                    }
                return {
                    "ok": 200 <= resp.status_code < 300,
                    "status_code": resp.status_code,
                    "challenge_detected": False,
                    "redirect_url": None,
                    "reason": "muse_mcp_healthy",
                    "platform": PlatformType.MUSE.value,
                    "tier": self.config.tier.value,
                }
            except Exception as exc:
                return {
                    "ok": False,
                    "status_code": 503,
                    "challenge_detected": False,
                    "redirect_url": None,
                    "reason": f"Muse MCP unreachable: {exc}",
                    "platform": PlatformType.MUSE.value,
                    "tier": self.config.tier.value,
                }

        return {
            "ok": True,
            "status_code": 200,
            "challenge_detected": False,
            "redirect_url": None,
            "reason": "hatch_sess_present",
            "platform": PlatformType.MUSE.value,
            "tier": self.config.tier.value,
        }

    async def extract_and_refresh_cookies(self) -> dict[str, Any]:
        """Extract `hatch_sess` via local CDP (`127.0.0.1:9222`) and save with `0600` permissions."""
        if self.config.mock_upstream:
            cookie_payload = {
                "platform": PlatformType.MUSE.value,
                "hatch_sess": f"mock_hatch_sess_{uuid.uuid4().hex[:16]}",
                "source": "mock_cdp_127.0.0.1:9222",
                "extracted_at_ms": now_ms(),
            }
            path = self._save_cookies(cookie_payload)
            self.clear_simulated_challenge()
            return {
                "ok": True,
                "cookie_path": str(path),
                "has_hatch_sess": True,
                "mode": "0600",
                "mock": True,
            }

        # Real CDP extraction on local 127.0.0.1:9222 (strictly post-human-login, no anti-bot evasion).
        cdp_base = self.config.cdp_endpoint.rstrip("/")
        hatch_sess: Optional[str] = None
        async with httpx.AsyncClient(timeout=10.0) as client:
            targets_resp = await client.get(f"{cdp_base}/json")
            targets_resp.raise_for_status()
            targets = targets_resp.json()

        ws_url = None
        for target in targets:
            if isinstance(target, dict) and target.get("webSocketDebuggerUrl"):
                if "muse" in str(target.get("url") or "").lower() or ws_url is None:
                    ws_url = str(target["webSocketDebuggerUrl"])

        if ws_url:
            import websockets

            async with websockets.connect(ws_url, open_timeout=10) as ws:
                await ws.send(json.dumps({"id": 1, "method": "Network.getAllCookies"}))
                raw_msg = await asyncio.wait_for(ws.recv(), timeout=10)
                reply = json.loads(raw_msg)
                cookies_list = (reply.get("result") or {}).get("cookies") or []
                for cookie in cookies_list:
                    if isinstance(cookie, dict) and cookie.get("name") == "hatch_sess":
                        hatch_sess = str(cookie.get("value") or "")
                        break

        if not hatch_sess:
            raise ChallengeDetectedError(
                "CDP Network.getAllCookies did not find 'hatch_sess'; human login still incomplete",
                status_code=401,
            )

        path = self._save_cookies(
            {
                "platform": PlatformType.MUSE.value,
                "hatch_sess": hatch_sess,
                "source": f"cdp:{cdp_base}",
                "extracted_at_ms": now_ms(),
            }
        )
        return {
            "ok": True,
            "cookie_path": str(path),
            "has_hatch_sess": True,
            "mode": "0600",
            "mock": False,
        }

    async def wake_live_view(self, fps: int = 20, quality: str = "medium") -> dict[str, Any]:
        if self.profile_lock.current_holder() != self.LOCK_HOLDER_VISUAL:
            self.profile_lock.acquire(self.LOCK_HOLDER_VISUAL)
        self._live_active = True
        self._live_fps = int(fps)
        self._live_quality = str(quality)
        engine = (
            self.config.live_engine.value
            if self.config.live_engine != LiveEngineType.NONE
            else LiveEngineType.SELKIES.value
        )
        return {
            "engine": engine,
            "platform": PlatformType.MUSE.value,
            "resolution": "1280x720",
            "fps": self._live_fps,
            "quality": self._live_quality,
            "active": True,
            "lock_holder": self.profile_lock.current_holder(),
        }

    async def pause_live_view(self) -> dict[str, Any]:
        self._live_active = False
        return {"engine": self.config.live_engine.value, "active": False, "paused": True}

    async def sleep_container(self) -> dict[str, Any]:
        self._live_active = False
        if self.profile_lock.current_holder() == self.LOCK_HOLDER_VISUAL:
            self.profile_lock.release(self.LOCK_HOLDER_VISUAL)
        return {"engine": self.config.live_engine.value, "active": False, "sleeping": True}

    async def deliver_file(self, path: Path) -> dict[str, Any]:
        self.delivered_files.append(str(path))
        return {
            "ok": True,
            "platform": PlatformType.MUSE.value,
            "path": str(path),
            "filename": path.name,
            "delivered_at_ms": now_ms(),
        }

    async def handle_live_control(self, event: dict[str, Any]) -> dict[str, Any]:
        action = str(event.get("action") or event.get("type") or "noop")
        return {
            "ok": True,
            "engine": self.config.live_engine.value,
            "platform": PlatformType.MUSE.value,
            "action": action,
            "handled": True,
            "mock": self.config.mock_upstream,
            "timestamp_ms": now_ms(),
        }
