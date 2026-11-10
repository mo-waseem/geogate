# Domain Guard

A macOS app that lets a domain (and all its subdomains) open only when your public IP is in a country you choose.

Example: `facebook.com` → United Arab Emirates. Facebook opens only while your VPN is on a UAE location.

## How it works

- A root background service (`Resources/domainguard.sh`, run by launchd) asks Cloudflare (`/cdn-cgi/trace`) for your IP's country.
- It checks when macOS reports a network or VPN change (`scutil` notifications), when you edit a rule, and every 60 seconds as a backup.
- A domain that is not allowed is blocked in `/etc/hosts` (domain and `www.`) and with an `/etc/resolver/<domain>` file (all subdomains).
- If the country is unknown (offline), every rule blocks.

The app (SwiftUI, macOS 13+) edits the rules, shows the status and a health check, and has a menu bar icon:

| Icon | Meaning |
|---|---|
| Red | A domain is blocked now |
| Blue | All domains are allowed |
| Gray | The service is not running |

Quit only closes the window; the app stays in the menu bar. Use **Quit Domain Guard Completely** from the menu bar to exit. Blocking keeps working when the app is closed.

## Build

Needs the Xcode Command Line Tools.

```bash
./build.sh
```

Output: `build/Domain Guard.app` (Apple Silicon + Intel) and `build/DomainGuard.dmg`.

The app has an ad-hoc signature only. On another Mac, right-click the app → **Open** the first time (or allow it in System Settings → Privacy & Security). Sign and notarize with a Developer ID to remove that warning.

To redraw the icon: `swift make_icon.swift icon.png`, then build an `.iconset` and run `iconutil -c icns` into `Resources/AppIcon.icns`.

## Limits

- The service checks the Mac's connection. A browser-only VPN or proxy is not seen.
- A browser using its own DNS (Secure DNS / DNS over HTTPS) can skip the block.
- Anyone with an admin password can uninstall it.

## Files

- `Sources/DomainGuardApp.swift`: the app
- `Resources/domainguard.sh`: the service (`run`, `watch`, `install <user>`, `uninstall`)
- `Info.plist`, `build.sh`, `make_icon.swift`
