"""Multiplexed WebSocket hub bridging Mobile clients and East-West Node Agents.

Enforces strict 1:1 Sticky Pinning (zero failover to other nodes), scoped
clipboard isolation, monotonic per-account delta cursor replay (<100ms),
offline-staged tus upload auto-flush on agent reconnect, and automatic 300s
takeover token minting + alert dispatch on challenge detection.
"""

from __future__ import annotations

import asyncio
import base64
import hmac
import json
import logging
import os
import uuid
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Optional
from urllib.parse import urljoin

import httpx
from fastapi import WebSocket, WebSocketDisconnect

from backend.control_plane.config import ControlPlaneConfig
from backend.control_plane.notifier import TakeoverNotifier
from backend.control_plane.store import (
    ControlPlaneStore,
    StagedTusUpload,
    StickyPinningConflictError,
)
from backend.shared.auth import (
    AuthError,
    extract_bearer_token,
    verify_jwt,
    verify_mtls_header,
)
from backend.shared.protocol import (
    AccountHealthState,
    ERROR_INVALID_SCOPE,
    ERROR_NODE_OFFLINE_STICKY_PINNED,
    MuxFrame,
    MuxFrameType,
    PERSISTED_CHAT_FRAMES,
    TAKEOVER_TRIGGER_STATES,
    TakeoverTokenResponse,
    make_frame,
    now_ms,
)

logger = logging.getLogger(__name__)


def build_tus_metadata(filename: str, existing_metadata: str = "") -> str:
    """Ensure Upload-Metadata carries a base64-encoded filename entry."""
    if existing_metadata and "filename " in existing_metadata:
        return existing_metadata
    encoded = base64.b64encode(filename.encode("utf-8")).decode("ascii")
    if existing_metadata:
        return f"{existing_metadata},filename {encoded}"
    return f"filename {encoded}"


@dataclass
class AgentConnection:
    node_id: str
    account_id: str
    websocket: WebSocket
    agent_http_url: str
    connected_at_ms: int = field(default_factory=now_ms)
    send_lock: asyncio.Lock = field(default_factory=asyncio.Lock)

    async def send_frame(self, frame: MuxFrame) -> None:
        payload = frame.model_dump(mode="json")
        async with self.send_lock:
            await self.websocket.send_json(payload)


@dataclass
class MobileClient:
    client_id: str
    subject: str
    websocket: WebSocket
    subscribed_accounts: set[str] = field(default_factory=set)
    send_lock: asyncio.Lock = field(default_factory=asyncio.Lock)

    async def send_frame(self, frame: MuxFrame) -> None:
        payload = frame.model_dump(mode="json")
        async with self.send_lock:
            await self.websocket.send_json(payload)


class ControlPlaneHub:
    """Central multiplexed WS router for /v1/mobile/mux and /v1/agent/stream."""

    def __init__(
        self,
        *,
        config: ControlPlaneConfig,
        store: ControlPlaneStore,
        notifier: TakeoverNotifier,
    ) -> None:
        self.config = config
        self.store = store
        self.notifier = notifier
        self._agents_by_node: dict[str, AgentConnection] = {}
        self._mobile_clients: dict[str, MobileClient] = {}
        self._flush_locks: dict[str, asyncio.Lock] = {}
        self._background_tasks: set[asyncio.Task[Any]] = set()

    def get_agent(self, node_id: str) -> Optional[AgentConnection]:
        return self._agents_by_node.get(node_id)

    def is_node_online(self, node_id: str) -> bool:
        return node_id in self._agents_by_node

    def issue_takeover_token(self, account_id: str) -> TakeoverTokenResponse:
        account = self.store.get_account(account_id)
        if account is None:
            raise KeyError(f"Unknown account_id: {account_id}")
        ttl = self.config.takeover_token_ttl_seconds
        record = self.store.issue_takeover_token(
            account_id=account.account_id,
            node_id=account.node_id,
            ttl_seconds=ttl,
        )
        return TakeoverTokenResponse(
            token=record.token,
            expires_in=ttl,
            deep_link=f"hubapp://takeover?account={account.account_id}&token={record.token}",
            live_proxy_path=f"/v1/proxy/{account.node_id}/live/",
        )

    def _spawn_task(self, coro: Any) -> asyncio.Task[Any]:
        task = asyncio.create_task(coro)
        self._background_tasks.add(task)
        task.add_done_callback(self._background_tasks.discard)
        return task

    async def shutdown(self) -> None:
        tasks = list(self._background_tasks)
        for task in tasks:
            task.cancel()
        if tasks:
            await asyncio.gather(*tasks, return_exceptions=True)

        for conn in list(self._agents_by_node.values()):
            try:
                await conn.websocket.close(code=1001, reason="Control Plane shutting down")
            except Exception:
                pass
        self._agents_by_node.clear()

        for client in list(self._mobile_clients.values()):
            try:
                await client.websocket.close(code=1001, reason="Control Plane shutting down")
            except Exception:
                pass
        self._mobile_clients.clear()

    async def broadcast_to_account(self, account_id: str, frame: MuxFrame) -> None:
        dead_ids: list[str] = []
        for client_id, client in list(self._mobile_clients.items()):
            if account_id not in client.subscribed_accounts:
                continue
            try:
                await client.send_frame(frame)
            except Exception:
                dead_ids.append(client_id)
        for client_id in dead_ids:
            self._mobile_clients.pop(client_id, None)

    # ------------------------------------------------------------------
    # East-West Agent Stream: WS /v1/agent/stream
    # ------------------------------------------------------------------
    async def handle_agent_ws(self, websocket: WebSocket) -> None:
        qp = websocket.query_params
        provided_token = (
            websocket.headers.get("x-agent-token")
            or qp.get("agent_token")
            or ""
        )
        if not provided_token or not hmac.compare_digest(provided_token, self.config.agent_token):
            await websocket.close(code=4401, reason="Invalid agent token")
            return

        node_id = (qp.get("node_id") or "").strip()
        account_id = (qp.get("account_id") or "").strip()
        agent_http_url = (qp.get("agent_http_url") or "").strip().rstrip("/")
        if not node_id or not account_id or node_id == "*" or account_id == "*":
            await websocket.close(code=4400, reason="node_id and account_id are required")
            return

        try:
            account = self.store.ensure_agent_binding(
                account_id=account_id,
                node_id=node_id,
                alias=qp.get("alias") or None,
                platform=qp.get("platform") or None,
                tier=qp.get("tier") or None,
                region=qp.get("region") or "",
                egress_ip_masked=qp.get("egress_ip_masked") or "",
                accent_hex=qp.get("accent_hex") or "#3B82F6",
                live_engine=qp.get("live_engine") or None,
            )
        except StickyPinningConflictError as exc:
            await websocket.close(code=4409, reason=str(exc))
            return
        except ValueError as exc:
            await websocket.close(code=4400, reason=str(exc))
            return

        await websocket.accept()

        conn = AgentConnection(
            node_id=node_id,
            account_id=account_id,
            websocket=websocket,
            agent_http_url=agent_http_url,
        )
        previous = self._agents_by_node.get(node_id)
        self._agents_by_node[node_id] = conn
        if previous is not None and previous is not conn:
            try:
                await previous.websocket.close(code=4000, reason="Superseded by newer agent connection")
            except Exception:
                pass

        initial_state = (
            AccountHealthState.ACTIVE
            if account.health_state == AccountHealthState.OFFLINE
            else account.health_state
        )
        updated = self.store.update_account_runtime(
            account_id,
            online=True,
            health_state=initial_state,
        )
        if updated is not None:
            online_frame = make_frame(
                MuxFrameType.HEALTH_UPDATE,
                account_id=account_id,
                node_id=node_id,
                seq=updated.last_seq,
                payload={
                    "health_state": updated.health_state.value,
                    "state": updated.health_state.value,
                    "online": True,
                },
            )
            await self.broadcast_to_account(account_id, online_frame)

        # Flush any offline-staged tus files waiting for this node_id
        if agent_http_url:
            self._spawn_task(self.flush_staged_uploads(node_id, conn))

        try:
            while True:
                raw_text = await websocket.receive_text()
                try:
                    raw_obj = json.loads(raw_text)
                    frame = MuxFrame.model_validate(raw_obj)
                except Exception as exc:
                    logger.warning("Malformed frame from agent %s: %s", node_id, exc)
                    continue

                await self._handle_agent_frame(conn, frame)
        except WebSocketDisconnect:
            pass
        except Exception as exc:
            logger.warning("Agent stream %s terminated with error: %s", node_id, exc)
        finally:
            if self._agents_by_node.get(node_id) is conn:
                self._agents_by_node.pop(node_id, None)
                offline_acc = self.store.update_account_runtime(
                    account_id,
                    online=False,
                    health_state=AccountHealthState.OFFLINE,
                )
                if offline_acc is not None:
                    offline_frame = make_frame(
                        MuxFrameType.HEALTH_UPDATE,
                        account_id=account_id,
                        node_id=node_id,
                        seq=offline_acc.last_seq,
                        payload={
                            "health_state": AccountHealthState.OFFLINE.value,
                            "state": AccountHealthState.OFFLINE.value,
                            "online": False,
                        },
                    )
                    await self.broadcast_to_account(account_id, offline_frame)

    async def _handle_agent_frame(self, conn: AgentConnection, frame: MuxFrame) -> None:
        # Strict 1:1 pinning: agent can ONLY emit frames for its own bound account_id/node_id
        if frame.account_id and frame.account_id != conn.account_id:
            logger.warning(
                "Dropped spoofed frame from node %s claiming account %s (bound to %s)",
                conn.node_id,
                frame.account_id,
                conn.account_id,
            )
            return

        canonical = frame.model_copy(
            update={"account_id": conn.account_id, "node_id": conn.node_id}
        )

        if canonical.type == MuxFrameType.HEALTH_UPDATE.value:
            canonical = await self._process_health_update(conn, canonical)
        elif canonical.type in PERSISTED_CHAT_FRAMES:
            canonical = self.store.append_frame(conn.account_id, canonical)

        await self.broadcast_to_account(conn.account_id, canonical)

    async def _process_health_update(
        self, conn: AgentConnection, frame: MuxFrame
    ) -> MuxFrame:
        payload = dict(frame.payload)
        state_raw = payload.get("health_state") or payload.get("state")
        parsed_state: Optional[AccountHealthState] = None
        if state_raw:
            try:
                parsed_state = AccountHealthState(str(state_raw))
            except ValueError:
                logger.warning("Unknown health_state '%s' from node %s", state_raw, conn.node_id)

        update_kwargs: dict[str, Any] = {"online": payload.get("online", True)}
        if parsed_state is not None:
            update_kwargs["health_state"] = parsed_state
        for key in (
            "latency_ms",
            "cpu_percent",
            "ram_used_mb",
            "ram_total_mb",
            "live_engine",
            "region",
            "egress_ip_masked",
            "alias",
        ):
            if key in payload and payload[key] is not None:
                update_kwargs[key] = payload[key]

        updated = self.store.update_account_runtime(conn.account_id, **update_kwargs)

        if (
            updated is not None
            and parsed_state is not None
            and parsed_state.value in TAKEOVER_TRIGGER_STATES
        ):
            takeover = self.issue_takeover_token(conn.account_id)
            reason = str(payload.get("reason") or payload.get("message") or "")
            await self.notifier.notify_takeover(
                account=updated,
                health_state=parsed_state,
                takeover=takeover,
                reason=reason,
            )
            payload.setdefault("health_state", parsed_state.value)
            payload.setdefault("takeover_token", takeover.token)
            payload.setdefault("deep_link", takeover.deep_link)
            payload.setdefault("live_proxy_path", takeover.live_proxy_path)
            payload.setdefault("expires_in", takeover.expires_in)

        return frame.model_copy(
            update={
                "seq": updated.last_seq if updated is not None else frame.seq,
                "payload": payload,
            }
        )

    # ------------------------------------------------------------------
    # Offline-Staged tus Upload Auto-Flush on Agent Reconnect
    # ------------------------------------------------------------------
    async def flush_staged_uploads(
        self, node_id: str, conn: Optional[AgentConnection] = None
    ) -> list[str]:
        """Flush completed offline-staged tus files to the reconnected node agent."""
        active_conn = conn or self._agents_by_node.get(node_id)
        if active_conn is None or not active_conn.agent_http_url:
            return []

        lock = self._flush_locks.setdefault(node_id, asyncio.Lock())
        flushed_ids: list[str] = []
        async with lock:
            pending = self.store.list_pending_staged_uploads(node_id)
            if not pending:
                return []

            async with httpx.AsyncClient(timeout=self.config.proxy_timeout_seconds) as client:
                for record in pending:
                    ok = await self._flush_single_upload(client, active_conn, record)
                    if ok:
                        flushed_ids.append(record.upload_id)
        return flushed_ids

    async def _flush_single_upload(
        self,
        client: httpx.AsyncClient,
        conn: AgentConnection,
        record: StagedTusUpload,
    ) -> bool:
        local_file = Path(record.local_path)
        if not local_file.exists():
            logger.warning("Staged file missing on disk for upload %s", record.upload_id)
            self.store.mark_staged_upload_flushed(record.upload_id)
            return False

        data = local_file.read_bytes()
        upload_length = len(data)
        metadata = build_tus_metadata(record.filename, record.upload_metadata)
        create_url = f"{conn.agent_http_url}/files/tus"

        try:
            create_resp = await client.post(
                create_url,
                headers={
                    "Tus-Resumable": "1.0.0",
                    "Upload-Length": str(upload_length),
                    "Upload-Metadata": metadata,
                    "X-Agent-Token": self.config.agent_token,
                },
            )
            if create_resp.status_code not in (200, 201):
                logger.warning(
                    "Agent %s rejected staged tus create (%s): %s",
                    conn.node_id,
                    create_resp.status_code,
                    create_resp.text,
                )
                return False

            location = create_resp.headers.get("location")
            if not location:
                logger.warning("Agent %s returned tus create without Location header", conn.node_id)
                return False

            patch_url = urljoin(f"{conn.agent_http_url}/", location.lstrip("/"))
            if location.startswith("http://") or location.startswith("https://"):
                patch_url = location
            elif location.startswith("/"):
                patch_url = f"{conn.agent_http_url}{location}"

            offset = 0
            chunk_size = 1024 * 1024
            if upload_length > 0:
                while offset < upload_length:
                    chunk = data[offset : offset + chunk_size]
                    patch_resp = await client.patch(
                        patch_url,
                        content=chunk,
                        headers={
                            "Tus-Resumable": "1.0.0",
                            "Upload-Offset": str(offset),
                            "Content-Type": "application/offset+octet-stream",
                            "X-Agent-Token": self.config.agent_token,
                        },
                    )
                    if patch_resp.status_code not in (200, 204):
                        logger.warning(
                            "Agent %s rejected staged tus PATCH (%s): %s",
                            conn.node_id,
                            patch_resp.status_code,
                            patch_resp.text,
                        )
                        return False
                    offset += len(chunk)

            self.store.mark_staged_upload_flushed(record.upload_id)
            try:
                os.remove(local_file)
            except OSError:
                pass

            account_id = record.account_id or conn.account_id
            file_event = make_frame(
                MuxFrameType.FILE_EVENT,
                account_id=account_id,
                node_id=conn.node_id,
                payload={
                    "event": "staged_upload_flushed",
                    "upload_id": record.upload_id,
                    "filename": record.filename,
                    "size_bytes": upload_length,
                    "area": "inbox",
                },
            )
            persisted = self.store.append_frame(account_id, file_event)
            await self.broadcast_to_account(account_id, persisted)
            return True
        except Exception as exc:
            logger.warning(
                "Failed flushing staged upload %s to node %s: %s",
                record.upload_id,
                conn.node_id,
                exc,
            )
            return False

    # ------------------------------------------------------------------
    # Northbound Mobile Multiplexed Channel: WS /v1/mobile/mux
    # ------------------------------------------------------------------
    async def handle_mobile_ws(self, websocket: WebSocket) -> None:
        try:
            verify_mtls_header(
                websocket.headers.get("x-client-cert-dn"),
                required=self.config.require_mtls,
                allowed_dn_substrings=self.config.allowed_client_cert_dns,
            )
            token = (
                websocket.query_params.get("token")
                or extract_bearer_token(websocket.headers.get("authorization"))
                or ""
            )
            claims = verify_jwt(token, self.config.jwt_secret)
        except AuthError as exc:
            await websocket.close(code=4401, reason=str(exc))
            return

        await websocket.accept()
        client = MobileClient(
            client_id=uuid.uuid4().hex,
            subject=str(claims.get("sub", "mobile")),
            websocket=websocket,
        )
        self._mobile_clients[client.client_id] = client

        try:
            while True:
                raw_text = await websocket.receive_text()
                try:
                    raw_obj = json.loads(raw_text)
                    frame = MuxFrame.model_validate(raw_obj)
                except Exception as exc:
                    err = make_frame(
                        MuxFrameType.ERROR,
                        account_id="",
                        payload={"code": "INVALID_FRAME", "message": f"Invalid MuxFrame: {exc}"},
                    )
                    await client.send_frame(err)
                    continue

                await self._handle_mobile_frame(client, frame)
        except WebSocketDisconnect:
            pass
        except Exception as exc:
            logger.warning("Mobile client %s terminated with error: %s", client.client_id, exc)
        finally:
            self._mobile_clients.pop(client.client_id, None)

    async def _handle_mobile_frame(self, client: MobileClient, frame: MuxFrame) -> None:
        frame_type = frame.type
        account_id = (frame.account_id or "").strip()

        # Scoped clipboard guard: strictly reject empty or wildcard '*' account_id
        if frame_type in (
            MuxFrameType.CLIPBOARD_PUSH.value,
            MuxFrameType.CLIPBOARD_PULL.value,
        ):
            payload_acc = frame.payload.get("account_id")
            if (
                not account_id
                or account_id == "*"
                or (payload_acc is not None and (str(payload_acc).strip() in ("", "*") or str(payload_acc).strip() != account_id))
            ):
                err = make_frame(
                    MuxFrameType.ERROR,
                    account_id=frame.account_id,
                    node_id=frame.node_id,
                    payload={
                        "code": ERROR_INVALID_SCOPE,
                        "message": "Clipboard operations require a single explicit account_id; empty or '*' broadcast is forbidden.",
                    },
                )
                await client.send_frame(err)
                return

        if not account_id or account_id == "*":
            err = make_frame(
                MuxFrameType.ERROR,
                account_id=frame.account_id,
                node_id=frame.node_id,
                payload={
                    "code": ERROR_INVALID_SCOPE,
                    "message": "account_id must target a single explicit account.",
                },
            )
            await client.send_frame(err)
            return

        account = self.store.get_account(account_id)
        if account is None:
            err = make_frame(
                MuxFrameType.ERROR,
                account_id=account_id,
                node_id=frame.node_id,
                payload={
                    "code": "ACCOUNT_NOT_FOUND",
                    "message": f"Unknown account_id '{account_id}'.",
                },
            )
            await client.send_frame(err)
            return

        # 1. Subscribe -> immediate snapshot + delta cursor replay (<100ms)
        if frame_type == MuxFrameType.SUBSCRIBE.value:
            client.subscribed_accounts.add(account_id)
            since_seq = int(frame.payload.get("since_seq", 0) or 0)
            messages = self.store.get_frames_since(account_id, since_seq=since_seq)
            snapshot = make_frame(
                MuxFrameType.SNAPSHOT,
                account_id=account.account_id,
                node_id=account.node_id,
                seq=account.last_seq,
                payload={
                    "account": account.model_dump(mode="json"),
                    "messages": messages,
                },
            )
            await client.send_frame(snapshot)
            return

        # 2. Enforce 1:1 Sticky Pinning if caller explicitly supplied a mismatched node_id
        if frame.node_id and frame.node_id != account.node_id:
            err = make_frame(
                MuxFrameType.ERROR,
                account_id=account.account_id,
                node_id=account.node_id,
                seq=account.last_seq,
                payload={
                    "code": "NODE_MISMATCH_STICKY_PINNED",
                    "message": (
                        f"Account '{account.account_id}' is strictly pinned to node '{account.node_id}', "
                        f"cannot route to '{frame.node_id}'."
                    ),
                },
            )
            await client.send_frame(err)
            return

        # 3. Strict 1:1 Sticky Pinning: NEVER fail over when pinned node is offline
        agent_conn = self._agents_by_node.get(account.node_id)
        if agent_conn is None:
            err = make_frame(
                MuxFrameType.ERROR,
                account_id=account.account_id,
                node_id=account.node_id,
                seq=account.last_seq,
                payload={
                    "code": ERROR_NODE_OFFLINE_STICKY_PINNED,
                    "message": (
                        f"Pinned node '{account.node_id}' for account '{account.account_id}' is offline. "
                        "Failover to another node is permanently disabled."
                    ),
                },
            )
            await client.send_frame(err)
            return

        client.subscribed_accounts.add(account.account_id)
        outbound = frame.model_copy(
            update={"account_id": account.account_id, "node_id": account.node_id}
        )
        if outbound.type == MuxFrameType.CHAT_SEND.value:
            outbound = self.store.append_frame(account.account_id, outbound)

        try:
            await agent_conn.send_frame(outbound)
        except Exception as exc:
            logger.warning("Failed sending frame to pinned node %s: %s", account.node_id, exc)
            if self._agents_by_node.get(account.node_id) is agent_conn:
                self._agents_by_node.pop(account.node_id, None)
                self.store.update_account_runtime(
                    account.account_id,
                    online=False,
                    health_state=AccountHealthState.OFFLINE,
                )
            err = make_frame(
                MuxFrameType.ERROR,
                account_id=account.account_id,
                node_id=account.node_id,
                seq=account.last_seq,
                payload={
                    "code": ERROR_NODE_OFFLINE_STICKY_PINNED,
                    "message": (
                        f"Pinned node '{account.node_id}' disconnected while forwarding frame. "
                        "Failover is disabled."
                    ),
                },
            )
            await client.send_frame(err)
