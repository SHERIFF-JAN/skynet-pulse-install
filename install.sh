#!/bin/sh
# ==================================================================
#  PULSE VPN MANAGER — public bootstrap installer (password-gated)
#  One permanent URL. Asks for a password, downloads the ENCRYPTED
#  installer for this router's arch, decrypts it, verifies SHA256,
#  then runs it. No GitHub token needed. The encrypted blob is
#  useless without the password.
#
#     sh -c "$(wget -qO- https://raw.githubusercontent.com/SHERIFF-JAN/skynet-pulse-install/main/install.sh)"
#     Installation password: ****
#
#  Non-interactive:  PULSE_PASS=... sh install.sh
#
#  REM Scanner (optional, asked after the VPN manager is installed):
#     PULSE_SCANNER=yes|no|only   only = install/update just the scanner
#     REM_CODE='REMSCAN:…' REM_NET=TMCELL REM_EVERY=6   (otherwise asked)
# ==================================================================
set -u

BASE="https://raw.githubusercontent.com/SHERIFF-JAN/skynet-pulse-install/main"
MIRROR="${PULSE_MIRROR:-}"
PASS="${PULSE_PASS:-}"
SCANNER="${PULSE_SCANNER:-}"

RED='\033[0;31m'; GRN='\033[0;32m'; YLW='\033[1;33m'; CYN='\033[0;36m'; NC='\033[0m'
ok(){ printf "${GRN}[ OK ]${NC} %s\n" "$1"; }
inf(){ printf "${CYN}[ .. ]${NC} %s\n" "$1"; }
wrn(){ printf "${YLW}[ !! ]${NC} %s\n" "$1"; }
die(){ printf "${RED}[ERR ]${NC} %s\n" "$1" >&2; exit 1; }

TMP=$(mktemp -d /tmp/pulse-boot.XXXXXX) || die "cannot create temporary directory."
trap 'stty echo 2>/dev/null; rm -rf "$TMP"' EXIT
trap 'exit 1' HUP INT TERM

# ---- 1. detect arch ---------------------------------------------
PKGARCH=""; [ -f /etc/openwrt_release ] && { . /etc/openwrt_release; PKGARCH="${DISTRIB_ARCH:-}"; }
MACH=$(uname -m 2>/dev/null || echo "")
case "$PKGARCH$MACH" in
  *aarch64*|*arm64*)  RARCH=aarch64;;
  *arm_*|*armv7*|*armhf*) RARCH=arm;;
  *mipsel*|*mipsle*)  RARCH=mipsel;;
  *mips*)             RARCH=mips;;
  *x86_64*|*amd64*)   RARCH=x86_64;;
  *riscv64*)          RARCH=riscv64;;
  *) RARCH=unknown;;
esac
[ "$RARCH" = unknown ] && die "Unsupported architecture ($PKGARCH / $MACH)."
if command -v curl >/dev/null 2>&1; then FETCH=curl
elif command -v wget >/dev/null 2>&1; then FETCH=wget
else die "curl or wget required."; fi
inf "architecture: $RARCH"

get(){ # $1 url  $2 out  (public, no auth)
  if [ "$FETCH" = curl ]; then curl -fsSL -o "$2" "$1"; else wget -q -O "$2" "$1"; fi
}
fetch(){ # $1 relpath  $2 out — try main URL then mirror
  get "$BASE/$1" "$2" 2>/dev/null && [ -s "$2" ] && return 0
  [ -n "$MIRROR" ] && get "$MIRROR/$1" "$2" 2>/dev/null && [ -s "$2" ] && { wrn "used mirror for $1"; return 0; }
  return 1
}

# ---- 2. ensure openssl (for decryption) -------------------------
ensure_openssl(){
  command -v openssl >/dev/null 2>&1 && return 0
  inf "installing openssl-util…"
  if command -v apk >/dev/null 2>&1; then apk update >/dev/null 2>&1; apk add openssl-util >/dev/null 2>&1
  elif command -v opkg >/dev/null 2>&1; then opkg update >/dev/null 2>&1; opkg install openssl-util >/dev/null 2>&1; fi
  command -v openssl >/dev/null 2>&1 || die "openssl not available (install openssl-util manually)."
}

# ---- 3. manifest: arch -> enc file + expected decrypted sha ------
fetch "manifest.txt" "$TMP/manifest.txt" || die "cannot fetch manifest (check network / URL)."
ROW=$(awk -v a="$RARCH" '$1==a{print; exit}' "$TMP/manifest.txt")
[ -n "$ROW" ] || die "no build published for arch '$RARCH' yet."
ENC=$(echo "$ROW" | awk '{print $2}')
WANT=$(echo "$ROW"  | awk '{print $3}')
[ -n "$ENC" ] && [ -n "$WANT" ] || die "malformed manifest row."
SROW=$(awk -v a="scanner-$RARCH" '$1==a{print; exit}' "$TMP/manifest.txt")
[ "$SCANNER" = only ] && [ -z "$SROW" ] && die "no REM Scanner build for '$RARCH' yet."

# ---- 4. password ------------------------------------------------
if [ -z "$PASS" ]; then
  printf "Installation password: "
  # stock OpenWrt has no stty: hide the input with ash's read -s when available
  if (echo x | read -rs _) 2>/dev/null; then IFS= read -rs PASS
  else stty -echo 2>/dev/null; IFS= read -r PASS; stty echo 2>/dev/null; fi
  echo
fi
[ -n "$PASS" ] || die "Installation password required."
export PULSE_PASS="$PASS"   # openssl reads it from the environment, not from the command line

# ---- 5. download + decrypt + verify -----------------------------
ensure_openssl
decrypt(){ # $1 in  $2 out
  openssl enc -d -aes-256-cbc -pbkdf2 -iter 200000 -pass env:PULSE_PASS -in "$1" -out "$2" 2>/dev/null
}
if [ "$SCANNER" != only ]; then
inf "downloading encrypted installer…"
fetch "$ENC" "$TMP/pkg.enc" || die "cannot download $ENC."
inf "decrypting…"
if ! decrypt "$TMP/pkg.enc" "$TMP/installer.sh"; then
  die "Wrong password or corrupted download — access denied."
fi
GOT=$(sha256sum "$TMP/installer.sh" 2>/dev/null | awk '{print $1}')
[ "$GOT" = "$WANT" ] || die "integrity check failed (sha mismatch) — refusing to run."
rm -f "$TMP/pkg.enc"
ok "password accepted, installer verified"

# ---- 6. run -----------------------------------------------------
chmod +x "$TMP/installer.sh"
sh "$TMP/installer.sh" "$@" || exit "$?"
rm -f "$TMP/installer.sh"
fi

# ---- 7. REM Scanner (optional) ------------------------------------
LIB=/usr/lib/rem-scanner
SCONF=/etc/rem-scanner/settings
kb_free(){ df -k "$1" 2>/dev/null | awk 'NR==2{print $4}'; }
mem_avail(){ awk '/^MemAvailable:/{print int($2/1024)}' /proc/meminfo 2>/dev/null; }

install_scanner(){
  SENC=$(echo "$SROW" | awk '{print $2}'); SWANT=$(echo "$SROW" | awk '{print $3}'); SVER=$(echo "$SROW" | awk '{print $4}')
  [ -n "$SENC" ] && [ -n "$SWANT" ] || { wrn "malformed scanner row in manifest — scanner skipped."; return 1; }
  # the scanner (~31 MB) lives on flash: unpacking it to /tmp would cost the same amount of RAM
  mkdir -p "$LIB" || { wrn "cannot create $LIB"; return 1; }
  free_kb=$(kb_free "$LIB"); old_kb=0
  [ -f "$LIB/rem-scanner" ] && old_kb=$(( $(wc -c <"$LIB/rem-scanner") / 1024 ))
  if [ -n "$free_kb" ] && [ $(( free_kb + old_kb )) -lt 40000 ]; then
    wrn "not enough flash for REM Scanner: $(( (free_kb + old_kb) / 1024 )) MB free, need 40 MB — skipped."; return 1
  fi
  m=$(mem_avail); [ -n "$m" ] && [ "$m" -lt 50 ] && wrn "only $m MB RAM available — scans need ~45 MB and will wait for free memory."
  inf "downloading REM Scanner ${SVER:-}…"
  fetch "$SENC" "$TMP/scan.enc" || { wrn "cannot download $SENC — scanner skipped."; return 1; }
  decrypt "$TMP/scan.enc" "$TMP/scan.gz" || { wrn "cannot decrypt the scanner (wrong password?) — skipped."; return 1; }
  rm -f "$TMP/scan.enc"
  GOT=$(sha256sum "$TMP/scan.gz" | awk '{print $1}')
  [ "$GOT" = "$SWANT" ] || { wrn "scanner integrity check failed — skipped."; return 1; }
  fetch "rem-scan.sh" "$TMP/rem-scan" && head -n1 "$TMP/rem-scan" | grep -q '^#!/bin/sh' ||
    { wrn "cannot download rem-scan.sh — scanner skipped."; return 1; }
  gunzip -c "$TMP/scan.gz" >"$LIB/rem-scanner.new" && chmod 755 "$LIB/rem-scanner.new" &&
    mv "$LIB/rem-scanner.new" "$LIB/rem-scanner" || { rm -f "$LIB/rem-scanner.new"; wrn "cannot write $LIB (flash full?)"; return 1; }
  rm -f "$TMP/scan.gz"
  echo "${SVER:-?}" >"$LIB/version"
  cp "$TMP/rem-scan" /usr/bin/rem-scan && chmod 755 /usr/bin/rem-scan || { wrn "cannot install /usr/bin/rem-scan"; return 1; }

  # settings: keep the old ones, ask only what is missing (or everything when interactive)
  CODE=""; NET=""; ISP=""; SCOPE=all; WAN_IF=wan; EVERY=6; EXTRA=""
  [ -f "$SCONF" ] && . "$SCONF"
  if [ -n "${REM_CODE:-}" ]; then CODE="$REM_CODE"
  elif [ -t 0 ]; then
    printf "Binding code from the bot (Panel → Scanner IP → Cloud → Binding code)%s: " "${CODE:+ [Enter — keep]}"
    IFS= read -r a; a=$(echo "$a" | tr -d ' \r'); [ -n "$a" ] && CODE="$a"
  fi
  if [ -n "${REM_NET:-}" ]; then NET="$REM_NET"
  elif [ -t 0 ]; then
    printf "Network: 1 — TMCELL, 2 — TurkmenTelekom, 3 — AŞTU (АГТС), or a name%s: " "${NET:+ [Enter — $NET]}"
    IFS= read -r a
    case "$a" in 1) NET=TMCELL;; 2) NET=TurkmenTelekom;; 3) NET="AŞTU";; "") ;; *) NET="$a";; esac
  fi
  if [ -n "${REM_EVERY:-}" ]; then EVERY="$REM_EVERY"
  elif [ -t 0 ]; then
    printf "Auto-scan every N hours (1,2,3,4,6,8,12,24; 0 — off) [%s]: " "$EVERY"; IFS= read -r a; [ -n "$a" ] && EVERY="$a"
  fi
  case "$EVERY" in 0|1|2|3|4|6|8|12|24) ;; *) wrn "bad interval '$EVERY' — using 6"; EVERY=6;; esac
  q(){ printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }
  mkdir -p /etc/rem-scanner && chmod 700 /etc/rem-scanner
  ( umask 077
    { echo "# REM Scanner settings (install.sh). Edit and run: rem-scan check"
      echo "CODE=$(q "$CODE")"; echo "NET=$(q "$NET")"; echo "ISP=$(q "$ISP")"; echo "SCOPE=$(q "$SCOPE")"
      echo "WAN_IF=$(q "$WAN_IF")"; echo "EVERY=$EVERY"; echo "EXTRA=$(q "$EXTRA")"
    } >"$SCONF" ) || { wrn "cannot write $SCONF"; return 1; }
  ok "REM Scanner ${SVER:-} installed (command: rem-scan)"
  if [ -n "$CODE" ]; then
    rem-scan check || wrn "binding code check failed — fix CODE in $SCONF, then: rem-scan check"
  else
    wrn "no binding code yet — put it into $SCONF (CODE=…), then: rem-scan check"
  fi
  rem-scan every "$EVERY"
  return 0
}

if [ -n "$SROW" ] && [ "$SCANNER" != no ]; then
  if [ -z "$SCANNER" ]; then
    if [ -t 0 ]; then
      printf "Install REM Scanner (finds the fastest IPs for the bot, ~31 MB flash, ~45 MB RAM while scanning)? [y/N]: "
      IFS= read -r a; case "$a" in y|Y|yes|YES|д|Д|да) SCANNER=yes;; esac
    fi
  fi
  if [ "$SCANNER" = yes ] || [ "$SCANNER" = only ]; then
    install_scanner || [ "$SCANNER" != only ] || exit 1
  fi
fi
unset PULSE_PASS PASS
# Previous bootstraps kept both archives in this fixed directory.
if [ -d /tmp/pulse-boot ] && [ ! -L /tmp/pulse-boot ]; then
  rm -f /tmp/pulse-boot/manifest.txt /tmp/pulse-boot/pkg.enc /tmp/pulse-boot/installer.sh
  rmdir /tmp/pulse-boot 2>/dev/null || :
fi
ok "done."
