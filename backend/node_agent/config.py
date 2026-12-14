"""Configuration model for a Per-VPS Node-Agent instance."""

from __future__ import annotations

import os
from pathlib import Path
from typing import Optional

from pydantic import BaseModel, ConfigDict, Field, field_validator, model_validator

from ._protocol import LiveEngineType, PlatformType, TierType

DEFAULT_LIVE_UPSTREAM_URLS: dict[LiveEngineType, str] = {
    LiveEngineType.SELKIES: "http://127.0.0.1:3001",
    LiveEngineType.NEKO: "http://127.0.0.1:8080",
    LiveEngineType.FIREFOX_NOVNC: "http://127.0.0.1:5800",
    LiveEngineType.REDROID_WS_SCRCPY: "http://127.0.0.1:8000",
    LiveEngineType.NONE: "http://127.0.0.1:3001",
}


def resolve_default_live_upstream_url(live_engine: LiveEngineType) -> str:
    """Return default loopback container HTTP URL for the configured `live_engine`."""
    return DEFAULT_LIVE_UPSTREAM_URLS.get(live_engine, "http://127.0.0.1:3001")


def _parse_bool_env(name: str, default: bool = False) -> bool:
    raw = os.environ.get(name)
    if raw is None:
        return default
    return raw.strip().lower() in {"1", "true", "yes", "on"}


def _default_mock_upstream() -> bool:
    return _parse_bool_env("NODE_MOCK_UPSTREAM", default=False)


def _default_profile_dir() -> Path:
    account_id = os.environ.get("ACCOUNT_ID", "acct-local-1")
    raw = os.environ.get("PROFILE_DIR")
    if raw:
        return Path(raw)
    if os.name == "posix":
        return Path(f"/data/profiles/{account_id}")
    return Path.cwd() / "data" / "profiles" / account_id


def _default_workspace_dir() -> Path:
    account_id = os.environ.get("ACCOUNT_ID", "acct-local-1")
    raw = os.environ.get("WORKSPACE_DIR")
    if raw:
        return Path(raw)
    if os.name == "posix":
        return Path(f"/data/workspaces/{account_id}")
    return Path.cwd() / "data" / "workspaces" / account_id


class NodeAgentConfig(BaseModel):
    """Runtime configuration for a 1:1 Account<->VPS Node-Agent."""

    model_config = ConfigDict(arbitrary_types_allowed=True)

    node_id: str = "node-local-1"
    account_id: str = "acct-local-1"
    alias: str = "Local Node Account"
    platform: PlatformType = PlatformType.MUSE
    tier: TierType = TierType.TIER1_RPC
    region: str = "us-east"
    egress_ip_masked: str = "198.51.100.xxx"
    live_engine: LiveEngineType = LiveEngineType.SELKIES
    profile_dir: Path = Field(default_factory=_default_profile_dir)
    workspace_dir: Path = Field(default_factory=_default_workspace_dir)
    control_plane_ws_url: Optional[str] = None
    agent_token: str = "dev-agent-token"
    advertise_http_url: str = "http://127.0.0.1:8090"
    listen_host: str = "127.0.0.1"
    listen_port: int = 8090
    healthchecks_ping_url: Optional[str] = None
    timezone_name: str = "Asia/Shanghai"
    mock_upstream: bool = Field(default_factory=_default_mock_upstream)
    live_idle_pause_sec: int = 30
    live_upstream_url: str = ""

    # Optional adapter / runtime integration parameters
    accent_hex: str = "#3B82F6"
    muse_cli_bin: str = "muse"
    muse_mcp_url: Optional[str] = None
    cdp_endpoint: str = "http://127.0.0.1:9222"
    gemini_fastapi_url: Optional[str] = None
    docker_bin: str = "docker"
    container_name: Optional[str] = None
    adb_target: str = "127.0.0.1:5555"
    ws_scrcpy_url: str = "ws://127.0.0.1:8000"
    ws_reconnect_initial_sec: float = 0.5
    ws_reconnect_max_sec: float = 15.0
    enable_background_bridge: bool = True
    enable_watchdog_scheduler: bool = False

    @field_validator("node_id", "account_id")
    @classmethod
    def _validate_non_empty_id(cls, value: str) -> str:
        cleaned = value.strip()
        if not cleaned or cleaned == "*" or "*" in cleaned:
            raise ValueError("node_id and account_id must be non-empty and cannot contain '*'")
        return cleaned

    @field_validator("profile_dir", "workspace_dir", mode="before")
    @classmethod
    def _coerce_path(cls, value: str | Path) -> Path:
        return Path(value)

    @field_validator("platform", mode="before")
    @classmethod
    def _coerce_platform(cls, value: str | PlatformType) -> PlatformType:
        if isinstance(value, PlatformType):
            return value
        return PlatformType(str(value).strip().lower())

    @field_validator("tier", mode="before")
    @classmethod
    def _coerce_tier(cls, value: str | TierType) -> TierType:
        if isinstance(value, TierType):
            return value
        return TierType(str(value).strip().lower())

    @field_validator("live_engine", mode="before")
    @classmethod
    def _coerce_live_engine(cls, value: str | LiveEngineType) -> LiveEngineType:
        if isinstance(value, LiveEngineType):
            return value
        return LiveEngineType(str(value).strip().lower())

    @field_validator("live_idle_pause_sec")
    @classmethod
    def _validate_idle_sec(cls, value: int) -> int:
        if value < 1:
            raise ValueError("live_idle_pause_sec must be >= 1")
        return value

    @field_validator("live_upstream_url", mode="before")
    @classmethod
    def _coerce_live_upstream_url(cls, value: Optional[str]) -> str:
        if value is None:
            return ""
        return str(value).strip().rstrip("/")

    @model_validator(mode="after")
    def _resolve_live_upstream_url(self) -> "NodeAgentConfig":
        if not self.live_upstream_url:
            env_url = (os.environ.get("LIVE_UPSTREAM_URL") or "").strip().rstrip("/")
            if env_url:
                self.live_upstream_url = env_url
            else:
                self.live_upstream_url = resolve_default_live_upstream_url(self.live_engine)
        return self

    def ensure_directories(self) -> None:
        """Create profile and workspace inbox/outbox directories cleanly."""
        self.profile_dir.mkdir(parents=True, exist_ok=True)
        (self.workspace_dir / "inbox").mkdir(parents=True, exist_ok=True)
        (self.workspace_dir / "outbox").mkdir(parents=True, exist_ok=True)
        (self.workspace_dir / ".tus_uploads").mkdir(parents=True, exist_ok=True)

    @classmethod
    def from_env(cls) -> "NodeAgentConfig":
        """Build NodeAgentConfig from environment variables (Docker/VPS runtime)."""
        node_id = os.environ.get("NODE_ID", "node-local-1")
        account_id = os.environ.get("ACCOUNT_ID", "acct-local-1")
        alias = os.environ.get("ACCOUNT_ALIAS") or os.environ.get("ALIAS") or account_id
        platform_raw = os.environ.get("PLATFORM_TYPE") or os.environ.get("PLATFORM") or "muse"
        tier_raw = os.environ.get("TIER") or "tier1_rpc"
        live_engine_raw = os.environ.get("LIVE_ENGINE")
        if not live_engine_raw:
            if tier_raw == TierType.TIER3_ANDROID.value or platform_raw == PlatformType.ANDROID_APP.value:
                live_engine_raw = LiveEngineType.REDROID_WS_SCRCPY.value
            else:
                live_engine_raw = LiveEngineType.SELKIES.value

        listen_host = os.environ.get("LISTEN_HOST", "127.0.0.1")
        listen_port = int(os.environ.get("LISTEN_PORT", "8090"))
        advertise_http_url = os.environ.get(
            "ADVERTISE_HTTP_URL",
            f"http://{listen_host}:{listen_port}",
        )
        control_plane_ws_url = os.environ.get("CONTROL_PLANE_WS_URL") or None
        healthchecks_ping_url = os.environ.get("HEALTHCHECKS_PING_URL") or None

        return cls(
            node_id=node_id,
            account_id=account_id,
            alias=alias,
            platform=platform_raw,
            tier=tier_raw,
            region=os.environ.get("REGION", "us-east"),
            egress_ip_masked=os.environ.get("EGRESS_IP_MASKED", "198.51.100.xxx"),
            live_engine=live_engine_raw,
            profile_dir=Path(os.environ["PROFILE_DIR"]) if os.environ.get("PROFILE_DIR") else _default_profile_dir(),
            workspace_dir=(
                Path(os.environ["WORKSPACE_DIR"]) if os.environ.get("WORKSPACE_DIR") else _default_workspace_dir()
            ),
            control_plane_ws_url=control_plane_ws_url,
            agent_token=os.environ.get("AGENT_TOKEN", "dev-agent-token"),
            advertise_http_url=advertise_http_url,
            listen_host=listen_host,
            listen_port=listen_port,
            healthchecks_ping_url=healthchecks_ping_url,
            timezone_name=os.environ.get("TIMEZONE_NAME") or os.environ.get("TZ") or "Asia/Shanghai",
            mock_upstream=_parse_bool_env("NODE_MOCK_UPSTREAM", default=False),
            live_idle_pause_sec=int(os.environ.get("LIVE_IDLE_PAUSE_SEC", "30")),
            live_upstream_url=(os.environ.get("LIVE_UPSTREAM_URL") or "").strip(),
            accent_hex=os.environ.get("ACCENT_HEX", "#3B82F6"),
            muse_cli_bin=os.environ.get("MUSE_CLI_BIN", "muse"),
            muse_mcp_url=os.environ.get("MUSE_MCP_URL") or None,
            cdp_endpoint=os.environ.get("CDP_ENDPOINT", "http://127.0.0.1:9222"),
            gemini_fastapi_url=os.environ.get("GEMINI_FASTAPI_URL") or None,
            docker_bin=os.environ.get("DOCKER_BIN", "docker"),
            container_name=os.environ.get("CONTAINER_NAME") or None,
            adb_target=os.environ.get("ADB_TARGET", "127.0.0.1:5555"),
            ws_scrcpy_url=os.environ.get("WS_SCRCPY_URL", "ws://127.0.0.1:8000"),
            enable_background_bridge=_parse_bool_env("ENABLE_BACKGROUND_BRIDGE", default=True),
            enable_watchdog_scheduler=_parse_bool_env("ENABLE_WATCHDOG_SCHEDULER", default=False),
        )


def safe_chmod_0600(path: Path) -> None:
    """Restrict sensitive credential/cookie file permissions to 0600, handling Windows gracefully."""
    try:
        os.chmod(path, 0o600)
    except OSError:
        # Windows ACL filesystems or restricted mounts may not honor POSIX mode bits identically.
        pass
