from __future__ import annotations

from trail_simulator.device import tunneld


def test_start_instructions_windows(monkeypatch):
    monkeypatch.setattr(tunneld.sys, "platform", "win32")
    msg = tunneld.start_instructions()
    assert "Administrator" in msg
    assert "run-tunneld.ps1" in msg
    assert "sudo" not in msg


def test_start_instructions_macos(monkeypatch):
    monkeypatch.setattr(tunneld.sys, "platform", "darwin")
    msg = tunneld.start_instructions()
    assert "sudo pymobiledevice3 remote tunneld" in msg
    assert "sudo ./scripts/install.sh --tunneld-only" in msg
    assert "Administrator" not in msg


def test_start_instructions_windows_do_not_mention_the_macos_installer(monkeypatch):
    monkeypatch.setattr(tunneld.sys, "platform", "win32")
    assert "--tunneld-only" not in tunneld.start_instructions()


def test_tunnel_down_remedy_names_the_tunneld_only_install_and_the_restart():
    from trail_simulator.observatory.catalogue import CATALOGUE

    remedy = CATALOGUE["device.tunnel_down"].remedy
    assert "sudo ./scripts/install.sh --tunneld-only" in remedy
    assert "launchctl kickstart -k system/com.trail-simulator.tunneld" in remedy


def test_installer_scripts_parse_and_take_the_flag():
    import pathlib
    import subprocess

    root = pathlib.Path(__file__).resolve().parent.parent / "scripts"
    for name in ("install.sh", "uninstall.sh"):
        script = root / name
        subprocess.run(["bash", "-n", str(script)], check=True)
        assert "--tunneld-only" in script.read_text()
    # The installer refuses, installing nothing, when another tunneld holds the port.
    text = (root / "install.sh").read_text()
    assert "nc -z 127.0.0.1 49151" in text
    assert "a tunneld is already running" in text.lower()


def test_tunnel_not_running_raises_device_unavailable_with_tunnel_down_code(monkeypatch):
    import asyncio

    import pytest

    from trail_simulator.device import location
    from trail_simulator.device.injector import DeviceUnavailable

    monkeypatch.setattr(tunneld, "tunneld_reachable", lambda *a, **k: False)
    with pytest.raises(DeviceUnavailable) as ei:
        asyncio.run(location._build_service_provider(udid="U"))
    assert ei.value.code == "device.tunnel_down"
