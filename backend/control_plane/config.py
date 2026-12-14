"""Configuration for the Multi-VPS Control Plane server."""

from __future__ import annotations

import os
from dataclasses import dataclass
from pathlib import Path
from typing import Optional


def _parse_bool(value: Optional[str], default: bool = False) -> bool:
    if value is None:
        return default
    return value.strip().lower() in {"1", "true", "yes", "on"}


@dataclass
class ControlPlaneConfig:
    db_path: str = "./data/control_plane.db"
    staging_dir: str = "./data/tus_staging"
    jwt_secret: str = "dev-control-plane-jwt-secret-change-me"
    agent_token: str = "dev-agent-shared-token-change-me"
    require_mtls: bool = False
    allowed_client_cert_dns: tuple[str, ...] = ()
    takeover_token_ttl_seconds: int = 300
    bark_url: Optional[str] = None
    ntfy_url: Optional[str] = None
    ntfy_topic: Optional[str] = None
    ntfy_token: Optional[str] = None
    host: str = "0.0.0.0"
    port: int = 8080
    proxy_timeout_seconds: float = 30.0

    @classmethod
    def from_env(cls) -> "ControlPlaneConfig":
        raw_dns = os.getenv("CP_ALLOWED_CLIENT_CERT_DNS", "")
        allowed_dns = tuple(item.strip() for item in raw_dns.split(",") if item.strip())
        return cls(
            db_path=os.getenv("CP_DB_PATH") or os.getenv("CONTROL_PLANE_DB_PATH") or "./data/control_plane.db",
            staging_dir=os.getenv("CP_STAGING_DIR") or "./data/tus_staging",
            jwt_secret=os.getenv("CP_JWT_SECRET") or os.getenv("JWT_SECRET") or "dev-control-plane-jwt-secret-change-me",
            agent_token=os.getenv("CP_AGENT_TOKEN") or os.getenv("AGENT_TOKEN") or "dev-agent-shared-token-change-me",
            require_mtls=_parse_bool(os.getenv("CP_REQUIRE_MTLS"), default=False),
            allowed_client_cert_dns=allowed_dns,
            takeover_token_ttl_seconds=int(os.getenv("CP_TAKEOVER_TTL_SECONDS", "300")),
            bark_url=os.getenv("CP_BARK_URL") or os.getenv("BARK_URL") or None,
            ntfy_url=os.getenv("CP_NTFY_URL") or os.getenv("NTFY_URL") or None,
            ntfy_topic=os.getenv("CP_NTFY_TOPIC") or os.getenv("NTFY_TOPIC") or None,
            ntfy_token=os.getenv("CP_NTFY_TOKEN") or os.getenv("NTFY_TOKEN") or None,
            host=os.getenv("CP_HOST", "0.0.0.0"),
            port=int(os.getenv("CP_PORT", "8080")),
            proxy_timeout_seconds=float(os.getenv("CP_PROXY_TIMEOUT_SECONDS", "30.0")),
        )

    def ensure_directories(self) -> None:
        if self.db_path and self.db_path != ":memory:":
            Path(self.db_path).expanduser().resolve().parent.mkdir(parents=True, exist_ok=True)
        Path(self.staging_dir).expanduser().resolve().mkdir(parents=True, exist_ok=True)
