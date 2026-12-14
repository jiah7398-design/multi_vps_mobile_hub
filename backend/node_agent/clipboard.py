"""Strictly single-account ScopedClipboard (never broadcasts cross-node)."""

from __future__ import annotations

import threading
from typing import Any, Optional

from ._protocol import now_ms


class ScopedClipboard:
    """In-node clipboard strictly bound to one `account_id`.

    Every read/write requires the caller to pass the exact matching `account_id`.
    Empty, wildcard (`*`), or mismatched account identifiers immediately raise `ValueError`.
    """

    def __init__(self, account_id: str, *, max_bytes: int = 1_048_576) -> None:
        if not isinstance(account_id, str):
            raise ValueError("account_id must be a non-empty string")
        cleaned = account_id.strip()
        if not cleaned or cleaned == "*" or "*" in cleaned:
            raise ValueError("account_id cannot be empty or wildcard '*'")
        self.account_id = cleaned
        self.max_bytes = int(max_bytes)
        self._lock = threading.Lock()
        self._text: str = ""
        self._mime_type: str = "text/plain"
        self._updated_at_ms: int = 0
        self._seq: int = 0

    def _validate_account_scope(self, account_id: Optional[str]) -> None:
        if account_id is None or not isinstance(account_id, str):
            raise ValueError("Clipboard operation requires an explicit string account_id")
        cleaned = account_id.strip()
        if not cleaned or cleaned == "*" or "*" in cleaned:
            raise ValueError("Clipboard wildcard '*' or empty account_id is strictly forbidden")
        if cleaned != self.account_id:
            raise ValueError(
                f"Cross-account clipboard access denied: requested '{cleaned}', bound to '{self.account_id}'"
            )

    def push(self, account_id: str, text: str, *, mime_type: str = "text/plain") -> dict[str, Any]:
        """Store clipboard content scoped strictly to `self.account_id`."""
        self._validate_account_scope(account_id)
        if not isinstance(text, str):
            raise ValueError("Clipboard text must be a string")
        encoded = text.encode("utf-8")
        if len(encoded) > self.max_bytes:
            raise ValueError(f"Clipboard payload exceeds maximum size of {self.max_bytes} bytes")

        with self._lock:
            self._text = text
            self._mime_type = (mime_type or "text/plain").strip() or "text/plain"
            self._updated_at_ms = now_ms()
            self._seq += 1
            return {
                "account_id": self.account_id,
                "text": self._text,
                "mime_type": self._mime_type,
                "updated_at_ms": self._updated_at_ms,
                "seq": self._seq,
                "direction": "push",
            }

    def pull(self, account_id: str) -> dict[str, Any]:
        """Retrieve clipboard content scoped strictly to `self.account_id`."""
        self._validate_account_scope(account_id)
        with self._lock:
            return {
                "account_id": self.account_id,
                "text": self._text,
                "mime_type": self._mime_type,
                "updated_at_ms": self._updated_at_ms,
                "seq": self._seq,
                "direction": "pull",
            }

    def clear(self, account_id: str) -> dict[str, Any]:
        """Clear clipboard content scoped strictly to `self.account_id`."""
        return self.push(account_id, "")

    def set_text(self, account_id: str, text: str) -> dict[str, Any]:
        """Alias for `push(account_id, text)`."""
        return self.push(account_id, text)

    def get_text(self, account_id: str) -> str:
        """Convenience reader returning only the text after validating scope."""
        return str(self.pull(account_id)["text"])
