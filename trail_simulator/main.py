from __future__ import annotations

import argparse
import asyncio
import logging
import os
import signal
import subprocess
import sys
import time
import webbrowser
from contextlib import asynccontextmanager
from pathlib import Path

import uvicorn
from fastapi import FastAPI
from fastapi.responses import FileResponse
from fastapi.staticfiles import StaticFiles

from .api.rest import build_router
from .api.ws import build_ws_router
from .api.ws_steps import build_ws_steps_router
from .observatory import lifecycle as observatory_lifecycle
from .observatory.handlers import install as install_handlers
from .observatory.identity import Identity
from .observatory.journal import Journal
from .observatory.logbuffer import LogRingBuffer
from .observatory.router import build_incident_router
from .config import FRONTEND_DIR, SETTINGS
from .device.android import android_sdk_int, list_android_devices
from .device.android_location import AndroidLocationClient
from .device.developer_mode import preflight
from .device.location import LocationClient
from .device.multi_location import MultiLocationClient
from .device.discovery import discover_connected, discover_ios
from .device.registry import DeviceRegistry, fetch_device_name
from .device.tunneld import start_instructions, tunneld_reachable
from .session.controller import SessionController
from .session.manager import SessionManager
from .session.store import Store


log = logging.getLogger("trail_simulator")


class _StubLocation(LocationClient):
    """No-op device for --dev-no-device mode: lets the tick loop run so the
    browser UI can be exercised without a plugged-in iPhone."""

    async def open(self) -> None:  # noqa: D401
        log.info("[stub] device open()")

    async def set(self, lat: float, lon: float) -> None:
        pass

    async def clear(self) -> None:
        log.info("[stub] device clear()")

    async def rebuild(self) -> None:
        log.info("[stub] device rebuild()")


def _make_device_factory(android_serials: set[str]):
    """Dispatch each opaque device key to the right adapter: ADB serials in
    `android_serials` → AndroidLocationClient, everything else → iOS."""
    android = set(android_serials)

    def _factory(key: str):
        if key in android:
            return AndroidLocationClient(key)
        return LocationClient(udid=key)

    return _factory


def _free_stale_port(port: int) -> None:
    """Kill a stale trail-simulator still holding `port` from a previous run.

    A backend that didn't shut down cleanly keeps its in-memory client↔device
    bindings, so the next launch sees "client id already taken" with nothing
    connected. On POSIX we find the listener via lsof and terminate it — but
    only if its command line looks like our own backend, never an unrelated
    service that happens to own the port. No-op on Windows (see scripts/win).
    """
    if os.name != "posix":
        return

    def _listeners() -> list[int]:
        try:
            out = subprocess.run(
                ["lsof", "-ti", f"tcp:{port}", "-sTCP:LISTEN"],
                capture_output=True, text=True, timeout=5,
            ).stdout
        except (FileNotFoundError, subprocess.SubprocessError):
            return []
        return [int(p) for p in out.split() if int(p) != os.getpid()]

    for pid in _listeners():
        try:
            cmd = subprocess.run(
                ["ps", "-o", "command=", "-p", str(pid)],
                capture_output=True, text=True, timeout=5,
            ).stdout
        except subprocess.SubprocessError:
            continue
        if "trail_simulator" not in cmd and "trail-simulator" not in cmd:
            log.warning("port %d held by unrelated process (pid %d); not killing", port, pid)
            continue
        log.info("killing stale trail-simulator on port %d (pid %d)", port, pid)
        try:
            os.kill(pid, signal.SIGTERM)
        except ProcessLookupError:
            continue
        # Wait for graceful release; escalate to SIGKILL if it lingers.
        for _ in range(30):  # up to ~3s
            time.sleep(0.1)
            if pid not in _listeners():
                break
        else:
            try:
                os.kill(pid, signal.SIGKILL)
            except ProcessLookupError:
                pass


def build_app(
    manager: SessionManager,
    registry: DeviceRegistry,
    discover=None,
    journal: Journal | None = None,
) -> FastAPI:
    # Default to a journal beside the session store, so an app built over a
    # temporary store never touches the real database.
    if journal is None:
        journal = Journal(manager.store.path)
    identity = Identity(registry, manager)
    manager.attach_observatory(journal, identity)

    @asynccontextmanager
    async def lifespan(app: FastAPI):
        tasks = observatory_lifecycle.start(journal)
        try:
            yield
        finally:
            try:
                await manager.stop_all()
            except Exception:
                pass
            await observatory_lifecycle.stop(journal, tasks)

    app = FastAPI(title="Trail Simulator", lifespan=lifespan)
    app.include_router(build_router(manager, registry, discover=discover), prefix="/api")
    app.include_router(build_incident_router(journal, identity, registry), prefix="/api")
    app.include_router(build_ws_router(manager, registry, journal=journal))
    app.include_router(build_ws_steps_router())
    install_handlers(app, journal, identity)

    if FRONTEND_DIR.exists():
        app.mount(
            "/static",
            StaticFiles(directory=str(FRONTEND_DIR)),
            name="static",
        )

        @app.get("/")
        async def index():
            return FileResponse(FRONTEND_DIR / "index.html")

        @app.get("/observatory")
        async def observatory():
            return FileResponse(FRONTEND_DIR / "observatory.html")

    return app


def main() -> int:
    parser = argparse.ArgumentParser(prog="trail_simulator")
    parser.add_argument("--host", default=SETTINGS.host)
    parser.add_argument(
        "--port",
        type=int,
        default=SETTINGS.port,
        help="HTTP/WebSocket port. Avoid ports the iOS device tunnel uses: binding "
             "8787 has been observed to collide with the pymobiledevice3/RSD tunnel "
             "(tunneld stream resets, error_code=5 → GPS won't spoof). Use e.g. 8080.",
    )
    parser.add_argument(
        "--no-browser",
        action="store_true",
        help="Do not auto-open the browser.",
    )
    parser.add_argument(
        "--log-level",
        default="info",
        choices=["debug", "info", "warning", "error"],
    )
    parser.add_argument(
        "--dev-no-device",
        action="store_true",
        help="Skip preflight + use a stub device (UI preview only; no GPS injection).",
    )
    parser.add_argument(
        "--udid",
        action="append",
        default=None,
        help="Restrict to specific iPhone UDID(s) as an allow-list (repeat for "
             "several). With no --udid, every connected iPhone is discovered "
             "dynamically and more may connect while the backend runs.",
    )
    parser.add_argument(
        "--android",
        action="append",
        default=None,
        help="Target a rooted Android 12+ phone by adb serial (see `adb devices`). "
             "Repeat for multiple. Injects GPS via `cmd location` over adb — no app "
             "on the phone. Can be combined with --udid for a mixed device set.",
    )
    parser.add_argument(
        "--mirror",
        action="store_true",
        help="Mirror one session across all --udid devices (legacy fan-out). "
             "Default is parallel sessions — each --udid runs an independent "
             "session, addressed by the iPhone's DeviceName.",
    )
    args = parser.parse_args()

    logging.basicConfig(
        level=getattr(logging, args.log_level.upper()),
        format="%(asctime)s %(levelname)s %(name)s %(message)s",
    )

    if args.host != "127.0.0.1":
        log.warning("binding to %s — reachable from LAN (no auth)", args.host)

    # Port 8787 has been observed to collide with the iOS device tunnel
    # (pymobiledevice3/RSD): the tunneld HTTP/2 stream gets reset
    # (error_code=5) and GPS injection silently fails. Warn when targeting a
    # real device on that port; pick another (e.g. --port 8080) if it stalls.
    if args.port == 8787 and not args.dev_no_device:
        log.warning(
            "port 8787 can collide with the iOS device tunnel (RSD); "
            "if GPS won't spoof, retry with --port 8080"
        )

    requested_udids: list[str] = list(args.udid) if args.udid else []
    android_serials: list[str] = list(args.android) if args.android else []
    resolved_udids: list[str | None] = []
    android_devices: list[tuple[str, str]] = []  # (serial, model name)

    if args.mirror and android_serials:
        print("[error] --mirror is iOS-only and can't be combined with --android.",
              file=sys.stderr)
        return 2

    if not args.dev_no_device:
        # iOS preflight only when iPhones are in play. With --android and no
        # --udid, run Android-only and skip the iOS tunnel entirely.
        ios_in_play = bool(requested_udids) or not android_serials
        if ios_in_play:
            if not tunneld_reachable():
                print("[tunneld] NOT RUNNING", file=sys.stderr)
                print(start_instructions(), file=sys.stderr)
                return 3
            print("[tunneld] reachable at 127.0.0.1:49151")

            if requested_udids:
                # Explicit allow-list: validate each requested device up front.
                for u in requested_udids:
                    pf = preflight(udid=u)
                    print(f"[preflight] {pf.message}")
                    if not pf.ok:
                        print("[preflight] FAILED — fix above, or run with --dev-no-device to preview the UI.", file=sys.stderr)
                        return 2
                resolved_udids = list(requested_udids)
            else:
                # Dynamic mode: register whatever iPhones are connected now.
                # Zero is fine — devices that connect later appear in the app's
                # device list (discovered on-demand via /api/devices).
                discovered = asyncio.run(discover_ios())
                resolved_udids = [u for u, _ in discovered]
                if discovered:
                    print("[devices] discovered: " + ", ".join(n for _, n in discovered))
                else:
                    print("[devices] no iPhone connected yet — connect one and it "
                          "will appear in the app's device list.")

        # Android preflight: each serial must be online and API >= 31.
        if android_serials:
            try:
                online = dict(asyncio.run(list_android_devices()))
            except Exception as e:  # noqa: BLE001
                print(f"[android] adb error: {e}", file=sys.stderr)
                return 2
            for serial in android_serials:
                if serial not in online:
                    avail = ", ".join(online) or "none"
                    print(f"[android] {serial} not online via adb (available: {avail}).",
                          file=sys.stderr)
                    return 2
                sdk = asyncio.run(android_sdk_int(serial))
                if sdk < 31:
                    print(f"[android] {serial} is API {sdk}; need Android 12+ (API 31) "
                          "for app-free `cmd location` injection.", file=sys.stderr)
                    return 2
                android_devices.append((serial, online[serial]))
                print(f"[android] {serial} ready (API {sdk}, {online[serial]})")
    else:
        print("[preflight] SKIPPED (--dev-no-device) — GPS injection is stubbed.")
        resolved_udids = [requested_udids[0] if requested_udids else None]

    store = Store()
    registry = DeviceRegistry()

    if args.dev_no_device:
        # Stub: register a single fake device named after this Mac.
        import socket
        fake_udid = resolved_udids[0] or "DEV-STUB"
        registry.register(udid=fake_udid, name=socket.gethostname())
        def _factory(udid):
            return _StubLocation(udid=udid)
        manager = SessionManager(device_factory=_factory, store=store)
    elif args.mirror and len(resolved_udids) > 1:
        # Legacy mirror mode: one controller, MultiLocationClient across N devices.
        mirror_udids = [u for u in resolved_udids if u is not None]
        primary_udid = mirror_udids[0]
        try:
            primary_name = asyncio.run(fetch_device_name(primary_udid))
        except Exception:  # noqa: BLE001
            primary_name = primary_udid
        registry.register(udid=primary_udid, name=primary_name)
        mirror_client = MultiLocationClient(mirror_udids)
        def _factory(udid):  # returns the shared mirror client regardless of udid
            return mirror_client
        manager = SessionManager(device_factory=_factory, store=store)
        print(f"[devices] mirror mode active for {len(resolved_udids)} devices")
    else:
        # Default: one SessionController per device (iOS + Android), parallel.
        # iOS devices are named from lockdown DeviceName; Android from getprop.
        for u in resolved_udids:
            if u is None:
                continue
            try:
                name = asyncio.run(fetch_device_name(u))
            except Exception as e:  # noqa: BLE001
                log.warning("could not read DeviceName for %s, using UDID: %s", u, e)
                name = u
            registry.register(udid=u, name=name)
        for serial, name in android_devices:
            registry.register(udid=serial, name=name, device_type="android")
        manager = SessionManager(
            device_factory=_make_device_factory({s for s, _ in android_devices}),
            store=store,
        )
    total = len([u for u in resolved_udids if u is not None]) + len(android_devices)
    if total > 1 and not args.mirror:
        names = ", ".join(n for _, n in registry.list_devices())
        print(f"[devices] parallel session mode for {total} devices: {names}")

    from .api.ws_steps import broadcaster as _step_broadcaster

    async def _on_step_clients_change() -> None:
        await asyncio.gather(*[c._broadcast() for _, c in manager.list_active()])

    _step_broadcaster.set_change_callback(_on_step_clients_change)
    _step_broadcaster.set_registry(registry)

    # On-demand discovery for /api/devices: refresh the registry from the
    # live USB/adb device set each time the app asks. An explicit --udid /
    # --android allow-list (if given) filters what surfaces. Disabled for the
    # stub and legacy mirror modes, which manage their own fixed registry.
    discover = None
    if not args.dev_no_device and not (args.mirror and len(resolved_udids) > 1):
        allow = set(requested_udids) | set(android_serials)

        async def discover():
            devs = await discover_connected()
            return [d for d in devs if not allow or d[0] in allow]

    # Recent log lines for faults (ADR-0046), and the journal beside the store.
    journal = Journal(store.path, log_buffer=LogRingBuffer().install())
    app = build_app(manager, registry, discover=discover, journal=journal)

    _free_stale_port(args.port)

    url = f"http://{args.host}:{args.port}/"
    if not args.no_browser:
        try:
            webbrowser.open(url)
        except Exception:
            pass
    print(f"[trail-simulator] UI at {url}")

    config = uvicorn.Config(
        app,
        host=args.host,
        port=args.port,
        log_level=args.log_level,
        access_log=False,
    )
    server = uvicorn.Server(config)
    try:
        asyncio.run(server.serve())
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
