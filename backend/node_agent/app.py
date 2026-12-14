"""Per-VPS Node-Agent FastAPI application and outbound ControlPlaneBridge."""

from __future__ import annotations

import asyncio
import hmac
import html
import json
import logging
import os
import platform
import shutil
import ssl
import time
from contextlib import asynccontextmanager
from pathlib import Path
from typing import Any, Optional
from urllib.parse import parse_qsl, urlencode, urlparse, urlunparse

import httpx
import websockets
from fastapi import FastAPI, HTTPException, Request, Response, WebSocket, WebSocketDisconnect, status
from fastapi.responses import JSONResponse
from pydantic import BaseModel

from ._protocol import (
    AccountHealthState,
    ERROR_INVALID_SCOPE,
    LiveEngineType,
    MuxFrame,
    MuxFrameType,
    TierType,
    make_frame,
    now_ms,
)
from .adapters import AppAdapter, ChallengeDetectedError, ReDroidAdapter, WebContainerAdapter, create_adapter
from .clipboard import ScopedClipboard
from .config import NodeAgentConfig
from .files import TusFileManager, build_files_router
from .profile_lock import ProfileLock, ProfileLockBusyError
from .watchdog import AccountWatchdog, JitteredCheckinScheduler, StateTransition

logger = logging.getLogger(__name__)


class SimulateChallengeRequest(BaseModel):
    reason: str = "Simulated upstream HTTP 401 challenge"
    status_code: int = 401
    redirect_url: Optional[str] = None


def _collect_system_metrics(workspace_dir: Path) -> dict[str, Any]:
    """Collect lightweight cross-platform CPU/RAM/disk telemetry without native dependencies."""
    cpu_percent = 0.0
    if hasattr(os, "getloadavg"):
        try:
            load1 = os.getloadavg()[0]
            cpus = max(1, os.cpu_count() or 1)
            cpu_percent = round(min(100.0, (load1 / cpus) * 100.0), 1)
        except OSError:
            cpu_percent = 0.0

    ram_total_mb = 0
    ram_used_mb = 0
    meminfo = Path("/proc/meminfo")
    if meminfo.exists():
        try:
            values: dict[str, int] = {}
            for line in meminfo.read_text(encoding="utf-8").splitlines():
                parts = line.split(":")
                if len(parts) == 2:
                    key = parts[0].strip()
                    val_tok = parts[1].strip().split()[0]
                    values[key] = int(val_tok)
            total_kb = values.get("MemTotal", 0)
            avail_kb = values.get("MemAvailable", values.get("MemFree", 0))
            ram_total_mb = total_kb // 1024
            ram_used_mb = max(0, (total_kb - avail_kb) // 1024)
        except Exception:
            pass

    disk_free_mb = 0
    try:
        usage = shutil.disk_usage(workspace_dir)
        disk_free_mb = int(usage.free // (1024 * 1024))
    except OSError:
        pass

    return {
        "cpu_percent": cpu_percent,
        "ram_used_mb": ram_used_mb,
        "ram_total_mb": ram_total_mb,
        "disk_free_mb": disk_free_mb,
        "arch": platform.machine(),
        "os_name": os.name,
    }


def _build_agent_stream_url(config: NodeAgentConfig) -> str:
    """Append required East-West identity query parameters to `control_plane_ws_url`."""
    raw = (config.control_plane_ws_url or "").strip()
    if not raw:
        return ""
    parsed = urlparse(raw)
    query = dict(parse_qsl(parsed.query, keep_blank_values=True))
    query.update(
        {
            "node_id": config.node_id,
            "account_id": config.account_id,
            "agent_http_url": config.advertise_http_url.rstrip("/"),
            "alias": config.alias,
            "platform": config.platform.value,
            "tier": config.tier.value,
            "region": config.region,
            "egress_ip_masked": config.egress_ip_masked,
            "accent_hex": config.accent_hex,
            "live_engine": config.live_engine.value,
        }
    )
    return urlunparse(parsed._replace(query=urlencode(query)))


_LIVE_HTTP_METHODS = ["GET", "POST", "PUT", "DELETE", "HEAD", "OPTIONS"]

_SKIP_PROXY_REQ_HEADERS = frozenset(
    {
        "host",
        "content-length",
        "connection",
        "keep-alive",
        "transfer-encoding",
        "upgrade",
        "te",
        "trailers",
        "proxy-authenticate",
        "proxy-authorization",
        "accept-encoding",
        "x-agent-token",
    }
)

_PASSTHROUGH_LIVE_RESP_HEADERS = (
    "cache-control",
    "etag",
    "last-modified",
    "location",
    "accept-ranges",
    "content-range",
)


def _swap_http_scheme(base_url: str) -> Optional[str]:
    if base_url.startswith("http://"):
        return "https://" + base_url[len("http://") :]
    if base_url.startswith("https://"):
        return "http://" + base_url[len("https://") :]
    return None


def _build_live_http_candidates(base_url: str, subpath: str, query_params: dict[str, str]) -> list[str]:
    clean_base = base_url.rstrip("/")
    clean_sub = subpath.lstrip("/")
    qs = f"?{urlencode(query_params)}" if query_params else ""

    def _fmt(b: str) -> str:
        path_part = f"{b}/{clean_sub}" if clean_sub else f"{b}/"
        return f"{path_part}{qs}"

    urls = [_fmt(clean_base)]
    swapped = _swap_http_scheme(clean_base)
    if swapped:
        urls.append(_fmt(swapped))
    return urls


def _build_live_ws_candidates(base_url: str, subpath: str, query_params: dict[str, str]) -> list[str]:
    clean_base = base_url.rstrip("/")
    if clean_base.startswith("https://"):
        primary_ws = "wss://" + clean_base[len("https://") :]
        fallback_ws: Optional[str] = "ws://" + clean_base[len("https://") :]
    elif clean_base.startswith("http://"):
        primary_ws = "ws://" + clean_base[len("http://") :]
        fallback_ws = "wss://" + clean_base[len("http://") :]
    elif clean_base.startswith("wss://"):
        primary_ws = clean_base
        fallback_ws = "ws://" + clean_base[len("wss://") :]
    elif clean_base.startswith("ws://"):
        primary_ws = clean_base
        fallback_ws = "wss://" + clean_base[len("ws://") :]
    else:
        primary_ws = f"ws://{clean_base}"
        fallback_ws = f"wss://{clean_base}"

    clean_sub = subpath.lstrip("/")
    qs = f"?{urlencode(query_params)}" if query_params else ""

    urls = [f"{primary_ws}/{clean_sub}{qs}"]
    if fallback_ws:
        urls.append(f"{fallback_ws}/{clean_sub}{qs}")
    return urls


def _make_unverified_ssl_context() -> ssl.SSLContext:
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    return ctx


def _render_live_viewport_html(
    *,
    cfg: NodeAgentConfig,
    resolution: str,
    health_state: str,
) -> str:
    """Render a self-contained responsive HTML5 Live Screen viewport connected via `./ws`."""
    is_redroid = cfg.live_engine == LiveEngineType.REDROID_WS_SCRCPY
    width_px, height_px = (720, 1280) if is_redroid else (1280, 720)
    esc_node = html.escape(cfg.node_id)
    esc_acc = html.escape(cfg.account_id)
    esc_alias = html.escape(cfg.alias)
    esc_engine = html.escape(cfg.live_engine.value)
    esc_res = html.escape(resolution)
    esc_state = html.escape(health_state)

    android_nav_html = ""
    if is_redroid:
        android_nav_html = """
      <div class="nav-bar" id="android-nav-bar">
        <button type="button" onclick="sendNav('BACK')">&#9664; BACK</button>
        <button type="button" onclick="sendNav('HOME')">&#9679; HOME</button>
        <button type="button" onclick="sendNav('RECENTS')">&#9632; RECENTS</button>
      </div>
"""

    return f"""<!DOCTYPE html>
<html lang="zh-CN">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=1, user-scalable=no" />
  <title>Live Screen · {esc_alias} ({esc_node})</title>
  <style>
    * {{ box-sizing: border-box; margin: 0; padding: 0; }}
    body {{
      font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif;
      background: #0b1020;
      color: #e2e8f0;
      min-height: 100vh;
      display: flex;
      flex-direction: column;
      padding: 10px;
      gap: 10px;
    }}
    .topbar {{
      display: flex;
      flex-wrap: wrap;
      align-items: center;
      justify-content: space-between;
      gap: 8px;
      background: #131b33;
      border: 1px solid #263259;
      border-radius: 10px;
      padding: 8px 12px;
      font-size: 12px;
    }}
    .badges {{ display: flex; flex-wrap: wrap; gap: 6px; align-items: center; }}
    .badge {{
      padding: 3px 8px;
      border-radius: 999px;
      background: #1e293b;
      border: 1px solid #334155;
      font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
      font-size: 11px;
    }}
    .status-dot {{
      display: inline-block;
      width: 8px;
      height: 8px;
      border-radius: 50%;
      background: #f59e0b;
      margin-right: 5px;
    }}
    .status-live .status-dot {{ background: #10b981; }}
    .status-off .status-dot {{ background: #ef4444; }}
    .stage-wrap {{
      flex: 1;
      display: flex;
      align-items: center;
      justify-content: center;
      min-height: 260px;
    }}
    .touch-pad {{
      position: relative;
      width: 100%;
      max-width: {520 if is_redroid else 920}px;
      aspect-ratio: {width_px} / {height_px};
      background: radial-gradient(circle at 30% 25%, #1e294b, #0f172a 75%);
      border: 2px solid #4f46e5;
      border-radius: 14px;
      overflow: hidden;
      touch-action: none;
      cursor: crosshair;
      user-select: none;
      display: flex;
      flex-direction: column;
      align-items: center;
      justify-content: center;
      text-align: center;
      padding: 16px;
    }}
    .touch-pad h2 {{ font-size: 16px; color: #c7d2fe; margin-bottom: 6px; }}
    .touch-pad p {{ font-size: 12px; color: #94a3b8; line-height: 1.5; }}
    .ripple {{
      position: absolute;
      width: 24px;
      height: 24px;
      border-radius: 50%;
      border: 2px solid #34d399;
      background: rgba(52, 211, 153, 0.25);
      transform: translate(-50%, -50%);
      pointer-events: none;
      display: none;
    }}
    .controls {{
      display: flex;
      flex-direction: column;
      gap: 8px;
      background: #131b33;
      border: 1px solid #263259;
      border-radius: 10px;
      padding: 8px 10px;
    }}
    .key-row {{ display: flex; gap: 6px; }}
    .key-row input {{
      flex: 1;
      background: #0b1020;
      color: #f8fafc;
      border: 1px solid #334155;
      border-radius: 6px;
      padding: 7px 10px;
      font-size: 13px;
    }}
    button {{
      background: #4f46e5;
      color: #fff;
      border: none;
      border-radius: 6px;
      padding: 7px 12px;
      font-size: 12px;
      font-weight: 600;
      cursor: pointer;
    }}
    button:active {{ background: #4338ca; }}
    .nav-bar {{ display: flex; gap: 8px; justify-content: space-around; }}
    .nav-bar button {{ flex: 1; background: #1e293b; border: 1px solid #475569; }}
    .log-line {{
      font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
      font-size: 11px;
      color: #93c5fd;
      white-space: nowrap;
      overflow: hidden;
      text-overflow: ellipsis;
    }}
  </style>
</head>
<body>
  <div class="topbar">
    <div>
      <strong>{esc_alias}</strong>
      <span class="badge">account: {esc_acc}</span>
      <span class="badge">node: {esc_node}</span>
    </div>
    <div class="badges">
      <span class="badge">engine: {esc_engine}</span>
      <span class="badge">res: {esc_res}</span>
      <span class="badge">health: {esc_state}</span>
      <span class="badge" id="ws-badge"><span class="status-dot"></span><span id="ws-status">CONNECTING</span></span>
    </div>
  </div>

  <div class="stage-wrap">
    <div class="touch-pad" id="touch-pad" data-width="{width_px}" data-height="{height_px}">
      <div class="ripple" id="ripple"></div>
      <h2>Live Screen Viewport ({esc_engine})</h2>
      <p>Node <code>{esc_node}</code> &middot; Account <code>{esc_acc}</code> &middot; Virtual <code>{esc_res}</code></p>
      <p>轻触或点击此画布即可通过 <code>./ws</code> 实时下发远程坐标与按键指令</p>
    </div>
  </div>

  <div class="controls">
{android_nav_html}    <div class="key-row">
      <input id="key-input" type="text" placeholder="输入文本或验证码发送至当前远程会话..." />
      <button type="button" onclick="sendKeyText()">发送文本</button>
    </div>
    <div class="log-line" id="event-log">等待 ./ws 实时控制通道连接...</div>
  </div>

  <script>
    (function() {{
      const REL_WS_PATH = "./ws";
      const VIRT_W = {width_px};
      const VIRT_H = {height_px};
      const pad = document.getElementById("touch-pad");
      const ripple = document.getElementById("ripple");
      const wsBadge = document.getElementById("ws-badge");
      const wsStatus = document.getElementById("ws-status");
      const logEl = document.getElementById("event-log");
      let sock = null;

      function resolveWsUrl() {{
        const normPath = location.pathname.replace(/\\/live(?:\\/.*)?$/, "/live/");
        const baseHref = location.origin + (normPath.endsWith("/") ? normPath : (normPath + "/"));
        const target = new URL(REL_WS_PATH, baseHref);
        target.protocol = location.protocol === "https:" ? "wss:" : "ws:";
        const incomingToken = new URLSearchParams(location.search).get("token");
        if (incomingToken) {{
          target.searchParams.set("token", incomingToken);
        }}
        return target.toString();
      }}

      function setStatus(label, cls) {{
        wsStatus.textContent = label;
        wsBadge.className = "badge " + (cls || "");
      }}

      function connectWs() {{
        try {{
          sock = new WebSocket(resolveWsUrl());
        }} catch (err) {{
          setStatus("OFFLINE", "status-off");
          logEl.textContent = "WS 初始化失败: " + err;
          return;
        }}
        sock.onopen = function() {{
          setStatus("LIVE", "status-live");
          logEl.textContent = "已连接远程实时控制通道 (" + REL_WS_PATH + ")";
        }};
        sock.onmessage = function(ev) {{
          logEl.textContent = "节点回执: " + ev.data;
        }};
        sock.onclose = function() {{
          setStatus("DISCONNECTED", "status-off");
          setTimeout(connectWs, 2000);
        }};
        sock.onerror = function() {{
          setStatus("ERROR", "status-off");
        }};
      }}

      function sendEvent(payload) {{
        if (sock && sock.readyState === WebSocket.OPEN) {{
          sock.send(JSON.stringify(payload));
          logEl.textContent = "已发送: " + JSON.stringify(payload);
        }} else {{
          logEl.textContent = "通道未就绪，待重连: " + JSON.stringify(payload);
        }}
      }}

      pad.addEventListener("pointerdown", function(ev) {{
        const rect = pad.getBoundingClientRect();
        if (!rect.width || !rect.height) return;
        const relX = Math.max(0, Math.min(1, (ev.clientX - rect.left) / rect.width));
        const relY = Math.max(0, Math.min(1, (ev.clientY - rect.top) / rect.height));
        ripple.style.left = (relX * 100) + "%";
        ripple.style.top = (relY * 100) + "%";
        ripple.style.display = "block";
        const x = Math.round(relX * VIRT_W);
        const y = Math.round(relY * VIRT_H);
        sendEvent({{ action: "touch", x: x, y: y }});
      }});

      window.sendKeyText = function() {{
        const input = document.getElementById("key-input");
        const val = (input.value || "").trim();
        if (!val) return;
        sendEvent({{ action: "key", text: val }});
        input.value = "";
      }};

      window.sendNav = function(navBtn) {{
        sendEvent({{ action: "android_nav", nav: navBtn }});
      }};

      connectWs();
    }})();
  </script>
</body>
</html>
"""


class ControlPlaneBridge:
    """Outbound East-West WebSocket client connecting Node-Agent to Control Plane `/v1/agent/stream`."""

    def __init__(
        self,
        *,
        config: NodeAgentConfig,
        adapter: AppAdapter,
        watchdog: AccountWatchdog,
        clipboard: ScopedClipboard,
    ) -> None:
        self.config = config
        self.adapter = adapter
        self.watchdog = watchdog
        self.clipboard = clipboard
        self._ws: Any = None
        self._send_lock = asyncio.Lock()
        self._stop_event = asyncio.Event()
        self._task: Optional[asyncio.Task[None]] = None
        self._seq: int = 0
        self.connected: bool = False
        self.reconnect_attempts: int = 0
        self.sent_frames: list[MuxFrame] = []

    def _next_seq(self) -> int:
        self._seq += 1
        return self._seq

    def build_frame(
        self,
        frame_type: MuxFrameType | str,
        payload: dict[str, Any],
        *,
        account_id: Optional[str] = None,
    ) -> MuxFrame:
        return make_frame(
            frame_type,
            account_id=self.config.account_id if account_id is None else account_id,
            node_id=self.config.node_id,
            seq=self._next_seq(),
            payload=payload,
        )

    async def send_frame(self, frame: MuxFrame) -> bool:
        """Send an outbound `MuxFrame` to Control Plane if connected (recording locally for telemetry)."""
        self.sent_frames.append(frame)
        if len(self.sent_frames) > 200:
            self.sent_frames = self.sent_frames[-200:]
        ws = self._ws
        if ws is None:
            return False
        raw = json.dumps(frame.model_dump(mode="json"), ensure_ascii=False)
        async with self._send_lock:
            try:
                await ws.send(raw)
                return True
            except Exception as exc:
                logger.warning("Failed sending frame %s to Control Plane: %s", frame.type, exc)
                return False

    async def emit_health_update(
        self,
        *,
        state: Optional[AccountHealthState] = None,
        reason: str = "",
        status_code: Optional[int] = None,
        online: bool = True,
    ) -> MuxFrame:
        metrics = _collect_system_metrics(self.config.workspace_dir)
        active_state = state or self.watchdog.state
        payload: dict[str, Any] = {
            "health_state": active_state.value,
            "state": active_state.value,
            "online": online,
            "live_engine": self.config.live_engine.value,
            "region": self.config.region,
            "egress_ip_masked": self.config.egress_ip_masked,
            "alias": self.config.alias,
            "cpu_percent": metrics["cpu_percent"],
            "ram_used_mb": metrics["ram_used_mb"],
            "ram_total_mb": metrics["ram_total_mb"],
        }
        if reason:
            payload["reason"] = reason
        if status_code is not None:
            payload["status_code"] = status_code
        frame = self.build_frame(MuxFrameType.HEALTH_UPDATE, payload)
        await self.send_frame(frame)
        return frame

    async def on_watchdog_transition(self, transition: StateTransition) -> None:
        """Emit a `health.update` MuxFrame whenever AccountWatchdog changes state."""
        await self.emit_health_update(
            state=transition.to_state,
            reason=transition.reason,
            status_code=transition.status_code,
            online=transition.to_state != AccountHealthState.OFFLINE,
        )

    async def emit_file_event(self, path: Path, record: dict[str, Any], delivery: Optional[dict[str, Any]] = None) -> MuxFrame:
        payload: dict[str, Any] = {
            "event": "upload_complete",
            "upload_id": record.get("upload_id"),
            "filename": path.name,
            "size_bytes": path.stat().st_size if path.exists() else int(record.get("upload_length", 0)),
            "area": "inbox",
        }
        if delivery is not None:
            payload["delivery"] = delivery
        frame = self.build_frame(MuxFrameType.FILE_EVENT, payload)
        await self.send_frame(frame)
        return frame

    async def handle_inbound_frame(self, frame: MuxFrame) -> list[MuxFrame]:
        """Dispatch an inbound Control Plane `MuxFrame` and send all resulting outbound frames."""
        outbound: list[MuxFrame] = []

        async def _emit(frame_type: MuxFrameType | str, payload: dict[str, Any]) -> MuxFrame:
            built = self.build_frame(frame_type, payload)
            outbound.append(built)
            await self.send_frame(built)
            return built

        ftype = frame.type
        req_account = (frame.account_id or "").strip()

        # Strict single-account scope validation
        if not req_account or req_account == "*" or req_account != self.config.account_id:
            await _emit(
                MuxFrameType.ERROR,
                {
                    "code": ERROR_INVALID_SCOPE,
                    "message": (
                        f"Account scope violation: frame targeted '{frame.account_id}', "
                        f"but node '{self.config.node_id}' is bound strictly to '{self.config.account_id}'."
                    ),
                    "reply_to": frame.frame_id,
                },
            )
            return outbound

        # 1. chat.send
        if ftype == MuxFrameType.CHAT_SEND.value:
            if self.watchdog.is_circuit_broken:
                await _emit(
                    MuxFrameType.ERROR,
                    {
                        "code": "ACCOUNT_PAUSED_AWAITING_HUMAN",
                        "health_state": self.watchdog.state.value,
                        "message": (
                            f"Account '{self.config.account_id}' is paused ({self.watchdog.state.value}); "
                            "complete human takeover in Live Screen before sending chat prompts."
                        ),
                        "reply_to": frame.frame_id,
                    },
                )
                return outbound

            text = str(frame.payload.get("text") or frame.payload.get("content") or frame.payload.get("prompt") or "")
            attachments = frame.payload.get("attachments")
            if not isinstance(attachments, list):
                attachments = None

            try:
                async for event in self.adapter.send_message(text, attachments=attachments):
                    ev_type = str(event.get("type") or MuxFrameType.CHAT_DELTA.value)
                    ev_payload = dict(event.get("payload") or {})
                    ev_payload.setdefault("reply_to", frame.frame_id)
                    await _emit(ev_type, ev_payload)
            except ChallengeDetectedError as exc:
                await self.watchdog.atrigger_challenge(
                    exc.reason,
                    status_code=exc.status_code,
                    redirect_url=exc.redirect_url,
                )
                await _emit(
                    MuxFrameType.ERROR,
                    {
                        "code": AccountHealthState.CHALLENGE_DETECTED.value,
                        "health_state": self.watchdog.state.value,
                        "status_code": exc.status_code,
                        "message": exc.reason,
                        "reply_to": frame.frame_id,
                    },
                )
            except ProfileLockBusyError as exc:
                await _emit(
                    MuxFrameType.ERROR,
                    {
                        "code": "PROFILE_LOCK_BUSY",
                        "holder": exc.holder,
                        "message": str(exc),
                        "reply_to": frame.frame_id,
                    },
                )
            except Exception as exc:
                logger.exception("Unhandled error in chat.send on node %s", self.config.node_id)
                await _emit(
                    MuxFrameType.ERROR,
                    {
                        "code": "ADAPTER_ERROR",
                        "message": str(exc),
                        "reply_to": frame.frame_id,
                    },
                )
            return outbound

        # 2. clipboard.push
        if ftype == MuxFrameType.CLIPBOARD_PUSH.value:
            payload_acc = frame.payload.get("account_id")
            target_acc = str(payload_acc) if payload_acc is not None else req_account
            text = frame.payload.get("text", "")
            mime_type = str(frame.payload.get("mime_type") or "text/plain")
            try:
                data = self.clipboard.push(target_acc, str(text), mime_type=mime_type)
                data["reply_to"] = frame.frame_id
                await _emit(MuxFrameType.CLIPBOARD_DATA, data)
            except ValueError as exc:
                await _emit(
                    MuxFrameType.ERROR,
                    {"code": ERROR_INVALID_SCOPE, "message": str(exc), "reply_to": frame.frame_id},
                )
            return outbound

        # 3. clipboard.pull
        if ftype == MuxFrameType.CLIPBOARD_PULL.value:
            payload_acc = frame.payload.get("account_id")
            target_acc = str(payload_acc) if payload_acc is not None else req_account
            try:
                data = self.clipboard.pull(target_acc)
                data["reply_to"] = frame.frame_id
                await _emit(MuxFrameType.CLIPBOARD_DATA, data)
            except ValueError as exc:
                await _emit(
                    MuxFrameType.ERROR,
                    {"code": ERROR_INVALID_SCOPE, "message": str(exc), "reply_to": frame.frame_id},
                )
            return outbound

        # 4. container.wake / stream.start
        if ftype in {MuxFrameType.CONTAINER_WAKE.value, MuxFrameType.STREAM_START.value}:
            fps = int(frame.payload.get("fps") or 20)
            quality = str(frame.payload.get("quality") or "medium")
            if ftype == MuxFrameType.STREAM_START.value and self.watchdog.state in {
                AccountHealthState.CHALLENGE_DETECTED,
                AccountHealthState.PAUSED_AWAITING_HUMAN,
            }:
                await self.watchdog.abegin_human_takeover("stream_start_received")
            try:
                info = await self.adapter.wake_live_view(fps=fps, quality=quality)
                info.setdefault("ready", True)
                info.setdefault("stream_url", "/live/ws")
                info.setdefault("ws_path", "/live/ws")
                info["reply_to"] = frame.frame_id
                await _emit(MuxFrameType.STREAM_READY, info)
            except ProfileLockBusyError as exc:
                await _emit(
                    MuxFrameType.ERROR,
                    {
                        "code": "PROFILE_LOCK_BUSY",
                        "holder": exc.holder,
                        "message": str(exc),
                        "reply_to": frame.frame_id,
                    },
                )
            except Exception as exc:
                await _emit(
                    MuxFrameType.ERROR,
                    {"code": "STREAM_START_FAILED", "message": str(exc), "reply_to": frame.frame_id},
                )
            return outbound

        # 5. stream.pause
        if ftype == MuxFrameType.STREAM_PAUSE.value:
            info = await self.adapter.pause_live_view()
            info.setdefault("ready", False)
            info["reply_to"] = frame.frame_id
            await _emit(MuxFrameType.STREAM_READY, info)
            return outbound

        # 6. container.sleep
        if ftype == MuxFrameType.CONTAINER_SLEEP.value:
            info = await self.adapter.sleep_container()
            info.setdefault("ready", False)
            info["reply_to"] = frame.frame_id
            await _emit(MuxFrameType.STREAM_READY, info)
            return outbound

        # 7. takeover.complete
        if ftype == MuxFrameType.TAKEOVER_COMPLETE.value:
            await self.handle_takeover_complete()
            return outbound

        await _emit(
            MuxFrameType.ERROR,
            {
                "code": "UNSUPPORTED_FRAME_TYPE",
                "message": f"Unsupported inbound MuxFrame type '{ftype}'",
                "reply_to": frame.frame_id,
            },
        )
        return outbound

    async def handle_takeover_complete(self) -> dict[str, Any]:
        """Run post-takeover cookie refresh + verification state transitions (`HUMAN_TAKEOVER -> VERIFYING -> ACTIVE`)."""
        if self.watchdog.state in {
            AccountHealthState.CHALLENGE_DETECTED,
            AccountHealthState.PAUSED_AWAITING_HUMAN,
            AccountHealthState.HUMAN_TAKEOVER,
        }:
            await self.watchdog.abegin_verification("takeover_complete_received")
        elif self.watchdog.state != AccountHealthState.VERIFYING:
            # Already ACTIVE; still refresh cookies cleanly without breaking state machine.
            refresh = await self.adapter.extract_and_refresh_cookies()
            if self.config.tier == TierType.TIER1_RPC:
                await self.adapter.sleep_container()
            await self.emit_health_update(reason="cookies_refreshed_while_active")
            return {"verified": True, "state": self.watchdog.state.value, "refresh": refresh}

        try:
            refresh = await self.adapter.extract_and_refresh_cookies()
            if self.config.tier == TierType.TIER1_RPC:
                # Release Tier 2 visual browser lock so Tier 1 headless RPC can resume cleanly.
                await self.adapter.sleep_container()
            health = await self.adapter.check_health()
            verified = bool(health.get("ok")) and not bool(health.get("challenge_detected"))
            reason = str(health.get("reason") or ("takeover_verified" if verified else "takeover_verification_failed"))
            await self.watchdog.acomplete_verification(verified, reason=reason)
            return {
                "verified": verified,
                "state": self.watchdog.state.value,
                "refresh": refresh,
                "health": health,
            }
        except Exception as exc:
            await self.watchdog.acomplete_verification(False, reason=str(exc))
            return {
                "verified": False,
                "state": self.watchdog.state.value,
                "error": str(exc),
            }

    async def _connect_and_run_once(self, ws_url: str) -> None:
        connect_kwargs: dict[str, Any] = {
            "open_timeout": 10,
            "ping_interval": 20,
            "ping_timeout": 20,
        }
        headers = {"X-Agent-Token": self.config.agent_token}
        try:
            cm = websockets.connect(ws_url, additional_headers=headers, **connect_kwargs)
        except TypeError:
            cm = websockets.connect(ws_url, extra_headers=headers, **connect_kwargs)

        async with cm as ws:
            self._ws = ws
            self.connected = True
            self.reconnect_attempts = 0
            await self.emit_health_update(reason="agent_connected", online=True)
            try:
                async for raw_message in ws:
                    if self._stop_event.is_set():
                        break
                    if isinstance(raw_message, bytes):
                        raw_text = raw_message.decode("utf-8", errors="replace")
                    else:
                        raw_text = str(raw_message)
                    try:
                        frame = MuxFrame.model_validate(json.loads(raw_text))
                    except Exception as exc:
                        logger.warning("Ignoring malformed inbound MuxFrame: %s", exc)
                        continue
                    await self.handle_inbound_frame(frame)
            finally:
                self.connected = False
                self._ws = None

    async def _run_loop(self) -> None:
        ws_url = _build_agent_stream_url(self.config)
        if not ws_url:
            return
        backoff = max(0.1, float(self.config.ws_reconnect_initial_sec))
        max_backoff = max(backoff, float(self.config.ws_reconnect_max_sec))

        while not self._stop_event.is_set():
            try:
                await self._connect_and_run_once(ws_url)
                backoff = max(0.1, float(self.config.ws_reconnect_initial_sec))
            except asyncio.CancelledError:
                break
            except Exception as exc:
                self.reconnect_attempts += 1
                logger.warning(
                    "ControlPlaneBridge (%s) disconnected (attempt %d): %s",
                    self.config.node_id,
                    self.reconnect_attempts,
                    exc,
                )

            if self._stop_event.is_set():
                break
            try:
                await asyncio.wait_for(self._stop_event.wait(), timeout=backoff)
                break
            except asyncio.TimeoutError:
                backoff = min(max_backoff, backoff * 2.0)

    def start(self) -> None:
        if not self.config.control_plane_ws_url:
            return
        if self._task is not None and not self._task.done():
            return
        self._stop_event.clear()
        self._task = asyncio.create_task(self._run_loop(), name=f"cp-bridge-{self.config.node_id}")

    async def stop(self) -> None:
        self._stop_event.set()
        ws = self._ws
        if ws is not None:
            try:
                await ws.close()
            except Exception:
                pass
        if self._task is not None:
            self._task.cancel()
            try:
                await self._task
            except asyncio.CancelledError:
                pass
            self._task = None
        self.connected = False
        self._ws = None


def create_node_agent_app(config: Optional[NodeAgentConfig] = None) -> FastAPI:
    """Create a configured Per-VPS Node-Agent FastAPI application."""
    cfg = config or NodeAgentConfig.from_env()

    profile_lock = ProfileLock(cfg.profile_dir, default_holder=f"agent_{cfg.node_id}")
    clipboard = ScopedClipboard(cfg.account_id)
    file_manager = TusFileManager(cfg.workspace_dir)
    adapter = create_adapter(cfg, profile_lock)
    watchdog = AccountWatchdog(cfg.account_id, initial_state=AccountHealthState.ACTIVE)
    bridge = ControlPlaneBridge(
        config=cfg,
        adapter=adapter,
        watchdog=watchdog,
        clipboard=clipboard,
    )
    watchdog.add_listener(bridge.on_watchdog_transition)

    if isinstance(adapter, WebContainerAdapter):
        async def _on_idle_pause(info: dict[str, Any]) -> None:
            frame = bridge.build_frame(
                MuxFrameType.STREAM_READY,
                {**info, "ready": False, "paused": True},
            )
            await bridge.send_frame(frame)

        adapter._on_idle_pause = _on_idle_pause

    scheduler = JitteredCheckinScheduler(
        watchdog=watchdog,
        adapter=adapter,
        timezone_name=cfg.timezone_name,
        healthchecks_ping_url=cfg.healthchecks_ping_url,
    )

    started_at_monotonic = time.monotonic()

    @asynccontextmanager
    async def lifespan(_app: FastAPI):
        cfg.ensure_directories()
        if cfg.enable_background_bridge and cfg.control_plane_ws_url:
            bridge.start()
        if cfg.enable_watchdog_scheduler:
            scheduler.start()
        try:
            yield
        finally:
            await scheduler.stop()
            await bridge.stop()
            try:
                await adapter.sleep_container()
            except Exception:
                pass

    app = FastAPI(
        title=f"Multi-VPS Hub Node-Agent ({cfg.node_id})",
        version="0.1.0",
        lifespan=lifespan,
    )
    app.state.config = cfg
    app.state.profile_lock = profile_lock
    app.state.clipboard = clipboard
    app.state.file_manager = file_manager
    app.state.adapter = adapter
    app.state.watchdog = watchdog
    app.state.scheduler = scheduler
    app.state.bridge = bridge

    def _check_optional_agent_token(provided: Optional[str]) -> None:
        if provided is not None and provided != "":
            if not hmac.compare_digest(provided, cfg.agent_token):
                raise HTTPException(
                    status_code=status.HTTP_401_UNAUTHORIZED,
                    detail="Invalid X-Agent-Token",
                )

    async def _on_tus_upload_complete(final_path: Path, record: dict[str, Any]) -> None:
        delivery: Optional[dict[str, Any]] = None
        try:
            delivery = await adapter.deliver_file(final_path)
        except Exception as exc:
            logger.warning("Adapter file delivery error for %s: %s", final_path, exc)
            delivery = {"ok": False, "error": str(exc)}
        await bridge.emit_file_event(final_path, record, delivery=delivery)

    app.include_router(build_files_router(file_manager, on_upload_complete=_on_tus_upload_complete))

    # ------------------------------------------------------------------
    # Health & Telemetry
    # ------------------------------------------------------------------
    @app.get("/healthz")
    async def healthz() -> dict[str, Any]:
        return {
            "status": "ok",
            "node_id": cfg.node_id,
            "account_id": cfg.account_id,
            "alias": cfg.alias,
            "platform": cfg.platform.value,
            "tier": cfg.tier.value,
            "live_engine": cfg.live_engine.value,
            "health_state": watchdog.state.value,
            "mock_upstream": cfg.mock_upstream,
            "bridge_connected": bridge.connected,
        }

    @app.get("/metrics")
    async def metrics(request: Request) -> dict[str, Any]:
        _check_optional_agent_token(request.headers.get("x-agent-token"))
        sys_metrics = _collect_system_metrics(cfg.workspace_dir)
        return {
            "node_id": cfg.node_id,
            "account_id": cfg.account_id,
            "platform": cfg.platform.value,
            "tier": cfg.tier.value,
            "live_engine": cfg.live_engine.value,
            "health_state": watchdog.state.value,
            "uptime_seconds": round(time.monotonic() - started_at_monotonic, 2),
            "bridge_connected": bridge.connected,
            "reconnect_attempts": bridge.reconnect_attempts,
            "live_active": adapter.live_active,
            "profile_lock_holder": profile_lock.current_holder(),
            "scheduler_runs": scheduler.total_runs,
            **sys_metrics,
        }

    # ------------------------------------------------------------------
    # Live Visual Screen Info & Interactive Control WebSocket
    # ------------------------------------------------------------------
    def _build_live_info() -> dict[str, Any]:
        is_redroid = isinstance(adapter, ReDroidAdapter) or cfg.live_engine == LiveEngineType.REDROID_WS_SCRCPY
        resolution = "720x1280" if is_redroid else "1280x720"
        info: dict[str, Any] = {
            "node_id": cfg.node_id,
            "account_id": cfg.account_id,
            "platform": cfg.platform.value,
            "tier": cfg.tier.value,
            "engine": cfg.live_engine.value,
            "live_engine": cfg.live_engine.value,
            "resolution": resolution,
            "fps": getattr(adapter, "_live_fps", 20),
            "ready": True,
            "active": adapter.live_active,
            "stream_url": "/live/ws",
            "ws_path": "/live/ws",
            "health_state": watchdog.state.value,
            "lock_holder": profile_lock.current_holder(),
            "live_idle_pause_sec": cfg.live_idle_pause_sec,
            "live_upstream_url": cfg.live_upstream_url,
        }
        if isinstance(adapter, ReDroidAdapter):
            info["adb_target"] = adapter.adb_target
            info["ws_scrcpy_url"] = adapter.ws_scrcpy_url
            info["dpi"] = 320
            info["preflight"] = adapter.preflight_check()
        return info

    @app.get("/live/info")
    async def live_info(request: Request) -> dict[str, Any]:
        _check_optional_agent_token(request.headers.get("x-agent-token"))
        return _build_live_info()

    @app.websocket("/live/ws")
    async def live_ws(websocket: WebSocket) -> None:
        provided_token = websocket.headers.get("x-agent-token")
        if provided_token and not hmac.compare_digest(provided_token, cfg.agent_token):
            await websocket.close(code=4401, reason="Invalid X-Agent-Token")
            return

        await websocket.accept()

        if watchdog.state in {
            AccountHealthState.CHALLENGE_DETECTED,
            AccountHealthState.PAUSED_AWAITING_HUMAN,
        }:
            await watchdog.abegin_human_takeover("live_ws_connected")

        if not adapter.live_active:
            try:
                await adapter.wake_live_view()
            except ProfileLockBusyError as exc:
                await websocket.send_json(
                    {"ok": False, "code": "PROFILE_LOCK_BUSY", "holder": exc.holder, "error": str(exc)}
                )
            except Exception as exc:
                await websocket.send_json({"ok": False, "code": "LIVE_WAKE_ERROR", "error": str(exc)})

        try:
            while True:
                msg = await websocket.receive()
                if msg.get("type") == "websocket.disconnect":
                    break
                raw_text = msg.get("text")
                if raw_text is None:
                    raw_bytes = msg.get("bytes")
                    if raw_bytes is None:
                        continue
                    raw_text = raw_bytes.decode("utf-8", errors="replace")

                try:
                    event = json.loads(raw_text)
                    if not isinstance(event, dict):
                        raise ValueError("Live control payload must be a JSON object")
                except Exception as exc:
                    await websocket.send_json({"ok": False, "error": f"Invalid JSON control event: {exc}"})
                    continue

                action = str(event.get("action") or event.get("type") or "").strip().lower()
                if action == "ping":
                    await websocket.send_json({"ok": True, "action": "pong", "timestamp_ms": now_ms()})
                    continue
                if action in {"info", "status"}:
                    await websocket.send_json({"ok": True, "action": action, **_build_live_info()})
                    continue

                ack = await adapter.handle_live_control(event)
                await websocket.send_json(ack)
        except WebSocketDisconnect:
            pass
        except Exception as exc:
            logger.debug("Live WS closed with error on node %s: %s", cfg.node_id, exc)

    # ------------------------------------------------------------------
    # Live Screen HTTP UI Reverse Proxy (+ Self-Contained HTML5 Fallback) & Sub-WS Proxy
    # Placed AFTER specific `/live/info` and `/live/ws` so existing routes match first.
    # ------------------------------------------------------------------
    async def _proxy_or_render_live_http(request: Request, subpath: str = "") -> Response:
        _check_optional_agent_token(request.headers.get("x-agent-token"))

        if subpath == "info" and request.method == "GET":
            return JSONResponse(_build_live_info())

        if watchdog.state in {
            AccountHealthState.CHALLENGE_DETECTED,
            AccountHealthState.PAUSED_AWAITING_HUMAN,
        }:
            await watchdog.abegin_human_takeover("live_http_opened")

        if not adapter.live_active:
            try:
                await adapter.wake_live_view()
            except ProfileLockBusyError as exc:
                raise HTTPException(
                    status_code=status.HTTP_409_CONFLICT,
                    detail=f"Profile lock busy ({exc.holder}): {exc}",
                ) from exc
            except Exception as exc:
                logger.warning("wake_live_view warning on /live HTTP (%s): %s", cfg.node_id, exc)

        is_redroid = isinstance(adapter, ReDroidAdapter) or cfg.live_engine == LiveEngineType.REDROID_WS_SCRCPY
        resolution = "720x1280" if is_redroid else "1280x720"

        def _html_fallback_response() -> Response:
            if request.method == "OPTIONS":
                return Response(
                    status_code=status.HTTP_204_NO_CONTENT,
                    headers={"Allow": ", ".join(_LIVE_HTTP_METHODS)},
                )
            html_doc = _render_live_viewport_html(
                cfg=cfg,
                resolution=resolution,
                health_state=watchdog.state.value,
            )
            body_bytes = b"" if request.method == "HEAD" else html_doc.encode("utf-8")
            return Response(
                content=body_bytes,
                status_code=status.HTTP_200_OK,
                media_type="text/html; charset=utf-8",
            )

        if cfg.mock_upstream:
            return _html_fallback_response()

        fwd_query = {k: v for k, v in request.query_params.items() if k != "token"}
        candidates = _build_live_http_candidates(cfg.live_upstream_url, subpath, fwd_query)
        fwd_headers = {
            k: v
            for k, v in request.headers.items()
            if k.lower() not in _SKIP_PROXY_REQ_HEADERS
        }
        fwd_headers["Accept-Encoding"] = "identity"
        req_body = await request.body()

        last_exc: Optional[Exception] = None
        async with httpx.AsyncClient(verify=False, follow_redirects=False, timeout=30.0) as client:
            for idx, target_url in enumerate(candidates):
                try:
                    upstream_resp = await client.request(
                        method=request.method,
                        url=target_url,
                        content=req_body if req_body else None,
                        headers=fwd_headers,
                    )
                    # Loopback Selkies (:3001) may serve self-signed HTTPS and reject plain HTTP with 400
                    if (
                        idx == 0
                        and len(candidates) > 1
                        and upstream_resp.status_code == 400
                        and b"HTTPS" in upstream_resp.content[:512]
                    ):
                        continue

                    out_headers: dict[str, str] = {}
                    for h_name in _PASSTHROUGH_LIVE_RESP_HEADERS:
                        if h_name in upstream_resp.headers:
                            out_headers[h_name] = upstream_resp.headers[h_name]
                    content_type = upstream_resp.headers.get("content-type", "application/octet-stream")
                    content_bytes = b"" if request.method == "HEAD" else upstream_resp.content
                    return Response(
                        content=content_bytes,
                        status_code=upstream_resp.status_code,
                        headers=out_headers,
                        media_type=content_type,
                    )
                except httpx.ConnectError as exc:
                    # Local container port not listening -> return responsive HTML5 Live Screen fallback
                    last_exc = exc
                    break
                except (httpx.RemoteProtocolError, httpx.ReadError, httpx.WriteError, httpx.ProtocolError) as exc:
                    # Potential HTTP <-> HTTPS TLS mismatch on loopback; try swapped scheme candidate
                    last_exc = exc
                    continue
                except httpx.HTTPError as exc:
                    last_exc = exc
                    break

        logger.debug(
            "Falling back to built-in HTML5 Live Screen on node %s (%s): %s",
            cfg.node_id,
            cfg.live_upstream_url,
            last_exc,
        )
        return _html_fallback_response()

    @app.api_route("/live", methods=_LIVE_HTTP_METHODS)
    async def live_root_no_slash(request: Request) -> Response:
        return await _proxy_or_render_live_http(request, subpath="")

    @app.api_route("/live/", methods=_LIVE_HTTP_METHODS)
    async def live_root_slash(request: Request) -> Response:
        return await _proxy_or_render_live_http(request, subpath="")

    @app.api_route("/live/{subpath:path}", methods=_LIVE_HTTP_METHODS)
    async def live_subpath_http(subpath: str, request: Request) -> Response:
        return await _proxy_or_render_live_http(request, subpath=subpath)

    @app.websocket("/live/{subpath:path}")
    async def live_subpath_ws(subpath: str, websocket: WebSocket) -> None:
        if subpath.strip("/") == "ws":
            await live_ws(websocket)
            return

        provided_token = websocket.headers.get("x-agent-token")
        if provided_token and not hmac.compare_digest(provided_token, cfg.agent_token):
            await websocket.close(code=4401, reason="Invalid X-Agent-Token")
            return

        await websocket.accept()

        if watchdog.state in {
            AccountHealthState.CHALLENGE_DETECTED,
            AccountHealthState.PAUSED_AWAITING_HUMAN,
        }:
            await watchdog.abegin_human_takeover("live_sub_ws_connected")

        if not adapter.live_active:
            try:
                await adapter.wake_live_view()
            except Exception as exc:
                logger.debug("wake_live_view on sub-WS (%s): %s", subpath, exc)

        if cfg.mock_upstream:
            try:
                while True:
                    msg = await websocket.receive()
                    if msg.get("type") == "websocket.disconnect":
                        break
                    if msg.get("text") is not None:
                        raw_text = msg["text"]
                        try:
                            parsed: Any = json.loads(raw_text)
                        except Exception:
                            parsed = raw_text
                        await websocket.send_json(
                            {
                                "ok": True,
                                "mock": True,
                                "subpath": subpath,
                                "node_id": cfg.node_id,
                                "account_id": cfg.account_id,
                                "engine": cfg.live_engine.value,
                                "frame_kind": "text",
                                "echo": parsed,
                                "timestamp_ms": now_ms(),
                            }
                        )
                    elif msg.get("bytes") is not None:
                        raw_bytes = msg["bytes"]
                        await websocket.send_json(
                            {
                                "ok": True,
                                "mock": True,
                                "subpath": subpath,
                                "node_id": cfg.node_id,
                                "account_id": cfg.account_id,
                                "engine": cfg.live_engine.value,
                                "frame_kind": "binary",
                                "byte_length": len(raw_bytes),
                                "timestamp_ms": now_ms(),
                            }
                        )
            except WebSocketDisconnect:
                pass
            except Exception as exc:
                logger.debug("Mock live sub-WS (%s) ended on node %s: %s", subpath, cfg.node_id, exc)
            return

        fwd_query = {k: v for k, v in websocket.query_params.items() if k != "token"}
        ws_candidates = _build_live_ws_candidates(cfg.live_upstream_url, subpath, fwd_query)
        ssl_ctx = _make_unverified_ssl_context()

        upstream_conn = None
        last_err: Optional[Exception] = None
        for target_ws_url in ws_candidates:
            connect_kwargs: dict[str, Any] = {"open_timeout": 10}
            if target_ws_url.startswith("wss://"):
                connect_kwargs["ssl"] = ssl_ctx
            try:
                upstream_conn = await websockets.connect(target_ws_url, **connect_kwargs)
                break
            except Exception as exc:
                last_err = exc
                continue

        if upstream_conn is None:
            logger.warning(
                "Live sub-WS upstream '%s' unreachable on node %s: %s",
                subpath,
                cfg.node_id,
                last_err,
            )
            try:
                await websocket.close(code=1011, reason="Live upstream sub-socket unavailable")
            except Exception:
                pass
            return

        try:
            async with upstream_conn as upstream:
                async def _client_to_upstream() -> None:
                    while True:
                        msg = await websocket.receive()
                        if msg.get("type") == "websocket.disconnect":
                            break
                        if msg.get("text") is not None:
                            await upstream.send(msg["text"])
                        elif msg.get("bytes") is not None:
                            await upstream.send(msg["bytes"])

                async def _upstream_to_client() -> None:
                    while True:
                        data = await upstream.recv()
                        if isinstance(data, bytes):
                            await websocket.send_bytes(data)
                        else:
                            await websocket.send_text(str(data))

                t1 = asyncio.create_task(_client_to_upstream())
                t2 = asyncio.create_task(_upstream_to_client())
                done, pending = await asyncio.wait({t1, t2}, return_when=asyncio.FIRST_COMPLETED)
                for task in pending:
                    task.cancel()
                await asyncio.gather(*pending, return_exceptions=True)
                for task in done:
                    _ = task.exception()
        except Exception as exc:
            logger.debug("Live sub-WS proxy (%s) closed on node %s: %s", subpath, cfg.node_id, exc)
            try:
                await websocket.close(code=1011, reason="Live upstream sub-socket closed")
            except Exception:
                pass
        else:
            try:
                await websocket.close(code=1000)
            except Exception:
                pass

    # ------------------------------------------------------------------
    # E2E Mock Challenge Trigger (Strictly disabled unless mock_upstream=True)
    # ------------------------------------------------------------------
    @app.post("/internal/simulate-challenge")
    async def simulate_challenge(
        request: Request,
        body: Optional[SimulateChallengeRequest] = None,
    ) -> dict[str, Any]:
        if not cfg.mock_upstream:
            raise HTTPException(
                status_code=status.HTTP_404_NOT_FOUND,
                detail="/internal/simulate-challenge is disabled unless NODE_MOCK_UPSTREAM=true",
            )
        _check_optional_agent_token(request.headers.get("x-agent-token"))
        req = body or SimulateChallengeRequest()
        adapter.simulate_challenge(
            reason=req.reason,
            status_code=req.status_code,
            redirect_url=req.redirect_url,
        )
        transitions = await watchdog.atrigger_challenge(
            req.reason,
            status_code=req.status_code,
            redirect_url=req.redirect_url,
        )
        return {
            "ok": True,
            "node_id": cfg.node_id,
            "account_id": cfg.account_id,
            "health_state": watchdog.state.value,
            "status_code": req.status_code,
            "reason": req.reason,
            "transitions": [tr.to_dict() for tr in transitions],
        }

    return app


app = create_node_agent_app()


def main() -> None:
    import uvicorn

    cfg = NodeAgentConfig.from_env()
    uvicorn.run(
        "backend.node_agent.app:app",
        host=cfg.listen_host,
        port=cfg.listen_port,
        log_level="info",
    )


if __name__ == "__main__":
    main()
