"""Binding refresh (DEV-53, DEV-54, ADR-0064): a client takes over a held
device by presenting a 4-digit code that is shown only at the host.

Pending requests live in memory only: a backend restart voids them."""
from __future__ import annotations

import hmac
import secrets
import time
from dataclasses import dataclass
from typing import Callable

TTL_S = 300.0
MAX_ATTEMPTS = 3


@dataclass
class PendingRefresh:
    client_id: str
    udid: str
    code: str
    expires_at: float
    attempts_left: int = MAX_ATTEMPTS


class RefreshError(RuntimeError):
    """A refused confirmation. `mode` is wrong_code, voided, expired or
    not_pending; `code` is the matching incident code."""

    def __init__(self, mode: str, code: str, reason: str, attempts_left: int = 0) -> None:
        super().__init__(reason)
        self.mode = mode
        self.code = code
        self.attempts_left = attempts_left


class BindingRefreshes:
    """One pending request per device, keyed by UDID."""

    def __init__(self, clock: Callable[[], float] = time.time) -> None:
        self._clock = clock
        self._by_udid: dict[str, PendingRefresh] = {}

    def request(self, client_id: str, udid: str) -> PendingRefresh:
        """Create a request for `udid`, replacing any pending one."""
        pending = PendingRefresh(
            client_id=client_id,
            udid=udid,
            code=f"{secrets.randbelow(10_000):04d}",
            expires_at=self._clock() + TTL_S,
        )
        self._by_udid[udid] = pending
        return pending

    def confirm(self, client_id: str, udid: str, code: str) -> PendingRefresh:
        """Check `code` for the pending request of this client and device.
        Returns the request and discards it on success; raises RefreshError."""
        p = self._by_udid.get(udid)
        if p is None or p.client_id != client_id:
            raise RefreshError(
                "not_pending",
                "binding.refresh_not_pending",
                "No binding refresh is waiting for this client and device. "
                "Request a new one.",
            )
        if self._clock() >= p.expires_at:
            del self._by_udid[udid]
            raise RefreshError(
                "expired",
                "binding.refresh_expired",
                "The code expired after 5 minutes. Request a new binding refresh.",
            )
        if not hmac.compare_digest(code.encode(), p.code.encode()):
            p.attempts_left -= 1
            if p.attempts_left <= 0:
                del self._by_udid[udid]
                raise RefreshError(
                    "voided",
                    "binding.refresh_voided",
                    "Wrong code three times; this request is void. "
                    "Request a new binding refresh.",
                )
            n = p.attempts_left
            raise RefreshError(
                "wrong_code",
                "binding.refresh_wrong_code",
                f"Wrong code; {n} attempt{'s' if n != 1 else ''} left.",
                attempts_left=n,
            )
        del self._by_udid[udid]
        return p

    def pending(self) -> list[tuple[PendingRefresh, int]]:
        """Unexpired requests with whole seconds left. Does not prune."""
        now = self._clock()
        return [
            (p, int(p.expires_at - now))
            for p in self._by_udid.values()
            if p.expires_at > now
        ]
