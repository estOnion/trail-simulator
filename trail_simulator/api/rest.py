from __future__ import annotations

import asyncio
import logging
from dataclasses import asdict
from typing import Awaitable, Callable
from urllib.parse import unquote

from fastapi import APIRouter, Header, Query
from pydantic import BaseModel, Field

from ..device.binding_refresh import (
    MAX_ATTEMPTS,
    TTL_S,
    BindingRefreshes,
    RefreshError,
)
from ..device.registry import (
    DeviceAlreadyBoundError,
    DeviceRegistry,
    DuplicateClientIdError,
)
from ..device.injector import DeviceUnavailable
from ..geocode import GeocodeError, search as geocode_search
from ..routing.osrm import RouteError
from .diagnostics import diagnose_unroutable
from .errors import CodedHTTPException
from ..session.controller import SessionController
from ..session.manager import SessionManager


class Destination(BaseModel):
    lat: float = Field(..., ge=-90, le=90)
    lon: float = Field(..., ge=-180, le=180)


class StartReq(BaseModel):
    start_lat: float = Field(..., ge=-90, le=90)
    start_lon: float = Field(..., ge=-180, le=180)
    destinations: list[Destination] = Field(..., min_length=1)
    speed_kmh: float = Field(..., gt=0, le=20)
    loop: bool = False
    skip_cooldown: bool = False


class RetargetReq(BaseModel):
    destinations: list[Destination] = Field(..., min_length=1)
    loop: bool | None = None


class SpeedReq(BaseModel):
    speed_kmh: float = Field(..., gt=0, le=20)


class BindReq(BaseModel):
    client_id: str = Field(..., min_length=1)
    udid: str = Field(..., min_length=1)


class RefreshConfirmReq(BindReq):
    code: str = Field(..., min_length=1, max_length=16)


class FollowReq(BaseModel):
    follower_client_id: str = Field(..., min_length=1)
    leader_client_id: str = Field(..., min_length=1)


class UnfollowReq(BaseModel):
    client_id: str = Field(..., min_length=1)


log = logging.getLogger(__name__)

# API-41: how each refused confirmation is answered.
_REFRESH_STATUS = {"wrong_code": 403, "voided": 403, "expired": 410, "not_pending": 404}

# API-39: the longest a device reconnect may take before it answers 503.
RECONNECT_TIMEOUT_S = 20.0

Discoverer = Callable[[], Awaitable[list[tuple[str, str, str]]]]


def build_router(
    manager: SessionManager,
    registry: DeviceRegistry,
    discover: Discoverer | None = None,
    refreshes: BindingRefreshes | None = None,
) -> APIRouter:
    r = APIRouter()
    if refreshes is None:
        refreshes = BindingRefreshes()

    def _resolve(
        x_client_id: str | None,
        x_device_name: str | None,
        client: str | None,
        device: str | None,
    ) -> SessionController:
        # The iOS app percent-encodes the client ID (IOS-04) because iOS cuts a
        # header value at the first non-Latin-1 character (curly apostrophe).
        # Decode it; IDs without '%' pass through unchanged.
        if x_client_id is not None:
            x_client_id = unquote(x_client_id)
        cid = x_client_id or client
        if cid:
            udid = registry.resolve_client(cid)
            if udid is None:
                udid = registry.auto_bind(cid)
            if udid is None:
                why = diagnose_unroutable(registry, cid, None)
                raise CodedHTTPException(
                    400,
                    f"Unbound client id: {why.text}. "
                    f"POST /api/bind to choose a device.",
                    why.code,
                )
            return manager.get_or_create(udid)

        # Fallback: legacy device-name path (web frontend / single device).
        # The web client percent-encodes the name because device names carry
        # non-Latin-1 chars (curly apostrophe) that the Fetch API rejects in a
        # raw header. Decode it; raw names (iOS, no '%') pass through unchanged.
        if x_device_name is not None:
            x_device_name = unquote(x_device_name)
        name = x_device_name or device
        udid = registry.resolve(name) if name else None
        if udid is None:
            udid = registry.default_udid()
        if udid is None:
            why = diagnose_unroutable(registry, None, name)
            if name is None:
                raise CodedHTTPException(
                    400,
                    f"Cannot pick a device: {why.text}. "
                    f"Send X-Client-Id or X-Device-Name.",
                    why.code,
                )
            raise CodedHTTPException(
                404,
                f"No backend device registered for name {name!r}: {why.text}.",
                why.code,
            )
        return manager.get_or_create(udid)

    @r.get("/devices")
    async def list_devices():
        if discover is not None:
            registry.sync(await discover())
        return {
            "devices": [
                {
                    "udid": u,
                    "name": n,
                    "bound_client_id": registry.client_for(u),
                    "type": registry.type_for(u),
                }
                for u, n in registry.list_devices()
            ]
        }

    @r.get("/clients")
    async def list_clients():
        out = []
        for cid, udid, name in registry.list_clients():
            c = manager.get(udid)
            state = c.status().state.value if c else "idle"
            out.append({"client_id": cid, "name": name, "state": state})
        return {"clients": out}

    @r.post("/bind")
    async def bind(req: BindReq):
        if registry.name_for(req.udid) is None:
            raise CodedHTTPException(
                404,
                f"No connected device with udid {req.udid!r}.",
                "binding.unknown_device",
            )
        try:
            registry.bind(req.client_id, req.udid)
        except (DuplicateClientIdError, DeviceAlreadyBoundError) as e:
            raise CodedHTTPException(409, str(e), "binding.conflict")
        return {"ok": True}

    @r.post("/rebind")
    async def rebind(req: BindReq):
        """Operator takeover (backend/web-admin only — not used by the phone
        app): force-reassign a device to a new client UUID, evicting the
        previous binding."""
        if registry.name_for(req.udid) is None:
            raise CodedHTTPException(
                404,
                f"No connected device with udid {req.udid!r}.",
                "binding.unknown_device",
            )
        registry.force_bind(req.client_id, req.udid)
        return {"ok": True}

    def _require_connected(udid: str) -> None:
        if registry.name_for(udid) is None:
            raise CodedHTTPException(
                404,
                f"No connected device with udid {udid!r}.",
                "binding.unknown_device",
            )

    @r.post("/bind/refresh")
    async def bind_refresh(req: BindReq):
        """A client asks to take over a device (DEV-53). The code goes to the
        host's log and pages only, never back to the requester."""
        _require_connected(req.udid)
        pending = refreshes.request(req.client_id, req.udid)
        log.warning(
            "binding refresh code %s: client %r asks to take over %r "
            "(valid 5 min, 3 attempts)",
            pending.code,
            req.client_id,
            registry.name_for(req.udid),
        )
        return {"ok": True, "expires_in_s": int(TTL_S), "attempts": MAX_ATTEMPTS}

    @r.post("/bind/refresh/confirm")
    async def bind_refresh_confirm(req: RefreshConfirmReq):
        """The client presents the code: take the device over (DEV-54)."""
        _require_connected(req.udid)
        try:
            refreshes.confirm(req.client_id, req.udid, req.code)
        except RefreshError as e:
            raise CodedHTTPException(
                _REFRESH_STATUS[e.mode],
                {"refresh": e.mode, "reason": str(e), "attempts_left": e.attempts_left},
                e.code,
            )
        registry.force_bind(req.client_id, req.udid)
        log.info(
            "binding refresh confirmed: client %r took over %r",
            req.client_id,
            registry.name_for(req.udid),
        )
        return {"ok": True}

    @r.get("/bind/refresh")
    async def bind_refresh_pending():
        """Pending requests with their codes, for the host's pages (API-42)."""
        return {
            "pending": [
                {
                    "udid": p.udid,
                    "device_name": registry.name_for(p.udid) or p.udid,
                    "client_id": p.client_id,
                    "code": p.code,
                    "expires_in_s": left,
                }
                for p, left in refreshes.pending()
            ]
        }

    @r.post("/follow")
    async def follow(req: FollowReq):
        f_udid = registry.resolve_client(req.follower_client_id)
        if f_udid is None:
            raise CodedHTTPException(404, "Unknown follower client id.", "follow.unknown_client")
        l_udid = registry.resolve_client(req.leader_client_id)
        if l_udid is None:
            raise CodedHTTPException(404, "Unknown leader client id.", "follow.unknown_client")
        if f_udid == l_udid:
            raise CodedHTTPException(400, "A device cannot follow itself.", "follow.self")
        follower = manager.get_or_create(f_udid)
        leader = manager.get_or_create(l_udid)
        label = registry.name_for(l_udid) or req.leader_client_id
        await follower.follow(leader, label)
        return {"ok": True}

    @r.post("/unfollow")
    async def unfollow(req: UnfollowReq):
        udid = registry.resolve_client(req.client_id)
        if udid is None:
            raise CodedHTTPException(404, "Unknown client id.", "follow.unknown_client")
        await manager.get_or_create(udid).unfollow()
        return {"ok": True}

    @r.get("/status")
    async def status(
        x_client_id: str | None = Header(default=None),
        x_device_name: str | None = Header(default=None),
        client: str | None = Query(default=None),
        device: str | None = Query(default=None),
    ):
        controller = _resolve(x_client_id, x_device_name, client, device)
        return _to_dict(controller.status())

    @r.post("/session")
    async def start(
        req: StartReq,
        x_client_id: str | None = Header(default=None),
        x_device_name: str | None = Header(default=None),
        client: str | None = Query(default=None),
        device: str | None = Query(default=None),
    ):
        controller = _resolve(x_client_id, x_device_name, client, device)
        dests = [(d.lat, d.lon) for d in req.destinations]
        try:
            decision = await controller.start(
                req.start_lat, req.start_lon,
                dests,
                req.speed_kmh,
                loop=req.loop,
                skip_cooldown=req.skip_cooldown,
            )
        except RuntimeError as e:
            raise _conflict(e)
        if not decision.allowed:
            raise CodedHTTPException(
                429,
                {
                    "cooldown": True,
                    "required_wait_s": decision.required_wait_s,
                    "jump_km": decision.jump_km,
                    "reason": decision.reason,
                },
                "safety.cooldown",
                # Point the session's status snapshot at this same incident.
                after_record=controller.note_incident,
            )
        return {"ok": True, "reason": decision.reason}

    @r.post("/retarget")
    async def retarget(
        req: RetargetReq,
        x_client_id: str | None = Header(default=None),
        x_device_name: str | None = Header(default=None),
        client: str | None = Query(default=None),
        device: str | None = Query(default=None),
    ):
        controller = _resolve(x_client_id, x_device_name, client, device)
        dests = [(d.lat, d.lon) for d in req.destinations]
        try:
            await controller.update_destinations(dests, loop=req.loop)
        except RuntimeError as e:
            raise _conflict(e)
        except RouteError as e:
            raise CodedHTTPException(502, f"route: {e}", e.code)
        return {"ok": True}

    @r.post("/speed")
    async def speed(
        req: SpeedReq,
        x_client_id: str | None = Header(default=None),
        x_device_name: str | None = Header(default=None),
        client: str | None = Query(default=None),
        device: str | None = Query(default=None),
    ):
        controller = _resolve(x_client_id, x_device_name, client, device)
        try:
            await controller.change_speed(req.speed_kmh)
        except RouteError as e:
            raise CodedHTTPException(502, f"route: {e}", e.code)
        return {"ok": True}

    @r.post("/pause")
    async def pause(
        x_client_id: str | None = Header(default=None),
        x_device_name: str | None = Header(default=None),
        client: str | None = Query(default=None),
        device: str | None = Query(default=None),
    ):
        controller = _resolve(x_client_id, x_device_name, client, device)
        await controller.pause()
        return {"ok": True}

    @r.post("/resume")
    async def resume(
        x_client_id: str | None = Header(default=None),
        x_device_name: str | None = Header(default=None),
        client: str | None = Query(default=None),
        device: str | None = Query(default=None),
    ):
        controller = _resolve(x_client_id, x_device_name, client, device)
        await controller.resume()
        return {"ok": True}

    @r.post("/stop")
    async def stop(
        x_client_id: str | None = Header(default=None),
        x_device_name: str | None = Header(default=None),
        client: str | None = Query(default=None),
        device: str | None = Query(default=None),
    ):
        controller = _resolve(x_client_id, x_device_name, client, device)
        await controller.stop()
        return {"ok": True}

    @r.post("/reset")
    async def reset(
        x_client_id: str | None = Header(default=None),
        x_device_name: str | None = Header(default=None),
        client: str | None = Query(default=None),
        device: str | None = Query(default=None),
    ):
        controller = _resolve(x_client_id, x_device_name, client, device)
        try:
            await controller.reset_device()
        except RuntimeError as e:
            raise _conflict(e)
        return {"ok": True}

    @r.post("/device/reconnect")
    async def device_reconnect(
        x_client_id: str | None = Header(default=None),
        x_device_name: str | None = Header(default=None),
        client: str | None = Query(default=None),
        device: str | None = Query(default=None),
    ):
        """Look for the phone again and rebuild its connection (API-39)."""
        if discover is not None:
            registry.sync(await discover())
        controller = _resolve(x_client_id, x_device_name, client, device)
        try:
            outcome = await asyncio.wait_for(
                controller.reconnect_device(), RECONNECT_TIMEOUT_S
            )
        except DeviceUnavailable as e:
            raise CodedHTTPException(503, f"device: {e}", e.code or "device.connection_lost")
        except TimeoutError:
            raise CodedHTTPException(
                503,
                f"device: rebuilding the connection took longer than {RECONNECT_TIMEOUT_S:g} s",
                "device.connection_lost",
            )
        except OSError as e:
            raise CodedHTTPException(503, f"device: {e}", "device.connection_lost")
        return {"ok": True, "outcome": outcome}

    @r.get("/search")
    async def search(q: str = "", limit: int = 8):
        query = q.strip()
        if not query:
            return {"results": []}
        capped = max(1, min(20, limit))
        try:
            results = await geocode_search(query, limit=capped)
        except GeocodeError as e:
            raise CodedHTTPException(502, f"geocode: {e}", "geocode.service_down")
        return {"results": results}

    return r


def _conflict(e: RuntimeError) -> CodedHTTPException:
    """A refused session action as a 409 carrying the action's incident code."""
    return CodedHTTPException(409, str(e), getattr(e, "code", "request.invalid"))


def _to_dict(s) -> dict:
    d = asdict(s)
    d["state"] = s.state.value
    return d
