"""HMAC-SHA256 JWT, 300s single-use takeover tokens, and optional mTLS DN verification."""

from __future__ import annotations

import base64
import hashlib
import hmac
import json
import secrets
import threading
import time
from dataclasses import dataclass
from typing import Any, Optional, Sequence


class AuthError(ValueError):
    """Raised when JWT, takeover token, agent token, or mTLS verification fails."""


def _b64url_encode(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")


def _b64url_decode(segment: str) -> bytes:
    padding = "=" * (-len(segment) % 4)
    try:
        return base64.urlsafe_b64decode((segment + padding).encode("ascii"))
    except Exception as exc:
        raise AuthError("Malformed base64url segment") from exc


def issue_jwt(
    subject: str,
    secret: str,
    *,
    expires_in: int = 86400,
    extra_claims: Optional[dict[str, Any]] = None,
    now: Optional[int] = None,
) -> str:
    """Issue a compact HS256 JWT without external dependencies."""
    if not secret:
        raise ValueError("JWT secret must be non-empty")
    issued_at = int(time.time()) if now is None else int(now)
    header = {"alg": "HS256", "typ": "JWT"}
    payload: dict[str, Any] = {
        "sub": subject,
        "iat": issued_at,
        "exp": issued_at + int(expires_in),
    }
    if extra_claims:
        payload.update(extra_claims)

    header_b64 = _b64url_encode(
        json.dumps(header, separators=(",", ":"), sort_keys=True).encode("utf-8")
    )
    payload_b64 = _b64url_encode(
        json.dumps(payload, separators=(",", ":"), sort_keys=True).encode("utf-8")
    )
    signing_input = f"{header_b64}.{payload_b64}".encode("ascii")
    signature = hmac.new(secret.encode("utf-8"), signing_input, hashlib.sha256).digest()
    return f"{header_b64}.{payload_b64}.{_b64url_encode(signature)}"


def verify_jwt(
    token: str,
    secret: str,
    *,
    now: Optional[int] = None,
    leeway_seconds: int = 5,
) -> dict[str, Any]:
    """Verify an HS256 JWT signature and expiration, returning its decoded claims."""
    if not token or not secret:
        raise AuthError("Missing JWT token or secret")
    parts = token.split(".")
    if len(parts) != 3:
        raise AuthError("Invalid JWT format")

    header_b64, payload_b64, sig_b64 = parts
    try:
        header = json.loads(_b64url_decode(header_b64).decode("utf-8"))
        payload = json.loads(_b64url_decode(payload_b64).decode("utf-8"))
    except AuthError:
        raise
    except Exception as exc:
        raise AuthError("Invalid JWT JSON payload") from exc

    if not isinstance(header, dict) or header.get("alg") != "HS256":
        raise AuthError("Unsupported JWT algorithm")
    if not isinstance(payload, dict):
        raise AuthError("JWT payload must be a JSON object")

    signing_input = f"{header_b64}.{payload_b64}".encode("ascii")
    expected_sig = hmac.new(secret.encode("utf-8"), signing_input, hashlib.sha256).digest()
    actual_sig = _b64url_decode(sig_b64)
    if not hmac.compare_digest(expected_sig, actual_sig):
        raise AuthError("Invalid JWT signature")

    current = int(time.time()) if now is None else int(now)
    exp = payload.get("exp")
    if exp is not None:
        if not isinstance(exp, (int, float)) or current > int(exp) + leeway_seconds:
            raise AuthError("JWT has expired")
    nbf = payload.get("nbf")
    if nbf is not None:
        if not isinstance(nbf, (int, float)) or current + leeway_seconds < int(nbf):
            raise AuthError("JWT is not yet valid")
    return payload


def extract_bearer_token(authorization: Optional[str]) -> Optional[str]:
    """Extract token from an HTTP Authorization: Bearer <token> header."""
    if not authorization:
        return None
    parts = authorization.strip().split(None, 1)
    if len(parts) == 2 and parts[0].lower() == "bearer" and parts[1].strip():
        return parts[1].strip()
    return None


def verify_mtls_header(
    client_cert_dn: Optional[str],
    *,
    required: bool = False,
    allowed_dn_substrings: Optional[Sequence[str]] = None,
) -> Optional[str]:
    """Validate optional Caddy-forwarded X-Client-Cert-DN header for client mTLS."""
    dn = (client_cert_dn or "").strip()
    if not dn:
        if required:
            raise AuthError("Missing required X-Client-Cert-DN client mTLS header")
        return None

    allowed = [item.strip() for item in (allowed_dn_substrings or ()) if item and item.strip()]
    if allowed and not any(pattern in dn for pattern in allowed):
        raise AuthError("Client certificate DN is not authorized")
    return dn


LIVE_SESSION_COOKIE_NAME = "hub_live_sess"
LIVE_SESSION_DEFAULT_TTL_SECONDS = 900


def issue_live_session_cookie(
    node_id: str,
    secret: str,
    *,
    ttl_seconds: int = LIVE_SESSION_DEFAULT_TTL_SECONDS,
    subject: str = "live",
    now: Optional[int] = None,
) -> str:
    """Issue a 15-minute HMAC-SHA256 signed session cookie scoped strictly to node_id."""
    cleaned_node = (node_id or "").strip()
    if not cleaned_node or cleaned_node == "*":
        raise ValueError("node_id must be a single explicit node identifier")
    if not secret:
        raise ValueError("secret must be non-empty")

    issued_at = int(time.time()) if now is None else int(now)
    payload = {
        "node_id": cleaned_node,
        "sub": subject,
        "iat": issued_at,
        "exp": issued_at + int(ttl_seconds),
    }
    payload_b64 = _b64url_encode(
        json.dumps(payload, separators=(",", ":"), sort_keys=True).encode("utf-8")
    )
    signing_input = f"{LIVE_SESSION_COOKIE_NAME}.{payload_b64}".encode("ascii")
    sig = hmac.new(secret.encode("utf-8"), signing_input, hashlib.sha256).digest()
    return f"{payload_b64}.{_b64url_encode(sig)}"


def verify_live_session_cookie(
    cookie_value: str,
    *,
    expected_node_id: str,
    secret: str,
    now: Optional[int] = None,
    leeway_seconds: int = 2,
) -> dict[str, Any]:
    """Verify an HMAC-SHA256 hub_live_sess cookie scoped to expected_node_id."""
    if not cookie_value or not secret or not expected_node_id:
        raise AuthError("Missing live session cookie, node_id, or secret")
    parts = cookie_value.strip().split(".")
    if len(parts) != 2:
        raise AuthError("Invalid live session cookie format")

    payload_b64, sig_b64 = parts
    signing_input = f"{LIVE_SESSION_COOKIE_NAME}.{payload_b64}".encode("ascii")
    expected_sig = hmac.new(secret.encode("utf-8"), signing_input, hashlib.sha256).digest()
    actual_sig = _b64url_decode(sig_b64)
    if not hmac.compare_digest(expected_sig, actual_sig):
        raise AuthError("Invalid live session cookie signature")

    try:
        payload = json.loads(_b64url_decode(payload_b64).decode("utf-8"))
    except AuthError:
        raise
    except Exception as exc:
        raise AuthError("Invalid live session cookie payload") from exc

    if not isinstance(payload, dict):
        raise AuthError("Live session cookie payload must be a JSON object")
    if payload.get("node_id") != expected_node_id:
        raise AuthError("Live session cookie does not match target node_id")

    current = int(time.time()) if now is None else int(now)
    exp = payload.get("exp")
    if not isinstance(exp, (int, float)) or current > int(exp) + leeway_seconds:
        raise AuthError("Live session cookie has expired")
    return payload


@dataclass
class TakeoverTokenRecord:
    token: str
    account_id: str
    node_id: str
    created_at: float
    expires_at: float
    used: bool = False

    @property
    def ttl_remaining(self) -> int:
        return max(0, int(self.expires_at - time.time()))


class TakeoverTokenStore:
    """Thread-safe 300-second single-use takeover token store."""

    def __init__(self, default_ttl_seconds: int = 300) -> None:
        self.default_ttl_seconds = default_ttl_seconds
        self._lock = threading.Lock()
        self._tokens: dict[str, TakeoverTokenRecord] = {}

    def issue(
        self,
        account_id: str,
        node_id: str,
        *,
        ttl_seconds: Optional[int] = None,
        now: Optional[float] = None,
    ) -> TakeoverTokenRecord:
        if not account_id or not node_id:
            raise ValueError("account_id and node_id are required")
        ttl = self.default_ttl_seconds if ttl_seconds is None else int(ttl_seconds)
        current = time.time() if now is None else float(now)
        token = secrets.token_urlsafe(32)
        record = TakeoverTokenRecord(
            token=token,
            account_id=account_id,
            node_id=node_id,
            created_at=current,
            expires_at=current + ttl,
            used=False,
        )
        with self._lock:
            self._prune_expired_locked(current)
            self._tokens[token] = record
        return record

    def register(self, record: TakeoverTokenRecord) -> None:
        """Register an existing record (e.g., hydrated from persistent storage)."""
        with self._lock:
            self._tokens[record.token] = record

    def peek(self, token: str, *, now: Optional[float] = None) -> Optional[TakeoverTokenRecord]:
        current = time.time() if now is None else float(now)
        with self._lock:
            rec = self._tokens.get(token)
            if rec is None or rec.used or current > rec.expires_at:
                return None
            return rec

    def verify_and_consume(
        self,
        token: str,
        *,
        expected_node_id: Optional[str] = None,
        expected_account_id: Optional[str] = None,
        now: Optional[float] = None,
    ) -> TakeoverTokenRecord:
        """Atomically validate and consume a single-use takeover token."""
        if not token:
            raise AuthError("Missing takeover token")
        current = time.time() if now is None else float(now)
        with self._lock:
            rec = self._tokens.get(token)
            if rec is None:
                raise AuthError("Unknown takeover token")
            if rec.used:
                raise AuthError("Takeover token has already been used")
            if current > rec.expires_at:
                del self._tokens[token]
                raise AuthError("Takeover token has expired")
            if expected_node_id is not None and rec.node_id != expected_node_id:
                raise AuthError("Takeover token does not match target node")
            if expected_account_id is not None and rec.account_id != expected_account_id:
                raise AuthError("Takeover token does not match target account")
            rec.used = True
            return rec

    def _prune_expired_locked(self, current: float) -> None:
        expired = [tok for tok, rec in self._tokens.items() if current > rec.expires_at]
        for tok in expired:
            self._tokens.pop(tok, None)
