"""Per-VPS Node-Agent package for Multi-VPS Multi-Account Mobile Hub MVP."""

from .adapters import (
    AppAdapter,
    ChallengeDetectedError,
    GeminiAdapter,
    MuseAdapter,
    ReDroidAdapter,
    WebContainerAdapter,
    create_adapter,
)
from .app import ControlPlaneBridge, create_node_agent_app
from .clipboard import ScopedClipboard
from .config import (
    DEFAULT_LIVE_UPSTREAM_URLS,
    NodeAgentConfig,
    resolve_default_live_upstream_url,
    safe_chmod_0600,
)
from .files import (
    RangeNotSatisfiableError,
    TUS_RESUMABLE_VERSION,
    TusFileManager,
    TusNotFoundError,
    TusOffsetMismatchError,
    build_files_router,
    parse_http_range,
    parse_tus_metadata,
)
from .profile_lock import ProfileLock, ProfileLockBusyError, ProfileLockError
from .watchdog import (
    AccountWatchdog,
    InvalidStateTransitionError,
    JitteredCheckinScheduler,
    StateTransition,
)

__all__ = [
    "AccountWatchdog",
    "AppAdapter",
    "ChallengeDetectedError",
    "ControlPlaneBridge",
    "DEFAULT_LIVE_UPSTREAM_URLS",
    "GeminiAdapter",
    "InvalidStateTransitionError",
    "JitteredCheckinScheduler",
    "MuseAdapter",
    "NodeAgentConfig",
    "ProfileLock",
    "ProfileLockBusyError",
    "ProfileLockError",
    "RangeNotSatisfiableError",
    "ReDroidAdapter",
    "ScopedClipboard",
    "StateTransition",
    "TUS_RESUMABLE_VERSION",
    "TusFileManager",
    "TusNotFoundError",
    "TusOffsetMismatchError",
    "WebContainerAdapter",
    "build_files_router",
    "create_adapter",
    "create_node_agent_app",
    "parse_http_range",
    "parse_tus_metadata",
    "resolve_default_live_upstream_url",
    "safe_chmod_0600",
]
