# Pulse VPN Manager — Installer

One-line install for OpenWrt routers. Requires an **installation password** (ask the owner).

```sh
sh -c "$(wget -qO- https://raw.githubusercontent.com/SHERIFF-JAN/skynet-pulse-install/main/install.sh)"
# Installation password: ****
```

The installer is **encrypted** (AES-256) — without the password the files here are useless.
`install.sh` detects the router architecture, downloads the matching encrypted build,
decrypts it with your password, verifies SHA256, then installs.

Source code, CI and releases live in a separate private repository.

## REM Scanner on the router

Scans the provider's network on a schedule and sends the best Google IPs to the bot's cloud
(the bot then puts them into the Remnawave hosts). Needs the scanner password and the binding code
from the bot (Panel → 🛰 Scanner IP → ☁️ Cloud → 🔑 Binding code).

```sh
sh -c "$(wget -qO- https://raw.githubusercontent.com/SHERIFF-JAN/skynet-pulse-install/main/scanner/install-scanner.sh)"
```

On the router: `rem-scan status` · `rem-scan run` · `rem-scan log` · `rem-scan every 6` · `rem-scan uninstall`.
The scanner (aarch64) is published encrypted in the `scanner` release; it is stored gzip-compressed
(~11 MB of flash) and unpacked to `/tmp` only while scanning. If the router's default route goes
through a VPN, only the scanner's traffic is sent straight to the WAN, so it measures the real network.
Run the installer again to update; settings are kept.
