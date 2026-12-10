"""Binding refresh (DEV-53, DEV-54, API-40 to API-42, ADR-0064)."""
from __future__ import annotations

import hmac
import logging
from urllib.parse import quote

import pytest
from fastapi import FastAPI
from fastapi.testclient import TestClient

from trail_simulator.api.rest import build_router
from trail_simulator.device import binding_refresh
from trail_simulator.device.binding_refresh import (
    MAX_ATTEMPTS,
    TTL_S,
    BindingRefreshes,
    RefreshError,
)
from trail_simulator.device.registry import DeviceRegistry
from trail_simulator.main import build_app
from trail_simulator.observatory.journal import Journal
from trail_simulator.session.manager import SessionManager
from trail_simulator.session.store import Store


class Clock:
    def __init__(self, t=1000.0):
        self.t = t

    def __call__(self):
        return self.t


@pytest.fixture
def clock():
    return Clock()


@pytest.fixture
def refreshes(clock):
    return BindingRefreshes(clock=clock)


def _wrong(code):
    return "0000" if code != "0000" else "0001"


def _not_pending(refreshes, client="new", udid="UDID-A", code="1234"):
    with pytest.raises(RefreshError) as e:
        refreshes.confirm(client, udid, code)
    assert e.value.mode == "not_pending"
    assert e.value.code == "binding.refresh_not_pending"
    return e.value


def test_request_makes_a_four_digit_code_and_lists_five_minutes(refreshes):
    p = refreshes.request("new", "UDID-A")

    assert len(p.code) == 4 and p.code.isdigit()
    assert (TTL_S, MAX_ATTEMPTS) == (300.0, 3)
    [(listed, left)] = refreshes.pending()
    assert listed is p and left == 300


def test_success_clears_the_request(refreshes):
    p = refreshes.request("new", "UDID-A")

    assert refreshes.confirm("new", "UDID-A", p.code) is p

    assert refreshes.pending() == []
    _not_pending(refreshes, code=p.code)


def test_three_wrong_codes_void_the_request(refreshes):
    p = refreshes.request("new", "UDID-A")
    bad = _wrong(p.code)

    with pytest.raises(RefreshError) as e1:
        refreshes.confirm("new", "UDID-A", bad)
    with pytest.raises(RefreshError) as e2:
        refreshes.confirm("new", "UDID-A", bad)
    with pytest.raises(RefreshError) as e3:
        refreshes.confirm("new", "UDID-A", bad)

    assert (e1.value.mode, e1.value.attempts_left) == ("wrong_code", 2)
    assert str(e1.value) == "Wrong code; 2 attempts left."
    assert e1.value.code == "binding.refresh_wrong_code"
    assert (e2.value.mode, e2.value.attempts_left) == ("wrong_code", 1)
    assert str(e2.value) == "Wrong code; 1 attempt left."
    assert (e3.value.mode, e3.value.attempts_left) == ("voided", 0)
    assert e3.value.code == "binding.refresh_voided"
    assert str(e3.value) == (
        "Wrong code three times; this request is void. Request a new binding refresh."
    )
    # Voided: even the right code now finds nothing.
    _not_pending(refreshes, code=p.code)


def test_a_wrong_code_then_the_right_one_succeeds(refreshes):
    p = refreshes.request("new", "UDID-A")
    with pytest.raises(RefreshError):
        refreshes.confirm("new", "UDID-A", _wrong(p.code))

    assert refreshes.confirm("new", "UDID-A", p.code) is p


def test_expiry_refuses_and_discards(refreshes, clock):
    p = refreshes.request("new", "UDID-A")
    clock.t += 299
    assert len(refreshes.pending()) == 1
    clock.t += 1  # exactly 300 s: expired (at or after expiry)

    assert refreshes.pending() == []
    with pytest.raises(RefreshError) as e:
        refreshes.confirm("new", "UDID-A", p.code)
    assert (e.value.mode, e.value.code) == ("expired", "binding.refresh_expired")
    assert str(e.value) == "The code expired after 5 minutes. Request a new binding refresh."
    _not_pending(refreshes, code=p.code)


def test_a_replacing_request_keeps_its_attempts_and_voids_the_old_code(refreshes):
    old = refreshes.request("old", "UDID-A")
    new = refreshes.request("new", "UDID-A")

    assert [p for p, _ in refreshes.pending()] == [new]
    _not_pending(refreshes, client="old", code=old.code)
    # The old client's try did not burn the new request's attempts.
    with pytest.raises(RefreshError) as e:
        refreshes.confirm("new", "UDID-A", _wrong(new.code))
    assert e.value.attempts_left == 2
    assert refreshes.confirm("new", "UDID-A", new.code) is new


def test_another_client_cannot_use_or_burn_a_request(refreshes):
    p = refreshes.request("new", "UDID-A")

    for _ in range(5):
        err = _not_pending(refreshes, client="intruder", code=_wrong(p.code))
    assert str(err) == (
        "No binding refresh is waiting for this client and device. Request a new one."
    )

    assert refreshes.confirm("new", "UDID-A", p.code) is p  # attempts untouched


def test_a_request_for_another_device_is_not_pending(refreshes):
    p = refreshes.request("new", "UDID-A")
    _not_pending(refreshes, udid="UDID-B", code=p.code)


def test_the_code_is_compared_in_constant_time(refreshes, monkeypatch):
    calls = []
    real = hmac.compare_digest

    def spy(a, b):
        calls.append((a, b))
        return real(a, b)

    monkeypatch.setattr(binding_refresh.hmac, "compare_digest", spy)
    p = refreshes.request("new", "UDID-A")

    refreshes.confirm("new", "UDID-A", p.code)

    assert calls == [(p.code.encode(), p.code.encode())]


def test_a_non_ascii_code_is_a_wrong_code_not_a_type_error(refreshes):
    refreshes.request("new", "UDID-A")

    with pytest.raises(RefreshError) as e:
        refreshes.confirm("new", "UDID-A", "١٢٣٤")

    assert e.value.mode == "wrong_code"


# ---------------------------------------------------------------- REST ----


class _StubDevice:
    async def open(self): pass
    async def set(self, lat, lon): pass
    async def clear(self): pass
    async def reachable(self): return True


def _registry():
    registry = DeviceRegistry()
    registry.register(udid="UDID-A", name="Jack")
    registry.register(udid="UDID-B", name="Spare")
    return registry


@pytest.fixture
def rest(tmp_path, clock):
    registry = _registry()
    manager = SessionManager(
        device_factory=lambda u: _StubDevice(), store=Store(path=tmp_path / "s.db")
    )
    app = FastAPI()
    app.include_router(
        build_router(manager, registry, refreshes=BindingRefreshes(clock=clock)),
        prefix="/api",
    )
    return TestClient(app), registry


def _body(client_id="new", udid="UDID-A", **extra):
    return {"client_id": client_id, "udid": udid, **extra}


def _code(client, udid="UDID-A"):
    pending = client.get("/api/bind/refresh").json()["pending"]
    return next(p["code"] for p in pending if p["udid"] == udid)


def test_request_answers_without_the_code(rest):
    client, _ = rest

    r = client.post("/api/bind/refresh", json=_body())

    assert r.status_code == 200
    assert r.json() == {"ok": True, "expires_in_s": 300, "attempts": 3}


def test_request_for_an_unconnected_device_is_404_with_a_string_detail(rest):
    client, _ = rest

    r = client.post("/api/bind/refresh", json=_body(udid="GHOST"))

    assert r.status_code == 404
    assert isinstance(r.json()["detail"], str)
    assert client.get("/api/bind/refresh").json() == {"pending": []}


def test_request_logs_the_code_at_warning_level(rest, caplog):
    client, _ = rest
    with caplog.at_level(logging.WARNING, logger="trail_simulator.api.rest"):
        client.post("/api/bind/refresh", json=_body(client_id="Anna’s iPhone"))
        code = _code(client)

    warnings = [r for r in caplog.records if r.levelno == logging.WARNING]
    assert len(warnings) == 1
    assert f"binding refresh code {code}" in warnings[0].getMessage()
    assert "'Anna’s iPhone'" in warnings[0].getMessage()
    assert "'Jack'" in warnings[0].getMessage()


def test_pending_lists_the_request_for_the_host_pages(rest, clock):
    client, _ = rest
    client.post("/api/bind/refresh", json=_body())
    clock.t += 65

    [item] = client.get("/api/bind/refresh").json()["pending"]

    assert item["udid"] == "UDID-A" and item["device_name"] == "Jack"
    assert item["client_id"] == "new" and len(item["code"]) == 4
    assert item["expires_in_s"] == 235
    clock.t += 300
    assert client.get("/api/bind/refresh").json() == {"pending": []}


def test_full_takeover(rest):
    client, _ = rest
    assert client.post("/api/bind", json=_body("old")).status_code == 200
    assert client.post("/api/bind", json=_body("new")).status_code == 409
    client.post("/api/bind/refresh", json=_body("new"))

    r = client.post("/api/bind/refresh/confirm", json=_body("new", code=_code(client)))

    assert r.status_code == 200 and r.json() == {"ok": True}
    devices = {d["udid"]: d["bound_client_id"] for d in client.get("/api/devices").json()["devices"]}
    assert devices["UDID-A"] == "new"
    assert client.get("/api/bind/refresh").json() == {"pending": []}
    assert client.get("/api/status", headers={"X-Client-Id": "new"}).status_code == 200
    # The previous holder is out (two devices, so it cannot auto-bind).
    assert client.get("/api/status", headers={"X-Client-Id": "old"}).status_code == 400


def test_takeover_works_for_a_percent_encoded_client_id(rest):
    client, _ = rest
    raw = "Anna’s iPhone"
    client.post("/api/bind", json=_body("old"))
    client.post("/api/bind/refresh", json=_body(raw))
    client.post("/api/bind/refresh/confirm", json=_body(raw, code=_code(client)))

    r = client.get("/api/status", headers={"X-Client-Id": quote(raw, safe="")})

    assert r.status_code == 200


def test_takeover_detaches_the_requesters_previous_device(rest):
    client, registry = rest
    client.post("/api/bind", json=_body("old", "UDID-A"))
    client.post("/api/bind", json=_body("new", "UDID-B"))
    client.post("/api/bind/refresh", json=_body("new", "UDID-A"))

    client.post("/api/bind/refresh/confirm", json=_body("new", "UDID-A", code=_code(client)))

    assert registry.resolve_client("new") == "UDID-A"
    assert registry.client_for("UDID-B") is None
    assert registry.resolve_client("old") is None


def test_wrong_code_three_times(rest):
    client, registry = rest
    client.post("/api/bind", json=_body("old"))
    client.post("/api/bind/refresh", json=_body("new"))
    bad = _wrong(_code(client))

    answers = [
        client.post("/api/bind/refresh/confirm", json=_body(code=bad)) for _ in range(3)
    ]

    assert [a.status_code for a in answers] == [403, 403, 403]
    assert [a.json()["detail"]["refresh"] for a in answers] == ["wrong_code", "wrong_code", "voided"]
    assert [a.json()["detail"]["attempts_left"] for a in answers] == [2, 1, 0]
    assert answers[0].json()["detail"]["reason"] == "Wrong code; 2 attempts left."
    assert registry.client_for("UDID-A") == "old"
    assert client.get("/api/bind/refresh").json() == {"pending": []}


def test_expired_code_is_410(rest, clock):
    client, registry = rest
    client.post("/api/bind", json=_body("old"))
    client.post("/api/bind/refresh", json=_body("new"))
    code = _code(client)
    clock.t += 300

    r = client.post("/api/bind/refresh/confirm", json=_body(code=code))

    assert r.status_code == 410
    assert r.json()["detail"]["refresh"] == "expired"
    assert registry.client_for("UDID-A") == "old"


def test_confirm_without_a_request_is_404_not_pending(rest):
    client, _ = rest

    r = client.post("/api/bind/refresh/confirm", json=_body(code="1234"))

    assert r.status_code == 404
    assert r.json()["detail"] == {
        "refresh": "not_pending",
        "reason": "No binding refresh is waiting for this client and device. Request a new one.",
        "attempts_left": 0,
    }


def test_confirm_for_an_unknown_udid_is_404_with_a_string_detail(rest):
    client, _ = rest
    client.post("/api/bind/refresh", json=_body())

    r = client.post("/api/bind/refresh/confirm", json=_body(udid="GHOST", code="1234"))

    assert r.status_code == 404 and isinstance(r.json()["detail"], str)
    # No attempt of the pending request was used.
    ok = client.post("/api/bind/refresh/confirm", json=_body(code=_code(client)))
    assert ok.status_code == 200


def test_confirm_needs_a_code_of_one_to_sixteen_characters(rest):
    client, _ = rest
    assert client.post("/api/bind/refresh/confirm", json=_body(code="")).status_code == 422
    assert client.post("/api/bind/refresh/confirm", json=_body(code="1" * 17)).status_code == 422


def test_a_wrong_code_is_recorded_with_its_incident_code_and_remedy(tmp_path):
    registry = _registry()
    manager = SessionManager(
        device_factory=lambda u: _StubDevice(), store=Store(path=tmp_path / "s.db")
    )
    journal = Journal(tmp_path / "s.db", version="test")
    client = TestClient(build_app(manager, registry, journal=journal))
    client.post("/api/bind/refresh", json=_body())
    bad = _wrong(_code(client))

    r = client.post("/api/bind/refresh/confirm", json=_body(code=bad))

    assert r.status_code == 403
    body = r.json()
    assert body["detail"]["refresh"] == "wrong_code"
    assert body["incident"]["code"] == "binding.refresh_wrong_code"
    assert body["incident"]["remedy"]
    assert journal.get(body["incident"]["id"])["message"] == "Wrong code; 2 attempts left."
