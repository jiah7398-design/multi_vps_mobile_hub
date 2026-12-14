"""AccountWatchdog 6-state compliance circuit-breaker and JitteredCheckinScheduler."""

from __future__ import annotations

import asyncio
import inspect
import logging
import random
from dataclasses import dataclass, field
from datetime import datetime, time, timedelta, timezone, tzinfo
from typing import Any, Awaitable, Callable, Optional
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

import httpx

from ._protocol import AccountHealthState, now_ms

logger = logging.getLogger(__name__)

# Fallback fixed-offset table for Windows hosts lacking the optional `tzdata` package.
_FALLBACK_TZ_OFFSETS: dict[str, int] = {
    "UTC": 0,
    "Etc/UTC": 0,
    "GMT": 0,
    "Asia/Shanghai": 8 * 3600,
    "Asia/Hong_Kong": 8 * 3600,
    "Asia/Singapore": 8 * 3600,
    "Asia/Taipei": 8 * 3600,
    "Asia/Tokyo": 9 * 3600,
    "Asia/Seoul": 9 * 3600,
    "Europe/London": 0,
    "Europe/Berlin": 1 * 3600,
    "Europe/Amsterdam": 1 * 3600,
    "America/New_York": -5 * 3600,
    "America/Chicago": -6 * 3600,
    "America/Denver": -7 * 3600,
    "America/Los_Angeles": -8 * 3600,
}

# Legitimate personal productivity daily note prompts (NEVER social spam or fake engagement).
PERSONAL_CHECKIN_PROMPTS: tuple[str, ...] = (
    "Please draft a concise 3-item personal daily focus summary for my private notes.",
    "Summarize today's date as a short personal study journal header with 2 reflection questions.",
    "Create a brief personal task checklist template (Morning / Afternoon / Wrap-up) for my workspace notes.",
)

CHALLENGE_HTTP_STATUS_CODES: frozenset[int] = frozenset({401, 403, 429})

_LOGIN_REDIRECT_MARKERS: tuple[str, ...] = (
    "/login",
    "/signin",
    "accounts.google.com",
    "servicelogin",
    "/challenge",
    "/checkpoint",
    "/verify",
    "/auth/",
    "two-factor",
    "2fa",
)

_CHALLENGE_ERROR_MARKERS: tuple[str, ...] = (
    "401",
    "403",
    "429",
    "unauthorized",
    "forbidden",
    "rate limit",
    "too many requests",
    "login required",
    "sign in",
    "session expired",
    "challenge",
    "verification required",
    "2fa",
    "checkpoint",
)

# Exact 6-state machine transitions + OFFLINE lifecycle hooks.
ALLOWED_TRANSITIONS: dict[AccountHealthState, frozenset[AccountHealthState]] = {
    AccountHealthState.ACTIVE: frozenset(
        {
            AccountHealthState.CHECKING,
            AccountHealthState.CHALLENGE_DETECTED,
            AccountHealthState.OFFLINE,
        }
    ),
    AccountHealthState.CHECKING: frozenset(
        {
            AccountHealthState.ACTIVE,
            AccountHealthState.CHALLENGE_DETECTED,
            AccountHealthState.OFFLINE,
        }
    ),
    AccountHealthState.CHALLENGE_DETECTED: frozenset(
        {
            AccountHealthState.PAUSED_AWAITING_HUMAN,
            AccountHealthState.OFFLINE,
        }
    ),
    AccountHealthState.PAUSED_AWAITING_HUMAN: frozenset(
        {
            AccountHealthState.HUMAN_TAKEOVER,
            AccountHealthState.OFFLINE,
        }
    ),
    AccountHealthState.HUMAN_TAKEOVER: frozenset(
        {
            AccountHealthState.VERIFYING,
            AccountHealthState.PAUSED_AWAITING_HUMAN,
            AccountHealthState.OFFLINE,
        }
    ),
    AccountHealthState.VERIFYING: frozenset(
        {
            AccountHealthState.ACTIVE,
            AccountHealthState.PAUSED_AWAITING_HUMAN,
            AccountHealthState.OFFLINE,
        }
    ),
    AccountHealthState.OFFLINE: frozenset(
        {
            AccountHealthState.ACTIVE,
            AccountHealthState.CHECKING,
            AccountHealthState.PAUSED_AWAITING_HUMAN,
        }
    ),
}


def resolve_timezone(timezone_name: str) -> tzinfo:
    """Resolve an IANA timezone name with safe fixed-offset fallback on minimal Windows installs."""
    name = (timezone_name or "UTC").strip() or "UTC"
    try:
        return ZoneInfo(name)
    except ZoneInfoNotFoundError:
        offset_sec = _FALLBACK_TZ_OFFSETS.get(name, 0)
        return timezone(timedelta(seconds=offset_sec), name=name)


class InvalidStateTransitionError(ValueError):
    """Raised when an invalid AccountWatchdog state transition is attempted."""


@dataclass(frozen=True)
class StateTransition:
    from_state: AccountHealthState
    to_state: AccountHealthState
    reason: str
    timestamp_ms: int = field(default_factory=now_ms)
    status_code: Optional[int] = None
    metadata: dict[str, Any] = field(default_factory=dict)

    def to_dict(self) -> dict[str, Any]:
        return {
            "from_state": self.from_state.value,
            "to_state": self.to_state.value,
            "reason": self.reason,
            "timestamp_ms": self.timestamp_ms,
            "status_code": self.status_code,
            "metadata": dict(self.metadata),
        }


StateChangeCallback = Callable[[StateTransition], Awaitable[None] | None]


class AccountWatchdog:
    """Human-in-the-Loop 6-state compliance watchdog & circuit-breaker.

    State machine:
      ACTIVE -> CHECKING -> CHALLENGE_DETECTED -> PAUSED_AWAITING_HUMAN
             -> HUMAN_TAKEOVER -> VERIFYING -> ACTIVE
      (and VERIFYING -> PAUSED_AWAITING_HUMAN when verification fails)

    Strictly circuit-breaks on 401/403/429 or login redirects with ZERO automated retries.
    """

    def __init__(
        self,
        account_id: str,
        *,
        initial_state: AccountHealthState = AccountHealthState.ACTIVE,
        on_state_change: Optional[StateChangeCallback] = None,
    ) -> None:
        self.account_id = account_id
        self._state: AccountHealthState = initial_state
        self._history: list[StateTransition] = []
        self._callbacks: list[StateChangeCallback] = []
        if on_state_change is not None:
            self._callbacks.append(on_state_change)
        self.last_challenge_reason: Optional[str] = None
        self.last_status_code: Optional[int] = None
        self.last_checked_at_ms: Optional[int] = None
        self.retry_attempts_after_challenge: int = 0

    @property
    def state(self) -> AccountHealthState:
        return self._state

    @property
    def history(self) -> list[StateTransition]:
        return list(self._history)

    @property
    def is_circuit_broken(self) -> bool:
        return self._state in {
            AccountHealthState.CHALLENGE_DETECTED,
            AccountHealthState.PAUSED_AWAITING_HUMAN,
            AccountHealthState.HUMAN_TAKEOVER,
            AccountHealthState.VERIFYING,
        }

    def can_run_automated_tasks(self) -> bool:
        """Automated prompts/checks may run ONLY when strictly in ACTIVE state."""
        return self._state == AccountHealthState.ACTIVE

    def add_listener(self, callback: StateChangeCallback) -> None:
        self._callbacks.append(callback)

    @staticmethod
    def should_circuit_break(
        *,
        status_code: Optional[int] = None,
        redirect_url: Optional[str] = None,
        error_text: Optional[str] = None,
        challenge_detected: bool = False,
    ) -> bool:
        """Return True if an HTTP status, redirect, or error requires immediate human takeover."""
        if challenge_detected:
            return True
        if status_code is not None and int(status_code) in CHALLENGE_HTTP_STATUS_CODES:
            return True
        if redirect_url:
            lowered_url = redirect_url.lower()
            if any(marker in lowered_url for marker in _LOGIN_REDIRECT_MARKERS):
                return True
        if error_text:
            lowered_err = error_text.lower()
            if any(marker in lowered_err for marker in _CHALLENGE_ERROR_MARKERS):
                return True
        return False

    def _apply_transition(
        self,
        target: AccountHealthState,
        reason: str = "",
        *,
        status_code: Optional[int] = None,
        metadata: Optional[dict[str, Any]] = None,
    ) -> StateTransition:
        allowed = ALLOWED_TRANSITIONS.get(self._state, frozenset())
        if target not in allowed:
            raise InvalidStateTransitionError(
                f"Invalid state transition for '{self.account_id}': {self._state.value} -> {target.value}"
            )
        prev = self._state
        self._state = target
        transition = StateTransition(
            from_state=prev,
            to_state=target,
            reason=reason,
            status_code=status_code,
            metadata=dict(metadata) if metadata else {},
        )
        self._history.append(transition)

        if target in {AccountHealthState.CHALLENGE_DETECTED, AccountHealthState.PAUSED_AWAITING_HUMAN}:
            self.last_challenge_reason = reason or self.last_challenge_reason
            if status_code is not None:
                self.last_status_code = status_code
        elif target == AccountHealthState.ACTIVE:
            self.last_challenge_reason = None
            self.last_status_code = 200
            self.last_checked_at_ms = transition.timestamp_ms

        return transition

    async def _emit(self, transition: StateTransition) -> None:
        for cb in list(self._callbacks):
            try:
                result = cb(transition)
                if inspect.isawaitable(result):
                    await result
            except Exception:
                logger.exception("Watchdog state listener error for %s", self.account_id)

    def _emit_sync(self, transition: StateTransition) -> None:
        for cb in list(self._callbacks):
            try:
                result = cb(transition)
                if inspect.isawaitable(result):
                    try:
                        loop = asyncio.get_running_loop()
                        loop.create_task(result)
                    except RuntimeError:
                        # Sync caller without running event loop; close coroutine cleanly.
                        result.close()
            except Exception:
                logger.exception("Watchdog sync state listener error for %s", self.account_id)

    # --- Synchronous state transition API ---

    def begin_check(self, reason: str = "health_check_started") -> StateTransition:
        tr = self._apply_transition(AccountHealthState.CHECKING, reason)
        self._emit_sync(tr)
        return tr

    def mark_healthy(self, reason: str = "health_check_passed") -> StateTransition:
        tr = self._apply_transition(AccountHealthState.ACTIVE, reason, status_code=200)
        self._emit_sync(tr)
        return tr

    def report_challenge(
        self,
        reason: str = "login_or_verification_challenge",
        *,
        status_code: Optional[int] = None,
        redirect_url: Optional[str] = None,
        auto_pause: bool = False,
    ) -> StateTransition:
        meta = {"redirect_url": redirect_url} if redirect_url else {}
        tr = self._apply_transition(
            AccountHealthState.CHALLENGE_DETECTED,
            reason,
            status_code=status_code,
            metadata=meta,
        )
        self._emit_sync(tr)
        if auto_pause:
            return self.pause_for_human(reason=reason, status_code=status_code, metadata=meta)
        return tr

    def pause_for_human(
        self,
        reason: str = "paused_awaiting_human_takeover",
        *,
        status_code: Optional[int] = None,
        metadata: Optional[dict[str, Any]] = None,
    ) -> StateTransition:
        tr = self._apply_transition(
            AccountHealthState.PAUSED_AWAITING_HUMAN,
            reason,
            status_code=status_code,
            metadata=metadata,
        )
        self._emit_sync(tr)
        return tr

    def begin_human_takeover(self, reason: str = "human_takeover_started") -> StateTransition:
        tr = self._apply_transition(AccountHealthState.HUMAN_TAKEOVER, reason)
        self._emit_sync(tr)
        return tr

    def begin_verification(self, reason: str = "verifying_post_takeover_session") -> StateTransition:
        tr = self._apply_transition(AccountHealthState.VERIFYING, reason)
        self._emit_sync(tr)
        return tr

    def complete_verification(self, verified: bool, reason: str = "") -> StateTransition:
        if verified:
            tr = self._apply_transition(
                AccountHealthState.ACTIVE,
                reason or "verification_succeeded",
                status_code=200,
            )
        else:
            tr = self._apply_transition(
                AccountHealthState.PAUSED_AWAITING_HUMAN,
                reason or "verification_failed_retrying_human_takeover",
            )
        self._emit_sync(tr)
        return tr

    def mark_offline(self, reason: str = "node_offline") -> StateTransition:
        if self._state == AccountHealthState.OFFLINE:
            return StateTransition(AccountHealthState.OFFLINE, AccountHealthState.OFFLINE, reason)
        tr = self._apply_transition(AccountHealthState.OFFLINE, reason)
        self._emit_sync(tr)
        return tr

    # --- Async state transition API (awaits async callbacks reliably) ---

    async def abegin_check(self, reason: str = "health_check_started") -> StateTransition:
        tr = self._apply_transition(AccountHealthState.CHECKING, reason)
        await self._emit(tr)
        return tr

    async def amark_healthy(self, reason: str = "health_check_passed") -> StateTransition:
        tr = self._apply_transition(AccountHealthState.ACTIVE, reason, status_code=200)
        await self._emit(tr)
        return tr

    async def atrigger_challenge(
        self,
        reason: str = "login_or_verification_challenge",
        *,
        status_code: Optional[int] = None,
        redirect_url: Optional[str] = None,
    ) -> list[StateTransition]:
        """Circuit-break immediately: ACTIVE/CHECKING -> CHALLENGE_DETECTED -> PAUSED_AWAITING_HUMAN."""
        transitions: list[StateTransition] = []
        meta = {"redirect_url": redirect_url} if redirect_url else {}
        if self._state in {AccountHealthState.ACTIVE, AccountHealthState.CHECKING}:
            t1 = self._apply_transition(
                AccountHealthState.CHALLENGE_DETECTED,
                reason,
                status_code=status_code,
                metadata=meta,
            )
            transitions.append(t1)
            await self._emit(t1)
        if self._state == AccountHealthState.CHALLENGE_DETECTED:
            t2 = self._apply_transition(
                AccountHealthState.PAUSED_AWAITING_HUMAN,
                reason,
                status_code=status_code,
                metadata=meta,
            )
            transitions.append(t2)
            await self._emit(t2)
        return transitions

    async def abegin_human_takeover(self, reason: str = "human_takeover_started") -> Optional[StateTransition]:
        if self._state == AccountHealthState.HUMAN_TAKEOVER:
            return None
        if self._state == AccountHealthState.CHALLENGE_DETECTED:
            t_pause = self._apply_transition(AccountHealthState.PAUSED_AWAITING_HUMAN, reason)
            await self._emit(t_pause)
        if self._state != AccountHealthState.PAUSED_AWAITING_HUMAN:
            return None
        tr = self._apply_transition(AccountHealthState.HUMAN_TAKEOVER, reason)
        await self._emit(tr)
        return tr

    async def abegin_verification(self, reason: str = "verifying_post_takeover_session") -> StateTransition:
        if self._state == AccountHealthState.CHALLENGE_DETECTED:
            t_pause = self._apply_transition(AccountHealthState.PAUSED_AWAITING_HUMAN, reason)
            await self._emit(t_pause)
        if self._state == AccountHealthState.PAUSED_AWAITING_HUMAN:
            t_takeover = self._apply_transition(AccountHealthState.HUMAN_TAKEOVER, "takeover_reported_complete")
            await self._emit(t_takeover)
        tr = self._apply_transition(AccountHealthState.VERIFYING, reason)
        await self._emit(tr)
        return tr

    async def acomplete_verification(self, verified: bool, reason: str = "") -> StateTransition:
        if verified:
            tr = self._apply_transition(
                AccountHealthState.ACTIVE,
                reason or "verification_succeeded",
                status_code=200,
            )
        else:
            tr = self._apply_transition(
                AccountHealthState.PAUSED_AWAITING_HUMAN,
                reason or "verification_failed",
            )
        await self._emit(tr)
        return tr

    def snapshot(self) -> dict[str, Any]:
        return {
            "account_id": self.account_id,
            "health_state": self._state.value,
            "is_circuit_broken": self.is_circuit_broken,
            "last_challenge_reason": self.last_challenge_reason,
            "last_status_code": self.last_status_code,
            "last_checked_at_ms": self.last_checked_at_ms,
            "history_length": len(self._history),
        }


class JitteredCheckinScheduler:
    """Compliant personal check-in scheduler enforcing 08:30-22:00 local window and +-30..90m jitter.

    - Runs legitimate personal daily summary/note prompts ONLY when `watchdog.state == ACTIVE`.
    - Immediately circuit-breaks on 401/403/429 or login redirect with ZERO retry storms.
    - Pings `healthchecks_ping_url` on successful check-ins.
    """

    def __init__(
        self,
        watchdog: AccountWatchdog,
        adapter: Any,
        *,
        timezone_name: str = "Asia/Shanghai",
        window_start: time = time(8, 30),
        window_end: time = time(22, 0),
        min_jitter_minutes: int = 30,
        max_jitter_minutes: int = 90,
        base_interval_minutes: int = 240,
        healthchecks_ping_url: Optional[str] = None,
        rng: Optional[random.Random] = None,
        ping_func: Optional[Callable[[str], Awaitable[bool]]] = None,
    ) -> None:
        self.watchdog = watchdog
        self.adapter = adapter
        self.timezone_name = timezone_name
        self.tz = resolve_timezone(timezone_name)
        self.window_start = window_start
        self.window_end = window_end
        self.min_jitter_minutes = int(min_jitter_minutes)
        self.max_jitter_minutes = int(max_jitter_minutes)
        self.base_interval_minutes = int(base_interval_minutes)
        self.healthchecks_ping_url = healthchecks_ping_url
        self._rng = rng or random.Random()
        self._ping_func = ping_func
        self._task: Optional[asyncio.Task[None]] = None
        self._stop_event = asyncio.Event()
        self.last_run_result: Optional[dict[str, Any]] = None
        self.last_ping_ok: Optional[bool] = None
        self.total_runs: int = 0

    def to_local_time(self, now: Optional[datetime] = None) -> datetime:
        current = now if now is not None else datetime.now(timezone.utc)
        if current.tzinfo is None:
            return current.replace(tzinfo=self.tz)
        return current.astimezone(self.tz)

    def is_within_active_window(self, now: Optional[datetime] = None) -> bool:
        """Return True iff local time is within `[08:30, 22:00]`."""
        local_dt = self.to_local_time(now)
        local_t = local_dt.time()
        return self.window_start <= local_t <= self.window_end

    def compute_jitter_minutes(self) -> float:
        """Return signed random jitter in `[-90, -30] U [+30, +90]` minutes."""
        magnitude = self._rng.uniform(self.min_jitter_minutes, self.max_jitter_minutes)
        sign = self._rng.choice((-1.0, 1.0))
        return sign * magnitude

    def compute_jitter_seconds(self) -> float:
        return self.compute_jitter_minutes() * 60.0

    def compute_next_checkin(self, now: Optional[datetime] = None) -> datetime:
        """Compute next local-TZ check-in datetime strictly inside `08:30-22:00` with `+-30..90`m jitter."""
        local_now = self.to_local_time(now)
        jitter_min = self.compute_jitter_minutes()
        delay_min = max(15.0, float(self.base_interval_minutes) + jitter_min)
        candidate = local_now + timedelta(minutes=delay_min)

        start_today = datetime.combine(candidate.date(), self.window_start, tzinfo=self.tz)
        end_today = datetime.combine(candidate.date(), self.window_end, tzinfo=self.tz)

        if candidate < start_today:
            offset_min = self._rng.uniform(self.min_jitter_minutes, self.max_jitter_minutes)
            candidate = start_today + timedelta(minutes=offset_min)
        elif candidate > end_today:
            next_day = candidate.date() + timedelta(days=1)
            next_start = datetime.combine(next_day, self.window_start, tzinfo=self.tz)
            offset_min = self._rng.uniform(self.min_jitter_minutes, self.max_jitter_minutes)
            candidate = next_start + timedelta(minutes=offset_min)

        return candidate

    async def _ping_healthchecks(self) -> bool:
        if not self.healthchecks_ping_url:
            return False
        if self._ping_func is not None:
            ok = await self._ping_func(self.healthchecks_ping_url)
            self.last_ping_ok = bool(ok)
            return bool(ok)
        try:
            async with httpx.AsyncClient(timeout=10.0) as client:
                resp = await client.get(self.healthchecks_ping_url)
                ok = 200 <= resp.status_code < 300
                self.last_ping_ok = ok
                return ok
        except Exception:
            logger.warning("Healthchecks ping failed for %s", self.healthchecks_ping_url, exc_info=True)
            self.last_ping_ok = False
            return False

    async def run_once(
        self,
        *,
        now: Optional[datetime] = None,
        force_window: bool = False,
        run_personal_prompt: bool = True,
    ) -> dict[str, Any]:
        """Execute a single compliant check-in cycle (never retries after circuit-break)."""
        if not force_window and not self.is_within_active_window(now):
            result = {
                "executed": False,
                "ok": True,
                "reason": "outside_active_window",
                "state": self.watchdog.state.value,
                "circuit_broken": self.watchdog.is_circuit_broken,
                "pinged": False,
            }
            self.last_run_result = result
            return result

        if not self.watchdog.can_run_automated_tasks():
            # Strictly paused: zero retry storms!
            result = {
                "executed": False,
                "ok": False,
                "reason": f"circuit_broken_{self.watchdog.state.value}",
                "state": self.watchdog.state.value,
                "circuit_broken": True,
                "pinged": False,
            }
            self.last_run_result = result
            return result

        self.total_runs += 1
        await self.watchdog.abegin_check("jittered_checkin_started")

        # 1. Health check probe
        try:
            health = await self.adapter.check_health()
        except Exception as exc:
            status_code = getattr(exc, "status_code", None)
            redirect_url = getattr(exc, "redirect_url", None)
            reason = str(exc) or "health_check_exception"
            if self.watchdog.should_circuit_break(
                status_code=status_code,
                redirect_url=redirect_url,
                error_text=reason,
                challenge_detected=True,
            ):
                await self.watchdog.atrigger_challenge(
                    reason,
                    status_code=status_code,
                    redirect_url=redirect_url,
                )
            else:
                await self.watchdog.atrigger_challenge(reason, status_code=status_code)
            result = {
                "executed": True,
                "ok": False,
                "reason": reason,
                "state": self.watchdog.state.value,
                "circuit_broken": True,
                "pinged": False,
            }
            self.last_run_result = result
            return result

        status_code = health.get("status_code")
        redirect_url = health.get("redirect_url")
        challenge_flag = bool(health.get("challenge_detected"))
        reason_text = str(health.get("reason") or "")

        if not health.get("ok", False) or self.watchdog.should_circuit_break(
            status_code=status_code,
            redirect_url=redirect_url,
            error_text=reason_text,
            challenge_detected=challenge_flag,
        ):
            await self.watchdog.atrigger_challenge(
                reason_text or f"Upstream health check failed (status={status_code})",
                status_code=status_code,
                redirect_url=redirect_url,
            )
            result = {
                "executed": True,
                "ok": False,
                "reason": reason_text or "challenge_detected",
                "status_code": status_code,
                "state": self.watchdog.state.value,
                "circuit_broken": True,
                "pinged": False,
            }
            self.last_run_result = result
            return result

        # 2. Optional legitimate personal daily summary/note prompt (strictly non-spam)
        prompt_used: Optional[str] = None
        if run_personal_prompt and hasattr(self.adapter, "send_message"):
            prompt_used = self._rng.choice(PERSONAL_CHECKIN_PROMPTS)
            try:
                async for _event in self.adapter.send_message(prompt_used, attachments=None):
                    pass
            except Exception as exc:
                err_status = getattr(exc, "status_code", None)
                err_redirect = getattr(exc, "redirect_url", None)
                err_msg = str(exc) or "checkin_prompt_failed"
                await self.watchdog.atrigger_challenge(
                    err_msg,
                    status_code=err_status,
                    redirect_url=err_redirect,
                )
                result = {
                    "executed": True,
                    "ok": False,
                    "reason": err_msg,
                    "status_code": err_status,
                    "state": self.watchdog.state.value,
                    "circuit_broken": True,
                    "pinged": False,
                }
                self.last_run_result = result
                return result

        await self.watchdog.amark_healthy("jittered_checkin_passed")
        pinged = await self._ping_healthchecks()
        result = {
            "executed": True,
            "ok": True,
            "reason": "checkin_succeeded",
            "prompt_used": prompt_used,
            "state": self.watchdog.state.value,
            "circuit_broken": False,
            "pinged": pinged,
        }
        self.last_run_result = result
        return result

    async def _loop(self) -> None:
        while not self._stop_event.is_set():
            next_run = self.compute_next_checkin()
            wait_seconds = max(1.0, (next_run - self.to_local_time()).total_seconds())
            try:
                await asyncio.wait_for(self._stop_event.wait(), timeout=wait_seconds)
                break
            except asyncio.TimeoutError:
                pass
            if self._stop_event.is_set():
                break
            await self.run_once()

    def start(self) -> None:
        if self._task is not None and not self._task.done():
            return
        self._stop_event.clear()
        self._task = asyncio.create_task(self._loop(), name=f"checkin-{self.watchdog.account_id}")

    async def stop(self) -> None:
        self._stop_event.set()
        if self._task is not None:
            self._task.cancel()
            try:
                await self._task
            except asyncio.CancelledError:
                pass
            self._task = None
