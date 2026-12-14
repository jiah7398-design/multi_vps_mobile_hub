"""Tier 1 Google Gemini adapter (Gemini-FastAPI + official Playwright fallback + 0600 cookies)."""

from __future__ import annotations

import asyncio
import base64
import json
import uuid
from pathlib import Path
from typing import Any, AsyncIterator, Optional

import httpx

from .._protocol import LiveEngineType, PlatformType, now_ms
from ..config import NodeAgentConfig, safe_chmod_0600
from ..profile_lock import ProfileLock
from .base import AppAdapter, ChallengeDetectedError


class GeminiAdapter(AppAdapter):
    """Google Gemini Tier 1 adapter.

    Real-mode paths:
      1. `Gemini-FastAPI` service (`__Secure-1PSID` / `__Secure-1PSIDTS` cookie refresh health
         check + multimodal file attachment forwarding).
      2. Official `playwright` persistent context fallback guarded by `ProfileLock`
         (strictly official Apache-2.0 Playwright — NEVER anti-bot/CAPTCHA bypass forks).
      3. CDP `127.0.0.1:9222` extraction of `__Secure-1PSID` & `__Secure-1PSIDTS` persisted
         with `0600` permissions inside `profile_dir`.
    """

    COOKIE_FILENAME = "gemini_cookies.json"
    LOCK_HOLDER_HEADLESS = "tier1_gemini_playwright"
    LOCK_HOLDER_VISUAL = "tier2_visual_takeover"

    def __init__(self, config: NodeAgentConfig, profile_lock: ProfileLock) -> None:
        super().__init__(config, profile_lock)
        self.cookie_path = self.config.profile_dir / self.COOKIE_FILENAME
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

    def _encode_attachments(self, attachments: Optional[list[dict[str, Any]]]) -> list[dict[str, Any]]:
        encoded: list[dict[str, Any]] = []
        for item in attachments or []:
            entry = dict(item)
            raw_path = item.get("path") or item.get("filename")
            if raw_path:
                candidate = Path(str(raw_path))
                if not candidate.is_absolute():
                    candidate = self.config.workspace_dir / "inbox" / candidate.name
                if candidate.is_file():
                    entry["filename"] = candidate.name
                    entry["size_bytes"] = candidate.stat().st_size
                    entry["content_base64"] = base64.b64encode(candidate.read_bytes()).decode("ascii")
            encoded.append(entry)
        return encoded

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

        if self.config.gemini_fastapi_url:
            async for frame in self._send_via_gemini_fastapi(text, attachments):
                yield frame
            return

        async for frame in self._send_via_standard_playwright(text, attachments):
            yield frame

    async def _mock_send_message(
        self,
        text: str,
        attachments: Optional[list[dict[str, Any]]],
    ) -> AsyncIterator[dict[str, Any]]:
        att_names = [str(item.get("filename") or item.get("name") or "file") for item in (attachments or [])]
        att_suffix = f" (multimodal attachments: {', '.join(att_names)})" if att_names else ""
        chunks = [
            f"[Gemini:{self.config.alias}] ",
            f"Response to '{text.strip()}'{att_suffix}. ",
            "Session cookies __Secure-1PSID/__Secure-1PSIDTS active.",
        ]
        full_text = ""
        for idx, chunk in enumerate(chunks):
            full_text += chunk
            yield {
                "type": "chat.delta",
                "payload": {
                    "delta": chunk,
                    "index": idx,
                    "platform": PlatformType.GEMINI.value,
                    "transport": "mock_gemini_fastapi",
                },
            }
            await asyncio.sleep(0)

        yield {
            "type": "chat.done",
            "payload": {
                "text": full_text,
                "finish_reason": "stop",
                "platform": PlatformType.GEMINI.value,
                "attachments_count": len(att_names),
            },
        }

    async def _send_via_gemini_fastapi(
        self,
        text: str,
        attachments: Optional[list[dict[str, Any]]],
    ) -> AsyncIterator[dict[str, Any]]:
        base_url = (self.config.gemini_fastapi_url or "").rstrip("/")
        cookies = self._load_saved_cookies()
        headers: dict[str, str] = {}
        if cookies.get("__Secure-1PSID"):
            headers["X-Gemini-1PSID"] = str(cookies["__Secure-1PSID"])
        if cookies.get("__Secure-1PSIDTS"):
            headers["X-Gemini-1PSIDTS"] = str(cookies["__Secure-1PSIDTS"])

        payload: dict[str, Any] = {
            "model": "gemini-2.5-pro",
            "stream": True,
            "messages": [{"role": "user", "content": text}],
        }
        encoded_attachments = self._encode_attachments(attachments)
        if encoded_attachments:
            payload["attachments"] = encoded_attachments

        collected: list[str] = []
        idx = 0
        async with httpx.AsyncClient(timeout=120.0, follow_redirects=False) as client:
            async with client.stream(
                "POST",
                f"{base_url}/v1/chat/completions",
                json=payload,
                headers=headers,
            ) as resp:
                if resp.status_code in {301, 302, 303, 307, 308}:
                    loc = resp.headers.get("location", "")
                    raise ChallengeDetectedError(
                        f"Gemini redirected to {loc}",
                        status_code=resp.status_code,
                        redirect_url=loc,
                    )
                if resp.status_code in {401, 403, 429}:
                    raise ChallengeDetectedError(
                        f"Gemini-FastAPI returned HTTP {resp.status_code}; cookie refresh/takeover required",
                        status_code=resp.status_code,
                    )
                resp.raise_for_status()
                content_type = resp.headers.get("content-type", "")
                if "text/event-stream" in content_type:
                    async for line in resp.aiter_lines():
                        if not line or not line.startswith("data:"):
                            continue
                        raw = line[5:].strip()
                        if raw == "[DONE]":
                            break
                        try:
                            obj = json.loads(raw)
                        except json.JSONDecodeError:
                            continue
                        choices = obj.get("choices") or []
                        if choices and isinstance(choices[0], dict):
                            piece = (choices[0].get("delta") or {}).get("content")
                            if piece:
                                collected.append(str(piece))
                                yield {"type": "chat.delta", "payload": {"delta": str(piece), "index": idx}}
                                idx += 1
                else:
                    body = json.loads((await resp.aread()).decode("utf-8"))
                    reply_text = ""
                    choices = body.get("choices") or []
                    if choices and isinstance(choices[0], dict):
                        reply_text = str((choices[0].get("message") or {}).get("content") or "")
                    else:
                        reply_text = str(body.get("text") or body.get("response") or "")
                    if reply_text:
                        collected.append(reply_text)
                        yield {"type": "chat.delta", "payload": {"delta": reply_text, "index": 0}}

        yield {
            "type": "chat.done",
            "payload": {
                "text": "".join(collected),
                "finish_reason": "stop",
                "platform": PlatformType.GEMINI.value,
            },
        }

    async def _send_via_standard_playwright(
        self,
        text: str,
        attachments: Optional[list[dict[str, Any]]],
    ) -> AsyncIterator[dict[str, Any]]:
        """Standard official Playwright persistent-profile fallback (never anti-bot bypass forks)."""
        try:
            from playwright.async_api import async_playwright
        except ImportError as exc:
            raise RuntimeError(
                "Neither GEMINI_FASTAPI_URL nor official `playwright` is available, "
                "and NODE_MOCK_UPSTREAM is disabled."
            ) from exc

        async with self.profile_lock.ahold(self.LOCK_HOLDER_HEADLESS, timeout=5.0):
            async with async_playwright() as pw:
                context = await pw.chromium.launch_persistent_context(
                    user_data_dir=str(self.config.profile_dir),
                    headless=True,
                )
                try:
                    page = context.pages[0] if context.pages else await context.new_page()
                    await page.goto("https://gemini.google.com/app", wait_until="domcontentloaded", timeout=30000)
                    current_url = page.url
                    if "accounts.google.com" in current_url.lower() or "signin" in current_url.lower():
                        raise ChallengeDetectedError(
                            "Google account sign-in redirect detected in Playwright fallback",
                            status_code=401,
                            redirect_url=current_url,
                        )
                    # Standard DOM interaction without any challenge bypass
                    prompt_box = page.locator("div[contenteditable='true']").first
                    await prompt_box.click(timeout=15000)
                    await prompt_box.fill(text)
                    await page.keyboard.press("Enter")
                    await page.wait_for_timeout(1500)
                    reply_text = await page.locator("message-content").last.inner_text(timeout=30000)
                finally:
                    await context.close()

        yield {"type": "chat.delta", "payload": {"delta": reply_text, "index": 0}}
        yield {
            "type": "chat.done",
            "payload": {
                "text": reply_text,
                "finish_reason": "stop",
                "platform": PlatformType.GEMINI.value,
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
                "reason": str(info.get("reason") or "Simulated Gemini challenge"),
                "platform": PlatformType.GEMINI.value,
                "tier": self.config.tier.value,
            }

        if self.config.mock_upstream:
            return {
                "ok": True,
                "status_code": 200,
                "challenge_detected": False,
                "redirect_url": None,
                "reason": "mock_gemini_healthy",
                "platform": PlatformType.GEMINI.value,
                "tier": self.config.tier.value,
                "has_psid": self.cookie_path.exists(),
            }

        cookies = self._load_saved_cookies()
        has_psid = bool(cookies.get("__Secure-1PSID"))
        has_psidts = bool(cookies.get("__Secure-1PSIDTS"))
        if not has_psid:
            return {
                "ok": False,
                "status_code": 401,
                "challenge_detected": True,
                "redirect_url": "https://accounts.google.com/ServiceLogin",
                "reason": "Missing __Secure-1PSID cookie; human login takeover required",
                "platform": PlatformType.GEMINI.value,
                "tier": self.config.tier.value,
            }

        if self.config.gemini_fastapi_url:
            try:
                async with httpx.AsyncClient(timeout=10.0, follow_redirects=False) as client:
                    resp = await client.get(
                        f"{self.config.gemini_fastapi_url.rstrip('/')}/health",
                        headers={
                            "X-Gemini-1PSID": str(cookies["__Secure-1PSID"]),
                            "X-Gemini-1PSIDTS": str(cookies.get("__Secure-1PSIDTS") or ""),
                        },
                    )
                if resp.status_code in {401, 403, 429}:
                    return {
                        "ok": False,
                        "status_code": resp.status_code,
                        "challenge_detected": True,
                        "redirect_url": resp.headers.get("location"),
                        "reason": f"Gemini-FastAPI cookie refresh health returned HTTP {resp.status_code}",
                        "platform": PlatformType.GEMINI.value,
                        "tier": self.config.tier.value,
                    }
                return {
                    "ok": 200 <= resp.status_code < 300,
                    "status_code": resp.status_code,
                    "challenge_detected": False,
                    "redirect_url": None,
                    "reason": "gemini_fastapi_healthy",
                    "has_psid": has_psid,
                    "has_psidts": has_psidts,
                    "platform": PlatformType.GEMINI.value,
                    "tier": self.config.tier.value,
                }
            except Exception as exc:
                return {
                    "ok": False,
                    "status_code": 503,
                    "challenge_detected": False,
                    "redirect_url": None,
                    "reason": f"Gemini-FastAPI unreachable: {exc}",
                    "platform": PlatformType.GEMINI.value,
                    "tier": self.config.tier.value,
                }

        return {
            "ok": True,
            "status_code": 200,
            "challenge_detected": False,
            "redirect_url": None,
            "reason": "gemini_cookies_present",
            "has_psid": has_psid,
            "has_psidts": has_psidts,
            "platform": PlatformType.GEMINI.value,
            "tier": self.config.tier.value,
        }

    async def extract_and_refresh_cookies(self) -> dict[str, Any]:
        """Extract `__Secure-1PSID` & `__Secure-1PSIDTS` via CDP and persist with `0600` permissions."""
        if self.config.mock_upstream:
            payload = {
                "platform": PlatformType.GEMINI.value,
                "__Secure-1PSID": f"mock_1psid_{uuid.uuid4().hex[:16]}",
                "__Secure-1PSIDTS": f"mock_1psidts_{uuid.uuid4().hex[:16]}",
                "source": "mock_cdp_127.0.0.1:9222",
                "extracted_at_ms": now_ms(),
            }
            path = self._save_cookies(payload)
            self.clear_simulated_challenge()
            return {
                "ok": True,
                "cookie_path": str(path),
                "has_psid": True,
                "has_psidts": True,
                "mode": "0600",
                "mock": True,
            }

        cdp_base = self.config.cdp_endpoint.rstrip("/")
        psid: Optional[str] = None
        psidts: Optional[str] = None

        async with httpx.AsyncClient(timeout=10.0) as client:
            resp = await client.get(f"{cdp_base}/json")
            resp.raise_for_status()
            targets = resp.json()

        ws_url = None
        for target in targets:
            if isinstance(target, dict) and target.get("webSocketDebuggerUrl"):
                if "google.com" in str(target.get("url") or "").lower() or ws_url is None:
                    ws_url = str(target["webSocketDebuggerUrl"])

        if ws_url:
            import websockets

            async with websockets.connect(ws_url, open_timeout=10) as ws:
                await ws.send(json.dumps({"id": 1, "method": "Network.getAllCookies"}))
                raw_msg = await asyncio.wait_for(ws.recv(), timeout=10)
                reply = json.loads(raw_msg)
                for cookie in (reply.get("result") or {}).get("cookies") or []:
                    if not isinstance(cookie, dict):
                        continue
                    name = cookie.get("name")
                    if name == "__Secure-1PSID":
                        psid = str(cookie.get("value") or "")
                    elif name == "__Secure-1PSIDTS":
                        psidts = str(cookie.get("value") or "")

        if not psid:
            raise ChallengeDetectedError(
                "Missing __Secure-1PSID after human login; verification incomplete",
                status_code=401,
            )

        path = self._save_cookies(
            {
                "platform": PlatformType.GEMINI.value,
                "__Secure-1PSID": psid,
                "__Secure-1PSIDTS": psidts or "",
                "source": f"cdp:{cdp_base}",
                "extracted_at_ms": now_ms(),
            }
        )
        return {
            "ok": True,
            "cookie_path": str(path),
            "has_psid": True,
            "has_psidts": bool(psidts),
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
            "platform": PlatformType.GEMINI.value,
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
            "platform": PlatformType.GEMINI.value,
            "path": str(path),
            "filename": path.name,
            "delivered_at_ms": now_ms(),
        }

    async def handle_live_control(self, event: dict[str, Any]) -> dict[str, Any]:
        action = str(event.get("action") or event.get("type") or "noop")
        return {
            "ok": True,
            "engine": self.config.live_engine.value,
            "platform": PlatformType.GEMINI.value,
            "action": action,
            "handled": True,
            "mock": self.config.mock_upstream,
            "timestamp_ms": now_ms(),
        }
