"""Binding refresh (DEV-53, DEV-54, API-40 to API-42, ADR-0064)."""
from __future__ import annotations

import hmac

import pytest

from trail_simulator.device import binding_refresh
from trail_simulator.device.binding_refresh import (
    MAX_ATTEMPTS,
    TTL_S,
    BindingRefreshes,
    RefreshError,
)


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
