"""Device reconnect: SES-30 on the controller, API-39 over REST."""
from __future__ import annotations

import asyncio

import pytest
from fastapi.testclient import TestClient

import trail_simulator.api.rest as rest_mod
from trail_simulator.device.injector import DeviceUnavailable
from trail_simulator.device.registry import DeviceRegistry
from trail_simulator.main import build_app
from trail_simulator.observatory.journal import Journal
from trail_simulator.session.controller import SessionController, SessionState
from trail_simulator.session.manager import SessionManager
from trail_simulator.session.store import Store


class FakeDevice:
    def __init__(self, fail: BaseException | None = None, delay: float = 0.0):
        self.rebuilds = 0
        self.sets: list[tuple[float, float]] = []
        self.fail = fail
        self.delay = delay

    async def open(self): pass
    async def clear(self): pass
    async def reachable(self): return False

    async def set(self, lat, lon):
        self.sets.append((lat, lon))

    async def rebuild(self):
        self.rebuilds += 1
        if self.delay:
            await asyncio.sleep(self.delay)
        if self.fail is not None:
            raise self.fail


def _controller(tmp_path, dev=None):
    return SessionController(dev or FakeDevice(), Store(tmp_path / "c.db"))


# ---- SES-30 ------------------------------------------------------------------
@pytest.mark.asyncio
@pytest.mark.parametrize("state", [
    SessionState.starting, SessionState.running, SessionState.paused,
    SessionState.stopping, SessionState.following,
])
async def test_running_session_is_left_alone(tmp_path, state):
    dev = FakeDevice()
    c = _controller(tmp_path, dev)
    c._state = state

    assert await c.reconnect_device() == "in_use"

    assert dev.rebuilds == 0 and dev.sets == []
    assert c._state == state


@pytest.mark.asyncio
async def test_reconnecting_session_keeps_its_auto_resume(tmp_path):
    dev = FakeDevice()
    c = _controller(tmp_path, dev)
    c._state = SessionState.reconnecting
    c._last_error = "device: tunnel down"
    pending = asyncio.create_task(asyncio.sleep(60))
    c._reconnect_task = pending

    try:
        assert await c.reconnect_device() == "resuming"
        assert dev.rebuilds == 1
        assert c._state == SessionState.reconnecting
        assert c._last_error == "device: tunnel down"
        assert c._reconnect_task is pending and not pending.done()
    finally:
        pending.cancel()


@pytest.mark.asyncio
async def test_idle_session_with_a_position_is_held_again(tmp_path):
    dev = FakeDevice()
    c = _controller(tmp_path, dev)
    c._current = (25.0, 121.5)

    assert await c.reconnect_device() == "holding"

    assert dev.rebuilds == 1
    assert dev.sets == [(25.0, 121.5)]


@pytest.mark.asyncio
async def test_idle_session_without_a_position_is_ready(tmp_path):
    dev = FakeDevice()
    c = _controller(tmp_path, dev)

    assert await c.reconnect_device() == "ready"

    assert dev.rebuilds == 1 and dev.sets == []


@pytest.mark.asyncio
async def test_failed_rebuild_changes_nothing(tmp_path):
    dev = FakeDevice(fail=DeviceUnavailable("down", code="device.tunnel_down"))
    c = _controller(tmp_path, dev)
    c._state = SessionState.reconnecting
    c._last_error = "device: before"
    c._last_incident = {"id": 3, "code": "device.not_reachable", "remedy": None}
    pending = asyncio.create_task(asyncio.sleep(60))
    c._reconnect_task = pending

    try:
        with pytest.raises(DeviceUnavailable):
            await c.reconnect_device()
        assert c._state == SessionState.reconnecting
        assert c._last_error == "device: before"
        assert c._last_incident["id"] == 3
        assert c._reconnect_task is pending and not pending.done()
    finally:
        pending.cancel()


# ---- API-39 ------------------------------------------------------------------
def _rig(tmp_path, devices=(("UDID-A", "Jack"),), discovered=None, device=None):
    """discovered=None means discovery is disabled."""
    store = Store(path=tmp_path / "s.db")
    registry = DeviceRegistry()
    for udid, name in devices:
        registry.register(udid=udid, name=name)
    dev = device or FakeDevice()
    manager = SessionManager(device_factory=lambda u: dev, store=store)
    journal = Journal(tmp_path / "s.db", version="t")
    discover = None
    calls = {"n": 0}
    if discovered is not None:
        async def discover():
            calls["n"] += 1
            return list(discovered)
    app = build_app(manager, registry, discover=discover, journal=journal)
    return TestClient(app, raise_server_exceptions=False), journal, registry, manager, dev, calls


def test_reconnect_answers_ok_with_the_outcome(tmp_path):
    client, journal, _, _, dev, _ = _rig(tmp_path)

    r = client.post("/api/device/reconnect", headers={"X-Client-Id": "Jack"})

    assert r.status_code == 200
    assert r.json() == {"ok": True, "outcome": "ready"}
    assert dev.rebuilds == 1


def test_late_phone_is_found_and_bound(tmp_path):
    client, _, registry, _, dev, calls = _rig(
        tmp_path, devices=(), discovered=[("UDID-A", "Jack", "ios")]
    )
    assert registry.list_devices() == []

    r = client.post("/api/device/reconnect", headers={"X-Client-Id": "Jack"})

    assert r.status_code == 200
    assert calls["n"] == 1
    assert registry.resolve_client("Jack") == "UDID-A"
    assert dev.rebuilds == 1


def test_tunnel_down_answers_503_with_its_code_and_records_a_rejection(tmp_path):
    dev = FakeDevice(fail=DeviceUnavailable("tunneld is not running", code="device.tunnel_down"))
    client, journal, _, manager, _, _ = _rig(tmp_path, device=dev)
    controller = manager.get_or_create("UDID-A")
    controller._state = SessionState.error
    controller._last_error = "device: before"

    r = client.post("/api/device/reconnect", headers={"X-Client-Id": "Jack"})

    assert r.status_code == 503
    body = r.json()
    assert body["detail"].startswith("device: ")
    assert body["incident"]["code"] == "device.tunnel_down"
    items = journal.list()[0]
    assert [(i["code"], i["kind"]) for i in items] == [("device.tunnel_down", "rejection")]
    assert controller._state == SessionState.error
    assert controller._last_error == "device: before"


def test_failure_without_a_code_is_connection_lost(tmp_path):
    client, *_ = _rig(tmp_path, device=FakeDevice(fail=OSError(49, "gone")))

    r = client.post("/api/device/reconnect", headers={"X-Client-Id": "Jack"})

    assert r.status_code == 503
    assert r.json()["incident"]["code"] == "device.connection_lost"


def test_slow_rebuild_answers_503_connection_lost(tmp_path, monkeypatch):
    monkeypatch.setattr(rest_mod, "RECONNECT_TIMEOUT_S", 0.05)
    client, *_ = _rig(tmp_path, device=FakeDevice(delay=5.0))

    r = client.post("/api/device/reconnect", headers={"X-Client-Id": "Jack"})

    assert r.status_code == 503
    assert r.json()["detail"].startswith("device: ")
    assert r.json()["incident"]["code"] == "device.connection_lost"


def test_no_devices_answers_the_addressing_rejection(tmp_path):
    client, *_ = _rig(tmp_path, devices=(), discovered=[])

    r = client.post("/api/device/reconnect", headers={"X-Client-Id": "Jack"})

    assert r.status_code == 400
    assert r.json()["incident"]["code"] == "addressing.no_devices"


def test_without_discovery_the_registry_is_left_alone(tmp_path):
    client, _, registry, _, dev, calls = _rig(tmp_path, discovered=None)

    r = client.post("/api/device/reconnect", headers={"X-Client-Id": "Jack"})

    assert r.status_code == 200
    assert calls["n"] == 0
    assert registry.list_devices() == [("UDID-A", "Jack")]


def test_catalogue_lists_rejection_for_the_device_codes(tmp_path):
    client, *_ = _rig(tmp_path)
    codes = {c["code"]: c for c in client.get("/api/incident-codes").json()["codes"]}
    for code in ("device.tunnel_down", "device.not_reachable", "device.multiple",
                 "device.connection_lost", "device.adb"):
        assert codes[code]["kinds"] == ["fault", "rejection"]
