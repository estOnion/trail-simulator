from __future__ import annotations

import asyncio
import logging
from typing import Any

from ..config import SETTINGS
from .injector import DeviceUnavailable

log = logging.getLogger(__name__)

__all__ = ["DeviceUnavailable", "LocationClient"]


class LocationClient:
    """Wraps pymobiledevice3's LocationSimulation over DVT (iOS 17+).

    The current pymobiledevice3 is fully async:
      - `async with DvtProvider(provider) as dvt`
      - `async with LocationSimulation(dvt) as loc`
      - `await loc.set(lat, lon)` / `await loc.clear()`

    We keep the DvtProvider + LocationSimulation contexts open for the full
    session — opening them per-tick adds hundreds of ms of jitter.
    """

    def __init__(self, udid: str | None = None) -> None:
        self._udid = udid
        self._provider: Any = None
        self._dvt_cm: Any = None   # DvtProvider context manager
        self._loc_cm: Any = None   # LocationSimulation context manager
        self._loc: Any = None      # entered LocationSimulation
        self._reconnecting = False
        self._lock = asyncio.Lock()
        self._set_total = 0
        self._set_fail = 0

    # ------------------------------------------------------------------ #
    async def open(self) -> None:
        async with self._lock:
            if self._loc is not None:
                return
            await self._connect()

    async def rebuild(self) -> None:
        """Discard the DVT session (without telling the phone to stop simulating)
        and open a fresh one (DEV-49). Raises DeviceUnavailable carrying the code
        of what is in the way, or ``device.connection_lost`` for anything else."""
        async with self._lock:
            await self._discard_connection()
            try:
                await self._connect()
            except DeviceUnavailable:
                raise
            except Exception as e:  # noqa: BLE001
                raise DeviceUnavailable(
                    f"could not open a session to the iPhone: {e}",
                    code="device.connection_lost",
                ) from e

    async def reachable(self) -> bool:
        """Whether the iOS device tunnel is up. Used by auto-resume polling."""
        from . import tunneld
        # A blocking socket call: keep it off the event loop (DEV-51).
        return await asyncio.to_thread(tunneld.tunneld_reachable)

    async def _connect(self) -> None:
        from pymobiledevice3.services.dvt.instruments.dvt_provider import (
            DvtProvider,
        )
        from pymobiledevice3.services.dvt.instruments.location_simulation import (
            LocationSimulation,
        )

        provider = await _build_service_provider(udid=self._udid)
        dvt_cm = DvtProvider(provider)
        dvt = await dvt_cm.__aenter__()
        loc_cm = LocationSimulation(dvt)
        loc = await loc_cm.__aenter__()

        self._provider = provider
        self._dvt_cm = dvt_cm
        self._loc_cm = loc_cm
        self._loc = loc
        log.info("DVT LocationSimulation session opened")

    # ------------------------------------------------------------------ #
    async def set(self, lat: float, lon: float) -> None:
        if self._loc is None:
            await self._reconnect()
        self._set_total += 1
        try:
            await self._set_with_timeout(lat, lon)
        except Exception as e:  # noqa: BLE001
            self._set_fail += 1
            log.warning("location.set failed: %s — reconnecting", e)
            await self._reconnect()
            if self._loc is not None:
                try:
                    await self._set_with_timeout(lat, lon)
                except Exception as e2:  # noqa: BLE001
                    # The rebuilt session died immediately (e.g. Wi-Fi drop →
                    # OSError 49). Surface DeviceUnavailable so the controller
                    # takes its device-error/auto-resume path instead of a raw
                    # OSError landing in its "unexpected" branch.
                    raise DeviceUnavailable(
                        f"device connection lost: {e2}",
                        code="device.connection_lost",
                    ) from e2
        finally:
            self._maybe_log_reliability()

    def _maybe_log_reliability(self) -> None:
        # ~once a minute at 1 Hz: surface the running set() success rate so the
        # Windows reliability gate (>= 99%) can be read straight from the logs.
        if self._set_total and self._set_total % 60 == 0:
            ok = self._set_total - self._set_fail
            rate = 100.0 * ok / self._set_total
            log.info(
                "location.set reliability: %d/%d ok (%.2f%%)",
                ok, self._set_total, rate,
            )

    async def _set_with_timeout(self, lat: float, lon: float) -> None:
        # The DTX simulate_location reply can stall indefinitely if the tunnel
        # goes quiet; wait_for converts that into a TimeoutError so the caller's
        # reconnect path runs instead of the tick loop blocking forever.
        await asyncio.wait_for(
            self._loc.set(lat, lon), timeout=SETTINGS.device_set_timeout_s
        )

    # ------------------------------------------------------------------ #
    async def clear(self) -> None:
        loc_cm, dvt_cm, loc = self._loc_cm, self._dvt_cm, self._loc
        self._loc_cm = None
        self._dvt_cm = None
        self._loc = None
        self._provider = None

        if loc is not None:
            try:
                await loc.clear()
                log.info("DVT LocationSimulation cleared on device")
            except Exception as e:  # noqa: BLE001
                log.warning("location.clear failed: %s", e)
        if loc_cm is not None:
            try:
                await loc_cm.__aexit__(None, None, None)
            except Exception:
                pass
        if dvt_cm is not None:
            try:
                await dvt_cm.__aexit__(None, None, None)
            except Exception:
                pass

    # ------------------------------------------------------------------ #
    async def _discard_connection(self) -> None:
        """Close out a dead DVT session without touching the device.

        The context managers own the tunnel transport's background reader
        tasks; exiting them stops those tasks from erroring forever after the
        transport died (e.g. Wi-Fi drop → OSError 49). Errors are ignored —
        the connection underneath is already gone."""
        loc_cm, dvt_cm = self._loc_cm, self._dvt_cm
        self._loc = None
        self._loc_cm = None
        self._dvt_cm = None
        self._provider = None
        for cm in (loc_cm, dvt_cm):
            if cm is None:
                continue
            try:
                await cm.__aexit__(None, None, None)
            except Exception:  # noqa: BLE001
                pass

    async def _reconnect(self) -> None:
        if self._reconnecting:
            return
        self._reconnecting = True
        backoff = 1.0
        try:
            await self._discard_connection()
            for _ in range(6):
                await asyncio.sleep(backoff)
                try:
                    await self._connect()
                    return
                except Exception as e:  # noqa: BLE001
                    log.warning("reconnect failed: %s", e)
                    backoff = min(backoff * 2, SETTINGS.reconnect_max_backoff_s)
            raise DeviceUnavailable(
                "could not reconnect to iPhone — ensure "
                "'sudo pymobiledevice3 remote tunneld' is running, "
                "then click Walk to resume",
                code="device.tunnel_down",
            )
        finally:
            self._reconnecting = False


# ---------------------------------------------------------------------- #
# Service provider resolution
# ---------------------------------------------------------------------- #
async def _list_devices() -> Any:
    from . import tunneld

    try:
        return await tunneld.list_devices()
    except DeviceUnavailable:
        raise
    except Exception as e:  # noqa: BLE001
        raise DeviceUnavailable(
            f"tunneld query failed: {e}", code="device.tunnel_down"
        ) from e


async def _build_service_provider(udid: str | None = None) -> Any:
    """Get an RSD handle from tunneld. DVT on iOS 17+ requires tunneld —
    plain lockdown returns InvalidService, so we don't fall back.

    If `udid` is set, filter the tunneld device list to that device; otherwise,
    require exactly one device to avoid silently injecting into the wrong phone.
    """
    from . import tunneld
    from .tunneld import rsd_udid, start_instructions

    if not await asyncio.to_thread(tunneld.tunneld_reachable):
        raise DeviceUnavailable(start_instructions(), code="device.tunnel_down")

    listing = await _list_devices()
    # A tunnel tunneld lists but whose service discovery does not connect is
    # stale: have tunneld replace it, then look once more (DEV-50).
    wanted_stale = [u for u in listing.stale if udid is None or u == udid]
    attempted = False
    try:
        for stale_udid in wanted_stale:
            attempted = await tunneld.reset_stale_tunnel(stale_udid) or attempted
    except BaseException:   # cancelled mid-reset: close what the first listing opened
        await tunneld.close_rsds(listing.rsds)
        raise
    if attempted:
        await tunneld.close_rsds(listing.rsds)   # the first listing's handles
        listing = await _list_devices()
    rsds = listing.rsds

    if udid is not None:
        wanted = [r for r in rsds if rsd_udid(r) == udid]
        await tunneld.close_rsds([r for r in rsds if all(r is not w for w in wanted)])
        rsds = wanted
        if not rsds:
            raise DeviceUnavailable(
                f"Device with udid={udid} is not reachable via tunneld.",
                code="device.not_reachable",
            )

    if not rsds:
        raise DeviceUnavailable(
            "tunneld is running but reports no devices. "
            "Plug in via USB and tap Trust, or ensure 'wifi-connections on' was enabled "
            "and the iPhone is on the same network.",
            code="device.not_reachable",
        )

    if len(rsds) > 1:
        await tunneld.close_rsds(rsds)
        udids = ", ".join(rsd_udid(r) or "<?>" for r in rsds)
        raise DeviceUnavailable(
            f"Multiple devices reachable via tunneld: [{udids}]. "
            "Pass --udid to pick one.",
            code="device.multiple",
        )
    return rsds[0]
