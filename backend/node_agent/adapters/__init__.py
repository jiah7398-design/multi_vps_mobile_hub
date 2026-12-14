"""Adapter exports and factory selecting Tier 1, Tier 2, or Tier 3 implementation."""

from __future__ import annotations

from .._protocol import PlatformType, TierType
from ..config import NodeAgentConfig
from ..profile_lock import ProfileLock
from .base import AppAdapter, ChallengeDetectedError
from .gemini_adapter import GeminiAdapter
from .muse_adapter import MuseAdapter
from .redroid_adapter import ReDroidAdapter
from .web_container_adapter import WebContainerAdapter


def create_adapter(config: NodeAgentConfig, profile_lock: ProfileLock) -> AppAdapter:
    """Instantiate the appropriate Tier 1 / Tier 2 / Tier 3 adapter for `config`."""
    if config.tier == TierType.TIER3_ANDROID or config.platform == PlatformType.ANDROID_APP:
        return ReDroidAdapter(config, profile_lock)
    if config.tier == TierType.TIER2_WEB or config.platform == PlatformType.WEB_APP:
        return WebContainerAdapter(config, profile_lock)
    if config.platform == PlatformType.GEMINI:
        return GeminiAdapter(config, profile_lock)
    return MuseAdapter(config, profile_lock)


__all__ = [
    "AppAdapter",
    "ChallengeDetectedError",
    "GeminiAdapter",
    "MuseAdapter",
    "ReDroidAdapter",
    "WebContainerAdapter",
    "create_adapter",
]
