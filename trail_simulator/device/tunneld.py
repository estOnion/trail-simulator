from __future__ import annotations

import asyncio
import inspect
import json
import logging
import socket
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass, field
from typing import Any

from ..config import SETTINGS
from .injector import DeviceUnavailable

log = logging.getLogger(__name__)

# DEV-51: every request to tunneld's HTTP API is bounded.
REQUEST_TIMEOUT_S = 5.0        # listing, cancelling and the reachability probe
START_TUNNEL_TIMEOUT_S = 20.0  # starting a tunnel
CONNECT_TIMEOUT_S = 5.0        # connecting to one tunnel's service discovery
# tunneld cancels a tunnel in a task that may still be unwinding; give it a
# moment before asking for a new one for the same UDID (ADR-0062).
CANCEL_SETTLE_S = 1.5
# DEV-50: a UDID's tunnel is replaced at most once in this long.
RESET_INTERVAL_S = 60.0


def rsd_udid(rsd: Any) -> str | None:
    """Extract the udid from a tunneld RemoteServiceDiscovery object.

    Field name has varied across pymobiledevice3 versions, so fall back.
    """
    return (
        getattr(rsd, "udid", None)
        or getattr(rsd, "serial", None)
        or getattr(rsd, "identifier", None)
    )


def _default_address() -> tuple[str, int]:
    try:
        from pymobiledevice3.tunneld.api import TUNNELD_DEFAULT_ADDRESS
        return TUNNELD_DEFAULT_ADDRESS
    except Exception:
        return ("127.0.0.1", 49151)


def tunneld_reachable(timeout_s: float = REQUEST_TIMEOUT_S) -> bool:
    """Cheap TCP probe: is something listening on tunneld's port?"""
    host, port = _default_address()
    try:
        with socket.create_connection((host, port), timeout=timeout_s):
            return True
    except OSError:
        return False


# ---------------------------------------------------------------------- #
# tunneld's HTTP API, bounded (DEV-51)
# ---------------------------------------------------------------------- #
def _http_get(path: str, timeout_s: float) -> Any:
    """One blocking GET against tunneld; run it with ``asyncio.to_thread``.
    Returns the decoded JSON body. Raises OSError (a timeout or a refused
    connection included) or ValueError (an answer that is not JSON)."""
    host, port = _default_address()
    url = f"http://{host}:{port}{path}"
    try:
        with urllib.request.urlopen(url, timeout=timeout_s) as resp:  # noqa: S310
            return json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as e:
        raise OSError(f"tunneld answered HTTP {e.code} to {path.split('?')[0]}") from e
    except urllib.error.URLError as e:
        raise OSError(str(e.reason)) from e


def _not_answering(e: BaseException) -> DeviceUnavailable:
    reason = str(e) or type(e).__name__
    return DeviceUnavailable(
        f"tunneld is not answering ({reason}). If it is running, restart it.",
        code="device.tunnel_down",
    )


async def list_tunnels() -> dict[str, list[dict]]:
    """tunneld's tunnel listing: ``{udid: [{tunnel-address, tunnel-port,
    interface}]}``. A listing that times out or cannot connect fails with
    ``device.tunnel_down``."""
    try:
        tunnels = await asyncio.to_thread(_http_get, "/", REQUEST_TIMEOUT_S)
    except (OSError, ValueError) as e:
        raise _not_answering(e) from e
    if not isinstance(tunnels, dict):
        raise _not_answering(ValueError("unexpected listing"))
    return tunnels


async def cancel_tunnel(udid: str) -> None:
    await asyncio.to_thread(
        _http_get, "/cancel?" + urllib.parse.urlencode({"udid": udid}), REQUEST_TIMEOUT_S
    )


async def start_tunnel(udid: str) -> None:
    await asyncio.to_thread(
        _http_get, "/start-tunnel?" + urllib.parse.urlencode({"udid": udid}), START_TUNNEL_TIMEOUT_S
    )


async def _open_rsd(details: dict) -> Any:
    from pymobiledevice3.remote.remote_service_discovery import (
        RemoteServiceDiscoveryService,
    )

    rsd = RemoteServiceDiscoveryService(
        (details["tunnel-address"], details["tunnel-port"]), name=details["interface"]
    )
    try:
        await asyncio.wait_for(rsd.connect(), CONNECT_TIMEOUT_S)
    except BaseException:   # a failure, or the lookup being cancelled: do not leak it
        await close_rsds([rsd])
        raise
    return rsd


async def close_rsds(rsds: list[Any]) -> None:
    """Close service-discovery handles we are not going to use. Errors are ignored."""
    for rsd in rsds:
        try:
            result = getattr(rsd, "close", lambda: None)()
            if inspect.isawaitable(result):
                await result
        except Exception:  # noqa: BLE001
            pass


@dataclass
class TunnelListing:
    """What tunneld lists: the service-discovery handles that connected, and
    the UDIDs it lists a tunnel for where none connected (a stale tunnel)."""

    rsds: list[Any] = field(default_factory=list)
    stale: list[str] = field(default_factory=list)


async def list_devices() -> TunnelListing:
    """List tunneld's tunnels and connect to each one's service discovery,
    as ``pymobiledevice3.tunneld.api`` does, but bounded and off the event loop
    (DEV-51), and remembering the UDIDs that were listed but did not connect."""
    tunnels = await list_tunnels()
    out = TunnelListing()
    try:
        for udid, details in tunnels.items():
            connected = False
            for d in details or []:
                try:
                    out.rsds.append(await _open_rsd(d))
                    connected = True
                except Exception:  # noqa: BLE001 - any failure to connect means stale
                    continue
            if details and not connected:
                out.stale.append(udid)
    except BaseException:
        await close_rsds(out.rsds)   # cancelled mid-listing: do not leak handles
        raise
    return out


_last_reset: dict[str, float] = {}
_clock = time.monotonic
_sleep = asyncio.sleep


async def reset_stale_tunnel(udid: str) -> bool:
    """Ask tunneld to cancel ``udid``'s tunnel and start a new one (DEV-50), at
    most once per UDID per ``RESET_INTERVAL_S``. Returns whether a reset was
    attempted. Writes one log line naming the UDID and the outcome."""
    now = _clock()
    last = _last_reset.get(udid)
    if last is not None and now - last < RESET_INTERVAL_S:
        return False
    _last_reset[udid] = now
    try:
        await cancel_tunnel(udid)
        await _sleep(CANCEL_SETTLE_S)
        await start_tunnel(udid)
    except (OSError, ValueError) as e:
        log.warning("[tunneld] reset stale tunnel for %s: failed: %s", udid, e or type(e).__name__)
    else:
        log.warning("[tunneld] reset stale tunnel for %s: ok", udid)
    return True


_UNIX_INSTRUCTIONS = """\
tunneld is not running on {host}:{port}.

On iOS 17+ the DVT location-simulation service is only reachable over the
RemoteXPC tunnel, which tunneld provides. In a SEPARATE terminal, run:

    sudo pymobiledevice3 remote tunneld

Leave it running. If the app is already running, tunneld will be picked up
automatically — you do not need to restart the app.

Run from a terminal, nothing restarts tunneld when it exits. To have launchd
keep it running (and restart it) instead, install it as a service:

    sudo ./scripts/install.sh --tunneld-only

For Wi-Fi-only operation (no USB cable), the iPhone must already have been
paired via USB once and have Wi-Fi pairing enabled:

    python3 -m pymobiledevice3 lockdown wifi-connections on
"""

_WINDOWS_INSTRUCTIONS = """\
tunneld is not running on {host}:{port}.

On iOS 17+ the DVT location-simulation service is only reachable over the
RemoteXPC tunnel, which tunneld provides. In a SEPARATE, ELEVATED window run
(right-click PowerShell -> Run as Administrator, or use the helper which
self-elevates):

    .\\scripts\\win\\run-tunneld.ps1

Leave it running. If the app is already running, tunneld will be picked up
automatically — you do not need to restart the app.

See docs/WINDOWS.md for driver setup (Apple Devices / usbmux) and the WSL2
alternative.
"""


def start_instructions() -> str:
    host, port = _default_address()
    template = (
        _WINDOWS_INSTRUCTIONS if sys.platform == "win32" else _UNIX_INSTRUCTIONS
    )
    return template.format(host=host, port=port)
