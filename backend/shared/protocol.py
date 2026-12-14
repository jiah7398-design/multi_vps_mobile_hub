"""Frozen wire-protocol contract shared by Control Plane, Node Agents, and Mobile App."""

from __future__ import annotations

import time
import uuid
from enum import Enum
from typing import Any, Literal, Optional

from pydantic import BaseModel, ConfigDict, Field, field_validator


def now_ms() -> int:
    """Return current UTC epoch timestamp in milliseconds."""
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
    # Client -> Node
    SUBSCRIBE = "subscribe"
    CHAT_SEND = "chat.send"
    CLIPBOARD_PUSH = "clipboard.push"
    CLIPBOARD_PULL = "clipboard.pull"
    CONTAINER_WAKE = "container.wake"
    CONTAINER_SLEEP = "container.sleep"
    STREAM_START = "stream.start"
    STREAM_PAUSE = "stream.pause"
    TAKEOVER_COMPLETE = "takeover.complete"

    # Node -> Client
    SNAPSHOT = "snapshot"
    CHAT_DELTA = "chat.delta"
    CHAT_DONE = "chat.done"
    CHAT_PRESENTATION = "chat.presentation"
    CLIPBOARD_DATA = "clipboard.data"
    HEALTH_UPDATE = "health.update"
    FILE_EVENT = "file.event"
    STREAM_READY = "stream.ready"
    ERROR = "error"


CLIENT_TO_NODE_FRAMES: frozenset[str] = frozenset(
    {
        MuxFrameType.SUBSCRIBE.value,
        MuxFrameType.CHAT_SEND.value,
        MuxFrameType.CLIPBOARD_PUSH.value,
        MuxFrameType.CLIPBOARD_PULL.value,
        MuxFrameType.CONTAINER_WAKE.value,
        MuxFrameType.CONTAINER_SLEEP.value,
        MuxFrameType.STREAM_START.value,
        MuxFrameType.STREAM_PAUSE.value,
        MuxFrameType.TAKEOVER_COMPLETE.value,
    }
)

NODE_TO_CLIENT_FRAMES: frozenset[str] = frozenset(
    {
        MuxFrameType.SNAPSHOT.value,
        MuxFrameType.CHAT_DELTA.value,
        MuxFrameType.CHAT_DONE.value,
        MuxFrameType.CHAT_PRESENTATION.value,
        MuxFrameType.CLIPBOARD_DATA.value,
        MuxFrameType.HEALTH_UPDATE.value,
        MuxFrameType.FILE_EVENT.value,
        MuxFrameType.STREAM_READY.value,
        MuxFrameType.ERROR.value,
    }
)

PERSISTED_CHAT_FRAMES: frozenset[str] = frozenset(
    {
        MuxFrameType.CHAT_SEND.value,
        MuxFrameType.CHAT_DELTA.value,
        MuxFrameType.CHAT_DONE.value,
        MuxFrameType.CHAT_PRESENTATION.value,
        MuxFrameType.FILE_EVENT.value,
    }
)

TAKEOVER_TRIGGER_STATES: frozenset[str] = frozenset(
    {
        AccountHealthState.CHALLENGE_DETECTED.value,
        AccountHealthState.PAUSED_AWAITING_HUMAN.value,
    }
)

ERROR_NODE_OFFLINE_STICKY_PINNED = "NODE_OFFLINE_STICKY_PINNED"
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


class AccountCreateRequest(BaseModel):
    """Payload accepted by POST /v1/accounts to create a strict 1:1 account<->node binding."""

    model_config = ConfigDict(extra="ignore")

    account_id: str = Field(min_length=1)
    alias: str = Field(min_length=1)
    platform: PlatformType
    tier: TierType
    node_id: str = Field(min_length=1)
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

    @field_validator("account_id", "node_id")
    @classmethod
    def _reject_wildcard_or_blank(cls, value: str) -> str:
        cleaned = value.strip()
        if not cleaned or cleaned == "*":
            raise ValueError("Identifier must be non-empty and cannot be '*'")
        return cleaned


class AccountListResponse(BaseModel):
    accounts: list[AccountNodeSummary]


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


class TakeoverTokenResponse(BaseModel):
    token: str
    expires_in: int = 300
    deep_link: str
    live_proxy_path: str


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
    """Create a canonical MuxFrame with sensible defaults."""
    return MuxFrame(
        frame_id=frame_id or uuid.uuid4().hex,
        type=frame_type.value if isinstance(frame_type, Enum) else str(frame_type),
        account_id=account_id,
        node_id=node_id,
        seq=seq,
        timestamp_ms=timestamp_ms if timestamp_ms is not None else now_ms(),
        payload=dict(payload) if payload is not None else {},
    )
