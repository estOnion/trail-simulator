from __future__ import annotations

import logging
from typing import Any

log = logging.getLogger(__name__)

# DEV-17 / ADR-0063: apostrophe forms that count as one character when a client
# ID is matched to a device name.
_APOSTROPHES = str.maketrans({"’": "'", "‘": "'", "`": "'", "´": "'"})


def normalize_name(name: str) -> str:
    """Loose form of a name: one apostrophe form, lower case, single spaces."""
    return " ".join(name.translate(_APOSTROPHES).lower().split())


class DuplicateDeviceNameError(RuntimeError):
    """Two iPhones report the same DeviceName — the user must rename one."""


class DuplicateClientIdError(RuntimeError):
    """Another device already registered this client UUID."""


class DeviceAlreadyBoundError(RuntimeError):
    """This device (UDID) is already controlled by another client UUID."""


class DeviceRegistry:
    """In-memory map from human DeviceName to iPhone UDID.

    Populated at startup from pymobiledevice3 lockdown for each --udid the
    user passed (or the single auto-detected device). The TrailController
    iOS app sends UIDevice.current.name in the X-Device-Name header; the
    backend routes the request to the matching session.
    """

    def __init__(self) -> None:
        self._by_name: dict[str, str] = {}
        self._by_udid: dict[str, str] = {}
        self._client_to_udid: dict[str, str] = {}
        self._udid_to_client: dict[str, str] = {}
        self._type_by_udid: dict[str, str] = {}

    def register(self, udid: str, name: str, device_type: str = "ios") -> None:
        if name in self._by_name and self._by_name[name] != udid:
            raise DuplicateDeviceNameError(
                f"Two iPhones share the name {name!r}. Rename one in "
                "Settings → General → About → Name and restart the backend."
            )
        self._by_name[name] = udid
        self._by_udid[udid] = name
        self._type_by_udid[udid] = device_type

    def sync(self, discovered: list[tuple[str, str, str]]) -> None:
        """Reconcile the registry against the currently-connected devices.

        `discovered` is a list of (udid, name, device_type). Devices that
        appeared are added; renamed devices are updated; devices that vanished
        are dropped along with any client binding they held (so a reconnecting
        phone with the same UUID can re-bind, and a stale binding never routes
        to a gone device)."""
        present = {udid for udid, _, _ in discovered}

        self._by_name = {name: udid for udid, name, _ in discovered}
        self._by_udid = {udid: name for udid, name, _ in discovered}
        self._type_by_udid = {udid: dtype for udid, _, dtype in discovered}

        for udid in [u for u in self._udid_to_client if u not in present]:
            client_id = self._udid_to_client.pop(udid)
            self._client_to_udid.pop(client_id, None)

    def type_for(self, udid: str) -> str:
        """Device type ('ios' / 'android'). Defaults to 'ios' for unknown keys."""
        return self._type_by_udid.get(udid, "ios")

    def resolve(self, name: str) -> str | None:
        return self._by_name.get(name)

    def match_name(self, text: str) -> str | None:
        """UDID of the device whose name `text` matches (DEV-17): an exact name
        wins; otherwise the one device whose name is equal under
        `normalize_name`. Two or more loose matches match nothing."""
        udid = self._by_name.get(text)
        if udid is not None:
            return udid
        wanted = normalize_name(text)
        loose = [u for u, n in self._by_udid.items() if normalize_name(n) == wanted]
        return loose[0] if len(loose) == 1 else None

    def name_for(self, udid: str) -> str | None:
        return self._by_udid.get(udid)

    def list_devices(self) -> list[tuple[str, str]]:
        return [(u, n) for u, n in self._by_udid.items()]

    def default_udid(self) -> str | None:
        return next(iter(self._by_udid)) if len(self._by_udid) == 1 else None

    def bind(self, client_id: str, udid: str) -> None:
        existing = self._client_to_udid.get(client_id)
        if existing is not None and existing != udid:
            raise DuplicateClientIdError(
                f"client id {client_id!r} is already bound to another device."
            )
        old = self._udid_to_client.get(udid)
        if old is not None and old != client_id:
            raise DeviceAlreadyBoundError(
                f"device {udid!r} is already controlled by another client."
            )
        self._client_to_udid[client_id] = udid
        self._udid_to_client[udid] = client_id

    def force_bind(self, client_id: str, udid: str) -> None:
        """Operator takeover: reassign `udid` to `client_id`, evicting whatever
        client currently holds the device and detaching `client_id` from any
        device it previously held. Used by operator takeover and by a confirmed
        binding refresh (DEV-54); the regular bind() refuses collisions."""
        old_client = self._udid_to_client.get(udid)
        if old_client is not None and old_client != client_id:
            self._client_to_udid.pop(old_client, None)
        old_udid = self._client_to_udid.get(client_id)
        if old_udid is not None and old_udid != udid:
            self._udid_to_client.pop(old_udid, None)
        self._client_to_udid[client_id] = udid
        self._udid_to_client[udid] = client_id

    def resolve_client(self, client_id: str) -> str | None:
        return self._client_to_udid.get(client_id)

    def client_for(self, udid: str) -> str | None:
        return self._udid_to_client.get(udid)

    def auto_bind(self, client_id: str) -> str | None:
        """Bind `client_id` to a device without an explicit POST /api/bind.

        Two signals, tried in order:
          1. `client_id` matches a registered DeviceName (exactly, else loosely;
             see `match_name`). The iOS app defaults its identity to
             UIDevice.current.name, so a phone that has not overridden it in
             Settings names itself. The binding is stored under `client_id` as
             sent.
          2. Exactly one device is registered, so there is nothing to guess.
        Returns None when neither applies, or when the device that would be
        chosen is already held by another client.
        """
        udid = self.match_name(client_id)
        if udid is None and len(self._by_udid) == 1:
            udid = next(iter(self._by_udid))
        if udid is None:
            return None
        existing = self._udid_to_client.get(udid)
        if existing is not None and existing != client_id:
            return None
        self.bind(client_id, udid)
        return udid

    def list_clients(self) -> list[tuple[str, str, str]]:
        return [
            (cid, udid, self._by_udid.get(udid, ""))
            for cid, udid in self._client_to_udid.items()
        ]


async def fetch_device_name(udid: str) -> str:
    """Read DeviceName from pymobiledevice3 lockdown for the given UDID."""
    from pymobiledevice3.lockdown import create_using_usbmux

    lockdown = create_using_usbmux(serial=udid)
    name = (
        getattr(lockdown, "device_name", None)
        or (getattr(lockdown, "all_values", {}) or {}).get("DeviceName")
    )
    if not name:
        raise RuntimeError(f"lockdown returned no DeviceName for {udid}")
    return str(name)
