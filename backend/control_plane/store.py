"""SQLite persistence layer for the Control Plane.

Enforces strict 1:1 UNIQUE(account_id) and UNIQUE(node_id) Sticky Pinning,
stores monotonic per-account message logs for <100ms delta cursor replay,
tracks offline-staged tus 1.0.0 uploads, and persists single-use takeover tokens.
Always closes SQLite connections cleanly on shutdown for Windows safety.
"""

from __future__ import annotations

import json
import secrets
import sqlite3
import threading
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Optional

from backend.shared.auth import AuthError, TakeoverTokenRecord
from backend.shared.protocol import (
    AccountCreateRequest,
    AccountHealthState,
    AccountNodeSummary,
    LiveEngineType,
    MuxFrame,
    PlatformType,
    TierType,
    now_ms,
)


class StickyPinningConflictError(ValueError):
    """Raised when an operation violates 1:1 account_id <-> node_id Sticky Pinning."""


@dataclass
class StagedTusUpload:
    upload_id: str
    node_id: str
    account_id: Optional[str]
    filename: str
    upload_length: int
    upload_offset: int
    upload_metadata: str
    local_path: str
    completed: bool
    flushed: bool
    created_at_ms: int
    updated_at_ms: int


class ControlPlaneStore:
    """Thread-safe SQLite store with explicit lifecycle close() for Windows."""

    def __init__(self, db_path: str) -> None:
        self.db_path = db_path
        self._lock = threading.RLock()
        self._conn: Optional[sqlite3.Connection] = None

    def open(self) -> sqlite3.Connection:
        """Open SQLite connection and initialize schema if not already open."""
        with self._lock:
            if self._conn is not None:
                return self._conn
            if self.db_path != ":memory:":
                Path(self.db_path).expanduser().resolve().parent.mkdir(parents=True, exist_ok=True)
            conn = sqlite3.connect(self.db_path, check_same_thread=False)
            conn.row_factory = sqlite3.Row
            self._conn = conn
            self._configure_pragmas(conn)
            self._init_schema(conn)
            return conn

    def _ensure_conn(self) -> sqlite3.Connection:
        if self._conn is None:
            return self.open()
        return self._conn

    def _configure_pragmas(self, conn: sqlite3.Connection) -> None:
        cur = conn.cursor()
        if self.db_path != ":memory:":
            cur.execute("PRAGMA journal_mode=WAL;")
        cur.execute("PRAGMA synchronous=NORMAL;")
        cur.execute("PRAGMA foreign_keys=ON;")
        conn.commit()

    def _init_schema(self, conn: sqlite3.Connection) -> None:
        conn.executescript(
            """
            CREATE TABLE IF NOT EXISTS accounts (
                account_id TEXT PRIMARY KEY NOT NULL,
                node_id TEXT UNIQUE NOT NULL,
                alias TEXT NOT NULL,
                platform TEXT NOT NULL,
                tier TEXT NOT NULL,
                region TEXT NOT NULL DEFAULT '',
                egress_ip_masked TEXT NOT NULL DEFAULT '',
                accent_hex TEXT NOT NULL DEFAULT '#3B82F6',
                health_state TEXT NOT NULL DEFAULT 'OFFLINE',
                latency_ms INTEGER NOT NULL DEFAULT 0,
                online INTEGER NOT NULL DEFAULT 0,
                last_seq INTEGER NOT NULL DEFAULT 0,
                cpu_percent REAL NOT NULL DEFAULT 0.0,
                ram_used_mb INTEGER NOT NULL DEFAULT 0,
                ram_total_mb INTEGER NOT NULL DEFAULT 0,
                live_engine TEXT NOT NULL DEFAULT 'none',
                created_at_ms INTEGER NOT NULL,
                updated_at_ms INTEGER NOT NULL
            );

            CREATE TABLE IF NOT EXISTS message_log (
                account_id TEXT NOT NULL,
                seq INTEGER NOT NULL,
                frame_id TEXT NOT NULL,
                frame_type TEXT NOT NULL,
                frame_json TEXT NOT NULL,
                timestamp_ms INTEGER NOT NULL,
                PRIMARY KEY (account_id, seq)
            );

            CREATE INDEX IF NOT EXISTS idx_message_log_account_seq
                ON message_log (account_id, seq);

            CREATE TABLE IF NOT EXISTS staged_tus_uploads (
                upload_id TEXT PRIMARY KEY NOT NULL,
                node_id TEXT NOT NULL,
                account_id TEXT,
                filename TEXT NOT NULL,
                upload_length INTEGER NOT NULL,
                upload_offset INTEGER NOT NULL DEFAULT 0,
                upload_metadata TEXT NOT NULL DEFAULT '',
                local_path TEXT NOT NULL,
                completed INTEGER NOT NULL DEFAULT 0,
                flushed INTEGER NOT NULL DEFAULT 0,
                created_at_ms INTEGER NOT NULL,
                updated_at_ms INTEGER NOT NULL
            );

            CREATE INDEX IF NOT EXISTS idx_staged_tus_node_pending
                ON staged_tus_uploads (node_id, completed, flushed);

            CREATE TABLE IF NOT EXISTS takeover_tokens (
                token TEXT PRIMARY KEY NOT NULL,
                account_id TEXT NOT NULL,
                node_id TEXT NOT NULL,
                created_at REAL NOT NULL,
                expires_at REAL NOT NULL,
                used INTEGER NOT NULL DEFAULT 0
            );

            CREATE INDEX IF NOT EXISTS idx_takeover_tokens_expires
                ON takeover_tokens (expires_at);
            """
        )
        conn.commit()

    def close(self) -> None:
        """Flush WAL and close SQLite connection cleanly (critical on Windows)."""
        with self._lock:
            conn = self._conn
            if conn is None:
                return
            self._conn = None
            try:
                conn.commit()
            except Exception:
                pass
            if self.db_path != ":memory:":
                try:
                    conn.execute("PRAGMA wal_checkpoint(TRUNCATE);")
                except Exception:
                    pass
            try:
                conn.close()
            except Exception:
                pass

    @staticmethod
    def _row_to_account(row: sqlite3.Row) -> AccountNodeSummary:
        return AccountNodeSummary(
            account_id=row["account_id"],
            alias=row["alias"],
            platform=PlatformType(row["platform"]),
            tier=TierType(row["tier"]),
            node_id=row["node_id"],
            region=row["region"],
            egress_ip_masked=row["egress_ip_masked"],
            accent_hex=row["accent_hex"],
            health_state=AccountHealthState(row["health_state"]),
            latency_ms=int(row["latency_ms"]),
            online=bool(row["online"]),
            last_seq=int(row["last_seq"]),
            cpu_percent=float(row["cpu_percent"]),
            ram_used_mb=int(row["ram_used_mb"]),
            ram_total_mb=int(row["ram_total_mb"]),
            live_engine=LiveEngineType(row["live_engine"]),
        )

    @staticmethod
    def _row_to_staged_upload(row: sqlite3.Row) -> StagedTusUpload:
        return StagedTusUpload(
            upload_id=row["upload_id"],
            node_id=row["node_id"],
            account_id=row["account_id"],
            filename=row["filename"],
            upload_length=int(row["upload_length"]),
            upload_offset=int(row["upload_offset"]),
            upload_metadata=row["upload_metadata"],
            local_path=row["local_path"],
            completed=bool(row["completed"]),
            flushed=bool(row["flushed"]),
            created_at_ms=int(row["created_at_ms"]),
            updated_at_ms=int(row["updated_at_ms"]),
        )

    # ------------------------------------------------------------------
    # Accounts (strict 1:1 UNIQUE(account_id) & UNIQUE(node_id))
    # ------------------------------------------------------------------
    def create_account(self, req: AccountCreateRequest) -> AccountNodeSummary:
        ts = now_ms()
        with self._lock:
            conn = self._ensure_conn()
            existing_acc = conn.execute(
                "SELECT account_id, node_id FROM accounts WHERE account_id = ?",
                (req.account_id,),
            ).fetchone()
            if existing_acc is not None:
                raise StickyPinningConflictError(
                    f"Sticky Pinning conflict: account_id '{req.account_id}' is already bound "
                    f"to node_id '{existing_acc['node_id']}'."
                )

            existing_node = conn.execute(
                "SELECT account_id, node_id FROM accounts WHERE node_id = ?",
                (req.node_id,),
            ).fetchone()
            if existing_node is not None:
                raise StickyPinningConflictError(
                    f"Sticky Pinning conflict: node_id '{req.node_id}' is already bound "
                    f"to account_id '{existing_node['account_id']}'."
                )

            try:
                conn.execute(
                    """
                    INSERT INTO accounts (
                        account_id, node_id, alias, platform, tier, region,
                        egress_ip_masked, accent_hex, health_state, latency_ms,
                        online, last_seq, cpu_percent, ram_used_mb, ram_total_mb,
                        live_engine, created_at_ms, updated_at_ms
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    (
                        req.account_id,
                        req.node_id,
                        req.alias,
                        req.platform.value,
                        req.tier.value,
                        req.region,
                        req.egress_ip_masked,
                        req.accent_hex,
                        req.health_state.value,
                        req.latency_ms,
                        int(req.online),
                        req.last_seq,
                        req.cpu_percent,
                        req.ram_used_mb,
                        req.ram_total_mb,
                        req.live_engine.value,
                        ts,
                        ts,
                    ),
                )
                conn.commit()
            except sqlite3.IntegrityError as exc:
                conn.rollback()
                raise StickyPinningConflictError(
                    f"Sticky Pinning uniqueness constraint violated: {exc}"
                ) from exc

            row = conn.execute(
                "SELECT * FROM accounts WHERE account_id = ?", (req.account_id,)
            ).fetchone()
            assert row is not None
            return self._row_to_account(row)

    def ensure_agent_binding(
        self,
        *,
        account_id: str,
        node_id: str,
        alias: Optional[str] = None,
        platform: Optional[str] = None,
        tier: Optional[str] = None,
        region: str = "",
        egress_ip_masked: str = "",
        accent_hex: str = "#3B82F6",
        live_engine: Optional[str] = None,
    ) -> AccountNodeSummary:
        """Verify 1:1 Sticky Pinning when an agent connects, auto-registering only if unbound."""
        with self._lock:
            conn = self._ensure_conn()
            by_acc = conn.execute(
                "SELECT * FROM accounts WHERE account_id = ?", (account_id,)
            ).fetchone()
            by_node = conn.execute(
                "SELECT * FROM accounts WHERE node_id = ?", (node_id,)
            ).fetchone()

            if by_acc is not None and by_acc["node_id"] != node_id:
                raise StickyPinningConflictError(
                    f"Account '{account_id}' is strictly pinned to node '{by_acc['node_id']}', "
                    f"cannot accept connection from node '{node_id}'."
                )
            if by_node is not None and by_node["account_id"] != account_id:
                raise StickyPinningConflictError(
                    f"Node '{node_id}' is strictly pinned to account '{by_node['account_id']}', "
                    f"cannot accept connection for account '{account_id}'."
                )

            if by_acc is not None:
                return self._row_to_account(by_acc)

            resolved_platform = PlatformType(platform) if platform else PlatformType.WEB_APP
            resolved_tier = TierType(tier) if tier else TierType.TIER1_RPC
            resolved_engine = LiveEngineType(live_engine) if live_engine else LiveEngineType.NONE
            req = AccountCreateRequest(
                account_id=account_id,
                node_id=node_id,
                alias=alias or account_id,
                platform=resolved_platform,
                tier=resolved_tier,
                region=region,
                egress_ip_masked=egress_ip_masked,
                accent_hex=accent_hex,
                health_state=AccountHealthState.ACTIVE,
                online=True,
                live_engine=resolved_engine,
            )
            return self.create_account(req)

    def list_accounts(self) -> list[AccountNodeSummary]:
        with self._lock:
            conn = self._ensure_conn()
            rows = conn.execute(
                "SELECT * FROM accounts ORDER BY created_at_ms ASC, account_id ASC"
            ).fetchall()
            return [self._row_to_account(row) for row in rows]

    def get_account(self, account_id: str) -> Optional[AccountNodeSummary]:
        with self._lock:
            conn = self._ensure_conn()
            row = conn.execute(
                "SELECT * FROM accounts WHERE account_id = ?", (account_id,)
            ).fetchone()
            return self._row_to_account(row) if row is not None else None

    def get_account_by_node(self, node_id: str) -> Optional[AccountNodeSummary]:
        with self._lock:
            conn = self._ensure_conn()
            row = conn.execute(
                "SELECT * FROM accounts WHERE node_id = ?", (node_id,)
            ).fetchone()
            return self._row_to_account(row) if row is not None else None

    def update_account_runtime(
        self,
        account_id: str,
        *,
        online: Optional[bool] = None,
        health_state: Optional[AccountHealthState | str] = None,
        latency_ms: Optional[int] = None,
        cpu_percent: Optional[float] = None,
        ram_used_mb: Optional[int] = None,
        ram_total_mb: Optional[int] = None,
        live_engine: Optional[LiveEngineType | str] = None,
        region: Optional[str] = None,
        egress_ip_masked: Optional[str] = None,
        alias: Optional[str] = None,
    ) -> Optional[AccountNodeSummary]:
        updates: list[str] = []
        params: list[Any] = []

        if online is not None:
            updates.append("online = ?")
            params.append(int(online))
        if health_state is not None:
            hs = (
                health_state.value
                if isinstance(health_state, AccountHealthState)
                else AccountHealthState(str(health_state)).value
            )
            updates.append("health_state = ?")
            params.append(hs)
        if latency_ms is not None:
            updates.append("latency_ms = ?")
            params.append(int(latency_ms))
        if cpu_percent is not None:
            updates.append("cpu_percent = ?")
            params.append(float(cpu_percent))
        if ram_used_mb is not None:
            updates.append("ram_used_mb = ?")
            params.append(int(ram_used_mb))
        if ram_total_mb is not None:
            updates.append("ram_total_mb = ?")
            params.append(int(ram_total_mb))
        if live_engine is not None:
            le = (
                live_engine.value
                if isinstance(live_engine, LiveEngineType)
                else LiveEngineType(str(live_engine)).value
            )
            updates.append("live_engine = ?")
            params.append(le)
        if region is not None:
            updates.append("region = ?")
            params.append(region)
        if egress_ip_masked is not None:
            updates.append("egress_ip_masked = ?")
            params.append(egress_ip_masked)
        if alias is not None:
            updates.append("alias = ?")
            params.append(alias)

        if not updates:
            return self.get_account(account_id)

        updates.append("updated_at_ms = ?")
        params.append(now_ms())
        params.append(account_id)

        with self._lock:
            conn = self._ensure_conn()
            conn.execute(
                f"UPDATE accounts SET {', '.join(updates)} WHERE account_id = ?",
                params,
            )
            conn.commit()
            return self.get_account(account_id)

    # ------------------------------------------------------------------
    # Message Log & Delta Cursor Replay (<100ms)
    # ------------------------------------------------------------------
    def append_frame(self, account_id: str, frame: MuxFrame) -> MuxFrame:
        """Persist frame with strictly monotonic per-account seq."""
        with self._lock:
            conn = self._ensure_conn()
            acc_row = conn.execute(
                "SELECT last_seq FROM accounts WHERE account_id = ?", (account_id,)
            ).fetchone()
            max_log_row = conn.execute(
                "SELECT COALESCE(MAX(seq), 0) AS max_seq FROM message_log WHERE account_id = ?",
                (account_id,),
            ).fetchone()
            base_seq = max(
                int(acc_row["last_seq"]) if acc_row is not None else 0,
                int(max_log_row["max_seq"]) if max_log_row is not None else 0,
            )
            next_seq = base_seq + 1
            stored_frame = frame.model_copy(update={"account_id": account_id, "seq": next_seq})
            frame_json = stored_frame.model_dump_json()

            conn.execute(
                """
                INSERT INTO message_log (account_id, seq, frame_id, frame_type, frame_json, timestamp_ms)
                VALUES (?, ?, ?, ?, ?, ?)
                """,
                (
                    account_id,
                    next_seq,
                    stored_frame.frame_id,
                    stored_frame.type,
                    frame_json,
                    stored_frame.timestamp_ms,
                ),
            )
            if acc_row is not None:
                conn.execute(
                    "UPDATE accounts SET last_seq = ?, updated_at_ms = ? WHERE account_id = ?",
                    (next_seq, now_ms(), account_id),
                )
            conn.commit()
            return stored_frame

    def get_frames_since(
        self, account_id: str, *, since_seq: int = 0, limit: int = 500
    ) -> list[dict[str, Any]]:
        """Return persisted frames with seq > since_seq in ascending seq order."""
        with self._lock:
            conn = self._ensure_conn()
            rows = conn.execute(
                """
                SELECT frame_json FROM message_log
                WHERE account_id = ? AND seq > ?
                ORDER BY seq ASC
                LIMIT ?
                """,
                (account_id, int(since_seq), int(limit)),
            ).fetchall()
            return [json.loads(row["frame_json"]) for row in rows]

    # ------------------------------------------------------------------
    # Offline-Staged tus 1.0.0 Upload Records
    # ------------------------------------------------------------------
    def create_staged_upload(
        self,
        *,
        upload_id: str,
        node_id: str,
        account_id: Optional[str],
        filename: str,
        upload_length: int,
        upload_metadata: str,
        local_path: str,
        upload_offset: int = 0,
    ) -> StagedTusUpload:
        ts = now_ms()
        completed = 1 if upload_offset >= upload_length else 0
        with self._lock:
            conn = self._ensure_conn()
            conn.execute(
                """
                INSERT INTO staged_tus_uploads (
                    upload_id, node_id, account_id, filename, upload_length,
                    upload_offset, upload_metadata, local_path, completed,
                    flushed, created_at_ms, updated_at_ms
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 0, ?, ?)
                """,
                (
                    upload_id,
                    node_id,
                    account_id,
                    filename,
                    int(upload_length),
                    int(upload_offset),
                    upload_metadata,
                    local_path,
                    completed,
                    ts,
                    ts,
                ),
            )
            conn.commit()
            rec = self.get_staged_upload(upload_id)
            assert rec is not None
            return rec

    def get_staged_upload(self, upload_id: str) -> Optional[StagedTusUpload]:
        with self._lock:
            conn = self._ensure_conn()
            row = conn.execute(
                "SELECT * FROM staged_tus_uploads WHERE upload_id = ?", (upload_id,)
            ).fetchone()
            return self._row_to_staged_upload(row) if row is not None else None

    def update_staged_upload_offset(
        self, upload_id: str, new_offset: int
    ) -> Optional[StagedTusUpload]:
        with self._lock:
            conn = self._ensure_conn()
            row = conn.execute(
                "SELECT upload_length FROM staged_tus_uploads WHERE upload_id = ?",
                (upload_id,),
            ).fetchone()
            if row is None:
                return None
            completed = 1 if int(new_offset) >= int(row["upload_length"]) else 0
            conn.execute(
                """
                UPDATE staged_tus_uploads
                SET upload_offset = ?, completed = ?, updated_at_ms = ?
                WHERE upload_id = ?
                """,
                (int(new_offset), completed, now_ms(), upload_id),
            )
            conn.commit()
            return self.get_staged_upload(upload_id)

    def list_pending_staged_uploads(self, node_id: str) -> list[StagedTusUpload]:
        with self._lock:
            conn = self._ensure_conn()
            rows = conn.execute(
                """
                SELECT * FROM staged_tus_uploads
                WHERE node_id = ? AND completed = 1 AND flushed = 0
                ORDER BY created_at_ms ASC
                """,
                (node_id,),
            ).fetchall()
            return [self._row_to_staged_upload(row) for row in rows]

    def mark_staged_upload_flushed(self, upload_id: str) -> None:
        with self._lock:
            conn = self._ensure_conn()
            conn.execute(
                """
                UPDATE staged_tus_uploads
                SET flushed = 1, updated_at_ms = ?
                WHERE upload_id = ?
                """,
                (now_ms(), upload_id),
            )
            conn.commit()

    # ------------------------------------------------------------------
    # Single-Use 300s Takeover Tokens (SQLite-backed)
    # ------------------------------------------------------------------
    def issue_takeover_token(
        self,
        account_id: str,
        node_id: str,
        *,
        ttl_seconds: int = 300,
        now: Optional[float] = None,
    ) -> TakeoverTokenRecord:
        current = time.time() if now is None else float(now)
        token = secrets.token_urlsafe(32)
        record = TakeoverTokenRecord(
            token=token,
            account_id=account_id,
            node_id=node_id,
            created_at=current,
            expires_at=current + int(ttl_seconds),
            used=False,
        )
        with self._lock:
            conn = self._ensure_conn()
            conn.execute(
                "DELETE FROM takeover_tokens WHERE expires_at < ?",
                (current - 3600,),
            )
            conn.execute(
                """
                INSERT INTO takeover_tokens (token, account_id, node_id, created_at, expires_at, used)
                VALUES (?, ?, ?, ?, ?, 0)
                """,
                (
                    record.token,
                    record.account_id,
                    record.node_id,
                    record.created_at,
                    record.expires_at,
                ),
            )
            conn.commit()
        return record

    def peek_takeover_token(
        self,
        token: str,
        *,
        expected_node_id: Optional[str] = None,
        now: Optional[float] = None,
    ) -> Optional[TakeoverTokenRecord]:
        if not token:
            return None
        current = time.time() if now is None else float(now)
        with self._lock:
            conn = self._ensure_conn()
            row = conn.execute(
                "SELECT * FROM takeover_tokens WHERE token = ?", (token,)
            ).fetchone()
            if row is None or bool(row["used"]) or current > float(row["expires_at"]):
                return None
            if expected_node_id is not None and row["node_id"] != expected_node_id:
                return None
            return TakeoverTokenRecord(
                token=row["token"],
                account_id=row["account_id"],
                node_id=row["node_id"],
                created_at=float(row["created_at"]),
                expires_at=float(row["expires_at"]),
                used=bool(row["used"]),
            )

    def verify_and_consume_takeover_token(
        self,
        token: str,
        *,
        expected_node_id: Optional[str] = None,
        expected_account_id: Optional[str] = None,
        now: Optional[float] = None,
    ) -> TakeoverTokenRecord:
        if not token:
            raise AuthError("Missing takeover token")
        current = time.time() if now is None else float(now)
        with self._lock:
            conn = self._ensure_conn()
            row = conn.execute(
                "SELECT * FROM takeover_tokens WHERE token = ?", (token,)
            ).fetchone()
            if row is None:
                raise AuthError("Unknown takeover token")
            if bool(row["used"]):
                raise AuthError("Takeover token has already been used")
            if current > float(row["expires_at"]):
                conn.execute("DELETE FROM takeover_tokens WHERE token = ?", (token,))
                conn.commit()
                raise AuthError("Takeover token has expired")
            if expected_node_id is not None and row["node_id"] != expected_node_id:
                raise AuthError("Takeover token does not match target node")
            if expected_account_id is not None and row["account_id"] != expected_account_id:
                raise AuthError("Takeover token does not match target account")

            cur = conn.execute(
                "UPDATE takeover_tokens SET used = 1 WHERE token = ? AND used = 0",
                (token,),
            )
            conn.commit()
            if cur.rowcount != 1:
                raise AuthError("Takeover token has already been used")

            return TakeoverTokenRecord(
                token=row["token"],
                account_id=row["account_id"],
                node_id=row["node_id"],
                created_at=float(row["created_at"]),
                expires_at=float(row["expires_at"]),
                used=True,
            )
