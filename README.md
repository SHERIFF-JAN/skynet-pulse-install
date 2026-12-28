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

## REM Scanner (optional)

After the VPN manager is installed, `install.sh` offers **REM Scanner**: it scans the provider's
network on a schedule and sends the fastest Google IPs to the bot's cloud. Same password; it asks
for the binding code from the bot (Panel → 🛰 Scanner IP → ☁️ Cloud → 🔑 Binding code).

```sh
# only install / update the scanner (settings are kept)
PULSE_SCANNER=only sh -c "$(wget -qO- https://raw.githubusercontent.com/SHERIFF-JAN/skynet-pulse-install/main/install.sh)"
```

On the router: `rem-scan status` · `rem-scan run` · `rem-scan log` · `rem-scan every 6` · `rem-scan uninstall`.

Resources (aarch64, measured): **31 MB of flash**; while scanning **~36–50 MB RAM** (Go heap capped at
24 MB, ~23 MB of code), nothing between scans. A scan does not start with less than 45 MB RAM available,
and under memory pressure the kernel kills the scanner first, not the VPN. If the default route goes
through the VPN, only the scanner's traffic is sent straight to the WAN.

**Publishing a new scanner** (the password stays on your computer):

```sh
bash tools/pack-scanner.sh          # builds from SkyNet-BOT/scanner, asks the installation password
git add rem-scanner-aarch64.enc manifest.txt && git commit -m "REM Scanner for routers" && git push
```
