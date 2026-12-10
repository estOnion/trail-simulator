# On-Device Verification Checklist

Manual end-to-end verification of the TrailController iOS app against the trail-simulator backend.
Fill in **Result** (✅ / ❌) and **Notes** as you go.

- **Tester:**
- **Date:**
- **App build / commit:**
- **Backend version:** trail-simulator 0.1.0
- **Device & iOS version:**
- **Test environment:** [ ] iOS Simulator (UI/wiring only)  [ ] Physical iPhone (full GPS spoof)

> The **Simulator** validates UI + backend wiring but does **not** spoof a real device's GPS.
> Real GPS-spoofing behavior must be confirmed on a **physical iPhone** (the spoof target),
> with the Mac running `tunneld` and the device reachable (LAN or Tailscale).

---

## 0. Setup

| # | Step | Result | Notes |
|---|------|--------|-------|
| 0.1 | Backend started: `uv run trail-simulator --host 0.0.0.0 --port 8080` (not 8787 — RSD tunnel collision) | | |
| 0.2 | App launches without crash; state pill shows `idle` | | |
| 0.3 | (Device only) Settings → enter Mac LAN IP → **Test connection** → `OK — state: idle` → **Save** | | |
| 0.4 | (Device only) Granted Location + Local Network permission prompts | | |

## 1. Golden path

| # | Step | Expected | Result | Notes |
|---|------|----------|--------|-------|
| 1.1 | Tap map once | Green **Start** pin drops | | |
| 1.2 | Tap map again | Red **End** pin drops; crosshair overlay clears | | |
| 1.3 | Drag **Speed** slider | Value updates (0.5–20 km/h) | | |
| 1.4 | Tap **Walk** | Session starts; pill → `starting`/`running` | | |
| 1.5 | Watch route | Blue dot moves; green breadcrumb traces path | | |
| 1.6 | Tap **Pause** while running | Pill → `paused`; dot stops; breadcrumb frozen | | |
| 1.7 | Tap **Resume** while paused | Pill → `running`; movement resumes | | |
| 1.8 | Tap **Stop** | Pill → `idle`/`stopping`; movement halts | | |

## 2. Search

| # | Step | Expected | Result | Notes |
|---|------|----------|--------|-------|
| 2.1 | Type an address/place in search bar, run search | Results list appears | | |
| 2.2 | Tap a result | Next pin drops at that location | | |

## 3. Edge cases

| # | Step | Expected | Result | Notes |
|---|------|----------|--------|-------|
| 3.1 | Trigger a cooldown-gated move (Walk again immediately after Stop) | Cooldown alert with reason, jump distance, required wait | | |
| 3.2 | Dismiss / **Skip cooldown** in alert | Behaves as labeled | | |
| 3.3 | Tap **Reset pins** | Both pins + breadcrumb cleared | | |
| 3.4 | Background the app, then foreground | WS reconnects; pill returns to live state | | |
| 3.5 | Stop the backend mid-session | App surfaces transport/connection error gracefully | | |
| 3.6 | Leave the session in `error` (for example Walk between two pins OSRM cannot route), then place a fresh Start and End pin | Pill shows the error; **Walk**, **Stop** and **Reset GPS** are all enabled; tapping **Walk** starts a new walk and the old error clears. Repeat, but tap **Reset GPS** instead: pill → `idle` with no error and is no longer tappable | | |
| 3.7 | Make the router fail: start the backend with an unreachable `osrm_base` (for example `http://127.0.0.1:9`), place two pins, tap **Walk**, then tap the red `error` pill | Alert titled "Session error" shows the route message (naming the reason and saying it tried twice), then a separate paragraph with the remedy, and **Try again**, **Copy**, **OK** | | |
| 3.8 | In the same alert tap **Copy**, paste somewhere, then reopen the alert and tap **Try again** | The pasted text is the message only, without the remedy. **Try again** sends the same start as **Walk** (button shows "Working…", then the error returns while the router is still unreachable). If the router has recovered by the time you tap (for example a real timeout that cleared), the walk starts and the error clears | | |
| 3.9 | Leave the session in `error` from NoRoute (3.6), then tap the pill | Alert shows the message and the remedy about moving the pins; there is no **Try again** | | |

## 4. Step companions (optional)

| # | Step | Expected | Result | Notes |
|---|------|----------|--------|-------|
| 4.1 | Enable the Health tab's step writing | Panel lists this device's `/ws/steps` connection (label, UDID, total acked) | | |
| 4.2 | Nothing attached to `/ws/steps` | Panel shows "No step companions connected." | | |

## 5. Identity and following

| # | Step | Expected | Result | Notes |
|---|------|----------|--------|-------|
| 5.1 | Settings → Identity → save a UUID already held by another device | Rejected; backend returns 409; the reason shows under the field and "Already bound" offers a binding refresh (5.8), with no banner notice | | |
| 5.2 | Single device connected, fresh install | UUID auto-binds with no device picking | | |
| 5.3 | Map → Follow → *watch on map only* | Leader's position tracks on your map; your GPS untouched | | |
| 5.4 | Map → Follow → *mirror onto this phone* | Your spoofed GPS follows the leader; Stop ends it | | |
| 5.5 | Kill the backend while on the Map tab | Settings tab shows an unread badge; opening Settings clears it | | |
| 5.6 | Two phones connected. Settings → Device → pick this iPhone | The Identity field fills with the device's exact name (not saved); the line under it reads "✓ matches <name>". Type another ID: "No device name matches. Save UUID binds this ID to the device picked below." With one phone, the field is left alone | | |
| 5.7 | Type the name with a straight apostrophe and other case (`anna's iphone`) → Save UUID | Binds to the curly-apostrophe device; the hint shows ✓; Test connection works, and the backend sees the ID as `anna's iphone` | | |
| 5.8 | With the phone held by another ID, save a different ID → "Request refresh" | The backend log shows `binding refresh code NNNN` and the web UI and observatory pages show a banner with the code and time left; type the code in "Enter binding code" → "UUID saved ✓", the banner disappears, the old ID no longer routes | | |
| 5.9 | In the code prompt, enter a wrong code, then an empty one, then three wrong codes in a request; separately wait over 5 minutes | Wrong: the prompt returns with "Wrong code; 2 attempts left." and so on; empty: "Enter the 4-digit code."; third wrong or expiry: reason plus "Tap Save UUID to start again." under the field and a notice; nothing is rebound | | |

## 6. Errors, notices and the app log

Needs a physical iPhone and the Mac host unless a row says Simulator. Each row ends with what to check.

| # | Step | Expected | Result | Notes |
|---|------|----------|--------|-------|
| 6.1 | Make any request fail (stop the backend, then tap **Walk** with two pins placed) | A banner appears above the tabs with a title, message, remedy and an action button. **Got it** removes it and it does not come back until the app is closed | | |
| 6.2 | Stop the backend and wait about 5 s, then restart it and tap **Retry now** | Banner titled with the network diagnosis (for example "The host did not answer: ...") with **Retry now**; the pill reads `offline` and its alert names the start time, attempts, reason and URL. After the retry succeeds the banner shows "Resolved:", the pill returns to the session state, and the observatory has one `client.unreachable` incident for the outage | | |
| 6.3 | Stop the backend, force-quit the app, restart the backend, reopen the app | The outage is reported once, ended where the app was closed, and its message says so; the observatory shows it | | |
| 6.4 | iOS Settings > TrailController > Local Network off, reopen the app, then Settings > **Test connection** | Banner and the Test connection line say iOS is blocking Local Network access, with **Open iOS Settings**; Test connection answers in place and raises no banner | | |
| 6.5 | Turn Tailscale off on the phone while the backend URL is a Tailscale address | Wording says the URL is a Tailscale address but no VPN is active | | |
| 6.6 | Switch to cellular with a LAN backend URL | Wording says that on cellular the host's local address cannot be reached | | |
| 6.7 | Unplug the iPhone from the Mac and start a walk; plug it back in and tap **Check again** | Banner for `device.not_reachable` with **Check again**; after replugging the check succeeds and the banner is acknowledged | | |
| 6.8 | After a freeze that leaves the phone held again (state `holding`), tap **Check again** on a device banner | Outcome `holding` is in the app log; the walk can be resumed or stopped | | |
| 6.9 | Hold the device with another client, then start a walk on this phone | Banner for `addressing.device_held` with **Open admin panel**, which opens the web UI in a sheet (takeover is an operator act) | | |
| 6.10 | Settings > **Error log**; try **Copy all**, **Share** and **Send to backend** | Newest entries first, full text selectable; sending answers "Sent as incident #N" and the observatory shows the log under "App log". Against a backend that rejects it with 422 the screen says the backend is too old | | |
| 6.11 | Tap **Details** on a banner, then **Open in Observatory** on a log entry or in the pill's alert for an incident | The observatory opens in a sheet on that incident | | |
| 6.12 | Turn Location off and tap "My location"; turn Health write access off and enable step writing | Banners "Location access is off" and "Health write access is off", each with **Open iOS Settings** | | |
| 6.13 | Point the app at a backend that refuses `/ws/live` | Pill reads `refused`; the banner gives the reason the backend returned | | |

---

## Summary

- **Overall:** [ ] PASS  [ ] FAIL
- **Blocking issues found:**
- **Non-blocking issues found:**

## Phase 1.5 — HealthKit merge verification

- [ ] Fresh install → app prompts for HealthKit auth on first launch (HealthTabView "Request" button if denied initially).
- [ ] Toggle "Write steps to HealthKit" → row shows "Writes enabled".
- [ ] Start a session from the Map tab → step counter on Health tab increments live.
- [ ] Open iOS Health app → Steps source list shows TrailController writing samples.
- [ ] Background the app (home gesture) → after 2 minutes, return to app; counters should still be increasing (BackgroundAudioKeeper).
- [ ] Lock the phone → step events keep flowing (verify in Health app source data).
- [ ] Change backend URL in Settings → /ws/live and /ws/steps both reconnect; counters continue.
- [ ] Toggle off → /ws/steps disconnects, session counters reset to 0, cumulative persists.
