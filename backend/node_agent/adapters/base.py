"""Abstract AppAdapter interface shared across Tier 1, Tier 2, and Tier 3 adapters."""

from __future__ import annotations

from abc import ABC, abstractmethod
from pathlib import Path
from typing import Any, AsyncIterator, Optional

from ..config import NodeAgentConfig
from ..profile_lock import ProfileLock


class ChallengeDetectedError(RuntimeError):
    """Raised when an upstream platform returns 401/403/429 or a login/verification challenge.

    Callers MUST circuit-break immediately to PAUSED_AWAITING_HUMAN and route to human takeover
    via live visual UI (never auto-retry or attempt automated challenge bypass).
    """

    def __init__(
        self,
        reason: str,
        *,
        status_code: Optional[int] = None,
        redirect_url: Optional[str] = None,
    ) -> None:
        super().__init__(reason)
        self.reason = reason
        self.status_code = status_code
        self.redirect_url = redirect_url


class AppAdapter(ABC):
    """Base contract for platform adapters running inside a Per-VPS Node-Agent."""

    def __init__(self, config: NodeAgentConfig, profile_lock: ProfileLock) -> None:
        self.config = config
        self.profile_lock = profile_lock
        self._simulated_challenge: Optional[dict[str, Any]] = None
        self._live_active: bool = False
        self._live_fps: int = 20
        self._live_quality: str = "medium"

    @property
    def live_active(self) -> bool:
        return self._live_active

    def simulate_challenge(
        self,
        reason: str = "Simulated upstream 401 authentication challenge",
        *,
        status_code: int = 401,
        redirect_url: Optional[str] = None,
    ) -> None:
        """Activate a deterministic challenge trigger (used for mock/E2E human-takeover testing)."""
        self._simulated_challenge = {
            "reason": reason,
            "status_code": status_code,
            "redirect_url": redirect_url,
        }

    def clear_simulated_challenge(self) -> None:
        """Clear any simulated challenge (e.g., after human takeover cookie refresh)."""
        self._simulated_challenge = None

    def _raise_if_simulated_challenge(self, text: str = "") -> None:
        if self._simulated_challenge is not None:
            info = self._simulated_challenge
            raise ChallengeDetectedError(
                str(info.get("reason") or "Simulated challenge"),
                status_code=info.get("status_code", 401),
                redirect_url=info.get("redirect_url"),
            )
        if self.config.mock_upstream and text:
            if "[SIMULATE_401]" in text:
                raise ChallengeDetectedError(
                    "Simulated HTTP 401 Unauthorized: upstream session requires human re-login",
                    status_code=401,
                )
            if "[SIMULATE_403]" in text:
                raise ChallengeDetectedError(
                    "Simulated HTTP 403 Forbidden: upstream challenge requires human verification",
                    status_code=403,
                )
            if "[SIMULATE_429]" in text:
                raise ChallengeDetectedError(
                    "Simulated HTTP 429 Too Many Requests: circuit-breaking for cooldown/human check",
                    status_code=429,
                )

    @abstractmethod
    async def send_message(
        self,
        text: str,
        attachments: Optional[list[dict[str, Any]]] = None,
    ) -> AsyncIterator[dict[str, Any]]:
        """Stream chat events (`chat.delta`, `chat.presentation`, `chat.done`) from the platform."""
        if False:  # pragma: no cover - typing helper for async generator ABC
            yield {}

    @abstractmethod
    async def check_health(self) -> dict[str, Any]:
        """Probe session health without bypassing any login/verification gate."""

    @abstractmethod
    async def wake_live_view(self, fps: int = 20, quality: str = "medium") -> dict[str, Any]:
        """Start or resume the visual live screen engine (Selkies/Neko/Firefox/ReDroid)."""

    @abstractmethod
    async def pause_live_view(self) -> dict[str, Any]:
        """Pause outbound frame streaming to save bandwidth/CPU while preserving session state."""

    @abstractmethod
    async def sleep_container(self) -> dict[str, Any]:
        """Gracefully stop/sleep the visual container and release ProfileLock when applicable."""

    @abstractmethod
    async def extract_and_refresh_cookies(self) -> dict[str, Any]:
        """Extract/refresh authenticated cookies post-takeover and persist with `0600` permissions."""

    @abstractmethod
    async def deliver_file(self, path: Path) -> dict[str, Any]:
        """Deliver an uploaded inbox file to the platform/container workspace."""

    @abstractmethod
    async def handle_live_control(self, event: dict[str, Any]) -> dict[str, Any]:
        """Handle interactive live-view control events (`touch`, `key`, `scroll`, `android_nav`, etc.)."""
