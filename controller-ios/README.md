# TrailController — Xcode Setup & Sideload Guide

TrailController is a sideloaded native iOS app that replaces the trail-simulator web UI. Three tabs: **Map** (MapKit with two-tap pin selection, breadcrumb trail, address search, Walk/Pause/Resume/Stop, speed slider, cooldown handling), **Health** (HealthKit step writing), and **Settings** (backend address, identity, device binding). It drives the backend over your LAN — HTTP for REST calls (`/api/*`), plus WebSockets for live state (`/ws/live`) and steps (`/ws/steps`). A free Apple ID is enough to sideload it.

The Xcode project already exists in this repo (`controller-ios/ControllerApp/`). This guide tells you how to open, sign, build, and sideload it — you do **not** create the project from scratch.

## 1. Open the Xcode project

1. Open Xcode (16 or later).
2. **File → Open…** → select `controller-ios/ControllerApp/ControllerApp.xcodeproj`.
3. Wait for Xcode to resolve the project. The source lives one level below the `.xcodeproj`, under `ControllerApp/ControllerApp/`:
   ```
   ControllerApp/ControllerApp/App/          # @main entry (ControllerAppApp.swift)
   ControllerApp/ControllerApp/Models/       # Codable request/response types
   ControllerApp/ControllerApp/Network/      # BackendClient (REST), LiveStatusSubscriber (WS), BackendConfig
   ControllerApp/ControllerApp/Health/       # HealthStore, HealthWriter, StepClient
   ControllerApp/ControllerApp/Store/        # SessionStore (state + breadcrumb)
   ControllerApp/ControllerApp/Views/        # RootView (tabs), MapScreen, SessionControls, SearchBar,
                                             # SettingsScreen, FollowSheet, HealthTabView, StepCompanionsPanel
   ControllerApp/ControllerApp/Resources/    # Info.plist, entitlements
   ControllerApp/ControllerApp/Assets.xcassets
   ```
   Tests live alongside in `ControllerApp/ControllerAppTests/`.

## 2. Signing

1. Click the top-level project in the navigator → select the **ControllerApp** target.
2. **Signing & Capabilities** tab → **Team** → pick your Apple ID (add one via Xcode → Settings → Accounts if needed).
3. Set a unique **Bundle Identifier**, e.g. `com.yourname.trailcontroller`. Apple requires it to be globally unique, so use your own reverse-domain prefix.
4. Ensure **Automatically manage signing** is checked.

## 3. Info.plist path (already configured)

The target's **Build Settings → Info.plist File** is set to `ControllerApp/Resources/Info.plist`. You don't need to change anything — this is noted only for troubleshooting. If the build fails with a missing-Info.plist error after moving files around, confirm that Build Setting still points at `ControllerApp/Resources/Info.plist`.

The bundled `Info.plist` already declares the keys the app needs:
- `NSLocationWhenInUseUsageDescription` — used only to center the map on you; coordinates are never sent to the backend.
- `NSLocalNetworkUsageDescription` — needed to reach the backend over your local Wi-Fi.
- `NSAppTransportSecurity → NSAllowsLocalNetworking` — allows the plain-HTTP LAN connection to the Mac.
- `NSHealthShareUsageDescription` / `NSHealthUpdateUsageDescription` — for the Health tab's HealthKit writes.
- `UIBackgroundModes` — keeps the step stream alive while the screen is off.

## 4. Build

1. Pick any iOS Simulator (or your iPhone — see step 5) as the run destination.
2. Build with **⌘B**. To run the test suite, press **⌘U** (targets `ControllerAppTests`).

> **Note**: The deployment target is **iOS 17.0** (`IPHONEOS_DEPLOYMENT_TARGET = 17.0`) — the app installs on iPhones running iOS 17 or later. Build with Xcode 16 or later.

## 5. Sideload to a physical iPhone

1. Connect iPhone via USB. Trust the Mac on the phone if prompted.
2. Select your iPhone as the run destination in the toolbar.
3. Click **Run** (⌘R). Xcode builds and installs.
4. On the phone: **Settings → General → VPN & Device Management** → trust your developer certificate.
5. Open **TrailController** — it will ask for Location and Local Network permission. Grant both so the map can center on you and the app can reach the backend.

> **Note**: Free Apple ID sideloads expire after 7 days. Re-run from Xcode to refresh.

## 6. Connect to trail-simulator

1. On the Mac, start the backend bound to the LAN (run from the project root, see the top-level [`README.md`](../README.md)):
   ```bash
   uv run trail-simulator --host 0.0.0.0 --port 8080
   ```
   Use **port 8080, not 8787.** pymobiledevice3's RSD tunnel listens on `127.0.0.1:8787` on the iPhone itself, so with the backend on 8787 the phone's outbound LAN request gets intercepted by its own tunnel and GPS spoofing silently fails. Any other free port works.

   The URL baked into the app is `http://127.0.0.1:8787`, which is only useful in the iOS Simulator on the same Mac. On a physical iPhone you have to point it at the Mac's LAN IP anyway.
2. In TrailController, tap the **gear** icon (top right) → **Settings**.
3. In the **Backend** field, enter the Mac's address as a full URL **including the port**, e.g. `http://my-mac.local:8080` (the name from `scutil --get LocalHostName` on that Mac, plus `.local`) or `http://192.168.1.50:8080` (its LAN IP). Leave out `:8080` and the app tries port 80 and can't find the backend.
4. Tap **Test connection**. On success you'll see `OK — state: idle`. On failure you'll see `Failed: …` — check that the backend is running with `--host 0.0.0.0`, that both devices are on the same Wi-Fi, and that the IP/port are correct.
5. Tap **Save**. The app reconnects the `/ws/live` WebSocket to the new address and persists it for next launch.

## 7. Using the app

1. **Drop pins.** Tap the map once to drop the **Start** pin (green), then tap again to drop the **End** pin (red). A crosshair overlay shows until both pins are set. Alternatively, use the **search bar** at the top — type an address or place name, hit search, and tap a result to drop the next pin there.
2. **Pick a speed.** Drag the **Speed** slider (0.5–20 km/h; defaults to a 4 km/h walking pace).
3. **Walk.** Tap **Walk**. The button is enabled only once both pins are set and the session is idle. If the requested move is gated by the backend cooldown, an alert appears with the reason, jump distance, and required wait — you can dismiss it or tap **Skip cooldown**.
4. **Watch the route.** A blue dot marks the live position and a green breadcrumb polyline traces the path as the route plays. The breadcrumb only extends while the session is in an active state (`starting`, `running`, or `paused`) — it never splices in stale coordinates from a previous route.
5. **Pause / Resume / Stop.** **Pause** appears while running; **Resume** appears while paused; **Stop** appears in any active state (`starting`, `running`, `paused`, `reconnecting`).
6. **Reset.** Tap the **Reset pins** button (top-right of the map) to clear both pins and the breadcrumb so you can plan a fresh route.

### State pill

The pill in the top-left navigation bar reflects the live `SessionState` from the backend: `idle`, `starting`, `running`, `paused`, `stopping`, `reconnecting`, or `error` (an unrecognized value shows as `unknown`). It is color-coded — green for running, orange for paused, yellow for stopping/reconnecting, blue for starting, red for error.

### Identity and following

Settings → **Identity** holds this phone's UUID, sent as `X-Client-Id` on every
request so the backend can route it to its own session. It defaults to the
device name and can be anything unique; **Save** calls `POST /api/bind` and the
backend returns `409` if another device already holds it. With a single device
it binds automatically. With several, pick this iPhone under Settings → Device
first.

Picking a device under Settings → Device also fills the Identity field with that
device's exact name (unsaved; tap **Save UUID** to bind it). A line under the
field says whether the text matches a listed device name: "✓ matches Anna’s
iPhone", or that no device name matches. The backend compares loosely (`'` and
`’` are the same, case and extra spaces are ignored), so you don't have to type
the curly apostrophe. The app percent-encodes `X-Client-Id` and `X-Device-Name`
so such characters survive the header.

If **Save UUID** gets a `409` because another ID already holds the phone, the
reason shows under the field and the app asks "Request binding refresh?". Say
yes, then read the 4-digit code from the backend's log or from the banner on its
web UI or observatory page, and type it in the "Enter binding code" prompt. A
correct code takes the phone over for this ID and saves it. A wrong code asks
again and says how many attempts are left; after three wrong codes, or 5
minutes, the request is void and you tap Save UUID to start again.

Map → **Follow** watches another phone's session. *Watch on map only* mirrors
the leader's position onto your map and leaves your GPS alone; *mirror onto this
phone* spoofs your GPS along the leader's route until you tap Stop. See the
top-level [`README.md`](../README.md) for the backend side.

If the live connection drops while you're on another tab, the Settings tab picks
up an unread badge; opening Settings clears it.

### Step companions

The **Step companions** panel below the controls lists any companion connections currently active on the backend, or "No step companions connected." when none are attached. Step writing is now handled directly by the Health tab in this app — see section 8 below.

## 8. HealthKit (built-in)

The Health tab handles step-to-HealthKit writing on this device:
- First launch prompts for HealthKit write permission.
- "Write steps to HealthKit" toggle controls the `/ws/steps` subscription.
- Session and cumulative counters track what's been written.

A free Apple ID is sufficient — HealthKit is supported under Apple's free provisioning for personal sideloads (same 7-day expiry as the rest of the app).
