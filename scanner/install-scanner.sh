#!/bin/sh
# ==================================================================
#  REM SCANNER for OpenWrt routers — password-gated installer.
#  Downloads the ENCRYPTED scanner for this router's arch, decrypts it,
#  verifies SHA256, links it to the bot's cloud and schedules auto-scans.
#
#     sh -c "$(wget -qO- https://raw.githubusercontent.com/SHERIFF-JAN/skynet-pulse-install/main/scanner/install-scanner.sh)"
#
#  Non-interactive:
#     REM_PASS=... REM_CODE='REMSCAN:...' REM_NET=TMCELL REM_EVERY=6 sh install-scanner.sh
#  Optional: REM_ISP=altyn,agts  REM_SCOPE=all|local|google  REM_WAN=wan  REM_EXTRA="-quick"
#            REM_RAW / REM_REL — mirror for scanner/*.sh and for the release files
#  Update to the latest scanner: run the same command again (settings are kept).
# ==================================================================
set -u

REPO="SHERIFF-JAN/skynet-pulse-install"
RAW="${REM_RAW:-https://raw.githubusercontent.com/$REPO/main/scanner}"   # override: mirror / test server
REL="${REM_REL:-https://github.com/$REPO/releases/download/scanner}"
CONF=/etc/rem-scanner/settings
LIB=/usr/lib/rem-scanner

RED='\033[0;31m'; GRN='\033[0;32m'; YLW='\033[1;33m'; CYN='\033[0;36m'; NC='\033[0m'
ok(){ printf "${GRN}[ OK ]${NC} %s\n" "$1"; }
inf(){ printf "${CYN}[ .. ]${NC} %s\n" "$1"; }
wrn(){ printf "${YLW}[ !! ]${NC} %s\n" "$1"; }
die(){ printf "${RED}[ERR ]${NC} %s\n" "$1" >&2; exit 1; }

[ "$(id -u)" = 0 ] || die "run as root."

TMP=$(mktemp -d /tmp/rem-scan-inst.XXXXXX) || die "cannot create temporary directory."
trap 'stty echo 2>/dev/null; rm -rf "$TMP"' EXIT
trap 'exit 1' HUP INT TERM

# ---- 1. arch ------------------------------------------------------
PKGARCH=""; [ -f /etc/openwrt_release ] && { . /etc/openwrt_release; PKGARCH="${DISTRIB_ARCH:-}"; }
MACH=$(uname -m 2>/dev/null || echo "")
case "$PKGARCH$MACH" in
  *aarch64*|*arm64*)  RARCH=aarch64;;
  *arm_*|*armv7*|*armhf*) RARCH=arm;;
  *mipsel*|*mipsle*)  RARCH=mipsel;;
  *mips*)             RARCH=mips;;
  *x86_64*|*amd64*)   RARCH=x86_64;;
  *) RARCH=unknown;;
esac
[ "$RARCH" = unknown ] && die "unsupported architecture ($PKGARCH / $MACH)."
if command -v curl >/dev/null 2>&1; then FETCH=curl
elif command -v wget >/dev/null 2>&1; then FETCH=wget
else die "curl or wget required."; fi
get(){ if [ "$FETCH" = curl ]; then curl -fsSL -o "$2" "$1"; else wget -q -O "$2" "$1"; fi; }
inf "architecture: $RARCH"

# ---- 2. tools -----------------------------------------------------
pkg_add(){ # $1 package
  if command -v apk >/dev/null 2>&1; then apk update >/dev/null 2>&1; apk add "$1" >/dev/null 2>&1
  elif command -v opkg >/dev/null 2>&1; then opkg update >/dev/null 2>&1; opkg install "$1" >/dev/null 2>&1; fi
}
command -v openssl >/dev/null 2>&1 || { inf "installing openssl-util…"; pkg_add openssl-util; }
command -v openssl >/dev/null 2>&1 || die "openssl not available (install openssl-util manually)."
command -v gunzip >/dev/null 2>&1 || die "gunzip not found."

# ---- 3. manifest --------------------------------------------------
get "$REL/manifest.txt" "$TMP/manifest.txt" 2>/dev/null && [ -s "$TMP/manifest.txt" ] ||
  die "cannot fetch the scanner manifest (network / not published yet)."
ROW=$(awk -v a="$RARCH" '$1==a{print; exit}' "$TMP/manifest.txt")
[ -n "$ROW" ] || die "no scanner build for '$RARCH' yet."
ENC=$(echo "$ROW" | awk '{print $2}'); WANT=$(echo "$ROW" | awk '{print $3}'); VER=$(echo "$ROW" | awk '{print $4}')
[ -n "$ENC" ] && [ -n "$WANT" ] || die "malformed manifest row."

# ---- 4. space -----------------------------------------------------
mkdir -p "$LIB" /etc/rem-scanner || die "cannot create $LIB"
chmod 700 /etc/rem-scanner
kb(){ df -k "$1" 2>/dev/null | awk 'NR==2{print $4}'; }
FLASH=$(kb "$LIB"); TMPKB=$(kb /tmp)
OLD=0; [ -f "$LIB/rem-scanner.gz" ] && OLD=$(( $(wc -c <"$LIB/rem-scanner.gz") / 1024 ))
[ -z "$FLASH" ] || [ $(( FLASH + OLD )) -gt 14000 ] || die "not enough flash: $(( FLASH + OLD )) KB free, need ~14 MB."
[ -z "$TMPKB" ] || [ "$TMPKB" -gt 70000 ] || die "not enough RAM in /tmp: $TMPKB KB free, need ~70 MB during install."

# ---- 5. password --------------------------------------------------
PASS="${REM_PASS:-}"
if [ -z "$PASS" ]; then
  printf "Installation password: "
  stty -echo 2>/dev/null; IFS= read -r PASS; stty echo 2>/dev/null; echo
fi
[ -n "$PASS" ] || die "installation password required."

# ---- 6. download + decrypt + verify --------------------------------
inf "downloading scanner $VER…"
get "$REL/$ENC" "$TMP/pkg.enc" 2>/dev/null && [ -s "$TMP/pkg.enc" ] || die "cannot download $ENC."
inf "decrypting…"
export REM_PASS="$PASS"
openssl enc -d -aes-256-cbc -pbkdf2 -iter 200000 -pass env:REM_PASS -in "$TMP/pkg.enc" -out "$TMP/rem-scanner.gz" 2>/dev/null ||
  die "wrong password or corrupted download — access denied."
unset REM_PASS PASS
rm -f "$TMP/pkg.enc"
GOT=$(sha256sum "$TMP/rem-scanner.gz" | awk '{print $1}')
[ "$GOT" = "$WANT" ] || die "integrity check failed (sha mismatch) — refusing to install."
gunzip -t "$TMP/rem-scanner.gz" 2>/dev/null || die "archive is damaged."
ok "password accepted, scanner $VER verified"

get "$RAW/rem-scan.sh" "$TMP/rem-scan" 2>/dev/null && [ -s "$TMP/rem-scan" ] || die "cannot download rem-scan.sh."
head -n1 "$TMP/rem-scan" | grep -q '^#!/bin/sh' || die "rem-scan.sh looks wrong."

# ---- 7. settings --------------------------------------------------
CODE=""; NET=""; ISP=""; SCOPE=all; WAN_IF=wan; EVERY=6; EXTRA=""
[ -f "$CONF" ] && . "$CONF"
ask(){ # $1 prompt  $2 default → $ANS
  if [ -t 0 ]; then printf "%s" "$1"; IFS= read -r ANS; else ANS=""; fi
  [ -n "$ANS" ] || ANS="$2"
}
if [ -n "${REM_CODE:-}" ]; then CODE="$REM_CODE"
elif [ -z "$CODE" ] || [ -t 0 ]; then
  hint=""; [ -n "$CODE" ] && hint=" [Enter — keep current]"
  ask "Binding code from the bot (Panel → Scanner IP → Cloud → Binding code)$hint: " "$CODE"
  CODE=$(echo "$ANS" | tr -d ' \r\n')
fi
case "$CODE" in REMSCAN:*|[A-Za-z0-9_-]*) ;; *) CODE="";; esac
[ -n "$CODE" ] || die "binding code required (REMSCAN:…)."

if [ -n "${REM_NET:-}" ]; then NET="$REM_NET"
elif [ -t 0 ]; then
  printf "Network: 1 — TMCELL, 2 — TurkmenTelekom, 3 — AŞTU (АГТС), or type a name%s: " "${NET:+ [Enter — $NET]}"
  IFS= read -r ANS
  case "$ANS" in 1) NET=TMCELL;; 2) NET=TurkmenTelekom;; 3) NET="AŞTU";; "") ;; *) NET="$ANS";; esac
fi
[ -n "${REM_ISP:-}" ] && ISP="$REM_ISP"
[ -n "${REM_SCOPE:-}" ] && SCOPE="$REM_SCOPE"
[ -n "${REM_WAN:-}" ] && WAN_IF="$REM_WAN"
[ -n "${REM_EXTRA:-}" ] && EXTRA="$REM_EXTRA"
if [ -n "${REM_EVERY:-}" ]; then EVERY="$REM_EVERY"
elif [ -t 0 ]; then ask "Auto-scan every N hours (1,2,3,4,6,8,12,24; 0 — off) [$EVERY]: " "$EVERY"; EVERY="$ANS"; fi
case "$EVERY" in 0|1|2|3|4|6|8|12|24) ;; *) wrn "bad interval '$EVERY' — using 6"; EVERY=6;; esac
# router-friendly defaults: fewer parallel probes than on a PC
[ -n "$EXTRA" ] || EXTRA="-workers 100 -localworkers 250 -tunnelworkers 4"

q(){ printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }
umask 077
{
  echo "# REM Scanner settings — written by install-scanner.sh"
  echo "CODE=$(q "$CODE")"
  echo "NET=$(q "$NET")"
  echo "ISP=$(q "$ISP")"
  echo "SCOPE=$(q "$SCOPE")"
  echo "WAN_IF=$(q "$WAN_IF")"
  echo "EVERY=$EVERY"
  echo "EXTRA=$(q "$EXTRA")"
} >"$CONF.tmp" && mv "$CONF.tmp" "$CONF" || die "cannot write $CONF"
chmod 600 "$CONF"
umask 022

# ---- 8. install ---------------------------------------------------
mv "$TMP/rem-scanner.gz" "$LIB/rem-scanner.gz" || die "cannot write $LIB (flash full?)"
echo "$VER" >"$LIB/version"
install -m 755 "$TMP/rem-scan" /usr/bin/rem-scan 2>/dev/null || { cp "$TMP/rem-scan" /usr/bin/rem-scan && chmod 755 /usr/bin/rem-scan; } ||
  die "cannot install /usr/bin/rem-scan"
ok "installed scanner $VER → $LIB, command: rem-scan"

# VPN bypass needs 'ip rule uidrange' (ip-full) or nft; OpenWrt 22+ has nft (fw4)
if ! command -v nft >/dev/null 2>&1 && ! ip rule help 2>&1 | grep -q uidrange; then
  inf "installing ip-full (needed to scan outside the VPN)…"; pkg_add ip-full
fi

inf "checking the binding code…"
if /usr/bin/rem-scan check; then :; else wrn "cloud check failed — fix the code and run this installer again."; fi
/usr/bin/rem-scan every "$EVERY"

if [ -t 0 ]; then
  printf "Start the first scan now in the background? [Y/n]: "; IFS= read -r ANS
  case "$ANS" in n|N|no|NO) ;; *) ( /usr/bin/rem-scan run >/dev/null 2>&1 & ); ok "scan started — progress: rem-scan log";; esac
fi
ok "done. Status: rem-scan status"
