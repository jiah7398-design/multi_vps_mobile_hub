"""Wire-protocol imports from backend.shared.protocol with standalone fallback."""

from __future__ import annotations

import time
import uuid
from enum import Enum
from typing import Any, Literal, Optional

try:
    from backend.shared.protocol import (
        AccountHealthState,
        AccountNodeSummary,
        ERROR_INVALID_SCOPE,
        FileEntry,
        LiveEngineType,
        MuxFrame,
        MuxFrameType,
        PlatformType,
        TierType,
        make_frame,
        now_ms,
    )
except ImportError:
    from pydantic import BaseModel, ConfigDict, Field, field_validator

    def now_ms() -> int:
        return int(time.time() * 1000)

    class PlatformType(str, Enum):
        MUSE = "muse"
        GEMINI = "gemini"
        WEB_APP = "web_app"
        ANDROID_APP = "android_app"

    class TierType(str, Enum):
        TIER1_RPC = "tier1_rpc"
        TIER2_WEB = "tier2_web"
        TIER3_ANDROID = "tier3_android"

    class AccountHealthState(str, Enum):
        ACTIVE = "ACTIVE"
        CHECKING = "CHECKING"
        CHALLENGE_DETECTED = "CHALLENGE_DETECTED"
        PAUSED_AWAITING_HUMAN = "PAUSED_AWAITING_HUMAN"
        HUMAN_TAKEOVER = "HUMAN_TAKEOVER"
        VERIFYING = "VERIFYING"
        OFFLINE = "OFFLINE"

    class LiveEngineType(str, Enum):
        SELKIES = "selkies"
        NEKO = "neko"
        FIREFOX_NOVNC = "firefox_novnc"
        REDROID_WS_SCRCPY = "redroid_ws_scrcpy"
        NONE = "none"

    class MuxFrameType(str, Enum):
        SUBSCRIBE = "subscribe"
        CHAT_SEND = "chat.send"
        CLIPBOARD_PUSH = "clipboard.push"
        CLIPBOARD_PULL = "clipboard.pull"
        CONTAINER_WAKE = "container.wake"
        CONTAINER_SLEEP = "container.sleep"
        STREAM_START = "stream.start"
        STREAM_PAUSE = "stream.pause"
        TAKEOVER_COMPLETE = "takeover.complete"

        SNAPSHOT = "snapshot"
        CHAT_DELTA = "chat.delta"
        CHAT_DONE = "chat.done"
        CHAT_PRESENTATION = "chat.presentation"
        CLIPBOARD_DATA = "clipboard.data"
        HEALTH_UPDATE = "health.update"
        FILE_EVENT = "file.event"
        STREAM_READY = "stream.ready"
        ERROR = "error"

    ERROR_INVALID_SCOPE = "INVALID_ACCOUNT_SCOPE"

    class AccountNodeSummary(BaseModel):
        model_config = ConfigDict(use_enum_values=False)

        account_id: str
        alias: str
        platform: PlatformType
        tier: TierType
        node_id: str
        region: str = ""
        egress_ip_masked: str = ""
        accent_hex: str = "#3B82F6"
        health_state: AccountHealthState = AccountHealthState.OFFLINE
        latency_ms: int = 0
        online: bool = False
        last_seq: int = 0
        cpu_percent: float = 0.0
        ram_used_mb: int = 0
        ram_total_mb: int = 0
        live_engine: LiveEngineType = LiveEngineType.NONE

    class MuxFrame(BaseModel):
        frame_id: str = Field(default_factory=lambda: uuid.uuid4().hex)
        type: str
        account_id: str
        node_id: Optional[str] = None
        seq: int = 0
        timestamp_ms: int = Field(default_factory=now_ms)
        payload: dict[str, Any] = Field(default_factory=dict)

        @field_validator("type", mode="before")
        @classmethod
        def _coerce_frame_type(cls, value: Any) -> str:
            if isinstance(value, Enum):
                return str(value.value)
            return str(value)

    class FileEntry(BaseModel):
        name: str
        size_bytes: int = 0
        modified_ms: int = 0
        is_dir: bool = False
        area: Literal["inbox", "outbox", "workspace"] = "inbox"

    def make_frame(
        frame_type: MuxFrameType | str,
        account_id: str,
        payload: Optional[dict[str, Any]] = None,
        *,
        node_id: Optional[str] = None,
        seq: int = 0,
        frame_id: Optional[str] = None,
        timestamp_ms: Optional[int] = None,
    ) -> MuxFrame:
        return MuxFrame(
            frame_id=frame_id or uuid.uuid4().hex,
            type=frame_type.value if isinstance(frame_type, Enum) else str(frame_type),
            account_id=account_id,
            node_id=node_id,
            seq=seq,
            timestamp_ms=timestamp_ms if timestamp_ms is not None else now_ms(),
            payload=dict(payload) if payload is not None else {},
        )


__all__ = [
    "AccountHealthState",
    "AccountNodeSummary",
    "ERROR_INVALID_SCOPE",
    "FileEntry",
    "LiveEngineType",
    "MuxFrame",
    "MuxFrameType",
    "PlatformType",
    "TierType",
    "make_frame",
    "now_ms",
]
