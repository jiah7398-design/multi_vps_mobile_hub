"""Takeover alert notifier (Bark / ntfy) with in-memory audit recording."""

from __future__ import annotations

import logging
from typing import Any, Optional

import httpx

from backend.shared.protocol import (
    AccountHealthState,
    AccountNodeSummary,
    TakeoverTokenResponse,
    now_ms,
)

logger = logging.getLogger(__name__)


class TakeoverNotifier:
    """Dispatches human-takeover deep-link notifications via Bark / ntfy and logs to dispatched_alerts."""

    def __init__(
        self,
        *,
        bark_url: Optional[str] = None,
        ntfy_url: Optional[str] = None,
        ntfy_topic: Optional[str] = None,
        ntfy_token: Optional[str] = None,
        http_timeout: float = 5.0,
        dispatched_alerts: Optional[list[dict[str, Any]]] = None,
    ) -> None:
        self.bark_url = bark_url.rstrip("/") if bark_url else None
        self.ntfy_url = ntfy_url.rstrip("/") if ntfy_url else None
        self.ntfy_topic = ntfy_topic.strip("/") if ntfy_topic else None
        self.ntfy_token = ntfy_token
        self.http_timeout = http_timeout
        self.dispatched_alerts: list[dict[str, Any]] = (
            dispatched_alerts if dispatched_alerts is not None else []
        )

    async def notify_takeover(
        self,
        *,
        account: AccountNodeSummary,
        health_state: AccountHealthState | str,
        takeover: TakeoverTokenResponse,
        reason: str = "",
    ) -> dict[str, Any]:
        state_str = (
            health_state.value if isinstance(health_state, AccountHealthState) else str(health_state)
        )
        title = f"[{account.alias}] 需要人工接管 ({state_str})"
        body = (
            f"节点 {account.node_id} ({account.platform.value}) 检测到登录/安全验证，已暂停自动任务。"
            + (f" 原因: {reason}" if reason else "")
        )

        alert: dict[str, Any] = {
            "account_id": account.account_id,
            "alias": account.alias,
            "node_id": account.node_id,
            "platform": account.platform.value,
            "health_state": state_str,
            "reason": reason,
            "title": title,
            "body": body,
            "token": takeover.token,
            "expires_in": takeover.expires_in,
            "deep_link": takeover.deep_link,
            "live_proxy_path": takeover.live_proxy_path,
            "timestamp_ms": now_ms(),
            "channels": [],
        }

        if self.bark_url or self.ntfy_url:
            async with httpx.AsyncClient(timeout=self.http_timeout) as client:
                if self.bark_url:
                    await self._send_bark(client, title=title, body=body, deep_link=takeover.deep_link, alert=alert)
                if self.ntfy_url:
                    await self._send_ntfy(client, title=title, body=body, deep_link=takeover.deep_link, alert=alert)

        self.dispatched_alerts.append(alert)
        return alert

    async def _send_bark(
        self,
        client: httpx.AsyncClient,
        *,
        title: str,
        body: str,
        deep_link: str,
        alert: dict[str, Any],
    ) -> None:
        assert self.bark_url is not None
        try:
            resp = await client.post(
                self.bark_url,
                json={
                    "title": title,
                    "body": body,
                    "url": deep_link,
                    "group": "multi-vps-hub",
                    "level": "timeSensitive",
                },
            )
            alert["channels"].append({"provider": "bark", "status_code": resp.status_code})
        except Exception as exc:
            logger.warning("Bark takeover notification failed: %s", exc)
            alert["channels"].append({"provider": "bark", "error": str(exc)})

    async def _send_ntfy(
        self,
        client: httpx.AsyncClient,
        *,
        title: str,
        body: str,
        deep_link: str,
        alert: dict[str, Any],
    ) -> None:
        assert self.ntfy_url is not None
        target = f"{self.ntfy_url}/{self.ntfy_topic}" if self.ntfy_topic else self.ntfy_url
        headers = {
            "Title": title,
            "Priority": "urgent",
            "Click": deep_link,
            "Tags": "warning,shield",
        }
        if self.ntfy_token:
            headers["Authorization"] = f"Bearer {self.ntfy_token}"
        try:
            resp = await client.post(target, content=body.encode("utf-8"), headers=headers)
            alert["channels"].append({"provider": "ntfy", "status_code": resp.status_code})
        except Exception as exc:
            logger.warning("ntfy takeover notification failed: %s", exc)
            alert["channels"].append({"provider": "ntfy", "error": str(exc)})
