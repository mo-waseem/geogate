# GeoGate

A macOS app that lets a domain (and all its subdomains) open only when your public IP is in a country you choose.

Example: `facebook.com` → United Arab Emirates. Facebook opens only while your VPN is on a UAE location.

## Install

1. Double-click `GeoGate.dmg`.
2. Drag the **GeoGate** icon into the **Applications** folder.
3. Open GeoGate from Applications.

### If your Mac says "GeoGate can't be opened"

This happens the first time, because the app is not from the App Store. It is safe.

**Way 1 (no typing):**
1. Click **Done** on the message.
2. Open **System Settings** → **Privacy & Security**.
3. Scroll down. Next to "GeoGate was blocked", click **Open Anyway**.
4. Type your Mac password and click **Open**.

**Way 2 (if you see "GeoGate is damaged" or there is no Open Anyway button):**
1. Open the **Terminal** app (press `Cmd + Space`, type `Terminal`, press Enter).
2. Copy this line, paste it into Terminal, and press **Enter**:
   ```bash
   sudo xattr -dr com.apple.quarantine /Applications/GeoGate.app
   ```
3. Type your Mac password and press **Enter**. Nothing shows while you type. That is normal.
4. Open GeoGate again.

You only need to do this once.

## How it works

- A root background service (`Resources/geogate.sh`, run by launchd) asks Cloudflare (`/cdn-cgi/trace`) for your IP's country.
- It checks when macOS reports a network or VPN change (`scutil` notifications), when you edit a rule, and every 60 seconds as a backup.
- A domain that is not allowed is blocked in `/etc/hosts` (domain and `www.`) and with an `/etc/resolver/<domain>` file (all subdomains).
- If the country is unknown (offline), every rule blocks.

The app (SwiftUI, macOS 13+) edits the rules, shows the status and a health check, and has a menu bar icon:

| Icon | Meaning |
|---|---|
| Red | A domain is blocked now |
| Blue | All domains are allowed |
| Gray | The service is not running |

Quit only closes the window; the app stays in the menu bar. Use **Quit GeoGate Completely** from the menu bar to exit. Blocking keeps working when the app is closed.

## Build

Needs the Xcode Command Line Tools.

```bash
./build.sh
```

Output: `build/GeoGate.app` (Apple Silicon + Intel) and `build/GeoGate.dmg`.

The app has an ad-hoc signature only, so macOS warns the first time it opens on another Mac (see **Install** above). Sign and notarize with a Developer ID to remove that warning.

To redraw the icon: `swift make_icon.swift icon.png`, then build an `.iconset` and run `iconutil -c icns` into `Resources/AppIcon.icns`.

## Limits

- The service checks the Mac's connection. A browser-only VPN or proxy is not seen.
- A browser using its own DNS (Secure DNS / DNS over HTTPS) can skip the block.
- Anyone with an admin password can uninstall it.

## Files

- `Sources/GeoGateApp.swift`: the app
- `Resources/geogate.sh`: the service (`run`, `watch`, `install <user>`, `uninstall`)
- `Info.plist`, `build.sh`, `make_icon.swift`
