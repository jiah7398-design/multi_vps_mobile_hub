"""FastAPI application factory and REST / tus / Range / Live WS proxy routes."""

from __future__ import annotations

import asyncio
import base64
import logging
import uuid
from contextlib import asynccontextmanager
from pathlib import Path
from typing import Any, Optional
from urllib.parse import urlencode

import httpx
import websockets
from fastapi import FastAPI, HTTPException, Request, Response, WebSocket, WebSocketDisconnect, status
from fastapi.responses import JSONResponse

from backend.control_plane.config import ControlPlaneConfig
from backend.control_plane.hub import ControlPlaneHub
from backend.control_plane.notifier import TakeoverNotifier
from backend.control_plane.store import ControlPlaneStore, StickyPinningConflictError
from backend.shared.auth import (
    AuthError,
    LIVE_SESSION_COOKIE_NAME,
    LIVE_SESSION_DEFAULT_TTL_SECONDS,
    extract_bearer_token,
    issue_live_session_cookie,
    verify_jwt,
    verify_live_session_cookie,
    verify_mtls_header,
)
from backend.shared.protocol import (
    AccountCreateRequest,
    AccountHealthState,
    AccountListResponse,
    AccountNodeSummary,
    ERROR_NODE_OFFLINE_STICKY_PINNED,
    MuxFrameType,
    TakeoverTokenResponse,
    make_frame,
)

logger = logging.getLogger(__name__)

_PASSTHROUGH_DOWNLOAD_HEADERS = (
    "content-type",
    "content-range",
    "accept-ranges",
    "content-length",
    "content-disposition",
    "etag",
    "last-modified",
)

_LIVE_HTTP_FORWARD_REQUEST_HEADERS = (
    "content-type",
    "accept",
    "accept-language",
    "user-agent",
    "range",
    "if-none-match",
    "if-modified-since",
    "cache-control",
    "origin",
)

_LIVE_HTTP_PASSTHROUGH_RESPONSE_HEADERS = (
    "content-type",
    "cache-control",
    "etag",
    "last-modified",
    "content-range",
    "accept-ranges",
    "content-disposition",
)

_LIVE_HTTP_METHODS = ["GET", "POST", "PUT", "DELETE", "HEAD", "OPTIONS"]


def _parse_tus_filename(upload_metadata: str, fallback: str) -> str:
    if not upload_metadata:
        return fallback
    for entry in upload_metadata.split(","):
        parts = entry.strip().split(None, 1)
        if not parts or parts[0].lower() != "filename":
            continue
        if len(parts) == 2:
            try:
                decoded = base64.b64decode(parts[1]).decode("utf-8").strip()
                cleaned = Path(decoded).name
                if cleaned and cleaned not in (".", ".."):
                    return cleaned
            except Exception:
                pass
    return fallback


def _to_ws_url(http_url: str, path: str, query_params: dict[str, str]) -> str:
    base = http_url.rstrip("/")
    if base.startswith("https://"):
        ws_base = "wss://" + base[len("https://") :]
    elif base.startswith("http://"):
        ws_base = "ws://" + base[len("http://") :]
    elif base.startswith("ws://") or base.startswith("wss://"):
        ws_base = base
    else:
        ws_base = "ws://" + base

    full = f"{ws_base}/{path.lstrip('/')}"
    if query_params:
        full = f"{full}?{urlencode(query_params)}"
    return full


def create_control_plane_app(config: Optional[ControlPlaneConfig] = None) -> FastAPI:
    cfg = config or ControlPlaneConfig.from_env()

    store = ControlPlaneStore(cfg.db_path)
    dispatched_alerts: list[dict[str, Any]] = []
    notifier = TakeoverNotifier(
        bark_url=cfg.bark_url,
        ntfy_url=cfg.ntfy_url,
        ntfy_topic=cfg.ntfy_topic,
        ntfy_token=cfg.ntfy_token,
        dispatched_alerts=dispatched_alerts,
    )
    hub = ControlPlaneHub(config=cfg, store=store, notifier=notifier)

    @asynccontextmanager
    async def lifespan(application: FastAPI):
        cfg.ensure_directories()
        store.open()
        http_client = httpx.AsyncClient(timeout=cfg.proxy_timeout_seconds)
        application.state.http_client = http_client
        try:
            yield
        finally:
            await hub.shutdown()
            await http_client.aclose()
            application.state.http_client = None
            store.close()

    app = FastAPI(
        title="Multi-VPS Multi-Account Mobile Hub - Control Plane",
        version="0.1.0",
        lifespan=lifespan,
    )
    app.state.config = cfg
    app.state.store = store
    app.state.notifier = notifier
    app.state.hub = hub
    app.state.dispatched_alerts = dispatched_alerts
    app.state.http_client = None

    async def _get_http_client() -> tuple[httpx.AsyncClient, bool]:
        existing = app.state.http_client
        if existing is not None:
            return existing, False
        return httpx.AsyncClient(timeout=cfg.proxy_timeout_seconds), True

    def _require_mobile_jwt(request: Request, *, allow_query_token: bool = False) -> dict[str, Any]:
        try:
            verify_mtls_header(
                request.headers.get("x-client-cert-dn"),
                required=cfg.require_mtls,
                allowed_dn_substrings=cfg.allowed_client_cert_dns,
            )
            token = extract_bearer_token(request.headers.get("authorization"))
            if not token and allow_query_token:
                token = request.query_params.get("token")
            if not token:
                raise AuthError("Missing Bearer JWT")
            return verify_jwt(token, cfg.jwt_secret)
        except AuthError as exc:
            raise HTTPException(status_code=status.HTTP_401_UNAUTHORIZED, detail=str(exc)) from exc

    def _require_jwt_or_peek_takeover(request: Request, node_id: str) -> dict[str, Any]:
        try:
            verify_mtls_header(
                request.headers.get("x-client-cert-dn"),
                required=cfg.require_mtls,
                allowed_dn_substrings=cfg.allowed_client_cert_dns,
            )
        except AuthError as exc:
            raise HTTPException(status_code=status.HTTP_401_UNAUTHORIZED, detail=str(exc)) from exc

        token = extract_bearer_token(request.headers.get("authorization")) or request.query_params.get("token")
        cookie_val = request.cookies.get(LIVE_SESSION_COOKIE_NAME)

        if token:
            try:
                return verify_jwt(token, cfg.jwt_secret)
            except AuthError:
                rec = store.peek_takeover_token(token, expected_node_id=node_id)
                if rec is not None:
                    return {
                        "sub": f"takeover:{rec.account_id}",
                        "account_id": rec.account_id,
                        "node_id": rec.node_id,
                    }

        if cookie_val:
            try:
                return verify_live_session_cookie(
                    cookie_val, expected_node_id=node_id, secret=cfg.jwt_secret
                )
            except AuthError:
                pass

        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="Invalid or missing JWT, takeover token, or live session cookie",
        )

    def _check_tus_version(request: Request) -> None:
        tus_ver = request.headers.get("tus-resumable")
        if tus_ver is not None and tus_ver.strip() != "1.0.0":
            raise HTTPException(
                status_code=status.HTTP_412_PRECONDITION_FAILED,
                detail="Unsupported Tus-Resumable version; only 1.0.0 is supported",
                headers={"Tus-Version": "1.0.0"},
            )

    # ------------------------------------------------------------------
    # Health & Account Management
    # ------------------------------------------------------------------
    @app.get("/healthz")
    async def healthz() -> dict[str, str]:
        return {"status": "ok"}

    @app.get("/v1/pairing-bundle")
    async def get_pairing_bundle(request: Request) -> dict[str, Any]:
        _require_mobile_jwt(request)
        caller_token = extract_bearer_token(request.headers.get("authorization")) or ""
        return {
            "control_plane_url": str(request.base_url).rstrip("/"),
            "jwt_token": caller_token,
            "mtls_enabled": cfg.require_mtls,
            "accounts_count": len(store.list_accounts()),
        }

    @app.get("/v1/accounts", response_model=AccountListResponse)
    async def list_accounts(request: Request) -> AccountListResponse:
        _require_mobile_jwt(request)
        return AccountListResponse(accounts=store.list_accounts())

    @app.post(
        "/v1/accounts",
        response_model=AccountNodeSummary,
        status_code=status.HTTP_201_CREATED,
    )
    async def create_account(payload: AccountCreateRequest, request: Request) -> AccountNodeSummary:
        _require_mobile_jwt(request)
        try:
            return store.create_account(payload)
        except StickyPinningConflictError as exc:
            raise HTTPException(status_code=status.HTTP_409_CONFLICT, detail=str(exc)) from exc

    @app.post(
        "/v1/accounts/{account_id}/takeover-token",
        response_model=TakeoverTokenResponse,
    )
    async def create_takeover_token(account_id: str, request: Request) -> TakeoverTokenResponse:
        _require_mobile_jwt(request)
        try:
            return hub.issue_takeover_token(account_id)
        except KeyError as exc:
            raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail=str(exc)) from exc

    # ------------------------------------------------------------------
    # tus 1.0.0 Proxy + Offline Staging
    # ------------------------------------------------------------------
    async def _stage_tus_create(
        *,
        node_id: str,
        account_id: Optional[str],
        upload_length: int,
        upload_metadata: str,
        initial_body: bytes,
    ) -> Response:
        upload_id = uuid.uuid4().hex
        filename = _parse_tus_filename(upload_metadata, fallback=f"upload_{upload_id}.bin")
        node_dir = Path(cfg.staging_dir).expanduser().resolve() / node_id
        node_dir.mkdir(parents=True, exist_ok=True)
        local_path = node_dir / f"{upload_id}.part"

        if len(initial_body) > upload_length:
            raise HTTPException(
                status_code=status.HTTP_400_BAD_REQUEST,
                detail="Initial upload body exceeds Upload-Length",
            )
        local_path.write_bytes(initial_body)

        record = store.create_staged_upload(
            upload_id=upload_id,
            node_id=node_id,
            account_id=account_id,
            filename=filename,
            upload_length=upload_length,
            upload_metadata=upload_metadata,
            local_path=str(local_path),
            upload_offset=len(initial_body),
        )
        return Response(
            status_code=status.HTTP_201_CREATED,
            headers={
                "Location": f"/v1/proxy/{node_id}/tus/{record.upload_id}",
                "Tus-Resumable": "1.0.0",
                "Upload-Offset": str(record.upload_offset),
                "X-Staged-Offline": "true",
            },
        )

    @app.post("/v1/proxy/{node_id}/tus")
    async def proxy_tus_create(node_id: str, request: Request) -> Response:
        _require_mobile_jwt(request, allow_query_token=True)
        _check_tus_version(request)

        account = store.get_account_by_node(node_id)
        if account is None:
            raise HTTPException(
                status_code=status.HTTP_404_NOT_FOUND,
                detail=f"Unknown node_id '{node_id}'",
            )

        raw_length = request.headers.get("upload-length")
        if raw_length is None:
            raise HTTPException(
                status_code=status.HTTP_400_BAD_REQUEST,
                detail="Missing Upload-Length header",
            )
        try:
            upload_length = int(raw_length)
            if upload_length < 0:
                raise ValueError("negative length")
        except ValueError as exc:
            raise HTTPException(
                status_code=status.HTTP_400_BAD_REQUEST,
                detail="Invalid Upload-Length header",
            ) from exc

        upload_metadata = request.headers.get("upload-metadata", "")
        initial_body = await request.body()

        agent = hub.get_agent(node_id)
        if agent is not None and agent.agent_http_url:
            fwd_headers = {
                "Tus-Resumable": "1.0.0",
                "Upload-Length": str(upload_length),
                "X-Agent-Token": cfg.agent_token,
            }
            if upload_metadata:
                fwd_headers["Upload-Metadata"] = upload_metadata
            if request.headers.get("content-type"):
                fwd_headers["Content-Type"] = request.headers["content-type"]

            client, should_close = await _get_http_client()
            try:
                resp = await client.post(
                    f"{agent.agent_http_url}/files/tus",
                    content=initial_body if initial_body else None,
                    headers=fwd_headers,
                )
            except httpx.TransportError:
                return await _stage_tus_create(
                    node_id=node_id,
                    account_id=account.account_id,
                    upload_length=upload_length,
                    upload_metadata=upload_metadata,
                    initial_body=initial_body,
                )
            finally:
                if should_close:
                    await client.aclose()

            resp_headers: dict[str, str] = {
                "Tus-Resumable": resp.headers.get("tus-resumable", "1.0.0"),
            }
            if "upload-offset" in resp.headers:
                resp_headers["Upload-Offset"] = resp.headers["upload-offset"]
            if "location" in resp.headers:
                agent_upload_id = resp.headers["location"].rstrip("/").rsplit("/", 1)[-1]
                resp_headers["Location"] = f"/v1/proxy/{node_id}/tus/{agent_upload_id}"
            return Response(content=resp.content, status_code=resp.status_code, headers=resp_headers)

        return await _stage_tus_create(
            node_id=node_id,
            account_id=account.account_id,
            upload_length=upload_length,
            upload_metadata=upload_metadata,
            initial_body=initial_body,
        )

    @app.head("/v1/proxy/{node_id}/tus/{upload_id}")
    async def proxy_tus_head(node_id: str, upload_id: str, request: Request) -> Response:
        _require_mobile_jwt(request, allow_query_token=True)
        _check_tus_version(request)

        staged = store.get_staged_upload(upload_id)
        if staged is not None and staged.node_id == node_id:
            return Response(
                status_code=status.HTTP_200_OK,
                headers={
                    "Tus-Resumable": "1.0.0",
                    "Upload-Offset": str(staged.upload_offset),
                    "Upload-Length": str(staged.upload_length),
                    "Cache-Control": "no-store",
                    "X-Staged-Offline": "true",
                },
            )

        agent = hub.get_agent(node_id)
        if agent is None or not agent.agent_http_url:
            raise HTTPException(
                status_code=status.HTTP_404_NOT_FOUND,
                detail=f"Upload '{upload_id}' not found and node '{node_id}' is offline",
            )

        client, should_close = await _get_http_client()
        try:
            resp = await client.head(
                f"{agent.agent_http_url}/files/tus/{upload_id}",
                headers={"Tus-Resumable": "1.0.0", "X-Agent-Token": cfg.agent_token},
            )
        except httpx.TransportError as exc:
            raise HTTPException(
                status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
                detail={"code": ERROR_NODE_OFFLINE_STICKY_PINNED, "message": str(exc)},
            ) from exc
        finally:
            if should_close:
                await client.aclose()

        headers = {"Tus-Resumable": resp.headers.get("tus-resumable", "1.0.0"), "Cache-Control": "no-store"}
        for key in ("upload-offset", "upload-length"):
            if key in resp.headers:
                headers[key.title()] = resp.headers[key]
        return Response(status_code=resp.status_code, headers=headers)

    @app.patch("/v1/proxy/{node_id}/tus/{upload_id}")
    async def proxy_tus_patch(node_id: str, upload_id: str, request: Request) -> Response:
        _require_mobile_jwt(request, allow_query_token=True)
        _check_tus_version(request)

        raw_offset = request.headers.get("upload-offset")
        if raw_offset is None:
            raise HTTPException(
                status_code=status.HTTP_400_BAD_REQUEST,
                detail="Missing Upload-Offset header",
            )
        try:
            client_offset = int(raw_offset)
        except ValueError as exc:
            raise HTTPException(
                status_code=status.HTTP_400_BAD_REQUEST,
                detail="Invalid Upload-Offset header",
            ) from exc

        chunk = await request.body()

        staged = store.get_staged_upload(upload_id)
        if staged is not None and staged.node_id == node_id:
            if client_offset != staged.upload_offset:
                raise HTTPException(
                    status_code=status.HTTP_409_CONFLICT,
                    detail=f"Upload-Offset mismatch: expected {staged.upload_offset}, got {client_offset}",
                    headers={
                        "Tus-Resumable": "1.0.0",
                        "Upload-Offset": str(staged.upload_offset),
                    },
                )
            new_offset = client_offset + len(chunk)
            if new_offset > staged.upload_length:
                raise HTTPException(
                    status_code=status.HTTP_400_BAD_REQUEST,
                    detail="Chunk exceeds declared Upload-Length",
                )

            local_path = Path(staged.local_path)
            local_path.parent.mkdir(parents=True, exist_ok=True)
            with local_path.open("r+b" if local_path.exists() else "wb") as fh:
                fh.seek(client_offset)
                fh.write(chunk)

            updated = store.update_staged_upload_offset(upload_id, new_offset)
            assert updated is not None
            if updated.completed and hub.is_node_online(node_id):
                await hub.flush_staged_uploads(node_id)

            return Response(
                status_code=status.HTTP_204_NO_CONTENT,
                headers={
                    "Tus-Resumable": "1.0.0",
                    "Upload-Offset": str(updated.upload_offset),
                    "X-Staged-Offline": "true",
                },
            )

        agent = hub.get_agent(node_id)
        if agent is None or not agent.agent_http_url:
            raise HTTPException(
                status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
                detail={
                    "code": ERROR_NODE_OFFLINE_STICKY_PINNED,
                    "message": f"Pinned node '{node_id}' is offline",
                },
            )

        client, should_close = await _get_http_client()
        try:
            resp = await client.patch(
                f"{agent.agent_http_url}/files/tus/{upload_id}",
                content=chunk,
                headers={
                    "Tus-Resumable": "1.0.0",
                    "Upload-Offset": str(client_offset),
                    "Content-Type": request.headers.get(
                        "content-type", "application/offset+octet-stream"
                    ),
                    "X-Agent-Token": cfg.agent_token,
                },
            )
        except httpx.TransportError as exc:
            raise HTTPException(
                status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
                detail={"code": ERROR_NODE_OFFLINE_STICKY_PINNED, "message": str(exc)},
            ) from exc
        finally:
            if should_close:
                await client.aclose()

        headers = {"Tus-Resumable": resp.headers.get("tus-resumable", "1.0.0")}
        if "upload-offset" in resp.headers:
            headers["Upload-Offset"] = resp.headers["upload-offset"]
        return Response(content=resp.content, status_code=resp.status_code, headers=headers)

    # ------------------------------------------------------------------
    # File List & HTTP Range Download Proxy
    # ------------------------------------------------------------------
    @app.get("/v1/proxy/{node_id}/files")
    async def proxy_list_files(node_id: str, request: Request) -> Response:
        _require_mobile_jwt(request, allow_query_token=True)
        agent = hub.get_agent(node_id)
        if agent is None or not agent.agent_http_url:
            return JSONResponse(
                status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
                content={
                    "code": ERROR_NODE_OFFLINE_STICKY_PINNED,
                    "detail": f"Pinned node '{node_id}' is offline",
                },
            )

        params = {k: v for k, v in request.query_params.items() if k != "token"}
        client, should_close = await _get_http_client()
        try:
            resp = await client.get(
                f"{agent.agent_http_url}/files/list",
                params=params,
                headers={"X-Agent-Token": cfg.agent_token},
            )
        except httpx.TransportError as exc:
            return JSONResponse(
                status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
                content={"code": ERROR_NODE_OFFLINE_STICKY_PINNED, "detail": str(exc)},
            )
        finally:
            if should_close:
                await client.aclose()

        return Response(
            content=resp.content,
            status_code=resp.status_code,
            media_type=resp.headers.get("content-type", "application/json"),
        )

    @app.get("/v1/proxy/{node_id}/files/{filename:path}")
    async def proxy_download_file(node_id: str, filename: str, request: Request) -> Response:
        _require_mobile_jwt(request, allow_query_token=True)
        agent = hub.get_agent(node_id)
        if agent is None or not agent.agent_http_url:
            return JSONResponse(
                status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
                content={
                    "code": ERROR_NODE_OFFLINE_STICKY_PINNED,
                    "detail": f"Pinned node '{node_id}' is offline",
                },
            )

        fwd_headers = {"X-Agent-Token": cfg.agent_token}
        if "range" in request.headers:
            fwd_headers["Range"] = request.headers["range"]
        params = {k: v for k, v in request.query_params.items() if k != "token"}

        client, should_close = await _get_http_client()
        try:
            resp = await client.get(
                f"{agent.agent_http_url}/files/download/{filename}",
                params=params,
                headers=fwd_headers,
            )
        except httpx.TransportError as exc:
            return JSONResponse(
                status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
                content={"code": ERROR_NODE_OFFLINE_STICKY_PINNED, "detail": str(exc)},
            )
        finally:
            if should_close:
                await client.aclose()

        out_headers: dict[str, str] = {}
        for key in _PASSTHROUGH_DOWNLOAD_HEADERS:
            if key in resp.headers:
                out_headers[key] = resp.headers[key]
        return Response(
            content=resp.content,
            status_code=resp.status_code,
            headers=out_headers,
        )

    # ------------------------------------------------------------------
    # Live Screen Info, WebSocket Proxy & Full HTTP/WS UI Reverse-Proxy
    # ------------------------------------------------------------------
    async def _mark_human_takeover(account_id: str) -> None:
        updated = store.update_account_runtime(
            account_id,
            health_state=AccountHealthState.HUMAN_TAKEOVER,
        )
        if updated is not None:
            takeover_frame = make_frame(
                MuxFrameType.HEALTH_UPDATE,
                account_id=updated.account_id,
                node_id=updated.node_id,
                seq=updated.last_seq,
                payload={
                    "health_state": AccountHealthState.HUMAN_TAKEOVER.value,
                    "state": AccountHealthState.HUMAN_TAKEOVER.value,
                    "online": True,
                },
            )
            await hub.broadcast_to_account(updated.account_id, takeover_frame)

    async def _proxy_live_ws_subpath(
        node_id: str, subpath: str, websocket: WebSocket
    ) -> None:
        try:
            verify_mtls_header(
                websocket.headers.get("x-client-cert-dn"),
                required=cfg.require_mtls,
                allowed_dn_substrings=cfg.allowed_client_cert_dns,
            )
        except AuthError as exc:
            await websocket.close(code=4401, reason=str(exc))
            return

        token = (
            websocket.query_params.get("token")
            or extract_bearer_token(websocket.headers.get("authorization"))
            or ""
        ).strip()
        cookie_val = (websocket.cookies.get(LIVE_SESSION_COOKIE_NAME) or "").strip()

        auth_mode: Optional[str] = None
        if token:
            try:
                verify_jwt(token, cfg.jwt_secret)
                auth_mode = "jwt"
            except AuthError:
                if store.peek_takeover_token(token, expected_node_id=node_id) is not None:
                    auth_mode = "takeover"
                else:
                    await websocket.close(
                        code=4401, reason="Invalid, expired, or already-used token"
                    )
                    return
        elif cookie_val:
            try:
                verify_live_session_cookie(
                    cookie_val, expected_node_id=node_id, secret=cfg.jwt_secret
                )
                auth_mode = "cookie"
            except AuthError as exc:
                await websocket.close(code=4401, reason=str(exc))
                return
        else:
            await websocket.close(code=4401, reason="Missing auth token or live session cookie")
            return

        agent = hub.get_agent(node_id)
        if agent is None or not agent.agent_http_url:
            await websocket.close(code=4503, reason=ERROR_NODE_OFFLINE_STICKY_PINNED)
            return

        takeover_record = None
        if auth_mode == "takeover":
            try:
                takeover_record = store.verify_and_consume_takeover_token(
                    token, expected_node_id=node_id
                )
            except AuthError as exc:
                await websocket.close(code=4401, reason=str(exc))
                return

        await websocket.accept()

        if takeover_record is not None:
            await _mark_human_takeover(takeover_record.account_id)

        extra_qp = {k: v for k, v in websocket.query_params.items() if k != "token"}
        clean_sub = subpath.lstrip("/") or "ws"
        upstream_url = _to_ws_url(agent.agent_http_url, f"/live/{clean_sub}", extra_qp)

        try:
            async with websockets.connect(
                upstream_url,
                additional_headers={"X-Agent-Token": cfg.agent_token},
                open_timeout=cfg.proxy_timeout_seconds,
            ) as upstream:

                async def _client_to_upstream() -> None:
                    while True:
                        msg = await websocket.receive()
                        msg_type = msg.get("type")
                        if msg_type == "websocket.disconnect":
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
                done, pending = await asyncio.wait(
                    {t1, t2}, return_when=asyncio.FIRST_COMPLETED
                )
                for task in pending:
                    task.cancel()
                await asyncio.gather(*pending, return_exceptions=True)
                for task in done:
                    exc = task.exception()
                    if exc is not None and not isinstance(
                        exc, (WebSocketDisconnect, websockets.exceptions.ConnectionClosed)
                    ):
                        logger.debug("Live WS proxy task ended with: %s", exc)
        except Exception as exc:
            logger.warning("Live WS proxy to node %s/%s failed: %s", node_id, clean_sub, exc)
            try:
                await websocket.close(code=1011, reason="Upstream live stream error")
            except Exception:
                pass
        else:
            try:
                await websocket.close(code=1000)
            except Exception:
                pass

    async def _proxy_live_http(node_id: str, subpath: str, request: Request) -> Response:
        try:
            verify_mtls_header(
                request.headers.get("x-client-cert-dn"),
                required=cfg.require_mtls,
                allowed_dn_substrings=cfg.allowed_client_cert_dns,
            )
        except AuthError as exc:
            raise HTTPException(status_code=status.HTTP_401_UNAUTHORIZED, detail=str(exc)) from exc

        token = (
            extract_bearer_token(request.headers.get("authorization"))
            or request.query_params.get("token")
            or ""
        ).strip()
        cookie_val = (request.cookies.get(LIVE_SESSION_COOKIE_NAME) or "").strip()

        auth_mode: Optional[str] = None
        should_set_cookie = False
        subject = "live"

        if token:
            try:
                claims = verify_jwt(token, cfg.jwt_secret)
                auth_mode = "jwt"
                should_set_cookie = True
                subject = str(claims.get("sub", "mobile"))
            except AuthError:
                if store.peek_takeover_token(token, expected_node_id=node_id) is not None:
                    auth_mode = "takeover"
                    should_set_cookie = True

        if auth_mode is None and cookie_val:
            try:
                c_claims = verify_live_session_cookie(
                    cookie_val, expected_node_id=node_id, secret=cfg.jwt_secret
                )
                auth_mode = "cookie"
                should_set_cookie = False
                subject = str(c_claims.get("sub", "live"))
            except AuthError:
                pass

        if auth_mode is None:
            raise HTTPException(
                status_code=status.HTTP_401_UNAUTHORIZED,
                detail="Invalid or missing JWT, takeover token, or hub_live_sess cookie",
            )

        agent = hub.get_agent(node_id)
        if agent is None or not agent.agent_http_url:
            return JSONResponse(
                status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
                content={
                    "code": ERROR_NODE_OFFLINE_STICKY_PINNED,
                    "detail": f"Pinned node '{node_id}' is offline",
                },
            )

        if auth_mode == "takeover":
            try:
                takeover_record = store.verify_and_consume_takeover_token(
                    token, expected_node_id=node_id
                )
            except AuthError as exc:
                raise HTTPException(
                    status_code=status.HTTP_401_UNAUTHORIZED, detail=str(exc)
                ) from exc
            subject = f"takeover:{takeover_record.account_id}"
            await _mark_human_takeover(takeover_record.account_id)

        clean_sub = subpath.lstrip("/")
        upstream_path = f"/live/{clean_sub}" if clean_sub else "/live/"
        target_url = f"{agent.agent_http_url}{upstream_path}"
        params = [(k, v) for k, v in request.query_params.multi_items() if k != "token"]

        fwd_headers: dict[str, str] = {"X-Agent-Token": cfg.agent_token}
        for hdr in _LIVE_HTTP_FORWARD_REQUEST_HEADERS:
            if hdr in request.headers:
                fwd_headers[hdr] = request.headers[hdr]

        body = await request.body()
        client, should_close = await _get_http_client()
        try:
            resp = await client.request(
                request.method,
                target_url,
                params=params,
                content=body if body else None,
                headers=fwd_headers,
            )
        except httpx.TransportError as exc:
            return JSONResponse(
                status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
                content={"code": ERROR_NODE_OFFLINE_STICKY_PINNED, "detail": str(exc)},
            )
        finally:
            if should_close:
                await client.aclose()

        out_headers: dict[str, str] = {}
        for key in _LIVE_HTTP_PASSTHROUGH_RESPONSE_HEADERS:
            if key in resp.headers:
                out_headers[key] = resp.headers[key]
        if "location" in resp.headers:
            loc = resp.headers["location"]
            if loc.startswith("/live/"):
                loc = f"/v1/proxy/{node_id}/live/{loc[len('/live/'):]}"
            elif loc == "/live":
                loc = f"/v1/proxy/{node_id}/live/"
            out_headers["location"] = loc

        out = Response(
            content=resp.content,
            status_code=resp.status_code,
            headers=out_headers,
        )
        if should_set_cookie:
            signed_cookie = issue_live_session_cookie(
                node_id=node_id,
                secret=cfg.jwt_secret,
                ttl_seconds=LIVE_SESSION_DEFAULT_TTL_SECONDS,
                subject=subject,
            )
            out.set_cookie(
                key=LIVE_SESSION_COOKIE_NAME,
                value=signed_cookie,
                max_age=LIVE_SESSION_DEFAULT_TTL_SECONDS,
                path=f"/v1/proxy/{node_id}/live",
                httponly=True,
                samesite="lax",
            )
        return out

    @app.get("/v1/proxy/{node_id}/live/info")
    async def proxy_live_info(node_id: str, request: Request) -> Response:
        _require_jwt_or_peek_takeover(request, node_id)
        agent = hub.get_agent(node_id)
        if agent is None or not agent.agent_http_url:
            return JSONResponse(
                status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
                content={
                    "code": ERROR_NODE_OFFLINE_STICKY_PINNED,
                    "detail": f"Pinned node '{node_id}' is offline",
                },
            )

        client, should_close = await _get_http_client()
        try:
            resp = await client.get(
                f"{agent.agent_http_url}/live/info",
                headers={"X-Agent-Token": cfg.agent_token},
            )
        except httpx.TransportError as exc:
            return JSONResponse(
                status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
                content={"code": ERROR_NODE_OFFLINE_STICKY_PINNED, "detail": str(exc)},
            )
        finally:
            if should_close:
                await client.aclose()

        return Response(
            content=resp.content,
            status_code=resp.status_code,
            media_type=resp.headers.get("content-type", "application/json"),
        )

    @app.websocket("/v1/proxy/{node_id}/live/ws")
    async def proxy_live_ws(node_id: str, websocket: WebSocket) -> None:
        await _proxy_live_ws_subpath(node_id, "ws", websocket)

    @app.api_route("/v1/proxy/{node_id}/live", methods=_LIVE_HTTP_METHODS)
    async def proxy_live_root(node_id: str, request: Request) -> Response:
        return await _proxy_live_http(node_id, "", request)

    @app.api_route("/v1/proxy/{node_id}/live/{subpath:path}", methods=_LIVE_HTTP_METHODS)
    async def proxy_live_subpath(node_id: str, subpath: str, request: Request) -> Response:
        return await _proxy_live_http(node_id, subpath, request)

    @app.websocket("/v1/proxy/{node_id}/live/{subpath:path}")
    async def proxy_live_subpath_ws(
        node_id: str, subpath: str, websocket: WebSocket
    ) -> None:
        await _proxy_live_ws_subpath(node_id, subpath, websocket)

    # ------------------------------------------------------------------
    # Multiplexed Mobile & Agent WebSockets
    # ------------------------------------------------------------------
    @app.websocket("/v1/mobile/mux")
    async def mobile_mux_ws(websocket: WebSocket) -> None:
        await hub.handle_mobile_ws(websocket)

    @app.websocket("/v1/agent/stream")
    async def agent_stream_ws(websocket: WebSocket) -> None:
        await hub.handle_agent_ws(websocket)

    return app


app = create_control_plane_app()


def main() -> None:
    import uvicorn

    cfg = ControlPlaneConfig.from_env()
    uvicorn.run(
        "backend.control_plane.app:app",
        host=cfg.host,
        port=cfg.port,
        log_level="info",
    )


if __name__ == "__main__":
    main()
