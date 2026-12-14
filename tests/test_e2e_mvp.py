"""End-to-end verification tests for Phase 1 Multi-VPS Multi-Account Mobile Hub MVP.

Spins up 1 live Control Plane + 3 live Node-Agent instances (`NODE_MOCK_UPSTREAM=1`)
on ephemeral localhost ports representing:
  - vps-us-01 <-> muse-us-01    (Tier 1 Meta Muse + Tier 2 Selkies)
  - vps-jp-02 <-> gemini-jp-02  (Tier 1 Google Gemini)
  - vps-sg-03 <-> android-sg-03 (Tier 3 Native Android ReDroid + ws-scrcpy)
"""

from __future__ import annotations

import asyncio
import base64
import json
import os
import socket
import time
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Optional

import httpx
import pytest
import pytest_asyncio
import uvicorn
import websockets
from websockets.exceptions import ConnectionClosed, InvalidStatus

from backend.control_plane.app import create_control_plane_app
from backend.control_plane.config import ControlPlaneConfig
from backend.node_agent.adapters.muse_adapter import MuseAdapter
from backend.node_agent.app import create_node_agent_app
from backend.node_agent.config import NodeAgentConfig
from backend.node_agent.profile_lock import ProfileLock, ProfileLockBusyError
from backend.node_agent.watchdog import AccountWatchdog, JitteredCheckinScheduler
from backend.shared.auth import issue_jwt
from backend.shared.protocol import (
    AccountHealthState,
    ERROR_INVALID_SCOPE,
    ERROR_NODE_OFFLINE_STICKY_PINNED,
    LiveEngineType,
    MuxFrameType,
    PlatformType,
    TierType,
    make_frame,
)

JWT_SECRET = "e2e-test-jwt-secret-999"
AGENT_TOKEN = "e2e-test-agent-token-999"


def _find_free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind(("127.0.0.1", 0))
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        return int(sock.getsockname()[1])


@dataclass
class RunningServer:
    name: str
    host: str
    port: int
    app: Any
    server: uvicorn.Server
    task: asyncio.Task[None]

    @property
    def http_url(self) -> str:
        return f"http://{self.host}:{self.port}"

    @property
    def ws_url(self) -> str:
        return f"ws://{self.host}:{self.port}"

    async def stop(self) -> None:
        self.server.should_exit = True
        try:
            await asyncio.wait_for(self.task, timeout=8.0)
        except asyncio.TimeoutError:
            self.task.cancel()
            try:
                await self.task
            except asyncio.CancelledError:
                pass


async def _start_uvicorn(name: str, app: Any, *, port: Optional[int] = None) -> RunningServer:
    listen_port = port or _find_free_port()
    config = uvicorn.Config(
        app=app,
        host="127.0.0.1",
        port=listen_port,
        log_level="warning",
        lifespan="on",
    )
    server = uvicorn.Server(config)
    # Prevent Uvicorn from mutating OS signal handlers inside pytest.
    server.install_signal_handlers = lambda: None  # type: ignore[method-assign]
    task = asyncio.create_task(server.serve(), name=f"uvicorn-{name}-{listen_port}")

    running = RunningServer(
        name=name,
        host="127.0.0.1",
        port=listen_port,
        app=app,
        server=server,
        task=task,
    )

    deadline = time.monotonic() + 10.0
    async with httpx.AsyncClient(timeout=2.0) as client:
        while time.monotonic() < deadline:
            if task.done():
                exc = task.exception()
                raise RuntimeError(f"Server '{name}' exited prematurely: {exc}")
            try:
                resp = await client.get(f"{running.http_url}/healthz")
                if resp.status_code == 200:
                    return running
            except httpx.HTTPError:
                pass
            await asyncio.sleep(0.05)

    await running.stop()
    raise TimeoutError(f"Timed out waiting for '{name}' /healthz on port {listen_port}")


async def _wait_for_account_online(
    cp_url: str,
    jwt_token: str,
    account_id: str,
    *,
    expected_online: bool = True,
    timeout: float = 10.0,
) -> dict[str, Any]:
    deadline = time.monotonic() + timeout
    headers = {"Authorization": f"Bearer {jwt_token}"}
    async with httpx.AsyncClient(timeout=3.0) as client:
        while time.monotonic() < deadline:
            resp = await client.get(f"{cp_url}/v1/accounts", headers=headers)
            if resp.status_code == 200:
                for acc in resp.json().get("accounts", []):
                    if acc["account_id"] == account_id and bool(acc["online"]) is expected_online:
                        return acc
            await asyncio.sleep(0.05)
    raise TimeoutError(
        f"Timed out waiting for account '{account_id}' online={expected_online}"
    )


async def _recv_until(
    ws: Any,
    predicate: Any,
    *,
    timeout: float = 8.0,
) -> list[dict[str, Any]]:
    collected: list[dict[str, Any]] = []
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        remaining = max(0.05, deadline - time.monotonic())
        raw = await asyncio.wait_for(ws.recv(), timeout=remaining)
        frame = json.loads(raw)
        collected.append(frame)
        if predicate(frame, collected):
            return collected
    raise TimeoutError(f"Timed out waiting for WS frame; collected={collected}")


def _make_node_config(
    *,
    base_dir: Path,
    cp_ws_url: str,
    node_id: str,
    account_id: str,
    alias: str,
    platform: PlatformType,
    tier: TierType,
    live_engine: LiveEngineType,
    region: str,
    egress_ip_masked: str,
    port: int,
) -> NodeAgentConfig:
    return NodeAgentConfig(
        node_id=node_id,
        account_id=account_id,
        alias=alias,
        platform=platform,
        tier=tier,
        region=region,
        egress_ip_masked=egress_ip_masked,
        live_engine=live_engine,
        profile_dir=base_dir / "profiles" / account_id,
        workspace_dir=base_dir / "workspaces" / account_id,
        control_plane_ws_url=cp_ws_url,
        agent_token=AGENT_TOKEN,
        advertise_http_url=f"http://127.0.0.1:{port}",
        listen_host="127.0.0.1",
        listen_port=port,
        mock_upstream=True,
        ws_reconnect_initial_sec=0.1,
        ws_reconnect_max_sec=0.5,
        enable_background_bridge=True,
        enable_watchdog_scheduler=False,
    )


@dataclass
class E2ECluster:
    base_dir: Path
    jwt_token: str
    cp: RunningServer
    muse: RunningServer
    gemini: RunningServer
    android: RunningServer
    gemini_port: int

    async def stop_gemini(self) -> None:
        await self.gemini.stop()
        await _wait_for_account_online(
            self.cp.http_url,
            self.jwt_token,
            "gemini-jp-02",
            expected_online=False,
        )

    async def restart_gemini(self) -> RunningServer:
        cfg = _make_node_config(
            base_dir=self.base_dir,
            cp_ws_url=f"{self.cp.ws_url}/v1/agent/stream",
            node_id="vps-jp-02",
            account_id="gemini-jp-02",
            alias="Gemini-JP-02",
            platform=PlatformType.GEMINI,
            tier=TierType.TIER1_RPC,
            live_engine=LiveEngineType.SELKIES,
            region="JP",
            egress_ip_masked="203.0.113.22",
            port=self.gemini_port,
        )
        self.gemini = await _start_uvicorn(
            "vps-jp-02",
            create_node_agent_app(cfg),
            port=self.gemini_port,
        )
        await _wait_for_account_online(
            self.cp.http_url,
            self.jwt_token,
            "gemini-jp-02",
            expected_online=True,
        )
        return self.gemini


@pytest_asyncio.fixture
async def cluster(tmp_path: Path) -> E2ECluster:
    cp_cfg = ControlPlaneConfig(
        db_path=str(tmp_path / "control_plane.db"),
        staging_dir=str(tmp_path / "tus_staging"),
        jwt_secret=JWT_SECRET,
        agent_token=AGENT_TOKEN,
        require_mtls=False,
        takeover_token_ttl_seconds=300,
    )
    cp_server = await _start_uvicorn("control-plane", create_control_plane_app(cp_cfg))
    cp_agent_ws_url = f"{cp_server.ws_url}/v1/agent/stream"
    jwt_token = issue_jwt("mobile-e2e-user", JWT_SECRET)

    muse_port = _find_free_port()
    gemini_port = _find_free_port()
    android_port = _find_free_port()

    muse_cfg = _make_node_config(
        base_dir=tmp_path,
        cp_ws_url=cp_agent_ws_url,
        node_id="vps-us-01",
        account_id="muse-us-01",
        alias="Muse-US-01",
        platform=PlatformType.MUSE,
        tier=TierType.TIER1_RPC,
        live_engine=LiveEngineType.SELKIES,
        region="US",
        egress_ip_masked="203.0.113.11",
        port=muse_port,
    )
    gemini_cfg = _make_node_config(
        base_dir=tmp_path,
        cp_ws_url=cp_agent_ws_url,
        node_id="vps-jp-02",
        account_id="gemini-jp-02",
        alias="Gemini-JP-02",
        platform=PlatformType.GEMINI,
        tier=TierType.TIER1_RPC,
        live_engine=LiveEngineType.SELKIES,
        region="JP",
        egress_ip_masked="203.0.113.22",
        port=gemini_port,
    )
    android_cfg = _make_node_config(
        base_dir=tmp_path,
        cp_ws_url=cp_agent_ws_url,
        node_id="vps-sg-03",
        account_id="android-sg-03",
        alias="Android-SG-03",
        platform=PlatformType.ANDROID_APP,
        tier=TierType.TIER3_ANDROID,
        live_engine=LiveEngineType.REDROID_WS_SCRCPY,
        region="SG",
        egress_ip_masked="203.0.113.33",
        port=android_port,
    )

    muse_srv = await _start_uvicorn("vps-us-01", create_node_agent_app(muse_cfg), port=muse_port)
    gemini_srv = await _start_uvicorn("vps-jp-02", create_node_agent_app(gemini_cfg), port=gemini_port)
    android_srv = await _start_uvicorn("vps-sg-03", create_node_agent_app(android_cfg), port=android_port)

    env = E2ECluster(
        base_dir=tmp_path,
        jwt_token=jwt_token,
        cp=cp_server,
        muse=muse_srv,
        gemini=gemini_srv,
        android=android_srv,
        gemini_port=gemini_port,
    )

    try:
        for acc_id in ("muse-us-01", "gemini-jp-02", "android-sg-03"):
            await _wait_for_account_online(cp_server.http_url, jwt_token, acc_id, expected_online=True)
        yield env
    finally:
        # Stop agents first, then Control Plane (closing SQLite cleanly for Windows tmp_path teardown).
        for srv in (env.muse, env.gemini, env.android):
            await srv.stop()
        await env.cp.stop()
        env.cp.app.state.store.close()


# ---------------------------------------------------------------------------
# 1. Strict 1:1 Sticky Pinning & Zero Failover
# ---------------------------------------------------------------------------
@pytest.mark.asyncio
async def test_sticky_pinning_conflict_and_zero_failover(cluster: E2ECluster) -> None:
    headers = {"Authorization": f"Bearer {cluster.jwt_token}"}

    async with httpx.AsyncClient(timeout=5.0) as client:
        # Unauthenticated request rejected with 401
        unauth = await client.get(f"{cluster.cp.http_url}/v1/accounts")
        assert unauth.status_code == 401

        # All 3 accounts online with exact 1:1 node bindings
        resp = await client.get(f"{cluster.cp.http_url}/v1/accounts", headers=headers)
        assert resp.status_code == 200
        accounts = {a["account_id"]: a for a in resp.json()["accounts"]}
        assert accounts["muse-us-01"]["node_id"] == "vps-us-01"
        assert accounts["gemini-jp-02"]["node_id"] == "vps-jp-02"
        assert accounts["android-sg-03"]["node_id"] == "vps-sg-03"

        # Duplicate account_id bound to another node_id -> HTTP 409 Conflict
        dup_acc = await client.post(
            f"{cluster.cp.http_url}/v1/accounts",
            headers=headers,
            json={
                "account_id": "muse-us-01",
                "alias": "Duplicate Muse",
                "platform": "muse",
                "tier": "tier1_rpc",
                "node_id": "vps-extra-99",
            },
        )
        assert dup_acc.status_code == 409

        # Duplicate node_id bound to another account_id -> HTTP 409 Conflict
        dup_node = await client.post(
            f"{cluster.cp.http_url}/v1/accounts",
            headers=headers,
            json={
                "account_id": "muse-extra-99",
                "alias": "Cross-bound Muse",
                "platform": "muse",
                "tier": "tier1_rpc",
                "node_id": "vps-us-01",
            },
        )
        assert dup_node.status_code == 409

    # Disconnect vps-jp-02 and verify chat.send to gemini-jp-02 returns NODE_OFFLINE_STICKY_PINNED
    # with ZERO failover to vps-us-01 or vps-sg-03.
    muse_sent_before = len(cluster.muse.app.state.bridge.sent_frames)
    android_sent_before = len(cluster.android.app.state.bridge.sent_frames)
    await cluster.stop_gemini()

    mux_url = f"{cluster.cp.ws_url}/v1/mobile/mux?token={cluster.jwt_token}"
    async with websockets.connect(mux_url) as ws:
        chat_frame = make_frame(
            MuxFrameType.CHAT_SEND,
            account_id="gemini-jp-02",
            payload={"text": "Should never fail over to US node"},
        )
        await ws.send(chat_frame.model_dump_json())
        frames = await _recv_until(ws, lambda f, _: f["type"] == "error")
        err = frames[-1]
        assert err["account_id"] == "gemini-jp-02"
        assert err["node_id"] == "vps-jp-02"
        assert err["payload"]["code"] == ERROR_NODE_OFFLINE_STICKY_PINNED

        # Explicit mismatched node_id on online account also rejected
        mismatch = make_frame(
            MuxFrameType.CHAT_SEND,
            account_id="muse-us-01",
            node_id="vps-sg-03",
            payload={"text": "Wrong node override attempt"},
        )
        await ws.send(mismatch.model_dump_json())
        m_frames = await _recv_until(ws, lambda f, _: f["type"] == "error")
        assert m_frames[-1]["payload"]["code"] == "NODE_MISMATCH_STICKY_PINNED"

    # Confirm zero frames leaked onto vps-us-01 or vps-sg-03
    assert len(cluster.muse.app.state.bridge.sent_frames) == muse_sent_before
    assert len(cluster.android.app.state.bridge.sent_frames) == android_sent_before

    # Restart vps-jp-02 cleanly
    await cluster.restart_gemini()


# ---------------------------------------------------------------------------
# 2. Multiplexed WSS Streaming (Muse + Gemini) & since_seq Delta Replay
# ---------------------------------------------------------------------------
@pytest.mark.asyncio
async def test_multiplexed_wss_streaming_and_since_seq_replay(cluster: E2ECluster) -> None:
    mux_url = f"{cluster.cp.ws_url}/v1/mobile/mux?token={cluster.jwt_token}"

    async with websockets.connect(mux_url) as ws:
        # Turn 1 on Meta Muse (vps-us-01): expect chat.delta -> chat.presentation -> chat.done
        turn1 = make_frame(
            MuxFrameType.CHAT_SEND,
            account_id="muse-us-01",
            payload={"text": "Generate Hatch VM briefing"},
        )
        await ws.send(turn1.model_dump_json())
        muse_t1 = await _recv_until(
            ws, lambda f, _: f["account_id"] == "muse-us-01" and f["type"] == "chat.done"
        )
        t1_types = [f["type"] for f in muse_t1 if f["account_id"] == "muse-us-01"]
        assert "chat.delta" in t1_types
        assert "chat.presentation" in t1_types
        assert t1_types[-1] == "chat.done"

        pres_frame = next(f for f in muse_t1 if f["type"] == "chat.presentation")
        assert pres_frame["payload"]["kind"] == "image"
        assert pres_frame["payload"]["filename"] == "muse_preview.png"

        t1_seqs = [f["seq"] for f in muse_t1 if f["account_id"] == "muse-us-01"]
        assert t1_seqs == sorted(t1_seqs) and len(set(t1_seqs)) == len(t1_seqs)
        checkpoint_seq = t1_seqs[-1]

        # Same multiplexed socket -> Google Gemini (vps-jp-02): expect chat.delta -> chat.done
        gem_req = make_frame(
            MuxFrameType.CHAT_SEND,
            account_id="gemini-jp-02",
            payload={"text": "Summarize Tokyo schedule"},
        )
        await ws.send(gem_req.model_dump_json())
        gem_frames = await _recv_until(
            ws, lambda f, _: f["account_id"] == "gemini-jp-02" and f["type"] == "chat.done"
        )
        gem_types = [f["type"] for f in gem_frames if f["account_id"] == "gemini-jp-02"]
        assert "chat.delta" in gem_types
        assert gem_types[-1] == "chat.done"
        assert all(f["node_id"] == "vps-jp-02" for f in gem_frames if f["account_id"] == "gemini-jp-02")

        # Turn 2 on Muse while client records what happened AFTER checkpoint_seq
        turn2 = make_frame(
            MuxFrameType.CHAT_SEND,
            account_id="muse-us-01",
            payload={"text": "Second Muse prompt after checkpoint"},
        )
        await ws.send(turn2.model_dump_json())
        muse_t2 = await _recv_until(
            ws, lambda f, _: f["account_id"] == "muse-us-01" and f["type"] == "chat.done"
        )
        t2_seqs = [f["seq"] for f in muse_t2 if f["account_id"] == "muse-us-01"]
        assert min(t2_seqs) > checkpoint_seq

    # Reconnect a brand-new mobile WS and subscribe with since_seq=checkpoint_seq
    async with websockets.connect(mux_url) as ws_reconnected:
        sub = make_frame(
            MuxFrameType.SUBSCRIBE,
            account_id="muse-us-01",
            payload={"since_seq": checkpoint_seq},
        )
        t0 = time.perf_counter()
        await ws_reconnected.send(sub.model_dump_json())
        snap_frames = await _recv_until(ws_reconnected, lambda f, _: f["type"] == "snapshot")
        elapsed_ms = (time.perf_counter() - t0) * 1000.0

        snap = snap_frames[-1]
        assert snap["account_id"] == "muse-us-01"
        assert snap["payload"]["account"]["node_id"] == "vps-us-01"
        replayed = snap["payload"]["messages"]
        assert len(replayed) >= len(t2_seqs)
        replayed_seqs = [m["seq"] for m in replayed]
        assert all(s > checkpoint_seq for s in replayed_seqs)
        assert replayed_seqs == sorted(replayed_seqs)
        assert any(m["type"] == "chat.send" and "Second Muse prompt" in m["payload"].get("text", "") for m in replayed)
        assert any(m["type"] == "chat.presentation" for m in replayed)
        assert any(m["type"] == "chat.done" for m in replayed)
        # Delta cursor replay should be fast (<1s even under loaded CI/Windows test runner)
        assert elapsed_ms < 1000.0


# ---------------------------------------------------------------------------
# 3. Resumable tus 1.0.0 Upload (Online + Offline Staging Auto-Flush) & HTTP 206 Range
# ---------------------------------------------------------------------------
@pytest.mark.asyncio
async def test_tus_resumable_online_offline_staging_and_range_download(cluster: E2ECluster) -> None:
    auth_headers = {"Authorization": f"Bearer {cluster.jwt_token}"}

    # --- A. Online multi-chunk tus 1.0.0 upload to vps-us-01 ---
    online_bytes = b"0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ" * 20  # 720 bytes
    chunk1 = online_bytes[:250]
    chunk2 = online_bytes[250:]
    filename = "briefing_report.bin"
    b64_name = base64.b64encode(filename.encode("utf-8")).decode("ascii")

    async with httpx.AsyncClient(timeout=10.0) as client:
        create_resp = await client.post(
            f"{cluster.cp.http_url}/v1/proxy/vps-us-01/tus",
            headers={
                **auth_headers,
                "Tus-Resumable": "1.0.0",
                "Upload-Length": str(len(online_bytes)),
                "Upload-Metadata": f"filename {b64_name}",
            },
        )
        assert create_resp.status_code == 201
        location = create_resp.headers["location"]
        assert location.startswith("/v1/proxy/vps-us-01/tus/")
        upload_url = f"{cluster.cp.http_url}{location}"

        # PATCH chunk 1 at offset 0
        p1 = await client.patch(
            upload_url,
            content=chunk1,
            headers={
                **auth_headers,
                "Tus-Resumable": "1.0.0",
                "Upload-Offset": "0",
                "Content-Type": "application/offset+octet-stream",
            },
        )
        assert p1.status_code == 204
        assert int(p1.headers["upload-offset"]) == len(chunk1)

        # HEAD verifies resumable offset
        head_resp = await client.head(
            upload_url,
            headers={**auth_headers, "Tus-Resumable": "1.0.0"},
        )
        assert head_resp.status_code == 200
        assert int(head_resp.headers["upload-offset"]) == len(chunk1)
        assert int(head_resp.headers["upload-length"]) == len(online_bytes)

        # Wrong offset returns HTTP 409 Conflict
        bad_patch = await client.patch(
            upload_url,
            content=b"bad",
            headers={
                **auth_headers,
                "Tus-Resumable": "1.0.0",
                "Upload-Offset": "0",
                "Content-Type": "application/offset+octet-stream",
            },
        )
        assert bad_patch.status_code == 409

        # PATCH chunk 2 completes upload
        p2 = await client.patch(
            upload_url,
            content=chunk2,
            headers={
                **auth_headers,
                "Tus-Resumable": "1.0.0",
                "Upload-Offset": str(len(chunk1)),
                "Content-Type": "application/offset+octet-stream",
            },
        )
        assert p2.status_code == 204
        assert int(p2.headers["upload-offset"]) == len(online_bytes)

        # Verify landed in target node workspace/inbox
        inbox_file = cluster.base_dir / "workspaces" / "muse-us-01" / "inbox" / filename
        assert inbox_file.is_file()
        assert inbox_file.read_bytes() == online_bytes

        # Verify listed via /v1/proxy/{node_id}/files
        list_resp = await client.get(
            f"{cluster.cp.http_url}/v1/proxy/vps-us-01/files",
            headers=auth_headers,
        )
        assert list_resp.status_code == 200
        names = [entry["name"] for entry in list_resp.json()["files"]]
        assert filename in names

        # --- B. HTTP 206 Partial Content Range download ---
        range_resp = await client.get(
            f"{cluster.cp.http_url}/v1/proxy/vps-us-01/files/{filename}",
            headers={**auth_headers, "Range": "bytes=10-59"},
        )
        assert range_resp.status_code == 206
        assert range_resp.headers["accept-ranges"] == "bytes"
        assert range_resp.headers["content-range"] == f"bytes 10-59/{len(online_bytes)}"
        assert range_resp.content == online_bytes[10:60]

        # --- C. Offline staging on disconnected vps-jp-02 + auto-flush upon reconnect ---
        await cluster.stop_gemini()

        offline_name = "offline_queued_notes.txt"
        offline_bytes = b"Queued while Tokyo VPS was rebooting -- auto-flush test payload!"
        off_chunk1 = offline_bytes[:24]
        off_chunk2 = offline_bytes[24:]
        off_b64 = base64.b64encode(offline_name.encode("utf-8")).decode("ascii")

        staged_create = await client.post(
            f"{cluster.cp.http_url}/v1/proxy/vps-jp-02/tus",
            headers={
                **auth_headers,
                "Tus-Resumable": "1.0.0",
                "Upload-Length": str(len(offline_bytes)),
                "Upload-Metadata": f"filename {off_b64}",
            },
        )
        assert staged_create.status_code == 201
        assert staged_create.headers.get("x-staged-offline") == "true"
        staged_url = f"{cluster.cp.http_url}{staged_create.headers['location']}"

        sp1 = await client.patch(
            staged_url,
            content=off_chunk1,
            headers={
                **auth_headers,
                "Tus-Resumable": "1.0.0",
                "Upload-Offset": "0",
                "Content-Type": "application/offset+octet-stream",
            },
        )
        assert sp1.status_code == 204
        assert int(sp1.headers["upload-offset"]) == len(off_chunk1)

        shead = await client.head(staged_url, headers={**auth_headers, "Tus-Resumable": "1.0.0"})
        assert shead.status_code == 200
        assert shead.headers.get("x-staged-offline") == "true"
        assert int(shead.headers["upload-offset"]) == len(off_chunk1)

        sp2 = await client.patch(
            staged_url,
            content=off_chunk2,
            headers={
                **auth_headers,
                "Tus-Resumable": "1.0.0",
                "Upload-Offset": str(len(off_chunk1)),
                "Content-Type": "application/offset+octet-stream",
            },
        )
        assert sp2.status_code == 204
        assert int(sp2.headers["upload-offset"]) == len(offline_bytes)

        gemini_inbox_file = cluster.base_dir / "workspaces" / "gemini-jp-02" / "inbox" / offline_name
        assert not gemini_inbox_file.exists()

    # Subscribe mobile WS to gemini-jp-02, reconnect vps-jp-02, and confirm auto-flush + file.event!
    mux_url = f"{cluster.cp.ws_url}/v1/mobile/mux?token={cluster.jwt_token}"
    async with websockets.connect(mux_url) as ws:
        await ws.send(
            make_frame(MuxFrameType.SUBSCRIBE, account_id="gemini-jp-02", payload={"since_seq": 0}).model_dump_json()
        )
        await _recv_until(ws, lambda f, _: f["type"] == "snapshot")

        await cluster.restart_gemini()

        file_events = await _recv_until(
            ws,
            lambda f, _: f["type"] == "file.event" and f["payload"].get("filename") == offline_name,
            timeout=10.0,
        )
        ev = file_events[-1]
        assert ev["account_id"] == "gemini-jp-02"
        assert ev["node_id"] == "vps-jp-02"

    # Wait briefly if disk rename finishes concurrently with event broadcast
    deadline = time.monotonic() + 5.0
    while time.monotonic() < deadline and not gemini_inbox_file.exists():
        await asyncio.sleep(0.05)
    assert gemini_inbox_file.is_file()
    assert gemini_inbox_file.read_bytes() == offline_bytes


# ---------------------------------------------------------------------------
# 4. Scoped Clipboard Isolation & Wildcard / Empty Rejection
# ---------------------------------------------------------------------------
@pytest.mark.asyncio
async def test_scoped_clipboard_isolation_and_wildcard_rejection(cluster: E2ECluster) -> None:
    mux_url = f"{cluster.cp.ws_url}/v1/mobile/mux?token={cluster.jwt_token}"
    secret_text = "muse-us-01-private-clip-9f8e7d"

    async with websockets.connect(mux_url) as ws:
        # Push clipboard strictly to muse-us-01
        await ws.send(
            make_frame(
                MuxFrameType.CLIPBOARD_PUSH,
                account_id="muse-us-01",
                payload={"text": secret_text, "mime_type": "text/plain"},
            ).model_dump_json()
        )
        push_frames = await _recv_until(ws, lambda f, _: f["type"] == "clipboard.data")
        assert push_frames[-1]["account_id"] == "muse-us-01"
        assert push_frames[-1]["payload"]["text"] == secret_text

        # Pull back on muse-us-01 -> matches secret_text
        await ws.send(
            make_frame(MuxFrameType.CLIPBOARD_PULL, account_id="muse-us-01").model_dump_json()
        )
        pull_muse = await _recv_until(ws, lambda f, _: f["type"] == "clipboard.data")
        assert pull_muse[-1]["payload"]["text"] == secret_text

        # Pull on gemini-jp-02 -> MUST NOT contain muse-us-01 secret
        await ws.send(
            make_frame(MuxFrameType.CLIPBOARD_PULL, account_id="gemini-jp-02").model_dump_json()
        )
        pull_gem = await _recv_until(ws, lambda f, _: f["type"] == "clipboard.data")
        assert pull_gem[-1]["account_id"] == "gemini-jp-02"
        assert pull_gem[-1]["payload"]["text"] == ""
        assert secret_text not in pull_gem[-1]["payload"]["text"]

        # Pull on android-sg-03 -> MUST NOT contain muse-us-01 secret
        await ws.send(
            make_frame(MuxFrameType.CLIPBOARD_PULL, account_id="android-sg-03").model_dump_json()
        )
        pull_and = await _recv_until(ws, lambda f, _: f["type"] == "clipboard.data")
        assert pull_and[-1]["account_id"] == "android-sg-03"
        assert pull_and[-1]["payload"]["text"] == ""
        assert secret_text not in pull_and[-1]["payload"]["text"]

        # Wildcard '*' and empty '' account_id MUST be rejected with error
        for bad_acc in ("", "*"):
            await ws.send(
                make_frame(
                    MuxFrameType.CLIPBOARD_PUSH,
                    account_id=bad_acc,
                    payload={"text": "forbidden broadcast"},
                ).model_dump_json()
            )
            err_frames = await _recv_until(ws, lambda f, _: f["type"] == "error")
            assert err_frames[-1]["payload"]["code"] == ERROR_INVALID_SCOPE

            await ws.send(
                make_frame(MuxFrameType.CLIPBOARD_PULL, account_id=bad_acc).model_dump_json()
            )
            err_pull = await _recv_until(ws, lambda f, _: f["type"] == "error")
            assert err_pull[-1]["payload"]["code"] == ERROR_INVALID_SCOPE


# ---------------------------------------------------------------------------
# 5. Tier 2 & Tier 3 Native Android Live Stream + ProfileLock Mutex
# ---------------------------------------------------------------------------
@pytest.mark.asyncio
async def test_tier2_and_tier3_android_live_stream_and_profile_lock(cluster: E2ECluster) -> None:
    mux_url = f"{cluster.cp.ws_url}/v1/mobile/mux?token={cluster.jwt_token}"
    auth_headers = {"Authorization": f"Bearer {cluster.jwt_token}"}

    # Verify Tier 3 ReDroid /live/info via Control Plane proxy
    async with httpx.AsyncClient(timeout=5.0) as client:
        info_resp = await client.get(
            f"{cluster.cp.http_url}/v1/proxy/vps-sg-03/live/info",
            headers=auth_headers,
        )
        assert info_resp.status_code == 200
        info_data = info_resp.json()
        assert info_data["engine"] == LiveEngineType.REDROID_WS_SCRCPY.value
        assert info_data["resolution"] == "720x1280"
        assert info_data["adb_target"] == "127.0.0.1:5555"
        assert "preflight" in info_data
        assert "redroid_flags" in info_data["preflight"]

    async with websockets.connect(mux_url) as ws:
        # --- Tier 2 (muse-us-01) stream.start acquires exclusive ProfileLock ---
        await ws.send(
            make_frame(
                MuxFrameType.STREAM_START,
                account_id="muse-us-01",
                payload={"fps": 15, "quality": "low"},
            ).model_dump_json()
        )
        muse_ready = await _recv_until(
            ws, lambda f, _: f["account_id"] == "muse-us-01" and f["type"] == "stream.ready"
        )
        assert muse_ready[-1]["payload"]["engine"] == LiveEngineType.SELKIES.value
        assert muse_ready[-1]["payload"]["active"] is True
        assert muse_ready[-1]["payload"]["lock_holder"] == MuseAdapter.LOCK_HOLDER_VISUAL

        muse_lock: ProfileLock = cluster.muse.app.state.profile_lock
        assert muse_lock.current_holder() == MuseAdapter.LOCK_HOLDER_VISUAL
        # Concurrent Tier 1 headless acquisition MUST be blocked by ProfileLock mutex!
        with pytest.raises(ProfileLockBusyError) as exc_info:
            muse_lock.acquire("tier1_muse_cli")
        assert exc_info.value.holder == MuseAdapter.LOCK_HOLDER_VISUAL

        # stream.pause idles stream cleanly; container.sleep releases ProfileLock
        await ws.send(make_frame(MuxFrameType.STREAM_PAUSE, account_id="muse-us-01").model_dump_json())
        muse_paused = await _recv_until(
            ws, lambda f, _: f["account_id"] == "muse-us-01" and f["type"] == "stream.ready"
        )
        assert muse_paused[-1]["payload"]["paused"] is True
        assert muse_paused[-1]["payload"]["active"] is False

        await ws.send(make_frame(MuxFrameType.CONTAINER_SLEEP, account_id="muse-us-01").model_dump_json())
        muse_slept = await _recv_until(
            ws, lambda f, _: f["account_id"] == "muse-us-01" and f["type"] == "stream.ready"
        )
        assert muse_slept[-1]["payload"]["sleeping"] is True
        assert muse_lock.current_holder() is None

        # --- Tier 3 Native Android (android-sg-03) stream.start -> live WS controls -> stream.pause ---
        await ws.send(
            make_frame(
                MuxFrameType.STREAM_START,
                account_id="android-sg-03",
                payload={"fps": 20, "quality": "medium"},
            ).model_dump_json()
        )
        and_ready = await _recv_until(
            ws, lambda f, _: f["account_id"] == "android-sg-03" and f["type"] == "stream.ready"
        )
        assert and_ready[-1]["payload"]["engine"] == "redroid_ws_scrcpy"
        assert and_ready[-1]["payload"]["resolution"] == "720x1280"
        assert and_ready[-1]["payload"]["adb_target"] == "127.0.0.1:5555"

        # Connect live interactive WebSocket proxy to vps-sg-03
        live_ws_url = f"{cluster.cp.ws_url}/v1/proxy/vps-sg-03/live/ws?token={cluster.jwt_token}"
        async with websockets.connect(live_ws_url) as live_ws:
            # Touch tap
            await live_ws.send(json.dumps({"action": "touch", "x": 360, "y": 640}))
            touch_ack = json.loads(await asyncio.wait_for(live_ws.recv(), timeout=5.0))
            assert touch_ack["ok"] is True
            assert touch_ack["engine"] == "redroid_ws_scrcpy"
            assert touch_ack["action"] == "touch"

            # Android virtual navigation keys: BACK, HOME, RECENTS
            expected_navs = [("BACK", 4), ("HOME", 3), ("RECENTS", 187)]
            for nav_btn, expected_code in expected_navs:
                await live_ws.send(json.dumps({"action": "android_nav", "nav": nav_btn}))
                nav_ack = json.loads(await asyncio.wait_for(live_ws.recv(), timeout=5.0))
                assert nav_ack["ok"] is True
                assert nav_ack["action"] == "android_nav"
                assert nav_ack["nav"] == nav_btn
                assert nav_ack["keycode"] == expected_code

            # APK install event
            await live_ws.send(json.dumps({"action": "apk_install", "filename": "demo-app.apk"}))
            apk_ack = json.loads(await asyncio.wait_for(live_ws.recv(), timeout=5.0))
            assert apk_ack["ok"] is True
            assert apk_ack["action"] == "apk_install"
            assert apk_ack["installed"] is True
            assert apk_ack["apk"] == "demo-app.apk"

        # Pause Tier 3 live stream cleanly
        await ws.send(make_frame(MuxFrameType.STREAM_PAUSE, account_id="android-sg-03").model_dump_json())
        and_paused = await _recv_until(
            ws, lambda f, _: f["account_id"] == "android-sg-03" and f["type"] == "stream.ready"
        )
        assert and_paused[-1]["payload"]["paused"] is True
        assert and_paused[-1]["payload"]["active"] is False


# ---------------------------------------------------------------------------
# 6. Compliant Keep-Alive Watchdog & Human-in-the-Loop Single-Use Takeover
# ---------------------------------------------------------------------------
@pytest.mark.asyncio
async def test_compliant_watchdog_takeover_and_single_use_token(
    cluster: E2ECluster,
    tmp_path: Path,
) -> None:
    # --- A. Direct verification of exact 6-state Watchdog + JitteredCheckinScheduler ---
    local_cfg = NodeAgentConfig(
        node_id="vps-wd-check",
        account_id="muse-wd-check",
        alias="Watchdog-Check",
        platform=PlatformType.MUSE,
        tier=TierType.TIER1_RPC,
        profile_dir=tmp_path / "wd_prof",
        workspace_dir=tmp_path / "wd_work",
        mock_upstream=True,
        timezone_name="Asia/Shanghai",
    )
    local_adapter = MuseAdapter(local_cfg, ProfileLock(local_cfg.profile_dir))
    local_wd = AccountWatchdog("muse-wd-check", initial_state=AccountHealthState.ACTIVE)
    pinged_urls: list[str] = []

    async def _fake_ping(url: str) -> bool:
        pinged_urls.append(url)
        return True

    scheduler = JitteredCheckinScheduler(
        watchdog=local_wd,
        adapter=local_adapter,
        timezone_name="Asia/Shanghai",
        healthchecks_ping_url="https://hc.example.invalid/ping/test",
        ping_func=_fake_ping,
    )

    # Check active window (08:30-22:00 local) & +-30..90m jitter bounds
    morning_ok = datetime(2026, 6, 1, 2, 0, tzinfo=timezone.utc)  # 10:00 Asia/Shanghai
    night_skip = datetime(2026, 6, 1, 18, 0, tzinfo=timezone.utc)  # 02:00 Asia/Shanghai
    assert scheduler.is_within_active_window(morning_ok) is True
    assert scheduler.is_within_active_window(night_skip) is False
    for _ in range(25):
        j = abs(scheduler.compute_jitter_minutes())
        assert 30.0 <= j <= 90.0

    # Healthy check-in pings healthchecks URL
    ok_res = await scheduler.run_once(now=morning_ok)
    assert ok_res["ok"] is True
    assert ok_res["pinged"] is True
    assert len(pinged_urls) == 1

    # Simulate upstream 401 -> ACTIVE -> CHECKING -> CHALLENGE_DETECTED -> PAUSED_AWAITING_HUMAN
    local_adapter.simulate_challenge(reason="HTTP 401 session expired", status_code=401)
    fail_res = await scheduler.run_once(now=morning_ok)
    assert fail_res["ok"] is False
    assert fail_res["circuit_broken"] is True
    assert local_wd.state == AccountHealthState.PAUSED_AWAITING_HUMAN

    tail_states = [tr.to_state for tr in local_wd.history[-3:]]
    assert tail_states == [
        AccountHealthState.CHECKING,
        AccountHealthState.CHALLENGE_DETECTED,
        AccountHealthState.PAUSED_AWAITING_HUMAN,
    ]

    # Subsequent automated run MUST be strictly halted (zero retry storms!)
    runs_before = scheduler.total_runs
    halted_res = await scheduler.run_once(now=morning_ok)
    assert halted_res["executed"] is False
    assert halted_res["circuit_broken"] is True
    assert scheduler.total_runs == runs_before

    # --- B. Full Live E2E Challenge -> Bark/ntfy Alert -> Single-Use Token -> Takeover -> ACTIVE ---
    headers = {"Authorization": f"Bearer {cluster.jwt_token}"}
    mux_url = f"{cluster.cp.ws_url}/v1/mobile/mux?token={cluster.jwt_token}"
    alerts_before = len(cluster.cp.app.state.dispatched_alerts)

    async with websockets.connect(mux_url) as ws:
        await ws.send(
            make_frame(MuxFrameType.SUBSCRIBE, account_id="muse-us-01", payload={"since_seq": 0}).model_dump_json()
        )
        await _recv_until(ws, lambda f, _: f["type"] == "snapshot")

        # Trigger simulated 401 challenge on live vps-us-01
        async with httpx.AsyncClient(timeout=5.0) as client:
            sim_resp = await client.post(
                f"{cluster.muse.http_url}/internal/simulate-challenge",
                headers={"X-Agent-Token": AGENT_TOKEN},
                json={"reason": "Muse hatch_sess expired (401)", "status_code": 401},
            )
            assert sim_resp.status_code == 200
            assert sim_resp.json()["health_state"] == AccountHealthState.PAUSED_AWAITING_HUMAN.value

        # Receive health.update transitioning to PAUSED_AWAITING_HUMAN
        health_frames = await _recv_until(
            ws,
            lambda f, _: (
                f["type"] == "health.update"
                and f["account_id"] == "muse-us-01"
                and f["payload"].get("health_state") == AccountHealthState.PAUSED_AWAITING_HUMAN.value
            ),
        )
        paused_frame = health_frames[-1]
        assert paused_frame["payload"]["deep_link"].startswith("hubapp://takeover?account=muse-us-01&token=")

        # Verify Control Plane dispatched Bark/ntfy takeover alert with hubapp://takeover deep-link
        new_alerts = cluster.cp.app.state.dispatched_alerts[alerts_before:]
        assert len(new_alerts) >= 1
        alert = new_alerts[-1]
        assert alert["account_id"] == "muse-us-01"
        assert alert["expires_in"] == 300
        assert alert["deep_link"].startswith("hubapp://takeover?account=muse-us-01&token=")

        # While paused, automated chat.send MUST be circuit-broken
        await ws.send(
            make_frame(
                MuxFrameType.CHAT_SEND,
                account_id="muse-us-01",
                payload={"text": "Blocked while awaiting human"},
            ).model_dump_json()
        )
        blocked = await _recv_until(ws, lambda f, _: f["type"] == "error")
        assert blocked[-1]["payload"]["code"] == "ACCOUNT_PAUSED_AWAITING_HUMAN"

        # Mint an explicit 300s single-use takeover token via REST endpoint
        async with httpx.AsyncClient(timeout=5.0) as client:
            tok_resp = await client.post(
                f"{cluster.cp.http_url}/v1/accounts/muse-us-01/takeover-token",
                headers=headers,
            )
            assert tok_resp.status_code == 200
            tok_data = tok_resp.json()
            assert tok_data["expires_in"] == 300
            assert tok_data["deep_link"] == f"hubapp://takeover?account=muse-us-01&token={tok_data['token']}"
            assert tok_data["live_proxy_path"] == "/v1/proxy/vps-us-01/live/"
            single_use_token = tok_data["token"]

        # 1st use of single-use takeover token succeeds and transitions to HUMAN_TAKEOVER
        live_takeover_url = f"{cluster.cp.ws_url}/v1/proxy/vps-us-01/live/ws?token={single_use_token}"
        async with websockets.connect(live_takeover_url) as takeover_ws:
            await takeover_ws.send(json.dumps({"action": "touch", "x": 120, "y": 240}))
            ack = json.loads(await asyncio.wait_for(takeover_ws.recv(), timeout=5.0))
            assert ack["ok"] is True

        # Wait for HUMAN_TAKEOVER update
        assert cluster.muse.app.state.watchdog.state == AccountHealthState.HUMAN_TAKEOVER

        # 2nd use of the EXACT SAME single-use token MUST BE REJECTED!
        reused_rejected = False
        try:
            async with websockets.connect(live_takeover_url) as replay_ws:
                await asyncio.wait_for(replay_ws.recv(), timeout=3.0)
        except (InvalidStatus, ConnectionClosed) as exc:
            reused_rejected = True
            if isinstance(exc, ConnectionClosed):
                assert exc.rcvd is not None and exc.rcvd.code == 4401
        assert reused_rejected is True, "Single-use takeover token MUST NOT be reusable twice!"

        # Emit takeover.complete -> HUMAN_TAKEOVER -> VERIFYING -> ACTIVE
        await ws.send(make_frame(MuxFrameType.TAKEOVER_COMPLETE, account_id="muse-us-01").model_dump_json())
        recovered = await _recv_until(
            ws,
            lambda f, _: (
                f["type"] == "health.update"
                and f["account_id"] == "muse-us-01"
                and f["payload"].get("health_state") == AccountHealthState.ACTIVE.value
            ),
            timeout=8.0,
        )
        assert recovered[-1]["payload"]["health_state"] == AccountHealthState.ACTIVE.value

        # Verify transition history recorded HUMAN_TAKEOVER -> VERIFYING -> ACTIVE
        wd_states = [tr.to_state for tr in cluster.muse.app.state.watchdog.history]
        assert AccountHealthState.HUMAN_TAKEOVER in wd_states
        assert AccountHealthState.VERIFYING in wd_states
        assert wd_states[-1] == AccountHealthState.ACTIVE
        assert wd_states.index(AccountHealthState.VERIFYING) < len(wd_states) - 1

        # Verify extracted cookie file exists (and mode 0600 on POSIX hosts)
        cookie_path = cluster.base_dir / "profiles" / "muse-us-01" / "muse_cookies.json"
        assert cookie_path.is_file()
        cookie_data = json.loads(cookie_path.read_text(encoding="utf-8"))
        assert cookie_data.get("hatch_sess")
        if os.name == "posix":
            assert (cookie_path.stat().st_mode & 0o777) == 0o600

        # Verify chat works normally again after recovery
        await ws.send(
            make_frame(
                MuxFrameType.CHAT_SEND,
                account_id="muse-us-01",
                payload={"text": "Post-takeover confirmation prompt"},
            ).model_dump_json()
        )
        post_frames = await _recv_until(
            ws, lambda f, _: f["account_id"] == "muse-us-01" and f["type"] == "chat.done"
        )
        assert post_frames[-1]["type"] == "chat.done"


# ---------------------------------------------------------------------------
# 7. One-Paste Pairing Bundle & Live Screen HTTP/WS Session-Cookie Proxy
# ---------------------------------------------------------------------------
@pytest.mark.asyncio
async def test_pairing_bundle_and_live_http_cookie_scoped_proxy(cluster: E2ECluster) -> None:
    auth_headers = {"Authorization": f"Bearer {cluster.jwt_token}"}

    async with httpx.AsyncClient(timeout=8.0) as client:
        # 1. GET /v1/pairing-bundle requires Bearer JWT and returns 1-paste pairing payload
        unauth_pair = await client.get(f"{cluster.cp.http_url}/v1/pairing-bundle")
        assert unauth_pair.status_code == 401

        pair_resp = await client.get(
            f"{cluster.cp.http_url}/v1/pairing-bundle",
            headers=auth_headers,
        )
        assert pair_resp.status_code == 200
        pair_json = pair_resp.json()
        assert pair_json["control_plane_url"] == cluster.cp.http_url
        assert pair_json["jwt_token"] == cluster.jwt_token
        assert pair_json["mtls_enabled"] is False
        assert pair_json["accounts_count"] == 3

        # 2. GET /v1/proxy/vps-us-01/live/ returns HTML5 Live Screen + Set-Cookie: hub_live_sess
        us_live = await client.get(
            f"{cluster.cp.http_url}/v1/proxy/vps-us-01/live/",
            headers=auth_headers,
        )
        assert us_live.status_code == 200
        assert "text/html" in us_live.headers.get("content-type", "")
        assert "vps-us-01" in us_live.text
        assert "muse-us-01" in us_live.text
        assert "1280x720" in us_live.text
        assert "./ws" in us_live.text
        us_cookie = us_live.cookies.get("hub_live_sess")
        assert us_cookie, "Expected Set-Cookie: hub_live_sess on /v1/proxy/vps-us-01/live/"

    # 3. Mint single-use takeover token for android-sg-03 and open /v1/proxy/vps-sg-03/live/?token=...
    async with httpx.AsyncClient(timeout=8.0) as raw_client:
        tok_resp = await raw_client.post(
            f"{cluster.cp.http_url}/v1/accounts/android-sg-03/takeover-token",
            headers=auth_headers,
        )
        assert tok_resp.status_code == 200
        sg_takeover_tok = tok_resp.json()["token"]

        sg_live = await raw_client.get(
            f"{cluster.cp.http_url}/v1/proxy/vps-sg-03/live/",
            params={"token": sg_takeover_tok, "fps": "20"},
        )
        assert sg_live.status_code == 200
        assert "text/html" in sg_live.headers.get("content-type", "")
        assert "vps-sg-03" in sg_live.text
        assert "android-sg-03" in sg_live.text
        assert "redroid_ws_scrcpy" in sg_live.text
        assert "720x1280" in sg_live.text
        sg_cookie = sg_live.cookies.get("hub_live_sess")
        assert sg_cookie, "Expected Set-Cookie: hub_live_sess on /v1/proxy/vps-sg-03/live/"

    # Fresh client (no cookie jar): replaying consumed single-use takeover token on HTTP MUST return 401
    async with httpx.AsyncClient(timeout=5.0) as fresh_client:
        replay_http = await fresh_client.get(
            f"{cluster.cp.http_url}/v1/proxy/vps-sg-03/live/",
            params={"token": sg_takeover_tok},
        )
        assert replay_http.status_code == 401

        # Sub-path request on vps-sg-03 succeeds using ONLY the node-scoped hub_live_sess cookie
        sub_probe = await fresh_client.get(
            f"{cluster.cp.http_url}/v1/proxy/vps-sg-03/live/assets/probe",
            headers={"Cookie": f"hub_live_sess={sg_cookie}"},
        )
        assert sub_probe.status_code == 200

        # Cross-node cookie replay (using vps-sg-03's hub_live_sess against vps-us-01) MUST return 401!
        cross_node_http = await fresh_client.get(
            f"{cluster.cp.http_url}/v1/proxy/vps-us-01/live/assets/probe",
            headers={"Cookie": f"hub_live_sess={sg_cookie}"},
        )
        assert cross_node_http.status_code == 401

    # Relative ./ws inside WebView authenticates via Cookie: hub_live_sess (no ?token= needed)
    sg_ws_url = f"{cluster.cp.ws_url}/v1/proxy/vps-sg-03/live/ws"
    async with websockets.connect(
        sg_ws_url,
        additional_headers={"Cookie": f"hub_live_sess={sg_cookie}"},
    ) as cookie_ws:
        await cookie_ws.send(json.dumps({"action": "android_nav", "nav": "HOME"}))
        nav_ack = json.loads(await asyncio.wait_for(cookie_ws.recv(), timeout=5.0))
        assert nav_ack["ok"] is True
        assert nav_ack["keycode"] == 3

    # Cross-node WS using vps-sg-03 cookie on vps-us-01 MUST be rejected with 4401!
    cross_ws_rejected = False
    try:
        async with websockets.connect(
            f"{cluster.cp.ws_url}/v1/proxy/vps-us-01/live/ws",
            additional_headers={"Cookie": f"hub_live_sess={sg_cookie}"},
        ) as bad_ws:
            await asyncio.wait_for(bad_ws.recv(), timeout=3.0)
    except (InvalidStatus, ConnectionClosed) as exc:
        cross_ws_rejected = True
        if isinstance(exc, ConnectionClosed):
            assert exc.rcvd is not None and exc.rcvd.code == 4401
    assert cross_ws_rejected is True, "Cross-node hub_live_sess WS must be rejected!"

    # Cleanly release container locks woken during HTTP /live/ inspection
    mux_url = f"{cluster.cp.ws_url}/v1/mobile/mux?token={cluster.jwt_token}"
    async with websockets.connect(mux_url) as mux_ws:
        for acc_id in ("muse-us-01", "android-sg-03"):
            await mux_ws.send(make_frame(MuxFrameType.CONTAINER_SLEEP, account_id=acc_id).model_dump_json())
            await _recv_until(mux_ws, lambda f, _, a=acc_id: f["account_id"] == a and f["type"] == "stream.ready")

