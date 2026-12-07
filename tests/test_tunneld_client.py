"""DEV-50, DEV-51: bounded requests to tunneld, and replacing a stale tunnel.

Every test talks to a fake tunneld on an ephemeral local port; the real
tunneld (127.0.0.1:49151) is never contacted."""
from __future__ import annotations

import asyncio
import json
import logging
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

import pytest

from trail_simulator.device import location, tunneld
from trail_simulator.device.injector import DeviceUnavailable

TUNNEL = {"tunnel-address": "fd00::1", "tunnel-port": 5000, "interface": "utun5"}


class FakeTunneld:
    """A tunneld that lists ``tunnels`` and records /cancel and /start-tunnel."""

    def __init__(self) -> None:
        self.tunnels: dict[str, list[dict]] = {}
        self.calls: list[str] = []
        self.on_start = lambda udid: None
        self.hang_s = 0.0
        self.fail_start = False
        self.cancel_removes = True
        outer = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *a):  # noqa: D102
                pass

            def do_GET(self):  # noqa: N802
                url = urlparse(self.path)
                udid = (parse_qs(url.query).get("udid") or [""])[0]
                if outer.hang_s:
                    time.sleep(outer.hang_s)
                if url.path == "/":
                    body, code = outer.tunnels, 200
                elif url.path == "/cancel":
                    outer.calls.append(f"cancel {udid}")
                    if outer.cancel_removes:
                        outer.tunnels.pop(udid, None)
                    body, code = {"data": True}, 200
                elif url.path == "/start-tunnel":
                    outer.calls.append(f"start {udid}")
                    if outer.fail_start:
                        body, code = {"error": "no"}, 501
                    else:
                        outer.on_start(udid)
                        body, code = {"address": "fd00::2", "port": 5001, "interface": "utun6"}, 200
                else:
                    body, code = {}, 404
                data = json.dumps(body).encode()
                self.send_response(code)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.port = self.server.server_address[1]
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()

    def stop(self) -> None:
        self.server.shutdown()
        self.server.server_close()


class FakeRsd:
    def __init__(self, udid: str) -> None:
        self.udid = udid
        self.closed = False

    async def close(self) -> None:
        self.closed = True


@pytest.fixture
def fake(monkeypatch):
    f = FakeTunneld()
    monkeypatch.setattr(tunneld, "_default_address", lambda: ("127.0.0.1", f.port))
    monkeypatch.setattr(tunneld, "tunneld_reachable", lambda *a, **k: True)
    monkeypatch.setattr(tunneld, "_last_reset", {})
    f.sleeps = []

    async def fast_sleep(delay):
        f.sleeps.append((delay, list(f.calls)))
    monkeypatch.setattr(tunneld, "_sleep", fast_sleep)
    f.opened = []
    # An RSD connects only for a tunnel whose address is the "good" one.
    async def open_rsd(details):
        if details["tunnel-address"] != "fd00::2":
            raise TimeoutError("stale")
        rsd = FakeRsd(details["udid"])
        f.opened.append(rsd)
        return rsd
    monkeypatch.setattr(tunneld, "_open_rsd", open_rsd)
    yield f
    f.stop()


def _good(udid: str) -> dict:
    return {"tunnel-address": "fd00::2", "tunnel-port": 5001, "interface": "utun6", "udid": udid}


def _stale(udid: str) -> dict:
    return {**TUNNEL, "udid": udid}


# ---------------------------------------------------------------- DEV-51
@pytest.mark.asyncio
async def test_listing_returns_tunnels(fake):
    fake.tunnels = {"A": [TUNNEL]}
    assert await tunneld.list_tunnels() == {"A": [TUNNEL]}


@pytest.mark.asyncio
async def test_a_listing_that_does_not_answer_fails_with_tunnel_down_and_does_not_block(fake, monkeypatch):
    monkeypatch.setattr(tunneld, "REQUEST_TIMEOUT_S", 0.2)
    fake.hang_s = 1.5
    ticks = 0

    async def ticker():
        nonlocal ticks
        while True:
            await asyncio.sleep(0.02)
            ticks += 1

    t = asyncio.create_task(ticker())
    start = time.monotonic()
    with pytest.raises(DeviceUnavailable) as ei:
        await tunneld.list_tunnels()
    took = time.monotonic() - start
    t.cancel()
    assert ei.value.code == "device.tunnel_down"
    assert "not answering" in str(ei.value)
    assert took < 1.2
    assert ticks >= 5  # the event loop kept running while we waited


@pytest.mark.asyncio
async def test_a_refused_connection_fails_the_same_way(monkeypatch):
    # Port 1 on localhost: nothing listens there.
    monkeypatch.setattr(tunneld, "_default_address", lambda: ("127.0.0.1", 1))
    with pytest.raises(DeviceUnavailable) as ei:
        await tunneld.list_tunnels()
    assert ei.value.code == "device.tunnel_down"


def test_timeouts_are_the_specified_ones():
    assert tunneld.REQUEST_TIMEOUT_S == 5.0
    assert tunneld.START_TUNNEL_TIMEOUT_S == 20.0
    assert tunneld.tunneld_reachable.__defaults__ == (5.0,)


def test_the_blocking_pymobiledevice3_listing_is_not_used():
    import pathlib
    root = pathlib.Path(location.__file__).parent.parent
    for f in root.rglob("*.py"):
        assert "get_tunneld_devices" not in f.read_text(), f


# ---------------------------------------------------------------- DEV-50
@pytest.mark.asyncio
async def test_stale_tunnel_is_replaced_then_the_device_opens(fake):
    fake.tunnels = {"A": [_stale("A")]}
    fake.on_start = lambda udid: fake.tunnels.__setitem__(udid, [_good(udid)])
    rsd = await location._build_service_provider(udid="A")
    assert rsd.udid == "A"
    assert fake.calls == ["cancel A", "start A"]


@pytest.mark.asyncio
async def test_a_reset_is_logged_once_with_the_udid_and_outcome(fake, caplog):
    fake.tunnels = {"A": [_stale("A")]}
    fake.on_start = lambda udid: fake.tunnels.__setitem__(udid, [_good(udid)])
    with caplog.at_level(logging.INFO):
        await location._build_service_provider(udid="A")
    lines = [r.getMessage() for r in caplog.records if "reset stale tunnel" in r.getMessage()]
    assert lines == ["[tunneld] reset stale tunnel for A: ok"]


@pytest.mark.asyncio
async def test_reset_at_most_once_per_60_s_per_udid(fake, monkeypatch):
    now = [1000.0]
    monkeypatch.setattr(tunneld, "_clock", lambda: now[0])
    fake.cancel_removes = False        # the phone is really gone: A stays stale
    fake.tunnels = {"A": [_stale("A")]}
    for _ in range(2):
        with pytest.raises(DeviceUnavailable) as ei:
            await location._build_service_provider(udid="A")
        assert ei.value.code == "device.not_reachable"
    assert fake.calls == ["cancel A", "start A"]   # one reset, not two
    now[0] += 61
    with pytest.raises(DeviceUnavailable):
        await location._build_service_provider(udid="A")
    assert fake.calls == ["cancel A", "start A"] * 2


@pytest.mark.asyncio
async def test_failed_reset_keeps_device_not_reachable_and_is_logged(fake, caplog):
    fake.cancel_removes = False
    fake.fail_start = True
    fake.tunnels = {"A": [_stale("A")]}
    with caplog.at_level(logging.INFO):
        with pytest.raises(DeviceUnavailable) as ei:
            await location._build_service_provider(udid="A")
    assert ei.value.code == "device.not_reachable"
    assert "udid=A" in str(ei.value)
    lines = [r.getMessage() for r in caplog.records if "reset stale tunnel" in r.getMessage()]
    assert len(lines) == 1 and lines[0].startswith("[tunneld] reset stale tunnel for A: failed: ")


@pytest.mark.asyncio
async def test_unpinned_lookup_resets_each_stale_udid(fake):
    fake.tunnels = {"A": [_stale("A")], "B": [_stale("B")]}
    fake.on_start = lambda udid: fake.tunnels.__setitem__(udid, [_good(udid)])
    with pytest.raises(DeviceUnavailable) as ei:
        await location._build_service_provider()
    assert ei.value.code == "device.multiple"      # both came back: still two phones
    assert sorted(fake.calls) == ["cancel A", "cancel B", "start A", "start B"]


@pytest.mark.asyncio
async def test_pinned_lookup_resets_only_its_own_udid(fake):
    fake.tunnels = {"A": [_stale("A")], "B": [_stale("B")]}
    fake.on_start = lambda udid: fake.tunnels.__setitem__(udid, [_good(udid)])
    rsd = await location._build_service_provider(udid="A")
    assert rsd.udid == "A"
    assert fake.calls == ["cancel A", "start A"]


@pytest.mark.asyncio
async def test_nothing_is_reset_when_every_tunnel_connects(fake):
    fake.tunnels = {"A": [_good("A")]}
    rsd = await location._build_service_provider(udid="A")
    assert rsd.udid == "A"
    assert fake.calls == []


@pytest.mark.asyncio
async def test_a_phone_tunneld_does_not_list_is_not_reset(fake):
    fake.tunnels = {}
    with pytest.raises(DeviceUnavailable) as ei:
        await location._build_service_provider(udid="A")
    assert ei.value.code == "device.not_reachable"
    assert fake.calls == []


# ------------------------------------------------- review round 3 fixes
@pytest.mark.asyncio
async def test_the_reachability_probe_does_not_block_the_event_loop(fake, monkeypatch):
    def slow_probe(*a, **k):
        time.sleep(0.5)
        return True
    monkeypatch.setattr(tunneld, "tunneld_reachable", slow_probe)
    ticks = 0

    async def ticker():
        nonlocal ticks
        while True:
            await asyncio.sleep(0.02)
            ticks += 1

    t = asyncio.create_task(ticker())
    assert await location.LocationClient().reachable() is True
    assert ticks >= 5
    ticks = 0
    fake.tunnels = {"A": [_good("A")]}
    await location._build_service_provider(udid="A")
    t.cancel()
    assert ticks >= 5


@pytest.mark.asyncio
async def test_the_first_listings_handles_are_closed_before_relisting(fake):
    fake.tunnels = {"A": [_good("A")], "B": [_stale("B")]}   # B is stale, A connects
    fake.on_start = lambda udid: fake.tunnels.__setitem__(udid, [_good(udid)])
    rsd = await location._build_service_provider(udid="B")
    assert rsd.udid == "B" and not rsd.closed
    # First listing opened A; the relist opened A and B. Only B (the wanted one) stays open.
    assert [r.udid for r in fake.opened] == ["A", "A", "B"]
    assert [r for r in fake.opened if not r.closed] == [rsd]


@pytest.mark.asyncio
async def test_a_lookup_cancelled_during_a_reset_closes_the_first_listings_handles(fake, monkeypatch):
    fake.tunnels = {"A": [_good("A")], "B": [_stale("B")]}   # A connects, B is stale
    started = asyncio.Event()

    async def hang(udid):
        started.set()
        await asyncio.Event().wait()                    # /start-tunnel never answers
    monkeypatch.setattr(tunneld, "start_tunnel", hang)
    task = asyncio.create_task(location._build_service_provider(udid="B"))
    await asyncio.wait_for(started.wait(), 2)
    task.cancel()
    with pytest.raises(asyncio.CancelledError):
        await task
    assert [r.udid for r in fake.opened] == ["A"] and fake.opened[0].closed


@pytest.mark.asyncio
async def test_a_handle_whose_connect_is_cancelled_is_closed(monkeypatch):
    closed = []

    class Rsd:
        def __init__(self, *a, **k): pass
        async def connect(self): await asyncio.Event().wait()
        async def close(self): closed.append(self)
    import pymobiledevice3.remote.remote_service_discovery as rsd_mod
    monkeypatch.setattr(rsd_mod, "RemoteServiceDiscoveryService", Rsd)
    task = asyncio.create_task(tunneld._open_rsd(
        {"tunnel-address": "fd00::1", "tunnel-port": 1, "interface": "utun9"}))
    await asyncio.sleep(0.01)
    task.cancel()
    with pytest.raises(asyncio.CancelledError):
        await task
    assert len(closed) == 1


@pytest.mark.asyncio
async def test_filtered_out_and_multiple_handles_are_closed(fake):
    fake.tunnels = {"A": [_good("A")], "B": [_good("B")]}
    with pytest.raises(DeviceUnavailable) as ei:
        await location._build_service_provider()
    assert ei.value.code == "device.multiple"
    assert all(r.closed for r in fake.opened) and len(fake.opened) == 2
    fake.opened.clear()
    with pytest.raises(DeviceUnavailable) as ei:
        await location._build_service_provider(udid="C")
    assert ei.value.code == "device.not_reachable"
    assert all(r.closed for r in fake.opened) and len(fake.opened) == 2


@pytest.mark.asyncio
async def test_any_failure_to_connect_marks_the_udid_stale_not_the_listing_failed(fake, monkeypatch):
    fake.tunnels = {"A": [_stale("A")]}

    async def boom(details):
        raise OSError(65, "No route to host")      # an OSError that is not a ConnectionError
    monkeypatch.setattr(tunneld, "_open_rsd", boom)
    listing = await tunneld.list_devices()
    assert listing.rsds == [] and listing.stale == ["A"]

    async def incomplete(details):
        raise asyncio.IncompleteReadError(b"", 4)
    monkeypatch.setattr(tunneld, "_open_rsd", incomplete)
    assert (await tunneld.list_devices()).stale == ["A"]


@pytest.mark.asyncio
async def test_a_cancelled_listing_closes_what_it_opened_and_propagates(fake, monkeypatch):
    fake.tunnels = {"A": [_good("A")], "B": [_good("B")]}
    opened = []

    async def open_then_cancel(details):
        if opened:
            raise asyncio.CancelledError()
        rsd = FakeRsd("A")
        opened.append(rsd)
        return rsd
    monkeypatch.setattr(tunneld, "_open_rsd", open_then_cancel)
    with pytest.raises(asyncio.CancelledError):
        await tunneld.list_devices()
    assert opened[0].closed


@pytest.mark.asyncio
async def test_connecting_to_a_tunnel_is_bounded_and_the_handle_closed(monkeypatch):
    import pymobiledevice3.remote.remote_service_discovery as rsd_mod

    made = []

    class Hanging:
        def __init__(self, *a, **k):
            self.closed = False
            made.append(self)

        async def connect(self):
            await asyncio.sleep(30)

        async def close(self):
            self.closed = True

    monkeypatch.setattr(rsd_mod, "RemoteServiceDiscoveryService", Hanging)
    monkeypatch.setattr(tunneld, "CONNECT_TIMEOUT_S", 0.1)
    start = time.monotonic()
    with pytest.raises(TimeoutError):
        await tunneld._open_rsd(TUNNEL)
    assert time.monotonic() - start < 2
    assert made[0].closed


def test_the_shipped_connect_bound_is_five_seconds():
    assert tunneld.CONNECT_TIMEOUT_S == 5.0


@pytest.mark.asyncio
async def test_a_connect_that_times_out_marks_the_udid_stale(fake, monkeypatch):
    fake.tunnels = {"A": [_stale("A")]}

    async def timing_out(details):
        raise TimeoutError()
    monkeypatch.setattr(tunneld, "_open_rsd", timing_out)
    assert (await tunneld.list_devices()).stale == ["A"]


@pytest.mark.asyncio
async def test_a_reset_waits_between_cancel_and_start(fake):
    fake.tunnels = {"A": [_stale("A")]}
    fake.on_start = lambda udid: fake.tunnels.__setitem__(udid, [_good(udid)])
    await location._build_service_provider(udid="A")
    assert fake.sleeps == [(1.5, ["cancel A"])]      # after the cancel, before the start
    assert fake.calls == ["cancel A", "start A"]
